"""Explain retained QC gaps without scoring or interpreting an error record as an output.

The runner inventory in a historical receipt is immutable. The cache can now
contain newer results, so show both views separately. Emit only known labels.
"""
from __future__ import annotations

import re
from collections import Counter, defaultdict

from qc import assessment, detectors, features, fit, lanes, models, review_coverage, review_queue, runtime, store


def _record(layout: store.Layout, model: dict, take: dict, runner: str) -> tuple[str, dict]:
    digest = take["audioSHA256"]
    if not isinstance(digest, str) or not re.fullmatch("[0-9a-f]{64}", digest):
        raise ValueError("invalid audio digest")
    variant = store.take_variant(model, take)
    path = store.result_path(layout, model["id"], digest, variant)
    if path.is_symlink() or not path.resolve().is_relative_to(layout.results.resolve()):
        raise ValueError("invalid result path")
    if not path.exists():
        return "absent", {}
    try:
        item = store.read_json(path)
    except (OSError, ValueError):
        return "malformed", {}
    if (not isinstance(item, dict) or item.get("schema") != store.RESULT_SCHEMA
            or item.get("model") != model["id"] or item.get("variantKey") != variant
            or item.get("audioSHA256") != digest or not item.get("runnerSHA256")):
        return "malformed", {}
    if item["runnerSHA256"] != runner:
        return "stale", {}
    if "error" in item:
        if "outputs" in item or not isinstance(item["error"], str) or not item["error"]:
            return "malformed", {}
        return ("lengthError" if item["error"] == "audio-too-long" else "otherError"), {}
    values = item.get("outputs")
    if not isinstance(values, dict) or not values:
        return "malformed", {}
    if model["id"].startswith("phones."):
        expected = path.with_suffix(".npz")
        if (values.get("posteriors") != expected.name or expected.is_symlink()
                or not expected.is_file() or not isinstance(values.get("phones"), list)):
            return "missingPhoneArtifact", {}
    return "outputRecord", values


def _observations(rows: dict, scores: dict, sources: dict, config: dict) -> dict:
    missing: Counter = Counter()
    status: Counter = Counter()
    gaps: Counter = Counter()
    qualified_gaps: Counter = Counter()
    short_voicing = 0
    roles = {v["id"]: {x["name"] for x in v["features"]} for v in config["detectors"]}
    for token, score in scores.items():
        if sources[token].get("control"):
            continue
        for name, value in score["assessment"].items():
            if not value["required"]:
                continue
            measured = rows[token]["features"]
            absent = {k for k in roles[name] if not assessment.finite((measured.get(k) or {}).get("value"))}
            if not absent.issubset(value["missingFeatures"]):
                raise ValueError("mismatched measurement gaps")
            missing.update(value["missingFeatures"])
            short_voicing += int("insufficient-agreeing-voiced-duration" in value["reasons"])
            if name == "pause.anomalous" and "pause.excerpt_phones" in absent:
                scope = review_queue.pause_scope(measured, minimum=config["params"]["excerptMinGapSeconds"])
                gaps[scope] += 1
                if value["qualification"] == "qualified":
                    qualified_gaps[scope] += 1
            status[value["inputStatus"] + "/" + value["qualification"]] += 1
    return {"requiredFeaturesMissing": missing, "featureAndCalibrationStatus": status,
            "insufficientVoicedDuration": short_voicing, "pauseExcerptGaps": gaps,
            "qualifiedPauseExcerptGaps": qualified_gaps}


def _disagreement(values: dict, row: dict, measured: dict, reference: dict) -> dict:
    """Describe a warning despite two matching language labels. Do not relabel it."""
    result = Counter(ordinary=1)
    language = row["language"]
    if not all(features.asr_language(values.get(role, {}).get("language")) == language for role in ("asrA", "asrB")):
        return dict(result)
    result["bothLabelsMatch"] += 1
    if row["assessment"]["language.wrong"]["decision"] not in ("warn", "fail"):
        return dict(result)
    result["bothMatchDespiteFlag"] += 1
    key = "asr.language_mismatch_min"
    actual = measured[key]["value"]
    table = reference.get("features", {}).get(key)
    if (table and assessment.finite(actual) and actual > table[-1]
            and measured["asr.script_mismatch_min"]["value"] == 0):
        result["aboveLanguageRangeWithZeroScriptMismatch"] += 1
    return dict(result)


