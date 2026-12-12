"""Lane runs: score a takes manifest, gate on its flags, queue takes worth hearing.

`run` scores the takes with each detector model, one model at a time and from
the cache when it can. After every role (the G2P role reads the scripts), a
second G2P pass reads the ASR transcripts not yet in the G2P cache, for the
sound-level transcript features. Then it computes the features and detector
scores (the provisional rules read the newest `config/qc/norms-v<N>.json`), and
writes these files under `build/private/qc/runs/<run-id>/`:
- `takes.json`: the manifest;
- `features.json`: the features, with the model identities and the scoring
  identity (`qc.detectors.scoring_identity`: the detectors configuration, the
  feature and detector code and the newest norms file);
- `flags.json`: the flags, each with its level and its evidence
  `{feature, value, start, end}`.

The level comes from the evaluation of the newest thresholds file (calibrated
on human controls or fitted on labels), applied only when the thresholds were
made on the same model identities and scoring identity as the run. Otherwise,
and before an evaluation exists, every flag is report-only and `flags.json`
(and `gate`) state why. Under human-reference thresholds, a flag of a language
the controls gave no reference (the provisional rule) stays report-only.

A lane named in the `lanes` map of `config/qc/detectors.json` runs its own roles
by default, and its gate reads only the detectors those roles (or the WAV alone)
can score, a detector's `gateLanes` aside (the clone detectors gate only in
`clone-lane`); any other lane name runs every role. A take marked `control` (a
negative control, such as the language bench's pinned hint over a script in
another language, or the clone lane's other speakers) is scored and flagged,
but always at report-only: it never gates.

`gate` defaults to coverage-v2: 0 assessed pass, 3 warn, 1 fail, 2 execution
error, 4 missing/unqualified/stale coverage. `--legacy-exit` deliberately preserves
the historical 0/1/2/3 flag policy without claiming quality acceptance. Features
and flags retain per-dimension input coverage, qualification and decisions.
`run --cache-only` never invokes a runner; `report` reads retained evidence only.
`queue` writes the most suspicious unlabelled takes as a label batch, which
`label serve` opens.
"""

from __future__ import annotations

import secrets
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

from qc import assessment as assessment_lib
from qc import detectors as detector_lib
from qc import features as feature_lib
from qc import fit as fit_lib
from qc import label, models, runtime, store, forensics, acoustics, evidence
from qc import norms as norms_lib
from qc.store import Layout

FEATURES_SCHEMA = "vocello.qc.features/1"
FLAGS_SCHEMA = "vocello.qc.flags/2"
LEVEL_RANK = {"report-only": 0, "warn": 1, "fail": 2}
EXIT_PASS, EXIT_FAIL, EXIT_ERROR, EXIT_WARN, EXIT_NOT_ASSESSED = 0, 1, 2, 3, 4
PITCH_ROLES = ("pitchA", "pitchB")
EXCERPT_ROLES = ("phones", "phonesB")  # the phone recognizers the excerpt test runs on a pause alone
LANE_RE = detector_lib.LANE_NAME


def utc_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")


def _role_models(config: dict[str, Any], registry: list[dict[str, Any]]) -> dict[str, dict[str, Any] | None]:
    by_id = {model["id"]: model for model in registry}
    return {role: by_id.get(model_id) for role, model_id in config["models"].items()}


