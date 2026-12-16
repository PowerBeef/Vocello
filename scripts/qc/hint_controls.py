"""Check wrong-language evidence against matched and deliberately mismatched language hints."""
from __future__ import annotations

from collections import Counter, defaultdict

from qc import calibrate, detectors, features, fit, fleurs, input_report, lanes, multimodal, review_coverage, store
from qc.speech_cache import Cache, check, identity, locked

KEY = "language.wrong"
ROLES = ("asrA", "asrB")


def _classify(heard: list[dict], expected: str, detector: dict, reference: dict) -> dict:
    """Keep the incumbent, both labels and their disagreements. Missing labels are not a match."""
    check(len(heard) == 2 and expected in store.LANGUAGES)
    labels = [features.asr_language(x.get("language")) for x in heard]
    if not all(labels):
        label = "unavailable"
    elif labels[0] == labels[1]:
        label = "agreeExpected" if labels[0] == expected else "agreeOther"
    else:
        label = "disagree"
    results = {k: {"outputs": x} for k, x in zip(ROLES, heard, strict=True) if x}
    pairs = features.asr_features({"language": expected, "text": ""}, results)
    best = detectors.human_reference_best(detector, pairs, reference)
    decision = "unavailable" if best is None else "alert" if best[0] >= reference["cut"] else "quiet"
    return {"detector": decision, "label": label, "features": {item["name"]: pairs[item["name"]]["value"]
                                                              for item in detector["features"]}}


def _summary(records: list[dict]) -> dict:
    cells = defaultdict(Counter)
    for r in records:
        tag = "clean" if r["actual"] == r["expected"] else "swapped"
        strata = [tag, tag + "-" + r["expected"], r["actual"] + "-" + r["expected"]]
        for cell in strata:
            cells[cell][r["detector"] + "-" + r["label"]] += 1
    return {k: dict(v) for k, v in cells.items()}


def _holdout(layout: store.Layout, path, study: dict, *, key: str = KEY) -> tuple[dict, dict]:
    baseline = store.read_json(path)
    check(baseline["method"] == "human-reference"
          and baseline["scoringSHA256"] == detectors.scoring_identity(layout)["sha256"])
    runs = baseline["controls"]["runs"]
    check(len(runs) == 1)
    review_coverage._private_run(layout, runs[0])
    control, _, version = calibrate.load_controls(layout, runs)
    check(calibrate.controls_digest(control, version) == baseline["controls"]["digest"])
    sources = {runs[0]: {v["token"] for v in control if v["half"] == calibrate.CHECK}}
    tables = {k: v for k, v in baseline["detectors"][key]["languages"].items() if v.get("features")}
    new = study["run"]
    review_coverage._private_run(layout, new)
    check(new.startswith(fleurs.LANE + "-") and new != runs[0])
    folder = layout.runs / new
    check(study["documents"] == {k: store.sha256_file(folder / k) for k in ("flags.json", "features.json", "takes.json")})
    rows = store.load_takes(folder / "takes.json")["takes"]
    _, _, measured, current, _ = lanes._load_run(layout, new, fleurs.LANE)
    check(current and len(rows) == 4 * fleurs.PER_SPLIT)
    sources[new] = {t["token"] for t in rows if t["split"] == "test"}
    config = detectors.load_config(layout)
    detector = next(v for v in config["detectors"] if v["id"] == key)
    for lang in fleurs.LANGUAGES.values():
        training = [{"features": measured[t["token"]]["features"], "family": t["family"],
                     "half": calibrate.CALIBRATION} for t in rows if t["language"] == lang and t["split"] == "train"]
        check(lang not in tables and len(training) == fleurs.PER_SPLIT)
        keys = {v["name"] for v in detector["features"]}
        tables[lang] = calibrate._language_reference(detector, training, [], keys, calibrate.DEFAULT_QUANTILE)
    check(set(tables) == set(store.LANGUAGES))
    return sources, tables