def inspect(layout: store.Layout, run: str) -> dict:
    """Read recorded evidence, even for failed lanes. No waveform or runner required."""
    review_coverage._private_run(layout, run)
    flags, document, rows, current, effective = lanes._load_run(layout, run)
    folder = layout.runs / run
    sources = lanes._indexed_takes(store.load_takes(folder / "takes.json"))
    scores = lanes._indexed_takes(flags)
    if sources.keys() != rows.keys() or any(v["language"] not in store.LANGUAGES for v in sources.values()):
        raise ValueError("inconsistent sources")
    config = detectors.load_config(layout)
    registry = {m["id"]: m for m in models.load_registry(layout)}
    durations = {}
    event_file = folder / "events.json"
    if event_file.is_symlink():
        raise ValueError("linked events")
    if event_file.is_file():
        events = store.read_json(event_file)
        index = lanes._indexed_takes(events)
        if (events.get("run") != run or events.get("scoringSHA256") != document.get("scoringSHA256")
                or index.keys() != sources.keys()
                or any(row["audioSHA256"] != sources[token]["audioSHA256"] for token, row in index.items())):
            raise ValueError("mismatched event record")
        durations = {k: v.get("durationSeconds") for k, v in index.items()}
    roles = {}
    values: dict[str, dict] = defaultdict(dict)
    pairs: dict[str, dict] = defaultdict(dict)
    for role, name in config["models"].items():
        model = registry[name]
        try:
            runner = runtime.runner_identity(layout, model)
        except runtime.RunnerError:
            runner = None
        rec = (flags.get("modelIdentities") or {}).get(role, {})
        same = bool(runner and rec.get("runnerSHA256") == runner and rec.get("id") == name)
        counts: Counter = Counter()
        for token, source in sources.items():
            if model.get("languages", "any") != "any" and source["language"] not in model["languages"]:
                label, output = "inapplicable", {}
            elif runner is None:
                label, output = "identityUnavailable", {}
            else:
                label, output = _record(layout, model, source, runner)
            counts[label] += 1
            if role in ("phones", "phonesB"):
                pairs[token][role] = label
            if same and role in ("asrA", "asrB"):
                values[token][role] = {"language": output.get("language")}
        count = rec.get("results")
        roles[role] = {"scheduled": role in flags.get("models", {}), "sameRunner": same,
                       "recordedEntries": count if type(count) is int else None, "currentCache": counts}
    by_length: Counter = Counter()
    # This is the default cap of qc.runners.wav2vec2_phones, not a product limit.
    cap = float((registry[config["models"]["phonesB"]].get("options") or {}).get("maxSeconds", 120))
    for token, pair in pairs.items():
        seconds = durations.get(token)
        bucket = ("unknownDuration" if seconds is None or not assessment.finite(seconds) or seconds <= 0
                  else "overLimit" if seconds > cap else "withinLimit")
        by_length[bucket, pair["phones"], pair["phonesB"]] += 1
    result = {"schema": "vocello.qc.input-report/1", "neverGates": True, "takes": len(rows),
              "currentScoringIdentity": current, "cachedOnlyRun": document.get("cacheOnly") is True,
              "controls": sum(s.get("control", False) for s in sources.values()), "roles": roles,
              "execution": effective["execution"] if effective["execution"] in ("complete", "error") else "unknown",
              "secondaryPhoneLimitSeconds": cap,
              "currentPhonePairs": [{"duration": k[0], "phones": k[1], "phonesB": k[2], "count": n}
                                    for k, n in sorted(by_length.items())]}
    if not current or str(effective.get("reason", "")).startswith("stale"):
        return result
    result.update(_observations(rows, scores, sources, config))
    path = fit.latest_thresholds(layout)
    if path and flags.get("thresholdsApplied") and path.name == flags.get("thresholds"):
        reference = store.read_json(path)
        if (reference.get("method") == "human-reference" and not lanes._thresholds_mismatch(
                reference, flags["modelIdentities"], flags["scoringSHA256"])):
            languages: dict[str, Counter] = defaultdict(Counter)
            for token, score in scores.items():
                if not score["assessment"]["language.wrong"]["required"]:
                    continue
                language = score["language"]
                ref = reference["detectors"]["language.wrong"]["languages"].get(language, {})
                languages[language].update(_disagreement(values[token], score, rows[token]["features"], ref))
            result["languageChecks"] = languages
    return result