def _reference_takes(takes: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Clone references as pseudo-takes, so the pitch models also measure each reference's register."""

    seen: dict[str, dict[str, Any]] = {}
    for take in takes:
        reference = take.get("reference")
        if not reference:
            continue
        digest = take.get("referenceSHA256") or store.audio_sha256(reference)
        seen.setdefault(digest, {"token": f"ref{digest[:13]}", "audio": reference, "audioSHA256": digest,
                                 "language": take.get("language"), "text": None, "reference": None,
                                 "referenceSHA256": None})
    return list(seen.values())


def run(layout: Layout, takes_path: str, lane: str, *, roles: list[str] | None = None,
        echo: Callable[[str], None] = lambda line: print(line, file=sys.stderr, flush=True),
        runner: Callable[..., runtime.RunnerReport] = runtime.run_runner, cache_only: bool = False) -> Path:
    if not LANE_RE.fullmatch(lane):
        raise ValueError(f"invalid lane name: {lane!r}")
    config = detector_lib.load_config(layout)
    manifest = store.load_takes(takes_path)
    takes = [dict(take) for take in manifest["takes"]]
    for take in takes:
        for path_key, digest_key in (("audio", "audioSHA256"), ("reference", "referenceSHA256")):
            if not take.get(path_key):
                continue
            actual = store.audio_sha256(take[path_key])
            if take.get(digest_key) and take[digest_key] != actual:
                raise ValueError(f"take {take['token']}: {digest_key} no longer matches audio")
            take[digest_key] = actual
    references = _reference_takes(takes)
    role_models = _role_models(config, models.load_registry(layout))
    selected = roles or detector_lib.lane_roles(config, lane)
    model_report: dict[str, Any] = {}
    with runtime.run_lock(layout):
        for role in ([] if cache_only else selected):
            model = role_models.get(role)
            if model is None:
                model_report[role] = {"id": config["models"].get(role), "error": "not registered"}
                continue
            inputs = takes + (references if role in PITCH_ROLES else [])
            try:
                report = runner(model, inputs, layout=layout, echo=echo)
            except runtime.RunnerError as error:
                echo(f"qc run: {role}: {error}")
                model_report[role] = {"id": model["id"], "error": str(error)}
                continue
            model_report[role] = {"id": model["id"], "ran": report.ran, "cached": report.cached,
                                  "failed": len(report.failed), "peakRSSBytes": report.peak_rss_bytes,
                                  "seconds": report.seconds, "exitCode": report.exit_code,
                                  "timedOut": report.timed_out}

        # Read every role's cached results, run now or earlier.
        identities: dict[str, Any] = {}
        results_by_token: dict[str, dict[str, Any]] = {take["token"]: {} for take in takes}
        reference_results: dict[str, dict[str, Any]] = {ref["audioSHA256"]: {} for ref in references}
        for role, model in role_models.items():
            if model is None:
                identities[role] = {"id": config["models"][role], "runnerSHA256": None, "available": False}
                continue
            try:
                identity = runtime.runner_identity(layout, model)
            except runtime.RunnerError:
                identities[role] = {"id": model["id"], "runnerSHA256": None, "available": False}
                continue
            found = 0
            for take in takes:
                if model.get("languages", "any") != "any" and take.get("language") not in model["languages"]:
                    continue
                variant = store.take_variant(model, take)
                result = store.read_result(layout, model["id"], take["audioSHA256"], variant, identity)
                if result is not None:
                    results_by_token[take["token"]][role] = result
                    found += 1
            if role in PITCH_ROLES:
                for reference in references:
                    result = store.read_result(layout, model["id"], reference["audioSHA256"], None, identity)
                    if result is not None:
                        reference_results[reference["audioSHA256"]][role] = result
            identities[role] = {"id": model["id"], "runnerSHA256": identity, "available": found > 0,
                                "environmentSHA256": runtime.environment_identity(layout, model["runtime"]), "results": found}

        # A second G2P pass, after the ASR roles ran (or were read from the cache): the transcripts'
        # phones for asr.phonetic_error_*. The cache is keyed by text, so only new transcripts run.
        if not cache_only and role_models.get("g2p") is not None and {"g2p", "asrA", "asrB"} & set(selected):
            transcripts = feature_lib.transcript_g2p_takes(takes, results_by_token, layout, dict(config["models"]))
            if transcripts:
                try:
                    runner(role_models["g2p"], transcripts, layout=layout, echo=echo)
                except runtime.RunnerError as error:
                    echo(f"qc run: transcript G2P: {error}")
            model_report["g2pTranscripts"] = {"texts": len(transcripts)}

        params = config.get("params", {})
        context = feature_lib.build_context(reference_results, params)
        context["referenceResults"] = reference_results
        context["referenceAcoustics"] = {}
        for reference in references:
            try:
                audio = feature_lib.read_wav(reference["audio"])
            except (OSError, ValueError):
                continue
            context["referenceAcoustics"][reference["audioSHA256"]] = acoustics.analyze(*audio)
        rows = []
        for take in takes:
            local = {}
            values = feature_lib.extract(take, results_by_token[take["token"]], context, params=params,
                                         layout=layout, model_ids=dict(config["models"]), diagnostics=local)
            diagnostic = None
            if take.get("language") == "french":
                expected, _ = feature_lib.expected_phones(take, results_by_token[take["token"]], layout,
                                                          dict(config["models"]))
                diagnostic = forensics.french(expected, {role: feature_lib.outputs(results_by_token[take["token"]], role)
                                                        for role in ("phones", "phonesB")})
                diagnostic.update({key: value for key, value in local.items() if key != "perceptualEvidence"})
            rows.append({"token": take["token"], "takeID": take.get("takeID"), "language": take.get("language"),
                         "mode": take.get("mode"), "hasReference": bool(take.get("referenceSHA256")),
                         "features": values, "phoneticEvidence": diagnostic,
                         "perceptualEvidence": local.get("perceptualEvidence")})
        model_report["excerptTest"] = excerpt_test(
            layout, takes, rows, {role: role_models.get(role) for role in EXCERPT_ROLES},
            {role: identities.get(role, {}) for role in EXCERPT_ROLES}, params,
            run_now=set() if cache_only else {role for role in EXCERPT_ROLES if role in selected}, runner=runner, echo=echo)

    run_id = f"{lane}-{utc_stamp()}-{secrets.token_hex(2)}"
    directory = layout.runs / run_id
    directory.mkdir(parents=True, exist_ok=False)
    scoring = detector_lib.scoring_identity(layout)
    store.write_json_atomic(directory / "takes.json", dict(manifest, takes=takes), indent=None)
    store.write_json_atomic(directory / "features.json", {
        "schema": FEATURES_SCHEMA, "run": run_id, "lane": lane, "source": manifest.get("source"),
        "cacheOnly": cache_only,
        "detectorsVersion": config["version"], "detectorsSHA256": detector_lib.config_digest(layout),
        "scoringSHA256": scoring["sha256"],
        "scoring": {"files": scoring["files"], "norms": scoring["norms"]}, "models": identities, "takes": rows,
    }, indent=None)
    controls = {take["token"] for take in takes if take.get("control")}
    flags = score_run(layout, config, rows, identities, lane=lane, controls=controls, scoring=scoring)
    flags.update(run=run_id, lane=lane, models=model_report)
    flags["assessment"] = assessment_lib.summarize(flags["takes"], flags["errors"], model_report)
    store.write_json_atomic(directory / "flags.json", flags, indent=None)
    store.write_json_atomic(directory / "events.json",
        evidence.events_document(run_id, scoring["sha256"], identities, takes, rows), indent=None)
    counts = flags["summary"]
    echo(f"qc run: {run_id}: {len(takes)} takes; flagged fail={counts['fail']} warn={counts['warn']} "
         f"report-only={counts['report-only']}; errors={len(flags['errors'])}")
    return directory


def excerpt_test(layout: Layout, takes: list[dict[str, Any]], rows: list[dict[str, Any]],
                 models: dict[str, dict[str, Any] | None], identities: dict[str, dict[str, Any]],
                 params: dict[str, Any], *, run_now: set[str], runner: Callable[..., runtime.RunnerReport],
                 echo: Callable[[str], None]) -> dict[str, Any]:
    """Run the phone recognizers on each take's longest pause alone.

    The pause, from `excerptMinGapSeconds` (0.4 s) up, is cut `excerptEdgeSeconds` (40 ms) inside its
    edges into `build/cache/qc/work/excerpts/<audioSHA256>-<startMs>-<endMs>.wav`. With no speech
    around it to lean on, what a recognizer hears there is in the pause: `pause.excerpt_phones` is
    the most phones either recognizer hears at `excerptPhoneMinProb` or more, breath-like phones
    (`excerptIgnorePhones`) aside. Zero says the pause holds no speech sound; muting a pause inside
    its sentence proved nothing, since recognizers fill in phones over zeros. The excerpts' results
    are cached by the excerpt's own digest.
    """

    minimum = params.get("excerptMinGapSeconds", 0.4)
    edge = params.get("excerptEdgeSeconds", 0.04)
    floor = params.get("excerptPhoneMinProb", 0.5)
    ignore = set(params.get("excerptIgnorePhones", ["h", "ɦ"]))
    candidates = []
    for take, row in zip(takes, rows):
        gap = row["features"].get("pause.longest_gap_seconds") or {}
        if gap.get("value") is None or gap["value"] < minimum or gap.get("start") is None or gap.get("end") is None:
            continue
        start, end = gap["start"] + edge, gap["end"] - edge
        path = layout.work / "excerpts" / f"{take['audioSHA256']}-{int(start * 1000)}-{int(end * 1000)}.wav"
        if not path.is_file():
            feature_lib.excerpt_wav(take["audio"], path, start, end)
        digest = store.audio_sha256(path)
        candidates.append((row, gap, {
            "token": f"gap{digest[:13]}", "audio": str(path), "audioSHA256": digest,
            "language": take.get("language"), "text": None, "reference": None, "referenceSHA256": None}))
    report: dict[str, Any] = {"candidates": len(candidates), "tested": 0, "empty": 0}
    usable = {role: model for role, model in models.items()
              if model is not None and identities.get(role, {}).get("runnerSHA256")}
    if not candidates or not usable:
        return report
    for role, model in usable.items():
        if role not in run_now:
            continue
        try:
            runner(model, [candidate[2] for candidate in candidates], layout=layout, echo=echo)
        except runtime.RunnerError as error:
            echo(f"qc run: excerpt test ({role}): {error}")
    for row, gap, excerpt in candidates:
        heard = []
        for role, model in usable.items():
            result = store.read_result(layout, model["id"], excerpt["audioSHA256"], None,
                                       identities[role]["runnerSHA256"])
            if not result or "outputs" not in result:
                continue
            phones = [item for item in result["outputs"].get("phones") or []
                      if (item.get("prob") is None or item["prob"] >= floor) and item.get("phone") not in ignore]
            heard.append(len(phones))
        if not heard:
            continue
        count = max(heard)
        row["features"]["pause.excerpt_phones"] = feature_lib.feature(float(count), gap["start"], gap["end"])
        report["tested"] += 1
        report["empty"] += int(count == 0)
    return report


def score_run(layout: Layout, config: dict[str, Any], rows: list[dict[str, Any]],
              identities: dict[str, Any], *, lane: str | None = None,
              controls: set[str] | frozenset[str] = frozenset(),
              scoring: dict[str, Any] | None = None) -> dict[str, Any]:
    """Flags for a run's feature rows, with the newest applicable thresholds and levels.

    The thresholds apply only when they were fitted on the run's model identities and its scoring
    identity (`scoring`, by default the current one); `thresholdsReason` says why they did not, or
    why no level came from an evaluation. A detector outside the lane's gated set, and every flag
    of a control take, stays report-only."""

    thresholds_path = fit_lib.latest_thresholds(layout)
    thresholds = store.read_json(thresholds_path) if thresholds_path else None
    scoring = scoring or detector_lib.scoring_identity(layout)
    reason = "no thresholds fitted"
    if thresholds_path is not None and thresholds is not None:
        mismatch = _thresholds_mismatch(thresholds, identities, scoring["sha256"])
        reason = None if mismatch is None else f"{thresholds_path.name} {mismatch}"
    active_thresholds = (
        thresholds if thresholds_path is not None and thresholds is not None and reason is None else None
    )
    applicable = active_thresholds is not None
    levels = fit_lib.levels_for(layout, thresholds_path) if applicable and thresholds_path is not None else {}
    if applicable and thresholds_path is not None and not levels:
        reason = f"{thresholds_path.name} has no evaluation"
    names = detector_lib.feature_names(config)
    run_norm = detector_lib.normalization(rows, names)
    # A human-reference file has no z-score statistics: its fallbacks rank on the run's own.
    norm = active_thresholds.get("normalization", run_norm) if active_thresholds is not None else run_norm
    gated = detector_lib.gated_detectors(config, lane)
    pool_norms = norms_lib.load(layout)  # the provisional rules' per-language percentiles
    out_takes, errors = [], []
    summary = {level: 0 for level in LEVEL_RANK}
    for row in rows:
        control = row["token"] in controls
        flags, scores, raw, assessments = [], {}, {}, {}
        for detector in config["detectors"]:
            fitted = active_thresholds["detectors"].get(detector["id"]) if active_thresholds is not None else None
            if fitted and fitted.get("reportOnly"):
                fitted = None
            outcome = detector_lib.score(detector, row["features"], row["language"], fitted, norm, norms=pool_norms)
            raw[detector["id"]] = detector_lib.uncalibrated(detector, row["features"], row["language"], run_norm)
            scores[detector["id"]] = outcome["score"]
            level = levels.get(detector["id"], {}).get(row["language"], "report-only")
            if control or detector["id"] not in gated:
                level = "report-only"
            relevant = detector["id"] in gated
            qualified = bool(fitted and outcome.get("cut") is not None and level != "report-only"
                             and outcome.get("scope") not in (None, "provisional", "uncalibrated"))
            assessment = assessment_lib.dimension(detector, row["features"], outcome,
                                                  qualified=qualified, relevant=relevant, control=control)
            assessments[detector["id"]] = assessment
            if outcome["score"] is None:
                if level != "report-only":
                    errors.append({"token": row["token"], "detector": detector["id"], "reason": "missing-inputs"})
                continue
            if outcome["cut"] is not None and outcome["score"] >= outcome["cut"]:
                if not qualified:
                    level = "report-only"  # provisional or unevaluated evidence cannot qualify
                flag = {"detector": detector["id"], "class": detector["class"], "level": level,
                        "score": round(outcome["score"], 6), "cut": outcome["cut"], "scope": outcome["scope"],
                        "evidence": outcome.get("evidence") or detector_lib.evidence(detector, row["features"])}
                if outcome.get("rule"):
                    flag["rule"] = outcome["rule"]
                flags.append(flag)
                if level != "report-only":
                    # A qualified hit still matters if some inputs are missing.
                    # summarize keeps partial coverage separate from detection.
                    assessment["decision"] = level
        if flags:
            summary[max((flag["level"] for flag in flags), key=LEVEL_RANK.__getitem__)] += 1
        entry = {"token": row["token"], "takeID": row.get("takeID"), "language": row["language"],
                 "flags": flags, "scores": scores, "rawScores": raw, "assessment": assessments}
        if control:
            entry["control"] = True
        out_takes.append(entry)
    return {
        "schema": FLAGS_SCHEMA, "createdAt": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "thresholds": thresholds_path.name if thresholds_path else None, "thresholdsApplied": applicable,
        "thresholdsMethod": active_thresholds.get("method", "logistic") if active_thresholds is not None else None,
        "thresholdsReason": reason, "scoringSHA256": scoring["sha256"], "norms": (pool_norms or {}).get("file"),
        "levelsFromEval": bool(levels), "takes": out_takes, "errors": errors, "summary": summary,
        "assessment": assessment_lib.summarize(out_takes, errors),
        "modelIdentities": identities,
    }


def _thresholds_mismatch(thresholds: dict[str, Any], identities: dict[str, Any], scoring_sha: str) -> str | None:
    """Why a thresholds file (fitted on labels or calibrated on human controls) does not apply to a
    run, or None when it does: it was made with other scoring code, configuration or norms, or on
    another identity of a model the run has results of."""

    if thresholds.get("scoringSHA256") != scoring_sha:
        return f"was fitted with other {fit_lib.SCORING_CHANGED}"
    for role, expected in thresholds.get("models", {}).items():
        current = identities.get(role) or {}
        if current.get("runnerSHA256") and current["runnerSHA256"] != expected.get("runnerSHA256"):
            return f"was fitted on another {role} model identity"
    return None


def lane_runs(layout: Layout, lane: str | None = None) -> list[Path]:
    runs = [path for path in layout.runs.glob("*") if (path / "flags.json").is_file()]
    if lane:
        runs = [path for path in runs if store.read_json(path / "flags.json").get("lane") == lane]
    return sorted(runs, key=lambda path: path.stat().st_mtime)


def _indexed_takes(document: dict) -> dict[str, dict]:
    rows = document.get("takes")
    # A screen may have no takes eligible for QC. Matching empty lists
    # remain readable, with no required dimensions and no assessed pass.
    if not isinstance(rows, list):
        raise ValueError("missing take rows")
    indexed = {}
    for row in rows:
        token = row.get("token")
        if not isinstance(token, str) or not token.strip() or token in indexed:
            raise ValueError("invalid or duplicate take token")
        indexed[token] = row
    return indexed


def _validate_current(layout: Layout, flags: dict, rows: dict[str, dict]) -> None:
    config = detector_lib.load_config(layout)
    detectors = {item["id"]: item for item in config["detectors"]}
    gated = detector_lib.gated_detectors(config, flags["lane"])
    summary = dict.fromkeys(LEVEL_RANK, 0)
    for take in flags["takes"]:
        assessment_lib.validate_take(take, rows[take["token"]], detectors, gated)
        levels = [flag["level"] for flag in take["flags"]]
        if levels:
            summary[max(levels, key=LEVEL_RANK.__getitem__)] += 1
    recorded = flags["assessment"]
    computed = assessment_lib.summarize(flags["takes"], flags["errors"], flags.get("models"))
    if (store.canonical_json(flags.get("summary")) != store.canonical_json(summary)
            or store.canonical_json(recorded) != store.canonical_json(computed)):
        raise ValueError("inconsistent assessment or flag summary")


def _load_run(layout: Layout, run_id: str, lane: str | None = None, *, legacy_exit: bool = False
              ) -> tuple[dict, dict, dict[str, dict], bool, dict]:
    """Read one matching set of retained documents. Never infer missing coverage from a different run."""
    if not run_id or run_id in (".", "..") or Path(run_id).name != run_id:
        raise ValueError("run must be an existing run id")
    directory = layout.runs / run_id
    flags = store.read_json(directory / "flags.json")
    features = store.read_json(directory / "features.json")
    manifest = store.read_json(directory / "takes.json")
    if manifest.get("schema") != store.TAKES_SCHEMA:
        raise ValueError("unsupported manifest schema")
    legacy = flags.get("schema") == "vocello.qc.flags/1"
    if (not legacy and flags.get("schema") != FLAGS_SCHEMA) or features.get("schema") != FEATURES_SCHEMA:
        raise ValueError("unsupported evidence schema")
    if (flags.get("run") != run_id or features.get("run") != run_id
            or not LANE_RE.fullmatch(flags.get("lane", "")) or features.get("lane") != flags["lane"]
            or (lane is not None and flags["lane"] != lane)):
        raise ValueError("run or lane mismatch")
    if not isinstance(flags.get("errors"), list) or not isinstance(flags.get("models", {}), dict):
        raise ValueError("invalid runner status")
    rows = _indexed_takes(features)
    sources = _indexed_takes(manifest)
    scored = _indexed_takes(flags)
    if rows.keys() != sources.keys() or rows.keys() != scored.keys():
        raise ValueError("take sets differ")
    for token, take in scored.items():
        row, source = rows[token], sources[token]
        if (not isinstance(row.get("features"), dict) or not isinstance(take.get("flags"), list)
                or not isinstance(source.get("control", False), bool)
                or take.get("control", False) is not source.get("control", False)
                or ("control" in row and row["control"] is not source.get("control", False))
                or any(not (row.get(key) == take.get(key) == source.get(key)) for key in ("language", "takeID"))
                or any(flag.get("level") not in LEVEL_RANK for flag in take["flags"])):
            raise ValueError("take metadata or flag mismatch")
    scoring = detector_lib.scoring_identity(layout)
    current = (not legacy and features.get("scoringSHA256") == flags.get("scoringSHA256") == scoring["sha256"])
    if not legacy:
        if (not isinstance(flags.get("modelIdentities"), dict)
                or flags["modelIdentities"] != features.get("models")):
            raise ValueError("model identities differ")
        if current and (features.get("scoring") != {"files": scoring["files"], "norms": scoring["norms"]}
                        or features.get("detectorsSHA256") != scoring["files"]["config/qc/detectors.json"]):
            raise ValueError("feature scoring receipts differ")
        if current and not legacy_exit:
            _validate_current(layout, flags, rows)
    effective = effective_assessment(layout, flags, scoring_sha=scoring["sha256"])
    if not current and not legacy and effective.get("reason") != "stale-scoring-identity":
        effective.update(coverage="not-assessed", decision="not-assessed", reason="stale-or-inconsistent-scoring-identity")
    return flags, features, rows, current, effective


def gate(layout: Layout, lane: str, run_id: str | None = None, *, legacy_exit: bool = False,
         json_output: bool = False) -> int:
    try:
        if run_id is None:
            runs = lane_runs(layout, lane)
            if not runs:
                raise ValueError("no run")
            run_id = runs[-1].name
        flags, _, _, _, assessment = _load_run(layout, run_id, lane, legacy_exit=legacy_exit)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, OverflowError):
        # Malformed retained data may carry private paths or free-form take text.
        if json_output:
            import json
            print(json.dumps({"schema": "vocello.qc.gate/2", "exitCode": EXIT_ERROR, "errors": 1,
                              "exitPolicy": "legacy-v1" if legacy_exit else "coverage-v2",
                              "assessment": {"execution": "error", "coverage": "not-assessed",
                                             "decision": "not-assessed", "reason": "invalid-evidence"}}))
        else:
            print("qc gate: ERROR reading retained evidence", file=sys.stderr)
        return EXIT_ERROR
    worst = "pass"
    for take in flags["takes"]:
        for flag in take["flags"]:
            if flag["level"] == "fail":
                worst = "fail"
            elif flag["level"] == "warn" and worst == "pass":
                worst = "warn"
    errors = flags.get("errors") or []
    legacy_code = EXIT_ERROR if errors else {"fail": EXIT_FAIL, "warn": EXIT_WARN}.get(worst, EXIT_PASS)
    code = legacy_code
    if not legacy_exit:
        if errors or assessment.get("execution") == "error":
            code = EXIT_ERROR
        elif (str(assessment.get("reason", "")).startswith("stale")
              or assessment.get("reason") == "legacy-report"):
            code = EXIT_NOT_ASSESSED
        elif worst == "fail":
            code = EXIT_FAIL
        elif assessment.get("coverage") != "complete":
            code = EXIT_NOT_ASSESSED
        elif worst == "warn":
            code = EXIT_WARN
        else:
            code = EXIT_PASS
    result = {"schema": "vocello.qc.gate/2", "run": flags["run"], "lane": lane,
              "exitCode": code, "exitPolicy": "legacy-v1" if legacy_exit else "coverage-v2",
              "detectedDefects": worst, "assessment": assessment,
              "thresholdsReason": flags.get("thresholdsReason"), "errors": len(errors)}
    if json_output:
        import json
        print(json.dumps(result, sort_keys=True))
    else:
        decision = ("ERROR" if code == EXIT_ERROR else "NOT_ASSESSED" if code == EXIT_NOT_ASSESSED else "FAIL" if worst == "fail" else
                    "NOT_ASSESSED" if assessment.get("coverage") != "complete" else assessment.get("decision"))
        print(f"qc gate {lane}: run {flags['run']}: {decision}; execution={assessment['execution']}; "
              f"coverage={assessment['coverage']}; detected={worst}; errors={len(errors)}; "
              f"exit-policy={result['exitPolicy']} (report-only: {flags.get('thresholdsReason') or 'see qualification'})")
    return code


