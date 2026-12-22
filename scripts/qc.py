#!/usr/bin/env python3
"""Vocello QC v2: the audio QC harness command line.

    python3 scripts/qc.py models list|fetch|verify|prune
    python3 scripts/qc.py runtimes setup|verify
    python3 scripts/qc.py label sample|serve|export
    python3 scripts/qc.py run | gate | report | queue | listen | calibrate | fit | eval | norms
    python3 scripts/qc.py controls build|report|fleurs|prosodic|word-panel|waves|instruments|speech|linguistics|hints|wording|locations|sounds
    python3 scripts/qc.py controls speakers|verifier|voices|voice-compare|passages|loops|doubles|rivals|regional|crossed|nuclei|prominence
    python3 scripts/qc.py confirm next|record
    python3 scripts/qc.py language-bench takes|evidence
    python3 scripts/qc.py multimodal coverage|review-cost|reserve-text|ballots|panel|bridge|bridge-panel|render-bridge|score-bridge|phonemes|segments|korean-block|korean-content|long-phones|korean-sections|korean-rejoin|korean-panel|speech-trace|text-influence|japanese-timing|japanese-pitch|speech-dynamics|clone-contrasts|clone-isolation|clone-speaker|clone-identity|review-shortcut|plan|prepare|prepare-screen|prepare-q1|prepare-q2|workflow|aggregate|qualify|report

Exit codes: 0 success (gate: pass), 1 failure (gate: fail), 2 error or usage,
3 gate warn, 4 gate not assessed (coverage-v2). See docs/reference/qc.md.
"""

from __future__ import annotations

import argparse
import json
import struct
import subprocess
import sys
import wave
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from qc import store  # noqa: E402
from qc.store import Layout  # noqa: E402

EXIT_OK, EXIT_FAIL, EXIT_ERROR, EXIT_WARN = 0, 1, 2, 3


def _print_json(value) -> None:
    print(json.dumps(value, indent=1, ensure_ascii=False, sort_keys=True))


def _csv(value: str) -> list[str]:
    return [item.strip() for item in value.split(",") if item.strip()]


# --- models -------------------------------------------------------------------

def cmd_models(args: argparse.Namespace, layout: Layout) -> int:
    from qc import models as registry

    entries = registry.load_registry(layout)
    if args.action == "list":
        rows = []
        for model in entries:
            statuses = {row["status"] for row in registry.verify_models(layout, [model])} if args.verify else set()
            rows.append({"id": model["id"], "kind": model["kind"], "runtime": model["runtime"],
                         "role": model.get("role", "primary"), "license": model["license"],
                         "memoryGB": model.get("memoryGB"), "bytes": registry.fetch_size([model]),
                         "fetched": (statuses == {"ok"}) if args.verify else
                         all(item.destination.is_file() for item in registry.model_files(layout, model))})
        if args.json:
            _print_json(rows)
        else:
            if not rows:
                print("no models registered (config/qc/models.json)")
            for row in rows:
                memory = f"{row['memoryGB']:>5} GB" if row["memoryGB"] else "     -  "
                print(f"{row['id']:<40} {row['kind']:<10} {row['runtime']:<9} {row['role']:<9} {memory} "
                      f"{row['bytes'] / 1024**3:7.2f} GB  {'fetched' if row['fetched'] else 'missing'}  {row['license']}")
        return EXIT_OK
    if args.action == "prune":
        from qc import prune

        try:
            found = prune.prune(layout, entries, dry_run=args.dry_run)
        except (prune.PruneError, OSError) as error:
            print(f"qc prune: refused: {error}", file=sys.stderr)
            return EXIT_FAIL
        for line in prune.report_lines(layout, found, dry_run=args.dry_run):
            print(line)
        return EXIT_OK

    selected = _select_models(registry, entries, args)
    if selected is None:
        return EXIT_ERROR
    if args.action == "fetch":
        seeds = tuple(Path(path) for path in args.seed_dir or ())
        missing = [str(path) for path in seeds if not path.is_dir()]
        if missing:
            print(f"qc fetch: seed directory not found: {', '.join(missing)}", file=sys.stderr)
            return EXIT_ERROR
        try:
            summary = registry.Fetcher(layout=layout, seed_dirs=seeds).fetch(selected)
        except (registry.FetchError, OSError) as error:
            print(f"qc fetch: {error}", file=sys.stderr)
            return EXIT_FAIL
        print(f"qc fetch: done, {summary['downloaded']} files downloaded ({summary['bytes']} bytes), "
              f"{summary['seeded']} seeded locally")
        return EXIT_OK

    rows = registry.verify_models(layout, selected)
    problems = [row for row in rows if row["status"] != "ok"]
    for row in rows:
        if row["status"] != "ok" or args.verbose:
            print(f"{row['status']:<16} {row['model']}/{row['path']}")
    print(f"qc verify: {len(rows) - len(problems)}/{len(rows)} files verified")
    return EXIT_FAIL if problems else EXIT_OK


def _select_models(registry, entries, args):
    """--model ids, or for --all (fetch) the models of --role (default primary); verify defaults to all."""

    if getattr(args, "all", False) or not args.model:
        if args.action == "fetch" and not args.all:
            print("qc fetch: name --model ID (repeatable) or --all", file=sys.stderr)
            return None
        role = getattr(args, "role", "any")
        return [model for model in entries if role == "any" or model.get("role", "primary") == role]
    try:
        return [registry.find_model(entries, model_id) for model_id in args.model]
    except KeyError as error:
        print(f"qc: {error.args[0]}", file=sys.stderr)
        return None


# --- runtimes -------------------------------------------------------------------

def cmd_runtimes(args: argparse.Namespace, layout: Layout) -> int:
    from qc import runtime

    if args.action == "setup":
        try:
            receipt = runtime.setup_runtime(layout, args.runtime)
        except (runtime.RuntimeSetupError, OSError) as error:
            print(f"qc runtimes: {error}", file=sys.stderr)
            return EXIT_FAIL
        except Exception as error:  # a failed venv or pip step
            print(f"qc runtimes: setup failed: {error}", file=sys.stderr)
            return EXIT_FAIL
        _print_json(receipt)
        return EXIT_OK
    names = [args.runtime] if args.runtime else list(runtime.RUNTIMES)
    problems = []
    for name in names:
        try:
            found = runtime.verify_runtime(layout, name)
        except (runtime.RuntimeSetupError, OSError) as error:
            found = [f"{name}: {error}"]
        problems.extend(found)
        print(f"{'ok' if not found else 'problem':<8} {name}")
    for problem in problems:
        print(f"  {problem}")
    return EXIT_FAIL if problems else EXIT_OK


# --- label ------------------------------------------------------------------------

def cmd_label(args: argparse.Namespace, layout: Layout) -> int:
    from qc import label

    if args.action == "sample":
        try:
            summary = label.sample_command(
                layout, args.runs, name=args.batch, size=args.size, languages=_csv(args.languages),
                enrich_file=args.enrich_file, blind=args.blind, seed=args.seed, overwrite=args.overwrite)
        except (FileExistsError, ValueError, OSError) as error:
            print(f"qc label sample: {error}", file=sys.stderr)
            return EXIT_ERROR
        _print_json(summary)
        return EXIT_OK
    if args.action == "serve":
        try:
            label.serve(layout, args.batch, port=args.port,
                        acoustic_only_languages=_csv(args.acoustic_only_languages or ""), rater=args.rater)
        except (ValueError, OSError) as error:
            print(f"qc label serve: {error}", file=sys.stderr)
            return EXIT_ERROR
        return EXIT_OK
    try:
        summary = label.export_summary(layout, args.batch, args.rater)
    except (ValueError, OSError) as error:
        print(f"qc label export: {error}", file=sys.stderr)
        return EXIT_ERROR
    if args.output:
        store.write_json_atomic(args.output, summary)
    _print_json(summary)
    return EXIT_OK


# --- lanes and calibration ------------------------------------------------------------

def cmd_run(args: argparse.Namespace, layout: Layout) -> int:
    from qc import detectors, fit, lanes, runtime

    try:
        calibration = fit.calibration_identity(layout)
        roles = lanes.parse_roles(args.models, detectors.load_config(layout))
        directory = lanes.run(layout, args.takes, args.lane, roles=roles, cache_only=args.cache_only)
        if calibration != fit.calibration_identity(layout):
            raise ValueError("calibration changed during scoring")
        store.write_json_atomic(directory / "calibration.json",
                                dict(calibration, flagsSHA256=store.sha256_file(directory / "flags.json")))
    except runtime.LockBusy as error:
        print(f"qc run: {error}", file=sys.stderr)
        return EXIT_ERROR
    except (ValueError, OSError) as error:
        print(f"qc run: {error}", file=sys.stderr)
        return EXIT_ERROR
    print(directory.name)
    return EXIT_OK


def cmd_gate(args: argparse.Namespace, layout: Layout) -> int:
    from qc import fit, lanes

    try:
        run = args.run
        if run is None:
            runs = lanes.lane_runs(layout, args.lane)
            run = runs[-1].name if runs else None
        if run and not args.legacy_exit and Path(run).name == run and run not in (".", ".."):
            status = fit.calibration_status(layout, layout.runs / run)
            if status in ("unverified", "stale"):
                flags, _, _, _, assessment = lanes._load_run(layout, run, args.lane)
                levels = {f["level"] for take in flags["takes"] for f in take["flags"]}
                detected = "fail" if "fail" in levels else "warn" if "warn" in levels else "pass"
                code = 2 if flags["errors"] or assessment["execution"] == "error" else 4
                assessment.update(coverage="not-assessed", decision="not-assessed", reason="stale-calibration")
                if args.json:
                    _print_json({"schema": "vocello.qc.gate/2", "run": run, "lane": args.lane,
                                 "exitCode": code, "exitPolicy": "coverage-v2", "assessment": assessment,
                                 "calibrationStatus": status, "errors": len(flags["errors"]),
                                 "detectedDefects": detected})
                else:
                    print(f"qc gate {args.lane} {'ERROR' if code == 2 else 'NOT_ASSESSED'} (calibration {status}, detected={detected})")
                return code
        return lanes.gate(layout, args.lane, run, legacy_exit=args.legacy_exit, json_output=args.json)
    except (ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError):
        if args.json:
            _print_json({"schema": "vocello.qc.gate/2", "exitCode": EXIT_ERROR, "errors": 1,
                         "assessment": {"execution": "error", "coverage": "not-assessed",
                                        "decision": "not-assessed", "reason": "invalid-evidence"}})
        else:
            print("qc gate: ERROR reading retained evidence", file=sys.stderr)
        return EXIT_ERROR


