"""Read-only coverage triage on retained reports. Never fit a cut or change a gate."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path
import unicodedata

from qc import calibrate, detectors, fit, lanes, review_queue, runtime, store
from qc.review_contract import MultimodalError


def _route(name: str, item: dict, features: dict, minimum: float) -> str:
    """Keep detections and unexpected evidence gaps ahead of any speed optimization."""
    if item["decision"] in ("warn", "fail"):
        return "preserveDetection"
    if name == "pause.anomalous":
        scope = review_queue.pause_scope(features, minimum=minimum)
        missing = item["missingFeatures"]
        if (scope == "below-excerpt-minimum" and missing == ["pause.excerpt_phones"]
                and (features.get("pause.excerpt_phones") or {}).get("value") is None):
            return "shortGap"
        if (scope == "no-gap" and missing == ["pause.excerpt_phones", "pause.nonspeech_level_db"]
                and all((features.get(key) or {}).get("value") is None for key in missing)):
            return "noGap"
    return "inspectInputs"


def _drivers(detector: dict, reference: dict, rows: list) -> dict:
    """Count each flagged check recording once, using the detector's own tie order."""
    features: Counter = Counter()
    speakers: Counter = Counter()
    hits = []
    for row in rows:
        best = detectors.human_reference_best(detector, row["features"], reference)
        if best is None:
            continue
        hits.append(best[0] >= reference["cut"])
        if hits[-1]:
            speakers[row["family"]] += 1
            features[best[1]] += 1
    measured = fit.weighted_rate(hits, [1.0] * len(hits))
    stored = reference[calibrate.CHECK]
    if (not hits or any(stored.get(k) != value for k, value in measured.items())
            or stored["speakers"] != len({r["family"] for r in rows if any(
                calibrate._value(r["features"], name) is not None for name in reference["measured"])})):
        raise MultimodalError("control check no longer reproduces")
    return {"check": measured, "flagged": sum(hits), "flaggedSpeakers": len(speakers),
            "largestSpeakerCount": max(speakers.values(), default=0), "leadingFeatures": features}


def _explain(layout: store.Layout, fitted: dict, config: dict, cells: dict) -> dict:
    controls = fitted["controls"]
    ids = controls["runs"]
    for name in ids:
        _private_run(layout, name)
    rows, models, scoring = calibrate.load_controls(layout, ids)
    if (scoring != fitted["scoringSHA256"] or models != fitted["models"]
            or any(row["language"] not in store.LANGUAGES for row in rows)
            or calibrate._controls_summary(rows, ids, scoring) != controls):
        raise MultimodalError("calibration inputs changed")
    checks = defaultdict(list)
    for row in rows:
        if row["half"] == calibrate.CHECK:
            checks[row["language"]].append(row)
    rules = {item["id"]: item for item in config["detectors"]}
    for name, cell in cells.items():
        if cell["reason"] not in ("falseAlarmRate", "upperBoundOnly"):
            continue
        language, detector = name.split("/")
        ref = fitted["detectors"][detector]["languages"][language]
        cell["controls"] = _drivers(rules[detector], ref, checks[language])
    minimum = config["params"]["excerptMinGapSeconds"]
    return {"takes": len(rows), "digest": controls["digest"],
            "checkPauseScope": {lang: Counter(review_queue.pause_scope(r["features"], minimum=minimum) for r in group)
                                for lang, group in checks.items()}}


def _private_run(layout: store.Layout, name: str) -> None:
    directory = layout.runs / name
    if (not name or name in (".", "..") or Path(name).name != name or directory.is_symlink()
            or not directory.resolve().is_relative_to(layout.private.resolve())
            or any((directory / f).is_symlink() for f in ("takes.json", "features.json", "flags.json"))):
        raise MultimodalError("invalid private run")


def _phrasing(text: str) -> str:
    """Conservative source-only strata. Never infer intent from the rendered pauses."""
    if not isinstance(text, str):
        raise MultimodalError("missing source for pause review")
    words = [i for i, char in enumerate(text) if char.isalnum()]
    if not words:
        return "unknown"
    interior = text[words[0]:words[-1] + 1]
    if any(char in ".!?…。！？।॥؟\r\n\u2028\u2029" for char in interior):
        return "sentenceCandidate"
    if any(char in ",;:—、，；：،؛" for char in interior):
        return "phraseCandidate"
    if any(unicodedata.category(char)[0] in "PS" for char in interior):
        return "ambiguous"
    return "unmarked"