def queue(layout: Layout, top: int, *, run_id: str | None = None, name: str | None = None) -> Path:
    """The `top` unlabelled takes most worth hearing, as a label batch (`kind: queue`)."""

    from qc.controls import CONTROLS_LANE

    runs = [layout.runs / run_id] if run_id else [
        path for path in lane_runs(layout) if store.read_json(path / "flags.json").get("lane") != CONTROLS_LANE][-1:]
    if not runs:
        raise FileNotFoundError("no run to queue from (run qc.py run first)")
    directory = runs[0]
    flags = store.read_json(directory / "flags.json")
    takes = {take["token"]: take for take in store.read_json(directory / "takes.json")["takes"]}
    labelled = set()
    for existing in label.batch_names(layout):
        batch = label.load_batch(layout, existing)
        labels = label.latest_labels(layout, existing)
        labelled.update(item["takeToken"] for item in batch["items"] if item["token"] in labels)

    def rank(entry: dict[str, Any]) -> tuple:
        # Advisory flags (loudness) never rank a take for listening.
        flags = [flag for flag in entry["flags"] if flag.get("class")]
        level = max((LEVEL_RANK[flag["level"]] for flag in flags), default=-1)
        raw = max((value for value in entry["rawScores"].values() if value is not None), default=float("-inf"))
        return (level, len(flags), raw)

    candidates = [entry for entry in flags["takes"] if entry["token"] not in labelled and entry["token"] in takes]
    chosen = sorted(candidates, key=rank, reverse=True)[:top]
    name = name or f"queue-{directory.name}"
    items = []
    for position, entry in enumerate(chosen):
        take = takes[entry["token"]]
        top_detectors = sorted(((value, detector) for detector, value in entry["rawScores"].items() if value is not None),
                               reverse=True)[:3]
        items.append({
            "token": label.label_token(name, 0, take["token"], 0), "takeToken": take["token"], "repeatOf": None,
            "split": label.split_for_family(str(take.get("family") or take.get("takeID"))),
            "inclusionProbability": None, "stratum": label.stratum(take), "enriched": True,
            "reasons": [flag["detector"] for flag in entry["flags"]] or [detector for _, detector in top_detectors],
            "order": position,
        })
    batch = {"schema": label.BATCH_SCHEMA, "batch": name, "kind": "queue", "createdAt": label.utc_now(),
             "params": {"run": directory.name, "top": top}, "items": items,
             "takes": {item["takeToken"]: takes[item["takeToken"]] for item in items}}
    label.write_batch(layout, batch, overwrite=True)
    store.write_json_atomic(layout.queues / f"{name}.json",
                            {"batch": name, "run": directory.name, "tokens": [item["takeToken"] for item in items]})
    return label.batch_path(layout, name)