def coverage_summary(layout: Layout, report: dict) -> dict:
    """Bounded aggregate view of the effective report. No arbitrary retained strings."""
    from collections import Counter

    from qc import detectors

    known = {item["id"] for item in detectors.load_config(layout)["detectors"]}
    decisions = {"pass", "fail", "warn", "uncertain", "not-assessed"}
    reasons = {"missing-inputs", "missing-pitch-coverage", "insufficient-agreeing-voiced-duration",
               "stale-calibration", "no-qualified-decision-boundary", "stale-or-inconsistent-scoring-identity",
               "stale-or-missing-runner-identity", "stale-scoring-identity", "legacy-report"}
    dimensions = {}
    gaps = Counter()
    for take in report["takes"]:
        for name, item in (take.get("assessment") or {}).items():
            if item.get("required") is not True:
                continue
            name = name if name in known else "other"
            choice = item.get("decision")
            dimensions.setdefault(name, Counter())[choice if choice in decisions else "unknown"] += 1
            for reason in item.get("reasons", []):
                gaps[reason if reason in reasons else "other"] += 1
    summary = report["assessment"]
    return {"schema": "vocello.qc.coverage-summary/1", "reportOnly": True,
            "takes": len(report["takes"]), "currentScoringIdentity": report["currentScoringIdentity"],
            "execution": summary["execution"], "coverage": summary["coverage"],
            "decision": summary["decision"], "reason": summary.get("reason"),
            "runnerFailures": len(summary.get("runnerFailures", [])),
            "requiredDecisions": dimensions, "reasonCounts": gaps}


def cmd_report(args: argparse.Namespace, layout: Layout) -> int:
    from qc import fit, lanes
    try:
        if args.inputs:
            from qc import input_report, runtime
            with runtime.run_lock(layout):
                _print_json(input_report.inspect(layout, args.run))
            return EXIT_OK
        value = lanes.report(layout, args.run)
        status = fit.calibration_status(layout, layout.runs / args.run)
        if status in ("unverified", "stale"):
            value["assessment"] = dict(value["assessment"], coverage="not-assessed",
                                       decision="not-assessed", reason="stale-calibration")
            for take in value["takes"]:
                take.setdefault("recordedAssessment", take.get("assessment"))
                take["assessment"] = {name: dict(item, decision="not-assessed", qualification="stale",
                                                 reasons=["stale-calibration"])
                                      for name, item in (take.get("assessment") or {}).items()}
        if args.summary:
            value = coverage_summary(layout, value)
        value["calibrationStatus"] = status
    except (ValueError, OSError, KeyError, TypeError, AttributeError, RuntimeError) as error:
        message = "unreadable or incomplete retained evidence" if args.summary or args.inputs else str(error)
        print(f"qc report: {message}", file=sys.stderr)
        return EXIT_ERROR
    if args.summary or args.json:
        _print_json(value)
    else:
        summary = value["assessment"]
        print(f"qc report {args.run}: coverage={summary['coverage']}; "
              f"current-scoring={value['currentScoringIdentity']}; calibration={status}; no native-accent acceptance")
        for take in value["takes"]:
            print(f"  {take['token']}: " + ", ".join(
                f"{name}={item['decision']}" for name, item in take.get("assessment", {}).items() if item["required"]))
    return EXIT_OK


def cmd_qualify(args: argparse.Namespace, layout: Layout) -> int:
    from qc import qualification
    try:
        path, value = qualification.evaluate(layout, args.panel, run_ids=args.runs, name=args.name)
    except (ValueError, OSError, KeyError) as error:
        print(f"qc qualify: {error}", file=sys.stderr)
        return EXIT_ERROR
    if args.json:
        _print_json(value)
    else:
        print(f"qc qualify: wrote {path}; candidate metrics only; acceptance policy unchanged")
    return EXIT_OK


def cmd_queue(args: argparse.Namespace, layout: Layout) -> int:
    from qc import lanes

    try:
        path = lanes.queue(layout, args.top, run_id=args.run, name=args.batch)
    except (ValueError, OSError) as error:
        print(f"qc queue: {error}", file=sys.stderr)
        return EXIT_ERROR
    print(f"qc queue: wrote batch {path.stem}; open it with: python3 scripts/qc.py label serve --batch {path.stem}")
    return EXIT_OK


def cmd_language_bench(args: argparse.Namespace, layout: Layout) -> int:
    from qc import language

    if args.action == "takes":
        try:
            manifest = language.build_takes(
                platform=args.platform, run_id=args.run_id, plan=Path(args.plan), corpus=Path(args.corpus),
                diagnostics=Path(args.diagnostics), wav_dir=Path(args.wav_dir) if args.wav_dir else None)
        except (language.LanguageBenchError, ValueError, OSError) as error:
            print(f"qc language-bench takes: {error}", file=sys.stderr)
            return EXIT_FAIL
        store.write_json_atomic(args.output, manifest)
        controls = sum(1 for take in manifest["takes"] if take["control"])
        print(f"qc language-bench takes: {len(manifest['takes'])} takes ({controls} negative controls) "
              f"for lane {language.LANES[args.platform]}")
        return EXIT_OK
    try:
        evidence = language.build_evidence(layout, args.run)
    except (language.LanguageBenchError, ValueError, OSError) as error:
        print(f"qc language-bench evidence: {error}", file=sys.stderr)
        return EXIT_ERROR
    store.write_json_atomic(args.output, evidence)
    for line in language.summary_lines(evidence):
        print(line)
    return language.exit_code(evidence)


def cmd_calibrate(args: argparse.Namespace, layout: Layout) -> int:
    from qc import calibrate

    try:
        path, document = calibrate.calibrate(layout, controls=args.controls, runs=args.runs, quantile=args.quantile,
                                             min_controls=args.min_controls, reuse_reason=args.reuse_reason)
    except (calibrate.CalibrationError, ValueError, OSError) as error:
        print(f"qc calibrate: {error}", file=sys.stderr)
        return EXIT_ERROR
    for line in calibrate.summary_lines(document):
        print(line)
    print(f"qc calibrate: wrote {path.relative_to(layout.root)}; commit it before qc.py eval")
    return EXIT_OK


def cmd_confirm(args: argparse.Namespace, layout: Layout) -> int:
    from qc import confirm, label, store

    try:
        if args.action == "replay":
            if not label.BATCH_NAME_RE.fullmatch(args.name):
                raise confirm.ConfirmError("choose a simple manifest name")
            path = layout.private / "manifests" / f"{args.name}.takes.json"
            if path.exists() or path.is_symlink():
                raise confirm.ConfirmError("manifest exists, choose a new name")
            manifest = confirm.replay_manifest(layout, args.batches)
            store.write_json_atomic(path, manifest)
            print(f"qc confirm: verified {len(manifest['takes'])} synthetic copies in {path.name}")
            return EXIT_OK
        if args.action == "next":
            result = confirm.next_batch(layout, args.run, n=args.n, languages=_csv(args.languages), name=args.name,
                                        mix_agreement=args.mix_agreement, unflagged=args.unflagged)
            for line in confirm.next_lines(result):
                print(line)
            return EXIT_OK
        summary = confirm.record(layout, args.batch, args.answers, classes=args.classes, rater=args.rater)
    except (confirm.ConfirmError, FileExistsError, ValueError, OSError) as error:
        print(f"qc confirm {args.action}: {error}", file=sys.stderr)
        return EXIT_ERROR
    verdicts = ", ".join(f"{verdict} {count}" for verdict, count in sorted(summary["verdicts"].items()))
    print(f"qc confirm: recorded {summary['recorded']} answers in {summary['batch']} ({verdicts}); "
          f"{summary['unanswered']} of {summary['takes']} takes unanswered")
    return EXIT_OK


def cmd_fit(args: argparse.Namespace, layout: Layout) -> int:
    from qc import fit

    try:
        path = fit.fit(layout, batches=args.batches, runs=args.runs, rater=args.rater, reuse_reason=args.reuse_reason)
    except (fit.FitError, ValueError, OSError) as error:
        print(f"qc fit: {error}", file=sys.stderr)
        return EXIT_ERROR
    print(f"qc fit: wrote {path.relative_to(layout.root)}; commit it before qc.py eval")
    return EXIT_OK


def cmd_eval(args: argparse.Namespace, layout: Layout) -> int:
    from qc import fit

    try:
        path = fit.evaluate(layout, thresholds=Path(args.thresholds) if args.thresholds else None,
                            batches=args.batches, runs=args.runs, rater=args.rater)
    except (fit.FitError, ValueError, OSError) as error:
        print(f"qc eval: {error}", file=sys.stderr)
        return EXIT_ERROR
    print(f"qc eval: wrote {path.relative_to(layout.root)}")
    return EXIT_OK


def cmd_norms(args: argparse.Namespace, layout: Layout) -> int:
    from qc import norms

    try:
        document, path = norms.command(layout, args.takes, min_count=args.min_count, dry_run=args.dry_run)
    except (ValueError, OSError) as error:
        print(f"qc norms: {error}", file=sys.stderr)
        return EXIT_ERROR
    for line in norms.summary_lines(document):
        print(line)
    if path is not None:
        print(f"qc norms: wrote {path.relative_to(layout.root)}; the provisional rules read the newest norms file")
    return EXIT_OK


