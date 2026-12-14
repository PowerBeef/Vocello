"""Read-only coverage triage on retained reports. Never fit a cut or change a gate."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path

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


def summarize(layout: store.Layout, runs: list[str], *, explain: bool) -> dict:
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
        import quality_screen as screen

        try:
            with screen.screen_host("cache-only"), runtime.run_lock(layout):
                result["humanReference"] = _explain(layout, fitted, config, cells)
        except (screen.ScreenError, runtime.LockBusy) as error:
            raise MultimodalError("control replay host unavailable") from error
    return result