def parse_roles(value: str | None, config: dict[str, Any]) -> list[str] | None:
    """`--models` accepts roles (asrA, pitchB, ...) or model ids."""

    if not value:
        return None
    by_id = {model_id: role for role, model_id in config["models"].items()}
    roles = []
    for item in (part.strip() for part in value.split(",") if part.strip()):
        if item in config["models"]:
            roles.append(item)
        elif item in by_id:
            roles.append(by_id[item])
        else:
            raise ValueError(f"unknown model or role: {item}")
    return roles



def effective_assessment(layout: Layout, flags: dict[str, Any], *,
                         scoring_sha: str | None = None) -> dict[str, Any]:
    recorded = flags.get("assessment") or {}
    if flags.get("schema") != FLAGS_SCHEMA or recorded.get("schema") != assessment_lib.SCHEMA:
        return {"execution": "unknown", "coverage": "not-assessed", "decision": "not-assessed",
                "reason": "legacy-report"}
    current = assessment_lib.summarize(flags["takes"], flags.get("errors") or [], flags.get("models"))
    if flags.get("scoringSHA256") != (scoring_sha or detector_lib.scoring_identity(layout)["sha256"]):
        current.update(coverage="not-assessed", decision="not-assessed", reason="stale-scoring-identity")
    else:
        required = {name for take in flags["takes"] for name, value in take.get("assessment", {}).items()
                    if value.get("required") and value.get("decision") in ("pass", "warn", "fail")}
        if not required:
            return current
        config = detector_lib.load_config(layout)
        roles = set().union(*(detector_lib.detector_roles(detector) for detector in config["detectors"]
                              if detector["id"] in required))
        if not roles:
            return current
        registry = {model["id"]: model for model in models.load_registry(layout)}
        stale = []
        for role in sorted(roles):
            expected = (flags.get("modelIdentities") or {}).get(role) or {}
            model = registry.get(config["models"].get(role))
            try:
                identity = runtime.runner_identity(layout, model) if model else None
            except (runtime.RunnerError, OSError):
                identity = None
            if not identity or expected.get("id") != (model or {}).get("id") or expected.get("runnerSHA256") != identity:
                stale.append(role)
        if stale:
            current.update(coverage="not-assessed", decision="not-assessed", reason="stale-or-missing-runner-identity",
                           unavailableRoles=stale)
    return current

