"""Mac-only diagnostic, isolated from production model selection, score thresholds and human evaluation."""
from __future__ import annotations

from collections import Counter
from pathlib import Path

from qc import detectors, lanes, models, multimodal, review_coverage, store, voice_measure, voice_pairs, voice_plan, voice_render
from qc.speech_cache import Cache, check, identity, locked

LANE = "voice-matrix"


def _score(layout: store.Layout, folder: Path, stage: str, takes: dict, outcomes: dict,
           plan: dict, refs: dict, *, create: bool) -> dict:
    manifest = {"schema": store.TAKES_SCHEMA, "source": folder.name + "-" + stage, "takes": list(takes.values())}
    directory = folder / stage
    path, marker = directory / "takes.json", directory / "run.json"
    check(bool(takes) and not path.is_symlink() and not marker.is_symlink())
    if create:
        check(not path.exists() and not marker.exists())
        registry = {m["id"]: m for m in models.load_registry(layout)}
        ids = detectors.load_config(layout)["models"]
        roles = [*voice_measure.EVALUATORS, "g2p"]
        verified = models.verify_models(layout, [registry[ids[role]] for role in roles])
        check(bool(verified) and all(v["status"] == "ok" for v in verified))
        store.write_json_atomic(path, manifest)
        run = lanes.run(layout, str(path), LANE, roles=roles, echo=lambda _: None)
        store.write_json_atomic(marker, {"run": run.name})
    run_id = store.read_json(marker)["run"]
    check(Path(run_id).name == run_id and run_id.startswith(LANE + "-"))
    review_coverage._private_run(layout, run_id)
    run = layout.runs / run_id
    flags, _, rows, current, effective = lanes._load_run(layout, run_id, LANE)
    check(current and not str(effective.get("reason", "")).startswith("stale")
          and store.load_takes(path) == manifest == store.load_takes(run / "takes.json")
          and all(t["control"] is True for t in flags["takes"]))
    cache = Cache(layout, voice_measure.EVALUATORS)
    measurements = voice_measure.measure(cache, plan["draws"], outcomes, takes, rows, refs)
    return {"run": run_id, "runners": cache.runners, "inputs": identity(cache.digests),
            "errors": len(flags["errors"]), "runnerFailures": len(flags["assessment"]["runnerFailures"]),
            "plan": identity(plan), "stage": stage, "measurements": measurements,
            "sources": {k: store.sha256_file(run / k) for k in ("takes.json", "features.json", "flags.json")},
            "render": store.sha256_file(directory / "render.json")}


def analyze(layout: store.Layout, source: str, session: str, step: str, stage: str | None,
            *, short: bool = False, pitch_panel: bool = False, combined_design: bool = False,
            rotation: int | None = None) -> dict:
    check(not (short and stage == "voices"))
    check(sum((short, pitch_panel, combined_design, rotation is not None)) <= 1)
    check(not (pitch_panel or combined_design) or stage in (None, "voices"))
    check((step == "plan" and stage is None) or
          (step in ("collect", "score", "report") and stage in voice_plan.STAGES))
    with locked(layout, operation="voice-matrix" if step != "report" else "cache-only") as head:
        return _run_locked(layout, source, session, step, stage, head, short, pitch_panel=pitch_panel,
                           combined_design=combined_design, rotation=rotation)


def _run_locked(layout: store.Layout, source: str, session: str, step: str, stage: str | None,
                head: str, short: bool, replay: dict | None = None, *, pitch_panel: bool = False,
                combined_design: bool = False, repeat_plan: dict | None = None, rotation: int | None = None) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "plan.json"
    check(path.absolute() == path.resolve() and (replay is None or step == "report"))
    if repeat_plan is not None:
        check(short and not pitch_panel and not combined_design and rotation is None
              and stage in (None, "references", "reuse"))
        plan = repeat_plan
    else:
        plan = voice_plan.plan(layout, source, short=short, pitch_panel=pitch_panel, combined_design=combined_design,
                               rotation=rotation)
    draws = plan["draws"]
    if step == "plan":
        pins = voice_render.build(layout, head)[1]
        folder.mkdir(parents=True, mode=0o700, exist_ok=False)
        store.write_json_atomic(path, {"pins": pins, "plan": plan})
        return {"plan": identity(plan), "stages": dict(Counter(r["stage"] for r in draws)),
                "gating": False}
    saved = store.read_json(path)
    check(saved["plan"] == plan)
    refs, picks, scores, runs = {}, {}, {}, {}
    refusals = Counter()
    observations = {}
    for part in (("voices",) if pitch_panel or combined_design else voice_plan.STAGES):
        create = part == stage and step != "report"
        if part == "reuse":
            if repeat_plan is not None:
                from qc import clone_repeats
                picks = clone_repeats.selections(draws, scores)
            elif rotation is not None:
                from qc import voice_rotation
                picks = voice_rotation.selections(draws, scores)
            else:
                picks = voice_plan.selections(draws, scores)
        if create and step == "collect":
            voice_render.render(layout, folder, part, draws, head, saved["pins"], picks, refs)
        outcomes, takes = voice_render.retained(folder, part, draws, saved["pins"], picks, refs)
        if repeat_plan is not None:
            check(all(outcomes[k]["result"]["finalModelLanguage"] == t["language"] and
                      (part != "reuse" or outcomes[k]["result"]["modelIntegrityManifestDigest"] == plan["model"])
                      for k, t in takes.items()))
        if pitch_panel:
            from qc import register_panel
            observations = register_panel.bind(draws, outcomes)
        elif combined_design:
            from qc import combined_design as combined
            observations = combined.bind(draws, outcomes)
        refusals.update(r["evidence"]["reason"] for r in outcomes.values() if r["outcome"] == "refused")
        target = folder / part / "analysis.json"
        check(target.absolute() == target.resolve() and (not create or not target.exists()))
        record = _score(layout, folder, part, takes, outcomes, plan, refs if part == "reuse" else {}, create=create)
        if create:
            store.write_json_atomic(target, {"commit": head, "record": record})
        else:
            check(identity(record) == identity(store.read_json(target)["record"]))
        if replay is not None:
            replay[part] = {"takes": takes, "outcomes": outcomes, "record": record,
                            "draws": [r for r in draws if r["stage"] == part]}
        if part == "references":
            refs = takes
        check(not set(scores).intersection(record["measurements"]))
        scores.update(record["measurements"])
        runs[part] = {k: record[k] for k in ("run", "errors", "runnerFailures")}
        if part == stage:
            break
    summary = {"plan": identity(plan), "runs": runs, "refusals": dict(refusals)}
    if repeat_plan is not None:
        from qc import clone_repeats
        return {**summary, **clone_repeats.summarize(plan, scores)}
    if pitch_panel:
        from qc import register_panel
        return {**summary, "inputChecks": observations, **register_panel.summarize(draws, scores)}
    if combined_design:
        from qc import combined_design as combined
        return {**summary, "inputChecks": observations, **combined.summarize(draws, scores)}
    if rotation is not None:
        from qc import voice_rotation
        summary["rotation"] = voice_rotation.summary(draws, scores, rotation)
    return {**summary, "paired": voice_pairs.comparisons(draws, scores), **voice_measure.summarize(draws, scores)}