def cmd_controls(args: argparse.Namespace, layout: Layout) -> int:
    from qc import controls

    if args.action in ("fleurs", "waves", "instruments", "speech", "linguistics", "hints", "wording", "nuclei", "prominence",
                       "speakers", "voices", "voice-compare", "loops", "locations", "sounds", "doubles",
                       "rivals", "regional", "crossed", "verifier", "passages", "prosodic", "word-panel", "reading",
                       "ja-reading", "ja-design", "ko-projects", "impulses", "transients", "brief-defects",
                       "pulse-closures", "matched-brief", "mandarin-warnings"):
        from qc import fleurs, hint_controls, instruments, linguistics, speech_controls
        try:
            if args.action == "voices":
                from qc import voice_matrix
                result = voice_matrix.analyze(layout, args.source, args.session, args.step, args.stage,
                                              short=args.short_references, pitch_panel=args.pitch_panel,
                                              combined_design=args.combined_design, rotation=args.rotation)
            elif args.action == "passages":
                from qc import passage_loss
                result = passage_loss.analyze(layout, args.source, args.session, args.voices, args.pitch,
                                              fill=args.fill_missing, placement_session=args.placement_session,
                                              record_placement=args.record_placement, phone_reference=args.phone_reference)
            elif args.action == "verifier":
                from qc import speaker_verifier
                names = {k: getattr(args, k) for k in speaker_verifier.PANELS}
                result = speaker_verifier.analyze(layout, args.source, args.session, args.run, args.speakers,
                                                  names, create=args.measure, all_rivals_session=args.all_rivals_session,
                                                  record_sets=args.record)
            elif args.action == "voice-compare":
                from qc import voice_compare
                result = voice_compare.compare(layout, args.source, args.session, args.baseline, args.candidate,
                                               args.short, args.pitch, create=args.record)
            elif args.action == "prominence":
                from qc import word_prominence
                result = word_prominence.analyze(layout, args.source, args.session, args.fleurs, args.voices,
                                                  create=args.fill_missing)
            elif args.action == "nuclei":
                from qc import japanese_nuclei
                if args.additional:
                    from qc import japanese_check
                    if args.record:
                        raise ValueError("use --fill-missing for additional Japanese controls")
                    result = japanese_check.analyze(layout, args.source, args.session, args.fleurs,
                                                    fill=args.fill_missing)
                else:
                    if args.fill_missing:
                        raise ValueError("use --record for the original Japanese check")
                    result = japanese_nuclei.analyze(layout, args.source, args.session, args.fleurs, args.voices,
                                                     create=args.record)
            elif args.action == "ko-projects":
                from qc import korean_projects, korean_recurrence
                if args.step == "endings":
                    from qc import korean_endings
                    if args.phone_reference:
                        raise ValueError("endings uses only the two cached word recognizers")
                    result = korean_endings.analyze(layout, args.session)
                elif args.step in ("locate", "compare"):
                    if not args.phone_reference:
                        raise ValueError("a verified phone comparison is required")
                    result = korean_recurrence.analyze(layout, args.session, args.phone_reference,
                                                       record=args.step == "locate")
                else:
                    if args.phone_reference:
                        raise ValueError("the phone comparison applies to completed projects")
                    result = korean_projects.analyze(layout, args.session, args.step)
            elif args.action == "ja-design":
                from qc import design_reading
                result = design_reading.analyze(layout, args.source, args.parent, args.session,
                                                create=args.step == "collect")
            elif args.action == "ja-reading":
                from qc import japanese_reading
                result = japanese_reading.analyze(layout, args.source, args.short, args.controls, args.marked,
                                                 args.session, args.step, relative_time=args.relative_time)
            elif args.action == "reading":
                from qc import reading_screen
                result = reading_screen.analyze(layout, args.source, args.short, args.session, args.step,
                                               verify=args.verify, record=args.record, padding=args.padding,
                                               deferred=args.deferred)
            elif args.action == "crossed":
                from qc import crossed_clone
                result = crossed_clone.analyze(layout, args.source, args.session, args.short, args.step,
                                               repeat_of=args.repeat_of, stage=args.stage,
                                               language_session=args.language_session,
                                               create_language=args.record and not args.position_session,
                                               position_session=args.position_session,
                                               record_positions=args.record and bool(args.position_session))
            elif args.action == "loops":
                from qc import repeat_controls
                result = repeat_controls.analyze(layout, args.source, args.session, args.fleurs, args.voices,
                                                 fill=args.fill_missing)
            elif args.action == "speakers" and args.changes_from:
                from qc import speaker_changes
                if args.record:
                    raise ValueError("use --fill-missing to stage speaker changes")
                result = speaker_changes.analyze(layout, args.run, args.changes_from, args.session,
                                                 fill=args.fill_missing, short_windows=args.short_windows)
            elif args.action == "speakers":
                from qc import speaker_controls
                if args.short_windows:
                    raise ValueError("--short-windows requires --changes-from")
                result = speaker_controls.analyze(layout, args.run, args.session, create=args.record or args.fill_missing,
                                                  fill=args.fill_missing, gallery_from=args.gallery_from,
                                                  normalize_from=args.normalize_from)
            elif args.action == "regional":
                from qc import regional_controls
                result = regional_controls.analyze(layout, args.source, args.session, args.voices, args.step,
                                                   posterior_session=args.posterior_session, create=args.record,
                                                   targeted=args.targeted)
            elif args.action == "rivals":
                from qc import voice_rivals
                result = voice_rivals.analyze(layout, args.source, args.session, args.voices, args.short,
                                              create=args.record)
            elif args.action == "doubles":
                from qc import repeated_reading
                result = repeated_reading.analyze(layout, args.source, args.session, args.fleurs, args.sounds, args.voices,
                                                  args.pitch, fill=args.fill_missing and not args.interval_session,
                                                  interval_session=args.interval_session,
                                                  fill_intervals=args.fill_missing and args.interval_session is not None,
                                                  posterior_session=args.posterior_session, record_paths=args.record)
            elif args.action == "sounds":
                from qc import sound_choices
                result = sound_choices.analyze(layout, args.session, args.fleurs, create=args.record,
                                               posterior_session=args.posterior_session,
                                               omissions_session=args.omissions_session,
                                               placement_session=args.placement_session,
                                               record_placement=args.record_placement, phone_reference=args.phone_reference)
            elif args.action == "locations":
                from qc import word_locations
                result = word_locations.analyze(layout, args.source, args.session, args.fleurs, args.wording,
                                                args.voices, create=args.record,
                                                phone_session=args.phone_session, fill=args.fill_missing)
            elif args.action == "wording":
                from qc import wording_controls
                result = wording_controls.analyze(layout, args.fleurs, args.session, fill=args.fill_missing)
            elif args.action == "hints":
                result = hint_controls.analyze(layout, args.fleurs, args.session, create=args.record)
            elif args.action == "linguistics" and args.contrasts:
                from qc import cue_controls
                result = cue_controls.analyze(layout, args.session, fill=args.fill_missing)
            elif args.action == "linguistics" and args.boundaries:
                from qc import tone_boundaries
                result = tone_boundaries.analyze(layout, args.session, fill=args.fill_missing)
            elif args.action == "linguistics":
                result = linguistics.analyze(layout, args.session, fill=args.fill_missing)
            elif args.action == "speech":
                result = speech_controls.analyze(layout, args.runs, args.session, args.signals, fill=args.fill_missing)
            elif args.action == "brief-defects":
                from qc import brief_controls
                result = brief_controls.analyze(layout, args.session, create=args.record)
            elif args.action == "pulse-closures":
                from qc import pulse_controls
                result = pulse_controls.analyze(layout, args.session, create=args.record)
            elif args.action == "matched-brief":
                from qc import matched_controls
                result = matched_controls.analyze(layout, args.session, create=args.record)
            elif args.action == "mandarin-warnings":
                if args.phase:
                    from qc import mandarin_phase
                    result = mandarin_phase.analyze(layout, args.session, create=args.record)
                else:
                    from qc import mandarin_controls
                    result = mandarin_controls.analyze(layout, args.session, create=args.record)
            elif args.action == "transients":
                from qc import impulse_challenge
                result = impulse_challenge.analyze(layout, args.session, create=args.record)
            elif args.action == "impulses":
                from qc import impulse_controls
                result = impulse_controls.analyze(layout, args.trace, args.session, create=args.record,
                                                  attribute=args.attribute)
            elif args.action == "waves" and args.events_on:
                from qc import waveform_events
                result = waveform_events.analyze(layout, args.source, args.fleurs, args.events_on, args.session,
                                                 create=args.record)
            elif args.action == "waves":
                from qc import wave_controls
                result = wave_controls.analyze(layout, args.source, args.fleurs, args.session, create=args.record)
            elif args.action == "word-panel":
                from qc import word_panel
                result = word_panel.analyze(layout, args.source, args.session, args.voices, args.controls,
                                             args.abx, args.timing, args.step, args.stage,
                                             text_session=args.text_session, recognize=args.recognize_controls,
                                             compare_kana=args.compare_kana)
            elif args.action == "prosodic":
                from qc import prosodic_controls
                result = prosodic_controls.analyze(layout, args.source, args.session, args.step,
                                                    abx_session=args.abx_session, measure_abx=args.measure_abx,
                                                    word_session=args.word_session, measure_words=args.measure_words)
            elif args.action == "fleurs":
                result = fleurs.analyze(layout, args.source, args.session, args.step)
            else:
                result = instruments.analyze(layout, args.session, fill=args.fill_missing, challenge=args.challenge)
            _print_json(result)
            return EXIT_OK
        except (ValueError, OSError, KeyError, TypeError, AttributeError, RuntimeError, IndexError, OverflowError,
                subprocess.SubprocessError, EOFError, wave.Error, struct.error):
            # Subprocess errors may carry complete CLI arguments, including scripts and enrollment paths.
            print("qc controls: missing, invalid or changed private controls", file=sys.stderr)
            return EXIT_ERROR

    try:
        if args.action == "build":
            manifest = controls.build_manifest(args.sources, per_language=args.per_language,
                                               per_speaker=args.per_speaker, seed=args.seed)
            path = controls.write_manifest(layout, manifest, args.name)
            print(f"qc controls: {len(manifest['takes'])} human takes -> {path.relative_to(layout.root)}")
            print(f"qc controls: score them with: python3 scripts/qc.py run --takes {path.relative_to(layout.root)} "
                  f"--lane {controls.CONTROLS_LANE}")
            return EXIT_OK
        document = controls.report(layout, args.runs, args.generated or [])
    except (controls.ControlsError, ValueError, OSError) as error:
        print(f"qc controls {args.action}: {error}", file=sys.stderr)
        return EXIT_ERROR
    for line in controls.format_report(document, limit=args.limit):
        print(line)
    if args.output:
        store.write_json_atomic(Path(args.output), document)
    return EXIT_OK


def cmd_listen(args: argparse.Namespace, layout: Layout) -> int:
    from qc import listen

    try:
        ballot = listen.verified(layout, args.study, args.stage, args.slot)
        if args.check:
            state = ballot.state()
            _print_json({"stage": args.stage, "items": len(state["items"]), "finished": state["finished"],
                         "answered": sum(v is not None for v in state["answers"]), "neverGates": True})
        else:
            listen.serve(ballot, args.port)
        return EXIT_OK
    except (KeyError, TypeError, ValueError, RuntimeError, OSError, OverflowError, AttributeError, IndexError):
        print("qc listen: verify the clean checkout, source packet, earlier ballots and local port.", file=sys.stderr)
        return EXIT_ERROR