def _pause_plan(layout: store.Layout, name: str, flags: dict, rows: dict, minimum: float) -> dict:
    """Report-only cross-tab. Rebind text and PCM to the frozen screen before grouping."""
    manifest = store.load_takes(layout.runs / name / "takes.json")
    inputs = lanes._indexed_takes(manifest)
    if inputs.keys() != rows.keys():
        raise MultimodalError("pause review input set changed")
    context, binding = review_queue._screen_context(layout, manifest["takes"])
    if context.keys() != rows.keys() or not binding:
        raise MultimodalError("pause review needs a verified screen arm")
    strata: dict[str, Counter] = {}
    for take in flags["takes"]:
        token = take["token"]
        source = inputs[token]
        if source["takeID"] != take["takeID"] or source["language"] != take["language"]:
            raise MultimodalError("pause review identity mismatch")
        item = take["assessment"].get("pause.anomalous")
        if not item or not item["required"]:
            continue
        group = _phrasing(source["text"])
        counts = strata.setdefault(group, Counter())
        counts["required"] += 1
        if item["inputStatus"] == "complete":
            counts["completeInputs"] += 1
            continue
        route = _route("pause.anomalous", item, rows[token]["features"], minimum)
        counts[route] += 1
        if item["qualification"] != "qualified":
            counts["alsoUnqualified"] += 1
    return {"planSHA256": binding["planSHA256"], "strata": strata}


def summarize(layout: store.Layout, runs: list[str], *, explain: bool, pause_plan: bool = False) -> dict:
    if not explain and not pause_plan:
        return _summarize(layout, runs, explain=False, pause_plan=False)
    import quality_screen as screen

    try:
        with screen.screen_host("cache-only"), runtime.run_lock(layout):
            return _summarize(layout, runs, explain=explain, pause_plan=pause_plan)
    except (screen.ScreenError, runtime.LockBusy) as error:
        raise MultimodalError("coverage replay host unavailable") from error


def _summarize(layout: store.Layout, runs: list[str], *, explain: bool, pause_plan: bool) -> dict:
    if not runs or len(set(runs)) != len(runs):
        raise MultimodalError("supply distinct retained runs")
    config = detectors.load_config(layout)
    path = fit.latest_thresholds(layout)
    if not path:
        raise MultimodalError("missing calibration")
    fitted = store.read_json(path)
    sha = store.sha256_file(path)
    rules = {item["id"] for item in config["detectors"]}
    totals: Counter = Counter()
    causes: Counter = Counter()
    pause: Counter = Counter()
    routes: Counter = Counter()
    reasons: Counter = Counter()
    cells: dict = {}
    sources = []
    plans = []
    evaluation = None
    for name in runs:
        _private_run(layout, name)
        flags, _, rows, current, assessment = lanes._load_run(layout, name, "quality-screen")
        if (not current or assessment["execution"] != "complete"
                or str(assessment.get("reason", "")).startswith("stale")
                or any(row["language"] not in store.LANGUAGES or set(row["assessment"]) - rules
                       for row in flags["takes"])):
            raise MultimodalError("need current completed quality screens")
        context = review_queue.calibration_context(layout, flags)
        if (context["status"] != "current-reference" or context["thresholdsSHA256"] != sha
                or (evaluation is not None and context["evaluationSHA256"] != evaluation)):
            raise MultimodalError("calibration or evaluation unavailable or changed")
        evaluation = context["evaluationSHA256"]
        if pause_plan:
            plans.append(_pause_plan(layout, name, flags, rows, config["params"]["excerptMinGapSeconds"]))
        data = review_queue.coverage({r["token"]: r for r in flags["takes"]}, rows,
                                     config["params"]["excerptMinGapSeconds"])
        totals.update(data["requiredDecisions"])
        causes.update(data["incompleteCauses"])
        pause.update(data["partialPauseEvidence"])
        for take in flags["takes"]:
            for detector, item in take["assessment"].items():
                if item["required"] and item["inputStatus"] != "complete":
                    route = _route(detector, item, rows[take["token"]]["features"],
                                   config["params"]["excerptMinGapSeconds"])
                    routes[route] += 1
        reasons.update(context["counts"])
        sources.append({"takes": len(rows), "coverage": assessment["coverage"], "decision": assessment["decision"],
                        "flagsSHA256": store.sha256_file(layout.runs / name / "flags.json")})
        for key, group in context["byLanguageAndDetector"].items():
            cell = cells.setdefault(key, {"required": 0, "inputsIncomplete": 0, "reason": group["reason"]})
            if cell["reason"] != group["reason"]:
                raise MultimodalError("inconsistent calibration reason")
            for count in ("required", "inputsIncomplete"):
                cell[count] += group[count]
    if (sum(routes.values()) != totals["missing"] or sum(causes.values()) != totals["strictIncomplete"]
            or sum(reasons.values()) != totals["unqualified"]
            or sum(g["inputsIncomplete"] for g in cells.values()) != totals["both"]):
        raise MultimodalError("inconsistent coverage totals")
    result = {"neverGates": True, "scope": "retained-decisions", "runsInInputOrder": sources,
              "scoringSHA256": fitted["scoringSHA256"], "thresholdsSHA256": sha,
              "evaluationSHA256": evaluation, "requiredDecisions": totals, "incompleteCauses": causes,
              "unqualified": reasons, "partialPauseEvidence": pause, "missingInputRoutes": routes,
              "byLanguageAndDetector": cells}
    if explain:
        result["humanReference"] = _explain(layout, fitted, config, cells)
    if pause_plan:
        result["pausePlan"] = {"rule": "source-punctuation-v1", "neverGates": True,
                               "excludedDecisions": 0, "runsInInputOrder": plans}
    return result