def _drivers(layout: store.Layout, takes: list[dict], measured: dict) -> dict:
    """Break down exploratory held-out alarms by triggering feature and source category."""
    result = {}
    detectors_by_id = detectors.load_config(layout)["detectors"]
    for language in fleurs.LANGUAGES.values():
        items = [r for r in takes if r["language"] == language]
        groups = [{"half": fleurs.SPLITS[r["split"]], "family": r["family"],
                   "features": measured[r["token"]]["features"]} for r in items]
        cells = {}
        for d in detectors_by_id:
            if d["id"] not in ("pause.anomalous", "signal.artifacts", KEY):
                continue
            ref = calibrate._language_reference(d, groups, [], {v["name"] for v in d["features"]},
                                                calibrate.DEFAULT_QUANTILE)
            bins = defaultdict(Counter)
            for r, group in zip(items, groups, strict=True):
                score = detectors.human_reference_best(d, group["features"], ref)
                which = "unavailable" if score is None else score[1] if score[0] >= ref["cut"] else "quiet"
                bins[r["split"]][which] += 1
                bins[r["split"] + "-" + r["category"]][which] += 1
            cells[d["id"]] = {"cut": ref["cut"], "counts": {k: dict(v) for k, v in bins.items()}}
        result[language] = cells
    return result


def analyze(layout: store.Layout, signals: str, session: str, *, create: bool) -> dict:
    study = multimodal.session_dir(layout, signals) / "study.json"
    path = multimodal.session_dir(layout, session) / "hints.json"
    baseline = fit.latest_thresholds(layout)
    if not baseline:
        raise ValueError("no human-reference tables")
    check(study.absolute() == study.resolve() and path.absolute() == path.resolve())
    with locked(layout) as head:
        sources, tables = _holdout(layout, baseline, store.read_json(study)["analysis"])
        detector = next(k for k in detectors.load_config(layout)["detectors"] if k["id"] == KEY)
        cache = Cache(layout, ROLES)
        evidence, drivers, comparisons = {}, {}, []
        for run, selected in sources.items():
            folder = layout.runs / run
            flags, _, measured, current, _ = lanes._load_run(layout, run)
            items = store.load_takes(folder / "takes.json")["takes"]
            check(current and all(flags["modelIdentities"][k]["runnerSHA256"] == cache.runners[k]["runnerSHA256"]
                                  for k in ROLES))
            evidence[run] = {k: store.sha256_file(folder / k) for k in ("flags.json", "features.json", "takes.json")}
            if run.startswith(fleurs.LANE + "-"):
                drivers = _drivers(layout, items, measured)
            for item in items:
                key, language = item["token"], item["language"]
                if key not in selected:
                    continue
                check(item["mode"] == "human" and item["control"] is True)
                heard = [input_report._record(layout, cache.evaluators[k], item, cache.runners[k]["runnerSHA256"])[1]
                         for k in ROLES]
                for expected in store.LANGUAGES:
                    row = _classify(heard, expected, detector, tables[expected])
                    if language == expected:
                        check(all(value == calibrate._value(measured[key]["features"], k)
                                  for k, value in row["features"].items()))
                    comparisons.append({"token": key, "expected": expected, "actual": language, **row})
        check(len(comparisons) == sum(map(len, sources.values())) * len(store.LANGUAGES))
        cells = _summary(comparisons)
        summary = {"sameHint": cells["clean"], "otherHint": cells["swapped"],
                   "recordings": sum(map(len, sources.values())),
                   "drivers": drivers, "liveCalibration": False, "neverGates": True}
        record = {"schema": "vocello.qc.hints/1", "sessions": evidence, "cells": cells,
                  "control": store.sha256_file(study), "measurement": identity(comparisons),
                  "tables": identity(tables), "thresholds": store.sha256_file(baseline), "summary": summary}
        if create:
            path.parent.mkdir(mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"analysis": record, "commit": head})
        else:
            check(identity(record) == identity(store.read_json(path)["analysis"]))
    return summary