def cmd_multimodal(args: argparse.Namespace, layout: Layout) -> int:
    from qc import multimodal, multimodal_workflow, review_bridge, review_panel, review_queue

    try:
        if args.action == "review-cost":
            from qc import review_cost
            _print_json(review_cost.analyze(layout, args.run))
            return EXIT_OK
        if args.action == "coverage":
            from qc import review_coverage
            _print_json(review_coverage.summarize(layout, args.run, explain=args.explain, pause_plan=args.pause_plan))
            return EXIT_OK
        if args.action == "bridge-panel":
            from qc import bridge_panel
            _print_json(bridge_panel.run(layout, args.original, args.followup, args.step, args.session))
            return EXIT_OK
        if args.action == "korean-panel":
            from qc import korean_panel
            _print_json(korean_panel.analyze(layout, args.original, args.run, args.control, args.secondary,
                                             args.step, args.session))
            return EXIT_OK
        if args.action == "korean-sections":
            from qc import korean_sections
            _print_json(korean_sections.analyze(layout, args))
            return EXIT_OK
        if args.action == "korean-rejoin":
            from qc import korean_rejoin
            _print_json(korean_rejoin.run(layout, args.session, args.control, args.step,
                                          voice_content=args.voice_content, audit_cuts=args.audit_cuts))
            return EXIT_OK
        if args.action == "long-phones":
            from qc import long_phones
            _print_json(long_phones.analyze(layout, args.run, args.session, fill=args.fill_missing,
                                            sentences=args.sentences, omission_session=args.omission_session,
                                            score_omissions=args.score_omissions, subset_session=args.subset_session,
                                            record_subsets=args.record_subsets, placement_session=args.placement_session,
                                            record_placement=args.record_placement, phone_reference=args.phone_reference))
            return EXIT_OK
        if args.action == "korean-content":
            from qc import korean_content
            _print_json(korean_content.analyze(layout, args.session, args.control, fill=args.fill_missing,
                                               sentences=args.sentences))
            return EXIT_OK
        if args.action == "review-shortcut":
            from qc import review_shortcut
            _print_json(review_shortcut.analyze(layout, args.single, args.clone, args.stress))
            return EXIT_OK
        if args.action == "clone-speaker":
            from qc import clone_speaker
            _print_json(clone_speaker.analyze(layout, args))
            return EXIT_OK
        if args.action == "clone-isolation":
            from qc import clone_isolation
            _print_json(clone_isolation.analyze(layout, args.screen, args.step, args.session, args.run, args.references))
            return EXIT_OK
        if args.action == "clone-identity":
            from qc import clone_identity
            _print_json(clone_identity.analyze(layout, args.screen, args.session, args.run, args.references,
                                              args.step, args.panel))
            return EXIT_OK
        if args.action == "clone-contrasts":
            from qc import clone_contrasts
            _print_json(clone_contrasts.analyze(layout, args.session, args.screen, args.references, args.run))
            return EXIT_OK
        if args.action == "korean-block":
            from qc import korean_block
            _print_json(korean_block.analyze(layout, args.control, record=args.record))
            return EXIT_OK
        if args.action == "text-influence":
            from qc import text_influence
            _print_json(text_influence.analyze(layout, args))
            return EXIT_OK
        if args.action == "japanese-timing":
            from qc import japanese_timing
            _print_json(japanese_timing.analyze(layout, args.session, record=args.record))
            return EXIT_OK
        if args.action == "japanese-pitch":
            from qc import japanese_pitch
            _print_json(japanese_pitch.analyze(layout, args.session, args.run))
            return EXIT_OK
        if args.action == "speech-dynamics":
            from qc import speech_dynamics
            _print_json(speech_dynamics.analyze(layout, args.session, args.run, args.endings, record=args.record))
            return EXIT_OK
        if args.action == "speech-trace":
            from qc import speech_trace
            _print_json(speech_trace.run_step(layout, args))
            return EXIT_OK
        if args.action == "segments":
            from qc import bridge_segments
            _print_json(bridge_segments.analyze(layout, args.session, args.run, record=args.record))
            return EXIT_OK
        if args.action == "phonemes":
            from qc import bridge_phonemes
            _print_json(bridge_phonemes.analyze(layout, args.session, fill=args.fill_missing,
                                               sentences_from=args.sentences_from))
            return EXIT_OK
        if args.action == "reserve-text":
            from qc import review_reserve
            _print_json(review_reserve.reserve(layout, args.session, verify=args.verify, plan_modes=args.plan_modes))
            return EXIT_OK
        if args.action in ("ballots", "panel"):
            if args.fidelity:
                _print_json(review_panel.fidelity(layout, args.session, prepare=args.action == "ballots"))
                return EXIT_OK
            function = review_panel.ballots if args.action == "ballots" else review_panel.evaluate
            _print_json(function(layout, args.session))
            return EXIT_OK
        if args.action == "score-bridge":
            from qc import bridge_analysis
            _print_json(bridge_analysis.score(layout, args.session, cache_only=args.cache_only,
                                              japanese_details=args.japanese_details))
            return EXIT_OK
        if args.action == "render-bridge":
            from qc import bridge_render
            _print_json(bridge_render.render(layout, args.session, japanese=args.japanese))
            return EXIT_OK
        if args.action == "bridge":
            _print_json(review_bridge.preflight(layout, args.session, japanese=args.japanese))
            return EXIT_OK
        if args.action == "plan":
            if args.content_check:
                from qc import review_content
                _print_json(review_content.plan(layout, args.run, args.limit, args.seed, args.controls_run))
            else:
                _print_json(review_queue.plan(layout, args.run, args.limit, args.seed, args.controls_run)["summary"])
            return EXIT_OK
        if args.action == "prepare":
            result = multimodal.prepare_qc_run(
                layout, args.run, session=args.session, limit=args.limit,
                seed=args.seed, include_local_zoom=not args.no_local_zoom, controls_run=args.controls_run,
            )
        elif args.action == "prepare-screen":
            result = multimodal.prepare_screen_ab(
                layout, args.screen_run, args.a, args.b,
                session=args.session, limit=args.limit, seed=args.seed,
            )
        elif args.action == "prepare-q1":
            result = multimodal.prepare_q1_controls(layout, session=args.session, seed=args.seed)
        elif args.action == "prepare-q2":
            result = multimodal.prepare_q2_calibration(
                layout, session=args.session,
                allow_synthetic_confirm_batches=args.allow_synthetic_confirm_batches,
                clean_per_language=args.clean_per_language, seed=args.seed,
            )
        elif args.action == "workflow":
            result = multimodal_workflow.write_workflow_script(
                layout, args.session, concurrency=args.concurrency,
                model_label=args.model, output_path=args.output,
            )
        elif args.action == "aggregate":
            result = multimodal.aggregate_session(layout, args.session, args.verdicts)
        elif args.action == "qualify":
            result = multimodal.build_qualification_eval(
                layout, q1_session=args.q1, q2_session=args.q2,
                model_name=args.model, output_path=Path(args.output) if args.output else None,
            )
        else:
            report_path = multimodal.session_dir(layout, args.session) / "report.json"
            if not report_path.is_file():
                raise multimodal.MultimodalError(f"no report.json for session {args.session!r}")
            result = store.read_json(report_path)
    except (ValueError, OSError, KeyError, TypeError, AttributeError, RuntimeError, IndexError, OverflowError) as error:
        # Untrusted evidence can contain transcript fragments or private paths.
        message = str(error) if isinstance(error, multimodal.MultimodalError) else "invalid or unavailable local evidence"
        print(f"qc multimodal {args.action}: {message}", file=sys.stderr)
        return EXIT_ERROR
    if getattr(args, "json", False) or args.action in ("prepare", "prepare-screen", "prepare-q1", "prepare-q2", "workflow"):
        _print_json(result)
    elif args.action == "qualify":
        axes = ", ".join(f"{k}={v}" for k, v in sorted(result["axisStatus"].items()))
        print(f"qc multimodal qualify: model={result['targetModel']} {axes}")
        if args.output:
            print(f"qc multimodal qualify: wrote {args.output} (aggregates only; report-only advisory)")
    else:
        print(f"qc multimodal {args.action}: session={result.get('session')} kind={result.get('kind')} "
              f"status={result.get('status')}")
    return EXIT_OK


# --- parser ---------------------------------------------------------------------------