def report(layout: Layout, run_id: str) -> dict[str, Any]:
    """Read existing evidence only. No models, downloads, waveform mutation or re-scoring."""
    flags, features, rows, current, effective = _load_run(layout, run_id)
    stale = not current or str(effective.get("reason", "")).startswith("stale")
    takes = []
    for take in flags["takes"]:
        entry = dict(take, phoneticEvidence=rows.get(take["token"], {}).get("phoneticEvidence"),
                     perceptualEvidence=rows.get(take["token"], {}).get("perceptualEvidence"),
                     diagnostics={name: value for name, value in rows.get(take["token"], {}).get("features", {}).items()
                                  if name.startswith(("pitch.", "speaker.", "pause.", "end."))})
        if stale:
            entry["recordedAssessment"] = entry.get("assessment")
            entry["assessment"] = {name: dict(value, decision="not-assessed", qualification="stale",
                                              reasons=value.get("reasons", []) + [effective.get("reason", "stale-identity")])
                                   for name, value in (entry.get("assessment") or {}).items()}
        takes.append(entry)
    return {"schema": "vocello.qc.report/1", "run": run_id, "lane": flags["lane"],
            "assessment": effective, "recordedAssessment": flags.get("assessment"),
            "currentScoringIdentity": current, "models": features.get("models"),
            "runnerExecution": flags.get("models"), "takes": takes}