def build_parser() -> argparse.ArgumentParser:
    from qc import controls as controls_lib  # the human-control defaults

    parser = argparse.ArgumentParser(prog="qc.py", description="Vocello QC v2 audio QC harness.")
    commands = parser.add_subparsers(dest="command", required=True)

    models = commands.add_parser("models", help="the model registry: list, fetch, verify, prune")
    models_actions = models.add_subparsers(dest="action", required=True)
    listing = models_actions.add_parser("list", help="registered models and whether they are fetched")
    listing.add_argument("--json", action="store_true")
    listing.add_argument("--verify", action="store_true", help="re-hash files to decide fetched")
    fetch = models_actions.add_parser("fetch", help="download pinned model files (https, sha256-verified)")
    fetch.add_argument("--model", action="append", help="model id (repeatable)")
    fetch.add_argument("--all", action="store_true", help="every registered model of --role")
    fetch.add_argument("--role", default="primary", choices=("primary", "fallback", "alternate", "any"),
                       help="with --all: which models (default primary)")
    fetch.add_argument("--seed-dir", action="append",
                       help="reuse local files with the pinned digest from this directory (repeatable)")
    verify = models_actions.add_parser("verify", help="re-hash fetched files; report missing ones")
    verify.add_argument("--model", action="append", help="model id (repeatable); default every model")
    verify.add_argument("--verbose", action="store_true")
    pruning = models_actions.add_parser("prune", help="remove the cached files and results of models no longer "
                                                      "registered, and retired runtimes")
    prune_mode = pruning.add_mutually_exclusive_group(required=True)
    prune_mode.add_argument("--dry-run", action="store_true", help="list each path and its bytes; remove nothing")
    prune_mode.add_argument("--yes", action="store_true", help="remove them")
    models.set_defaults(handler=cmd_models)

    runtimes = commands.add_parser("runtimes", help="the pinned runner venvs")
    runtime_actions = runtimes.add_subparsers(dest="action", required=True)
    setup = runtime_actions.add_parser("setup", help="build a runtime from its pinned requirements")
    setup.add_argument("--runtime", required=True, choices=("mlx", "onnx", "torch"))
    check = runtime_actions.add_parser("verify", help="check runtimes against their pins")
    check.add_argument("--runtime", choices=("mlx", "onnx", "torch"))
    runtimes.set_defaults(handler=cmd_runtimes)

    listen = commands.add_parser("listen", help="open one verified private ballot on this Mac")
    listen.add_argument("--study", choices=("korean", "paired", "clone"), required=True)
    listen.add_argument("--stage", choices=("blind", "fidelity", "identity"), default="blind")
    listen.add_argument("--slot", choices=("a", "b", "c"), required=True)
    listen.add_argument("--port", type=int, default=0, help="local port, default chooses a free port")
    listen.add_argument("--check", action="store_true", help="verify and show counts without opening a listener")
    listen.set_defaults(handler=cmd_listen)

    label = commands.add_parser("label", help="the maintainer's labels: sample, serve, export")
    label_actions = label.add_subparsers(dest="action", required=True)
    sample = label_actions.add_parser("sample", help="draw a stratified, enriched batch from qc-takes runs")
    sample.add_argument("--runs", nargs="+", required=True, help="qc-takes run directories or takes manifests")
    sample.add_argument("--batch", required=True, help="batch name")
    sample.add_argument("--size", type=int, default=96, help="takes before blind repeats (default 96)")
    sample.add_argument("--languages", default="french,english", help="comma-separated (default french,english)")
    sample.add_argument("--enrich-file", help="JSON of suspicious takes with reasons")
    sample.add_argument("--blind", type=float, default=0.1, help="blind-repeat fraction (default 0.1)")
    sample.add_argument("--seed", type=int, default=0)
    sample.add_argument("--overwrite", action="store_true", help="replace an existing batch of that name")
    serve = label_actions.add_parser("serve", help="serve the listening page on 127.0.0.1")
    serve.add_argument("--batch", required=True)
    serve.add_argument("--port", type=int, default=8765)
    serve.add_argument("--acoustic-only-languages", default="", help="e.g. zh,ja,ko,ru: hide the script and linguistic classes")
    serve.add_argument("--rater", help="who is labelling (default the protocol's rater); each rater keeps their own labels")
    export = label_actions.add_parser("export", help="counts per class, severity and language, plus intra-rater kappa")
    export.add_argument("--batch", required=True)
    export.add_argument("--rater", help="whose labels (default the protocol's rater)")
    export.add_argument("--output", help="also write the summary JSON here")
    label.set_defaults(handler=cmd_label)

    run = commands.add_parser("run", help="run the models and detectors over a takes manifest")
    run.add_argument("--takes", required=True, help="takes manifest or qc-takes run directory")
    run.add_argument("--lane", required=True,
                     help="lane name: one of the `lanes` of config/qc/detectors.json (language-bench, "
                          "ios-language-bench, qc-takes, controls, clone-lane, voice-reliability), or any other "
                          "name, such as pool, for every role")
    run.add_argument("--models", help="comma-separated roles or model ids to run now (default the lane's "
                                      "models); the others are read from the cache")
    run.add_argument("--cache-only", action="store_true", help="rescore verified cached results only; never invokes models")
    run.set_defaults(handler=cmd_run)

    bench = commands.add_parser("language-bench", help="the language lanes: takes manifest and recognitions")
    bench_actions = bench.add_subparsers(dest="action", required=True)
    takes = bench_actions.add_parser("takes", help="a lang-bench run's planned takes as a takes manifest")
    takes.add_argument("--platform", required=True, choices=("macos", "ios"))
    takes.add_argument("--run-id", required=True)
    takes.add_argument("--plan", required=True, help="the run's immutable language-run-plan.json")
    takes.add_argument("--corpus", required=True)
    takes.add_argument("--diagnostics", required=True,
                       help="macOS: the engine diagnostics root; iOS: the collected exact evidence tree")
    takes.add_argument("--wav-dir", help="macOS: the directory of <cell>.wav takes")
    takes.add_argument("--output", required=True)
    evidence = bench_actions.add_parser(
        "evidence", help="the two ASR families' recognitions of a QC run, with each take's verdict "
                         "(exit 0 every take met its outcome, 1 one did not, 2 a recognition is missing)")
    evidence.add_argument("--run", required=True, help="the QC run id `qc.py run` printed")
    evidence.add_argument("--output", required=True)
    bench.set_defaults(handler=cmd_language_bench)

    gate = commands.add_parser("gate", help="exit 0 assessed pass, 3 warn, 1 fail, 2 error, 4 not assessed")
    gate.add_argument("--lane", required=True)
    gate.add_argument("--run", help="run id (default the lane's newest)")
    gate.add_argument("--legacy-exit", action="store_true", help="explicit v1 0/1/2/3 exits; never asserts quality acceptance")
    gate.add_argument("--json", action="store_true")
    gate.set_defaults(handler=cmd_gate)

    report = commands.add_parser("report", help="inspect retained coverage and local phonetic/fidelity evidence")
    report.add_argument("--run", required=True)
    report.add_argument("--json", action="store_true")
    view = report.add_mutually_exclusive_group()
    view.add_argument("--inputs", action="store_true",
                      help="retained input gaps and matching cache records by role, aggregate JSON only")
    view.add_argument("--summary", action="store_true",
                        help="aggregate JSON only, omitting take IDs, paths and private diagnostics")
    report.set_defaults(handler=cmd_report)

    qualify = commands.add_parser("qualify", help="evaluate retained candidate events against a private held-out panel; never promotes gates")
    qualify.add_argument("--panel", required=True)
    qualify.add_argument("--runs", nargs="+", required=True)
    qualify.add_argument("--name")
    qualify.add_argument("--json", action="store_true")
    qualify.set_defaults(handler=cmd_qualify)

    queue = commands.add_parser("queue", help="write a listening queue the label tool opens as a batch")
    queue.add_argument("--top", type=int, default=40)
    queue.add_argument("--run", help="run id (default the newest)")
    queue.add_argument("--batch", help="batch name for the queue (default queue-<run id>)")
    queue.set_defaults(handler=cmd_queue)

    calibrate = commands.add_parser("calibrate", help="calibrate the detectors on human controls (no labels needed)")
    calibrate.add_argument("--controls", nargs="+", required=True, help="controls lane runs (human recordings)")
    calibrate.add_argument("--runs", nargs="+", help="generated runs: the share of their takes each reference "
                                                     "would flag (informational)")
    calibrate.add_argument("--quantile", type=float, default=0.99,
                           help="the share of human recordings under the cut (default 0.99)")
    calibrate.add_argument("--min-controls", type=int, default=150,
                           help="human recordings a language needs for a reference (default 150)")
    calibrate.add_argument("--reuse-reason", help="why eval may score a label set an earlier evaluation scored "
                                                  "(recorded in the thresholds file)")
    calibrate.set_defaults(handler=cmd_calibrate)

    confirm = commands.add_parser("confirm", help="chat confirmations: send flagged takes, record the answers")
    confirm_actions = confirm.add_subparsers(dest="action", required=True)
    confirm_next = confirm_actions.add_parser("next", help="copy a few flagged takes under neutral names, blind")
    confirm_next.add_argument("--run", required=True, help="a generated run id (never controls; clones are never sent)")
    confirm_next.add_argument("--n", type=int, default=5, help="takes to send (default 5)")
    confirm_next.add_argument("--languages", default="french,english",
                              help="comma-separated languages to prefer (default french,english)")
    confirm_next.add_argument("--name", help="batch name (default confirm-<NNN>)")
    confirm_next.add_argument("--mix-agreement", action="store_true",
                              help="half takes two or more detectors flagged, half takes one flagged, shuffled")
    confirm_next.add_argument("--unflagged", type=int, default=0,
                              help="also send this many takes no detector flagged, shuffled in (the base rate)")
    replay = confirm_actions.add_parser("replay", help="verify retained synthetic copies for offline rescoring")
    replay.add_argument("--batches", nargs="+", required=True, help="the original confirmation batches")
    replay.add_argument("--name", required=True, help="new manifest name under build/private/qc/manifests")
    confirm_record = confirm_actions.add_parser("record", help="record the maintainer's answers as labels")
    confirm_record.add_argument("--batch", required=True)
    confirm_record.add_argument("--answers", required=True, help='per take: x unusable, u usable, ? unsure, '
                                                                 'e.g. "1=x,2=u,3=?"')
    confirm_record.add_argument("--classes", help='optional classes, e.g. "1=devoiced:severe,pause:moderate"')
    confirm_record.add_argument("--rater", help="who answered (default the protocol's rater)")
    confirm.set_defaults(handler=cmd_confirm)

    fit = commands.add_parser("fit", help="fit detector thresholds on the labels, per family fold and in full")
    fit.add_argument("--batches", nargs="+", help="label batches (default every batch)")
    fit.add_argument("--runs", nargs="+", help="run ids whose features to use (default every run)")
    fit.add_argument("--rater", help="whose labels (default the protocol's rater)")
    fit.add_argument("--reuse-reason", help="why eval may score a label set an earlier evaluation scored "
                                            "(recorded in the thresholds file)")
    fit.set_defaults(handler=cmd_fit)

    evaluate = commands.add_parser("eval", help="evaluate committed thresholds once per label set: human false "
                                                "alarms and confirmations (calibrated), or the labelled sample "
                                                "out of fold (fitted)")
    evaluate.add_argument("--thresholds", help="thresholds file (default the newest)")
    evaluate.add_argument("--batches", nargs="+", help="label batches (default every batch; confirm batches for "
                                                       "a calibration)")
    evaluate.add_argument("--runs", nargs="+", help="run ids whose features score the labelled takes")
    evaluate.add_argument("--rater", help="whose labels (default the rater the thresholds were fitted on, or the "
                                          "protocol's)")
    evaluate.set_defaults(handler=cmd_eval)

    norms = commands.add_parser("norms", help="per-language pause, pace and ending percentiles of a takes pool")
    norms.add_argument("--takes", nargs="+", required=True, help="qc-takes run directories or takes manifests")
    norms.add_argument("--min-count", type=int, default=100,
                       help="values a language needs before it gets a feature's norms (default 100)")
    norms.add_argument("--dry-run", action="store_true", help="print the summary without writing config/qc/norms-v<N>.json")
    norms.set_defaults(handler=cmd_norms)

    controls = commands.add_parser("controls", help="human speech and diagnostic signal controls")
    control_actions = controls.add_subparsers(dest="action", required=True)
    words = control_actions.add_parser("word-panel", help="marked English and Japanese contrasts on the optimized CLI")
    words.add_argument("--source", required=True, help="verified public tables, reader and private synthetic briefs")
    words.add_argument("--controls", required=True, help="completed prosodic controls")
    words.add_argument("--abx", required=True, help="verified across-speaker measurements")
    words.add_argument("--timing", required=True, help="verified word timing comparison")
    words.add_argument("--voices", required=True, help="main study with complete synthetic Design references")
    words.add_argument("--session", required=True)
    words.add_argument("--step", required=True, choices=("plan", "collect", "score", "measure", "report"))
    words.add_argument("--stage", choices=("voices", "reuse"), help="only for collection or interrupted scoring")
    words.add_argument("--text-session", help="check recognizer agreement on recorded readings of the same sentences")
    words.add_argument("--recognize-controls", action="store_true", help="score the selected public readings locally")
    words.add_argument("--compare-kana", action="store_true", help="check Japanese spelling on a text replay")
    prosody = control_actions.add_parser("prosodic", help="verified Japanese and English lexical contrasts")
    prosody.add_argument("--source", required=True, help="approved private directory with the two pinned tables")
    prosody.add_argument("--session", required=True)
    prosody.add_argument("--step", required=True, choices=("prepare", "score", "report"))
    prosody.add_argument("--abx-session", help="test clipped word contrasts after a complete prosodic replay")
    prosody.add_argument("--measure-abx", action="store_true", help="measure local word distances with frozen XLSR")
    prosody.add_argument("--word-session", help="locate a word without its own marks on a verified ABX replay")
    prosody.add_argument("--measure-words", action="store_true", help="record estimated-interval distances locally")
    fleur = control_actions.add_parser("fleurs", help="Japanese and Russian research controls, no live fit")
    fleur.add_argument("--source", required=True, help="private directory containing pinned fleurs/data")
    fleur.add_argument("--session", required=True)
    fleur.add_argument("--step", required=True, choices=("prepare", "score", "report"))
    waves = control_actions.add_parser("waves", help="local paired interventions on verified public controls")
    waves.add_argument("--source", required=True, help="private directory used for the FLEURS study")
    waves.add_argument("--fleurs", required=True, help="completed controls fleurs session")
    waves.add_argument("--session", required=True)
    waves.add_argument("--record", action="store_true", help="record a fresh signal check, no playback")
    waves.add_argument("--events-on", help="extend event localization to approved controls and a primary voice study")
    impulses = control_actions.add_parser("impulses", help="compare impulse localization on retained Chinese speech")
    impulses.add_argument("--trace", required=True, help="registered private Chinese panel trace")
    impulses.add_argument("--session", required=True, help="separate diagnostic session")
    mode = impulses.add_mutually_exclusive_group()
    mode.add_argument("--record", action="store_true", help="save private measurements without saving audio")
    mode.add_argument("--attribute", action="store_true", help="replay and isolate limiter contributions to alerts")
    transients = control_actions.add_parser("transients", help="check the frozen predictor on independent speech")
    transients.add_argument("--session", required=True)
    transients.add_argument("--record", action="store_true", help="save a new private diagnostic without audio")
    brief = control_actions.add_parser("brief-defects", help="compare burst, dropout and impulse checks offline")
    brief.add_argument("--session", required=True)
    brief.add_argument("--record", action="store_true", help="record private measurements without audio")
    pulses = control_actions.add_parser("pulse-closures", help="test burst priorities and quiet stop gaps offline")
    pulses.add_argument("--session", required=True)
    pulses.add_argument("--record", action="store_true", help="record private measurements without audio")
    matched = control_actions.add_parser("matched-brief", help="pair brief defects with intact consonants offline")
    matched.add_argument("--session", required=True)
    matched.add_argument("--record", action="store_true", help="record private measurements without audio")
    mandarin = control_actions.add_parser("mandarin-warnings", help="compare Mandarin limiter clusters and intact controls")
    mandarin.add_argument("--session", required=True)
    mandarin.add_argument("--phase", action="store_true", help="test fixed phase dispersion on retained decoder floats")
    mandarin.add_argument("--record", action="store_true", help="record private measurements without audio")
    instrument = control_actions.add_parser("instruments", help="characterize pitch trackers on known signals")
    instrument.add_argument("--session", required=True)
    instrument.add_argument("--challenge", action="store_true", help="use the separate pitch and octave error set")
    instrument.add_argument("--fill-missing", action="store_true", help="new private measurement, no playback")
    speech = control_actions.add_parser("speech", help="test pitch and local pacing on benchmark derivatives")
    speech.add_argument("--session", required=True)
    speech.add_argument("--signals", required=True, help="completed controls instruments session")
    speech.add_argument("--runs", nargs=2, required=True, help="two current Mac language-bench runs")
    speech.add_argument("--fill-missing", action="store_true", help="new private session")
    linguistics = control_actions.add_parser("linguistics", help="pinned Mandarin and Italian control contrasts")
    linguistics.add_argument("--session", required=True)
    comparison = linguistics.add_mutually_exclusive_group()
    comparison.add_argument("--boundaries", action="store_true", help="separate Mandarin test with new utterances")
    comparison.add_argument("--contrasts", action="store_true", help="Mandarin cues and paired Italian delivery")
    linguistics.add_argument("--fill-missing", action="store_true", help="new private session")
    voices = control_actions.add_parser("voices", help="diagnostic-only product study with synthetic references")
    voices.add_argument("--session", required=True)
    voices.add_argument("--source", required=True, help="private folder holding the pinned synthetic brief set")
    voices.add_argument("--step", required=True, choices=("plan", "collect", "score", "report"))
    voices.add_argument("--stage", choices=("references", "reuse", "voices"))
    panel = voices.add_mutually_exclusive_group()
    panel.add_argument("--short-references", action="store_true", help="separate short-reference study")
    panel.add_argument("--pitch-panel", action="store_true", help="separate low, neutral and high register study")
    panel.add_argument("--combined-design", action="store_true", help="test pitch and speed together in Voice Design")
    panel.add_argument("--rotation", type=int, choices=range(1, 10),
                       help="short development check with fixed problems plus rotating voices and directions")
    changes = control_actions.add_parser("voice-compare", help="compare exact requests on two complete voice studies")
    changes.add_argument("--source", required=True, help="same pinned brief inputs")
    changes.add_argument("--baseline", required=True, help="earlier matching study or original main panel")
    changes.add_argument("--candidate", required=True, help="later complete study")
    changes.add_argument("--session", required=True, help="separate comparison ID")
    changes.add_argument("--short", help="with --pitch, compare a rotation to the three original studies")
    changes.add_argument("--pitch", help="with --short, supply the original pitch study")
    changes.add_argument("--record", action="store_true", help="create the comparison without new scoring")
    ko_projects = control_actions.add_parser("ko-projects", help="check Korean sentence coverage across fresh projects")
    ko_projects.add_argument("--session", required=True, help="new collection name or completed project session")
    ko_projects.add_argument("--step", choices=("plan", "render", "bind", "score", "report", "locate", "compare", "endings"),
                             required=True)
    ko_projects.add_argument("--phone-reference", help="completed FLEURS comparison for locate or compare")
    design = control_actions.add_parser("ja-design", help="check a language cue on the matched Japanese Design panel")
    design.add_argument("--source", required=True, help="local evaluation material")
    design.add_argument("--parent", required=True, help="verified Japanese reading session")
    design.add_argument("--session", required=True, help="separate private study")
    design.add_argument("--step", choices=("collect", "report"), required=True)
    ja_reading = control_actions.add_parser("ja-reading", help="check Japanese timing and wording on matched fresh scripts")
    ja_reading.add_argument("--source", required=True, help="local evaluation material")
    ja_reading.add_argument("--short", required=True, help="completed short synthetic references")
    ja_reading.add_argument("--controls", required=True, help="completed word controls")
    ja_reading.add_argument("--marked", required=True, help="earlier word panel")
    ja_reading.add_argument("--session", required=True)
    ja_reading.add_argument("--step", choices=("plan", "collect", "report", "trial", "compare"), required=True)
    ja_reading.add_argument("--relative-time", action="store_true",
                            help="replay only, compare levels and inspect long Built-in takes")
    reading = control_actions.add_parser("reading", help="test French wording across matched Clone sources and routes")
    reading.add_argument("--source", required=True, help="private synthetic study inputs")
    reading.add_argument("--short", required=True, help="completed short-reference study")
    reading.add_argument("--session", required=True)
    reading.add_argument("--step", choices=("plan", "base", "repeat", "noise", "report", "compare", "padding"), required=True,
                         help="compare verifies a saved Mac trial without regenerating speech")
    mode = reading.add_mutually_exclusive_group()
    mode.add_argument("--padding", help="separate reference-padding session for padding or compare")
    mode.add_argument("--deferred", help="archived delayed text session for compare only")
    reading.add_argument("--verify", help="check words, phone support and a second speaker model in this session")
    reading.add_argument("--record", action="store_true", help="collect verification once on a complete report")
    crossed = control_actions.add_parser("crossed", help="hold text and seed fixed across Clone sources and routes")
    crossed.add_argument("--source", required=True, help="private synthetic study inputs")
    crossed.add_argument("--short", required=True, help="completed short-reference study")
    crossed.add_argument("--session", required=True)
    crossed.add_argument("--repeat-of", help="completed crossed study with the original Korean references")
    supplement = crossed.add_mutually_exclusive_group()
    supplement.add_argument("--language-session", help="compare both word recognizers with and without a language hint")
    supplement.add_argument("--position-session", help="compare words and sounds over all tied alignments")
    crossed.add_argument("--record", action="store_true", help="new language-hint or position comparison")
    crossed.add_argument("--stage", choices=("references", "reuse"), help="stage of the repeated reference study")
    crossed.add_argument("--step", choices=("plan", "collect", "score", "report"), required=True)
    loops = control_actions.add_parser("loops", help="test recurrence on copies, retakes and controls")
    loops.add_argument("--source", required=True, help="private synthetic study inputs")
    loops.add_argument("--voices", required=True, help="complete primary voice study session")
    loops.add_argument("--fleurs", required=True, help="completed public control session")
    loops.add_argument("--session", required=True)
    loops.add_argument("--fill-missing", action="store_true", help="new session, two ASRs on synthetic assemblies")
    passages = control_actions.add_parser("passages", help="measure known passage omissions on synthetic assemblies")
    passages.add_argument("--source", required=True, help="private study inputs")
    passages.add_argument("--voices", required=True, help="complete primary study")
    passages.add_argument("--pitch", required=True, help="complete pitch study")
    passages.add_argument("--session", required=True)
    passages.add_argument("--fill-missing", action="store_true", help="create and score local synthetic assemblies")
    verifier = control_actions.add_parser("verifier", help="compare two local speaker models on the same assignments")
    verifier.add_argument("--run", required=True, help="public controls run")
    verifier.add_argument("--speakers", required=True, help="public speaker control session")
    verifier.add_argument("--source", required=True, help="private research inputs including the verified ONNX file")
    verifier.add_argument("--session", required=True)
    for parent in ("main", "short", "crossed", "repeated", "pitch", "combined"):
        verifier.add_argument("--" + parent, required=True, help="completed " + parent + " voice panel")
    verifier.add_argument("--all-rivals-session", help="compare all possible subsets of one, two, four and eight rivals")
    action = verifier.add_mutually_exclusive_group()
    action.add_argument("--measure", action="store_true", help="new private local measurements, no download")
    action.add_argument("--record", action="store_true", help="save the all-rivals report from a verified replay")
    speakers = control_actions.add_parser("speakers", help="test speaker recognition with the target present and absent")
    speakers.add_argument("--session", required=True)
    speakers.add_argument("--run", required=True, help="completed controls run with speaker families")
    speakers.add_argument("--short-windows", action="store_true", help="use new controls for one-second changes")
    follow = speakers.add_mutually_exclusive_group()
    follow.add_argument("--changes-from", help="use the verified speaker session to probe temporary changes")
    follow.add_argument("--gallery-from", help="vary the rival count and reverse a verified speaker comparison")
    follow.add_argument("--normalize-from", help="compare scores relative to same-language development speakers")
    creation = speakers.add_mutually_exclusive_group()
    creation.add_argument("--record", action="store_true", help="record using only existing results")
    creation.add_argument("--fill-missing", action="store_true", help="record and evaluate missing speaker embeddings")
    regional = control_actions.add_parser("regional", help="compare pronunciation paths with rate controls")
    regional.add_argument("--source", required=True, help="private synthetic study inputs")
    regional.add_argument("--voices", required=True, help="completed primary voice session")
    regional.add_argument("--targeted", action="store_true", help="new paired generation on distinct dictionary paths")
    regional.add_argument("--session", required=True)
    regional.add_argument("--step", choices=("prepare", "score", "report"), required=True)
    regional.add_argument("--posterior-session", help="on report, compare both paths with the retained CTC matrices")
    regional.add_argument("--record", action="store_true", help="save a separate posterior comparison on first use")
    rivals = control_actions.add_parser("rivals", help="test specific reference choice and a larger voice gallery")
    rivals.add_argument("--source", required=True, help="private synthetic study inputs")
    rivals.add_argument("--voices", required=True, help="completed primary voice session")
    rivals.add_argument("--short", required=True, help="completed short reference session")
    rivals.add_argument("--session", required=True)
    rivals.add_argument("--record", action="store_true", help="new private record, cached results only")
    doubles = control_actions.add_parser("doubles", help="whole repeated passages on both phone tracks")
    doubles.add_argument("--source", required=True, help="private synthetic study inputs")
    doubles.add_argument("--voices", required=True, help="completed primary voice session")
    doubles.add_argument("--pitch", required=True, help="completed pitch panel session")
    doubles.add_argument("--fleurs", required=True, help="completed supplemental speech controls")
    doubles.add_argument("--sounds", required=True, help="completed single-sound contrasts")
    doubles.add_argument("--session", required=True)
    doubles.add_argument("--fill-missing", action="store_true", help="new private session, phone models only")
    extras = doubles.add_mutually_exclusive_group()
    extras.add_argument("--posterior-session", help="compare passage orders on both saved CTC matrices")
    extras.add_argument("--interval-session", help="localize additions, with --fill-missing for new controls")
    doubles.add_argument("--record", action="store_true", help="record a new comparison of the saved probabilities")
    sounds = control_actions.add_parser("sounds", help="single-sound contrasts on held-out speech")
    sounds.add_argument("--fleurs", required=True, help="completed supplemental speech controls")
    sounds.add_argument("--session", required=True)
    variation = sounds.add_mutually_exclusive_group()
    variation.add_argument("--posterior-session", help="compare the same contrasts using all saved CTC alignments")
    variation.add_argument("--omissions-session", help="compose four passages from saved measurements and test losses")
    sounds.add_argument("--record", action="store_true", help="new private record, cached results only")
    emphasis = control_actions.add_parser("prominence", help="word stress cues on six languages")
    emphasis.add_argument("--source", required=True, help="private study inputs")
    emphasis.add_argument("--voices", required=True, help="completed primary voice panel")
    emphasis.add_argument("--fleurs", required=True, help="completed Japanese and Russian controls")
    emphasis.add_argument("--session", required=True)
    emphasis.add_argument("--fill-missing", action="store_true", help="new study, complete held public pitch tracks")
    nuclei = control_actions.add_parser("nuclei", help="Japanese pitch at word-internal vowel pairs")
    nuclei.add_argument("--source", required=True, help="private controls and study inputs")
    japanese = nuclei.add_mutually_exclusive_group(required=True)
    japanese.add_argument("--voices", help="completed primary voice session")
    japanese.add_argument("--additional", action="store_true", help="480 further Japanese controls")
    nuclei.add_argument("--fleurs", required=True, help="completed Japanese and Russian controls")
    nuclei.add_argument("--session", required=True)
    nuclei.add_argument("--record", action="store_true", help="new private report, cached audio evidence only")
    nuclei.add_argument("--fill-missing", action="store_true", help="stage and measure the additional controls")
    places = control_actions.add_parser("locations", help="local word changes on saved readings and public controls")
    places.add_argument("--source", required=True, help="private synthetic study inputs")
    places.add_argument("--voices", required=True, help="completed primary voice session")
    places.add_argument("--fleurs", required=True, help="completed supplemental speech controls")
    places.add_argument("--wording", required=True, help="completed wording session")
    places.add_argument("--session", required=True)
    places.add_argument("--phone-session", help="contrast each agreed edit with both acoustic decoders")
    places.add_argument("--fill-missing", action="store_true", help="new phone session, local text to phones only")
    places.add_argument("--record", action="store_true", help="new private record from existing results")
    wording = control_actions.add_parser("wording", help="paired script changes against unchanged local controls")
    wording.add_argument("--session", required=True)
    wording.add_argument("--fleurs", required=True, help="completed controls fleurs session")
    wording.add_argument("--fill-missing", action="store_true", help="new private session, text to phones only")
    hints = control_actions.add_parser("hints", help="cache-only speech control check with all target languages")
    hints.add_argument("--session", required=True)
    hints.add_argument("--fleurs", required=True, help="completed controls fleurs session")
    hints.add_argument("--record", action="store_true", help="record a fresh comparison without invoking a runner")
    build = control_actions.add_parser("build", help="a takes manifest of human read speech, marked control")
    build.add_argument("--sources", nargs="+", default=list(controls_lib.DEFAULT_SOURCES),
                       help="<corpus>:<language> pairs from config/audio-qc-corpora.json")
    build.add_argument("--per-language", type=int, default=controls_lib.DEFAULT_PER_LANGUAGE)
    build.add_argument("--per-speaker", type=int, default=controls_lib.DEFAULT_PER_SPEAKER)
    build.add_argument("--seed", type=int, default=0)
    build.add_argument("--name", default="controls-1", help="the manifest's name under build/private/qc/manifests")
    control_report = control_actions.add_parser("report", help="flag rates and feature percentiles, human vs generated")
    control_report.add_argument("--runs", nargs="+", required=True, help="controls lane runs")
    control_report.add_argument("--generated", nargs="*", help="generated-take runs to compare with")
    control_report.add_argument("--limit", type=float, default=0.05, help="mark rates above this share (default 0.05)")
    control_report.add_argument("--output", help="also write the report JSON here")
    controls.set_defaults(handler=cmd_controls)

    mm = commands.add_parser("multimodal", help="offline report-only multimodal audio QC complement (RF-72)")
    mm_actions = mm.add_subparsers(dest="action", required=True)
    mm_reserve = mm_actions.add_parser("reserve-text", help="screen cached CC0 text without scoring or synthesis")
    mm_coverage = mm_actions.add_parser("coverage", help="explain gaps in retained quality screens without inference")
    costs = mm_actions.add_parser("review-cost", help="replay the content review rule on check speakers and local screens")
    costs.add_argument("--run", action="append", required=True, help="completed quality screen with distinct recordings")
    mm_coverage.add_argument("--run", action="append", required=True)
    mm_coverage.add_argument("--explain", action="store_true", help="reproduce check rates from retained control features")
    mm_coverage.add_argument("--pause-plan", action="store_true", help="group retained pause inputs by source punctuation without changing applicability")
    mm_pairs = mm_actions.add_parser("bridge-panel", help="local-only Japanese and French paired listening")
    mm_pairs.add_argument("--original", required=True)
    mm_pairs.add_argument("--followup", required=True)
    mm_pairs.add_argument("--step", choices=("plan", "blind", "fidelity", "report"), default="plan")
    mm_pairs.add_argument("--session", help="private listening session, omit for plan")
    ko_panel = mm_actions.add_parser("korean-panel", help="private blind Korean endings and planned joins")
    ko_panel.add_argument("--original", required=True, help="verified bridge session")
    ko_panel.add_argument("--run", required=True, help="retained six-segment Korean run")
    ko_panel.add_argument("--control", required=True, help="verified Korean paired blocks")
    ko_panel.add_argument("--secondary", required=True, help="retained four-ending Korean run")
    ko_panel.add_argument("--step", choices=("plan", "blind", "fidelity", "report"), default="plan")
    ko_panel.add_argument("--session", help="fresh for blind, reuse for later steps, omit for plan")
    segments = mm_actions.add_parser("segments", help="replay Korean segment and joined coverage from private caches")
    segments.add_argument("--session", required=True)
    segments.add_argument("--run", required=True, help="matching retained korean-segments lane")
    segments.add_argument("--record", action="store_true", help="preserve the first private replay, never overwrite")
    block = mm_actions.add_parser("korean-block", help="bind every Korean terminal and the joined ASR scores")
    block.add_argument("--control", required=True, help="private name containing blocks 40 and 50")
    block.add_argument("--record", action="store_true", help="save one immutable local replay")
    long_phones = mm_actions.add_parser("long-phones", help="measure CTC window effects on joined Korean projects")
    long_phones.add_argument("--run", required=True, help="retained korean-projects run")
    long_phones.add_argument("--session", required=True)
    long_mode = long_phones.add_mutually_exclusive_group()
    long_mode.add_argument("--fill-missing", action="store_true", help="new private session with both recognizers")
    long_mode.add_argument("--sentences", choices=("scan", "score", "report"),
                           help="scan all sentences or compare to isolated section transcriptions")
    long_phones.add_argument("--omission-session", help="on sentence report, contrast whole sentences on phone tracks")
    long_phones.add_argument("--score-omissions", action="store_true", help="complete isolated phone and reading inputs")
    long_phones.add_argument("--subset-session", help="compare all subsets after verifying an omission session")
    long_phones.add_argument("--record-subsets", action="store_true", help="record the subset contrasts from cache")
    for placement in (long_phones, sounds, passages):
        placement.add_argument("--placement-session", help="check passage order and support after a verified replay")
        placement.add_argument("--record-placement", action="store_true", help="create a new placement record from cache")
        placement.add_argument("--phone-reference", help="test phone limits from the development split of FLEURS and the eight controls")
    content = mm_actions.add_parser("korean-content", help="check joined content within the phone models' limits")
    content.add_argument("--control", required=True, help="same verified source as korean-block")
    content.add_argument("--session", required=True)
    content_mode = content.add_mutually_exclusive_group()
    content_mode.add_argument("--fill-missing", action="store_true", help="score two phone tracks on verified content spans")
    content_mode.add_argument("--sentences", choices=("scan", "score", "report"),
                              help="locate joined losses from cache, score all isolated sections once, or replay both")
    sections = mm_actions.add_parser("korean-sections", help="bind delivered sections to independent local QC")
    sections.add_argument("--session", required=True, help="verified korean-content session")
    sections.add_argument("--control", required=True, help="same source as korean-block")
    sections.add_argument("--step", choices=("prepare", "triage", "record", "report"), required=True,
                          help="triage compares section checks with the joined sentence scan, without recording")
    sections.add_argument("--original", help="prepare only, original full-project QC run for the control block")
    sections.add_argument("--noise", help="prepare only, original full-project QC run for the noise block")
    sections.add_argument("--run", help="required after prepare, separate korean-sections QC run")
    rejoin = mm_actions.add_parser("korean-rejoin", help="compare both section orders from matched Korean projects")
    rejoin.add_argument("--control", required=True, help="same verified source as korean-block")
    rejoin.add_argument("--session", required=True, help="fresh for prepare, reuse for score or report")
    rejoin.add_argument("--step", choices=("prepare", "score", "report"), required=True,
                        help="only score may run the local ASR and speaker models")
    rejoin.add_argument("--audit-cuts", action="store_true", help="audit 16 s excerpt boundaries with --voice-content")
    rejoin.add_argument("--voice-content", metavar="CONTENT",
                        help="report only, compare voice windows using an existing korean-content session")
    trace = mm_actions.add_parser("speech-trace", help="prepare or verify a private optimized Mac decoder replay")
    trace.add_argument("--session", required=True)
    trace.add_argument("--step", choices=("prepare", "index", "report"), required=True)
    trace.add_argument("--control", help="prepare only, verified Korean control directory")
    trace.add_argument("--original", help="prepare only, original Mac comparison")
    trace.add_argument("--followup", help="prepare only, Japanese follow-up")
    trace.add_argument("--secondary", help="prepare only, four saved Korean endings instead of the two bridge sessions")
    trace.add_argument("--first-sections", action="store_true",
                       help="prepare only, use the registered four Korean first sections from --control")
    trace.add_argument("--second-draw", help="prepare only, compare delivered Korean endings from two registered draws")
    trace.add_argument("--run", help="report only, retained speech-trace QC run")
    influence = mm_actions.add_parser("text-influence", help="probe text sensitivity on saved Korean or Japanese codes")
    influence.add_argument("--session", required=True, help="fresh for prepare, reuse for record and report")
    influence.add_argument("--step", choices=("prepare", "record", "report"), required=True)
    influence.add_argument("--language", choices=("korean", "japanese"), help="prepare only")
    influence.add_argument("--trace", help="prepare only, original 23-input decoder trace")
    influence.add_argument("--peaks", action="store_true", help="report only, strongest 2, 4 and 8 s windows")
    influence.add_argument("--endings", help="Korean prepare only, four matched second sections")
    timing = mm_actions.add_parser("japanese-timing", help="account for duration and compare separate Japanese sentences")
    timing.add_argument("--session", required=True, help="completed Japanese text-influence session")
    timing.add_argument("--record", action="store_true", help="save one private report for replay")
    ja_pitch = mm_actions.add_parser("japanese-pitch", help="measure voicing in intervals without phone labels")
    ja_pitch.add_argument("--session", required=True, help="verified Japanese timing session")
    ja_pitch.add_argument("--run", help="retained japanese-pitch run, omit to create the private manifest once")
    dynamics = mm_actions.add_parser("speech-dynamics", help="compare Korean endings and Japanese timing from retained traces")
    dynamics.add_argument("--session", required=True, help="original 23-input decoder trace")
    dynamics.add_argument("--run", required=True, help="original speech-trace QC run")
    dynamics.add_argument("--endings", required=True, help="four matched Korean second sections trace")
    dynamics.add_argument("--record", action="store_true", help="save the first private measurement for replay")
    clones = mm_actions.add_parser("clone-contrasts", help="verify frozen Clone references and matched outputs")
    clones.add_argument("--session", required=True, help="fresh private directory for preparation, reuse with --run")
    clones.add_argument("--screen", required=True, help="name under the Mac quality-screen artifacts directory")
    clones.add_argument("--references", required=True, help="retained corpus-reference run from the same 48 inputs")
    clones.add_argument("--run", help="verify the retained clone-contrasts run after preparation")
    speaker = mm_actions.add_parser("clone-speaker", help="compare public recordings of the same Clone speaker")
    speaker.add_argument("--screen", required=True, help="full original Mac Clone parity screen")
    speaker.add_argument("--step", choices=("plan", "sources", "preflight", "render", "verify", "report"), default="plan")
    speaker.add_argument("--session", help="fresh for sources, reuse throughout the comparison")
    speaker.add_argument("--sources", help="clone-source run with three proposed enrollments and their separate anchors")
    speaker.add_argument("--references", help="report only, original 48 corpus-reference run")
    speaker.add_argument("--run", help="report only, the retained clone-speaker run")
    speaker_reports = speaker.add_mutually_exclusive_group()
    speaker_reports.add_argument("--choices", action="store_true", help="compare fixed per-speaker choices on replay")
    speaker_reports.add_argument("--compare-mode", nargs=2, metavar=("SESSION", "RUN"),
                                 help="report only, compare with the retained clone-isolation session and QC run")
    probe = mm_actions.add_parser("clone-isolation", help="separate recording choice and enrollment mode")
    probe.add_argument("--screen", required=True, help="original Mac Clone parity screen directory name")
    probe.add_argument("--step", choices=("plan", "render", "verify", "report"), default="plan")
    probe.add_argument("--session", help="fresh for render, reuse for verify and report, omit for plan")
    probe.add_argument("--run", help="report only, the full clone-isolation QC run")
    probe.add_argument("--references", help="report only, the original 48 public references QC run")
    identity = mm_actions.add_parser("clone-identity", help="compare saved speaker embeddings and stage local review")
    identity.add_argument("--screen", required=True, help="original Mac Clone parity screen directory name")
    identity.add_argument("--session", required=True, help="verified clone-isolation session with an existing report")
    identity.add_argument("--run", required=True, help="corresponding full clone-isolation QC run")
    identity.add_argument("--references", required=True, help="original 48 public references QC run")
    identity.add_argument("--step", choices=("plan", "blind", "fidelity", "identity", "report"), default="plan")
    identity.add_argument("--panel", help="new for blind, reuse for later ballots, omit for plan")
    shortcut = mm_actions.add_parser("review-shortcut", help="test a queue filter against retained challenge arms")
    shortcut.add_argument("--single", required=True, help="single parity screen directory name")
    shortcut.add_argument("--clone", required=True, help="Clone parity screen directory name")
    shortcut.add_argument("--stress", required=True, help="replicated hash-merges screen directory name")
    mm_phones = mm_actions.add_parser("phonemes", help="compare Japanese and French phone sequences on the Mac bridge")
    mm_phones.add_argument("--session", required=True)
    phone_operation = mm_phones.add_mutually_exclusive_group()
    phone_operation.add_argument("--fill-missing", action="store_true", help="run installed phone models and retain evidence once")
    phone_operation.add_argument("--sentences-from", help="compare whole Japanese draws using the verified follow-up split")
    reserve_action = mm_reserve.add_mutually_exclusive_group()
    reserve_action.add_argument("--session", help="freeze a private text draw in a new session")
    reserve_action.add_argument("--verify", help="rebuild a frozen session and check subsequent text exposures")
    mm_reserve.add_argument("--plan-modes", action="store_true", help="preview held-out mode balance with --verify")
    for name, description in (("ballots", "create three private blind listening ballots"),
                              ("panel", "compare local ASR triage against three complete ballots")):
        mm_local = mm_actions.add_parser(name, help=description)
        mm_local.add_argument("--session", required=True)
        mm_local.add_argument("--fidelity", action="store_true", help="local script check after all three blind ballots")
    mm_render = mm_actions.add_parser("render-bridge", help="render both pinned Mac arms locally")
    mm_render.add_argument("--session", required=True)
    mm_score = mm_actions.add_parser("score-bridge", help="compare the two Mac arms using installed QC models")
    mm_score.add_argument("--session", required=True)
    mm_score.add_argument("--cache-only", action="store_true", help="read matching cached results without running models")
    mm_score.add_argument("--japanese-details", action="store_true",
                          help="with --cache-only, compare Japanese readings, duration and language by case")
    mm_bridge = mm_actions.add_parser("bridge", help="check the frozen Mac development workload without rendering")
    mm_bridge.add_argument("--session", help="write the private workload under a fresh session name")
    for command in (mm_bridge, mm_render):
        command.add_argument("--japanese", action="store_true", help="use the frozen Japanese follow-up only")
    mm_plan = mm_actions.add_parser("plan", help="summarize a local review queue without staging or model calls")
    mm_plan.add_argument("--content-check", action="store_true",
                         help="compare the unchanged listening draw with both cached recognizers")
    mm_plan.add_argument("--run", required=True)
    mm_plan.add_argument("--limit", type=int, default=24)
    mm_plan.add_argument("--seed", type=int, default=0)
    mm_prep = mm_actions.add_parser("prepare", help="prepare a blinded multimodal review packet from a QC v2 run")
    mm_prep.add_argument("--run", required=True, help="QC v2 run id under build/private/qc/runs")
    mm_prep.add_argument("--session", help="session name under build/private/qc/multimodal")
    for command in (mm_plan, mm_prep):
        command.add_argument("--controls-run", help="reserve two slots for independent matched-language controls")
    mm_prep.add_argument("--limit", type=int, help="maximum takes to stage")
    mm_prep.add_argument("--seed", type=int, default=0)
    mm_prep.add_argument("--no-local-zoom", action="store_true", help="skip 2.5 s candidate zoom crops")
    mm_screen = mm_actions.add_parser("prepare-screen", help="prepare blinded dual-order AB/BA pairs from quality_screen.py")
    mm_screen.add_argument("--screen-run", required=True, help="quality_screen.py run directory")
    mm_screen.add_argument("--a", required=True, help="arm A name")
    mm_screen.add_argument("--b", required=True, help="arm B name")
    mm_screen.add_argument("--session")
    mm_screen.add_argument("--limit", type=int, default=24)
    mm_screen.add_argument("--seed", type=int, default=0)
    mm_q1 = mm_actions.add_parser("prepare-q1", help="build the 5-control Q1 bias and capability benchmark")
    mm_q1.add_argument("--session", default="q1-controls-v2")
    mm_q1.add_argument("--seed", type=int, default=20261122)
    mm_q2 = mm_actions.add_parser("prepare-q2", help="build the Q2 blind confirmation and human-control packet")
    mm_q2.add_argument("--session", default="q2-blind-cal-v2")
    mm_q2.add_argument("--allow-synthetic-confirm-batches", action="store_true",
                       help="explicitly opt into reading non-clone synthetic confirm-* WAVs")
    mm_q2.add_argument("--clean-per-language", type=int, default=15)
    mm_q2.add_argument("--seed", type=int, default=20261122)
    mm_wf = mm_actions.add_parser("workflow", help="emit a resumable Antigravity run_workflow script for a prepared session")
    mm_wf.add_argument("--session", required=True)
    mm_wf.add_argument("--concurrency", type=int, default=8)
    mm_wf.add_argument("--model", help="verify the configured target model (unverified identity)")
    mm_wf.add_argument("--output", help="override output workflow path (defaults to session/workflow.py)")
    mm_agg = mm_actions.add_parser("aggregate", help="reconcile worker verdicts and write private report.json")
    mm_agg.add_argument("--session", required=True)
    mm_agg.add_argument("--verdicts", required=True, help="path to vocello.qc.multimodal.verdicts/2 JSON")
    mm_agg.add_argument("--json", action="store_true")
    mm_qual = mm_actions.add_parser("qualify", help="compute privacy-safe aggregate Q1/Q2 evaluation metrics")
    mm_qual.add_argument("--q1", required=True, help="Q1 control session name")
    mm_qual.add_argument("--q2", help="optional Q2 blind calibration session name")
    mm_qual.add_argument("--model", help="verify the configured target model (unverified identity)")
    mm_qual.add_argument("--output", help="write aggregate-only eval JSON here")
    mm_qual.add_argument("--json", action="store_true")
    mm_rep = mm_actions.add_parser("report", help="inspect a completed multimodal session report")
    mm_rep.add_argument("--session", required=True)
    mm_rep.add_argument("--json", action="store_true")
    mm.set_defaults(handler=cmd_multimodal)
    return parser


def main(argv: list[str] | None = None, *, layout: Layout | None = None) -> int:
    args = build_parser().parse_args(argv)
    return args.handler(args, layout or Layout())


if __name__ == "__main__":
    sys.exit(main())
