"""Local-only development sampling and coverage. Never produces a QC decision."""

from __future__ import annotations

import random
import wave
from collections import Counter
from pathlib import Path
from typing import Any

from qc import assessment as assessment_lib, store
from qc.review_contract import MultimodalError

DEFAULT_LIMIT = 24


def pause_scope(features: dict[str, Any], *, minimum: float = 0.4) -> str:
    """Shadow applicability only. No imputation and no modification of calibrated features."""
    if not assessment_lib.finite(minimum) or minimum <= 0:
        raise MultimodalError("invalid pause excerpt minimum")
    gap = features.get("pause.longest_gap_seconds") or {}
    seconds = gap.get("value")
    if seconds is None or not assessment_lib.finite(seconds) or seconds < 0:
        return "segmentation-unavailable"
    if seconds == 0:
        return "no-gap"
    if (not assessment_lib.finite(gap.get("start")) or not assessment_lib.finite(gap.get("end"))
            or gap["start"] < 0 or gap["end"] <= gap["start"]
            or abs(gap["end"] - gap["start"] - seconds) > 0.001):
        return "segmentation-unavailable"
    if not assessment_lib.finite((features.get("pause.nonspeech_level_db") or {}).get("value")):
        return "level-unavailable"
    if seconds < minimum:
        return "below-excerpt-minimum"
    excerpt = features.get("pause.excerpt_phones") or {}
    phones = excerpt.get("value")
    if phones is None or not assessment_lib.finite(phones) or phones < 0 or not float(phones).is_integer():
        return "required-excerpt-unavailable"
    if any(k in excerpt and (not assessment_lib.finite(excerpt[k]) or abs(excerpt[k] - gap[k]) > 0.001)
           for k in ("start", "end")):
        return "excerpt-timing-mismatch"
    return "measured"


def coverage(flags: dict[str, Any], features: dict[str, Any], minimum: float = 0.4) -> dict[str, Any]:
    counts: Counter[str] = Counter()
    by_detector: dict[str, Counter[str]] = {}
    scopes = {k: pause_scope(r["features"], minimum=minimum) for k, r in features.items()}
    review: Counter[str] = Counter()
    causes: Counter[str] = Counter()
    for token, row in flags.items():
        for name, item in row.get("assessment", {}).items():
            if not item["required"]:
                continue
            stats = by_detector.setdefault(name, Counter())
            missing = item["inputStatus"] != "complete"
            unqualified = item["qualification"] != "qualified"
            unresolved = item["decision"] not in ("pass", "warn", "fail")
            if missing or unresolved:
                cause = ("unqualifiedMissing" if missing and unqualified else "unqualifiedComplete" if unqualified
                         else "qualifiedMissing" if missing else "qualifiedUnresolved")
                causes[cause] += 1
            if name == "pause.anomalous" and missing:
                if item["decision"] in ("warn", "fail"):
                    review["preserveDetection"] += 1
                elif unqualified:
                    review["unqualified"] += 1
                elif (item["missingFeatures"] == ["pause.excerpt_phones"]
                      and scopes.get(token) == "below-excerpt-minimum"):
                    review["shortGapOnly"] += 1
                elif (item["missingFeatures"] == ["pause.excerpt_phones", "pause.nonspeech_level_db"]
                      and scopes.get(token) == "no-gap"):
                    review["noInteriorGap"] += 1
                else:
                    review["otherMissing"] += 1
            for bucket in (counts, stats):
                bucket["required"] += 1
                bucket["missing"] += int(missing)
                bucket["unqualified"] += int(unqualified)
                bucket["both"] += int(missing and unqualified)
                bucket["unresolved"] += int(unresolved)
                bucket["strictIncomplete"] += int(missing or unresolved)
                if missing and not unqualified and item["missingFeatures"] == ["pause.excerpt_phones"]:
                    bucket["onlyExcerptMissing"] += 1
    return {"requiredDecisions": dict(counts), "byDetector": by_detector, "shadowPauseScope": Counter(scopes.values()),
            "partialPauseEvidence": review, "excerptMinimumSeconds": minimum, "incompleteCauses": causes}


def _calibration_reason(language: str, name: str, fitted: dict, evaluation: dict) -> str:
    """Describe the checked control evidence only. Never grant a detector level."""
    detector = fitted["detectors"].get(name, {})
    controls = fitted["controls"]["languages"].get(language)
    if not controls and detector.get("reportOnlyLanguages", {}).get(language) == "no human controls":
        return "noHumanControls"
    result = evaluation["detectors"].get(name, {}).get("languages", {}).get(language, {})
    check = detector.get("languages", {}).get(language, {}).get("check", {})
    reported = result.get("humanFalseAlarms", {})
    limits = evaluation["levels"]["humanReference"]
    rate, upper = check.get("rate"), check.get("upper")
    maximum, bound = limits.get("warnFalseAlarmRate"), limits.get("warnFalseAlarmUpper")
    if (not controls or result.get("level") != "report-only"
            or type(check.get("n")) is not int or check["n"] <= 0
            or any(not assessment_lib.finite(x) for x in (rate, upper, maximum, bound))
            or not 0 <= rate <= upper <= 1 or not 0 <= maximum <= bound <= 1
            or any(check.get(k) != reported.get(k) for k in ("n", "lower", "rate", "upper"))):
        return "unexplained"
    if rate > maximum:
        return "falseAlarmRate"
    return "upperBoundOnly" if upper > bound else "unexplained"


def calibration_context(layout: store.Layout, flags: dict) -> dict:
    """Link unqualified dimensions to the current matching calibration, without rescoring."""
    from qc import fit, lanes

    unavailable = {"status": "unavailable"}
    path = fit.latest_thresholds(layout)
    if (not path or flags.get("thresholdsApplied") is not True or flags.get("levelsFromEval") is not True
            or flags.get("thresholds") != path.name):
        return unavailable
    fitted = store.read_json(path)
    version = fitted.get("version")
    if (type(version) is not int or fitted.get("method") != "human-reference"
            or lanes._thresholds_mismatch(fitted, flags["modelIdentities"], flags["scoringSHA256"])):
        return unavailable
    eval_path = layout.root / "benchmarks/qc" / f"eval-v{version}.json"
    if not eval_path.is_file():
        return unavailable
    evaluation = store.read_json(eval_path)
    if (evaluation.get("version") != version or evaluation.get("thresholds") != path.name
            or evaluation.get("thresholdsSHA256") != store.sha256_file(path)
            or evaluation.get("scoringSHA256") != flags["scoringSHA256"]
            or evaluation.get("levels", {}).get("humanReference")
            != store.read_json(layout.config / "detectors.json")["levels"]["humanReference"]):
        return unavailable
    counts: Counter[str] = Counter()
    cells: dict[str, dict] = {}
    for row in flags["takes"]:
        for name, item in row["assessment"].items():
            if not item["required"] or item["qualification"] == "qualified":
                continue
            lang = row["language"]
            key = f"{lang}/{name}"
            if key not in cells:
                reason = _calibration_reason(lang, name, fitted, evaluation)
                cells[key] = {"reason": reason, "required": 0, "inputsIncomplete": 0}
            cell = cells[key]
            counts[cell["reason"]] += 1
            cell["required"] += 1
            cell["inputsIncomplete"] += int(item["inputStatus"] != "complete")
    return {"status": "current-reference", "evaluationSHA256": store.sha256_file(eval_path),
            "thresholdsSHA256": evaluation["thresholdsSHA256"], "counts": counts, "byLanguageAndDetector": cells}


def _screen_groups(plan: dict, planned: dict, rows: dict) -> tuple[dict, dict]:
    """Keep every planned outcome, even when the QC run is a subset of generated files."""
    from lib.language_metrics import PRODUCT_LANGUAGES

    groups: dict[str, dict] = {}
    by_id = {}
    for tid, request in planned.items():
        language = request["language"]
        mode = request.get("mode") or plan.get("mode")
        if language not in PRODUCT_LANGUAGES or mode not in ("custom", "design", "clone"):
            raise MultimodalError("invalid screen language or mode")
        if mode == "clone":
            cross = request.get("crossLanguage")
            if (request.get("referenceLanguage") not in PRODUCT_LANGUAGES or type(cross) is not bool
                    or cross != (request["referenceLanguage"] != language)):
                raise MultimodalError("inconsistent screen language pairing")
            mode = "clone-cross" if cross else "clone-same"
        bucket = groups.setdefault(f"{language}/{mode}", {name: Counter() for name in
                                   ("attempts", "modelLanguage", "recognizerLabels", "edits")})
        outcome = rows[tid]["outcome"]
        if outcome not in ("generated", "refused", "failed") or rows[tid]["seed"] != request["seed"]:
            raise MultimodalError("invalid screen outcome or seed")
        bucket["attempts"][outcome] += 1
        if outcome == "generated":
            routed = rows[tid].get("finalModelLanguage")
            bucket["modelLanguage"]["unknown" if not routed else "target" if routed == language else "other"] += 1
        by_id[tid] = bucket
    return groups, by_id


def _screen_context(layout: store.Layout, takes: list[dict[str, Any]]) -> tuple[dict[str, Any], dict[str, Any]]:
    """Read existing RF-57 sidecars when the source is a scored screen arm. No model calls."""
    import quality_screen as screen

    arms = {Path(t["audio"]).resolve().parent.parent for t in takes}
    if len(arms) != 1:
        return {}, {}
    arm = arms.pop()
    if arm.parent.name != "arms" or not (arm / "scores.json").is_file():
        return {}, {}
    try:
        plan = screen.checked_plan(arm.parent.parent / "plan.json")
        registry, identities = screen.scoring_identities(False)
    except screen.ScreenError as error:
        raise MultimodalError("invalid screen plan or unavailable evaluator identity") from error
    planned = {r["takeID"]: r for r in plan["takes"]}
    voices = {v["voice"]: v for v in plan["voices"]}
    scores = store.read_json(arm / "scores.json")
    manifest = store.read_json(arm / "takes.json")
    records = manifest["takes"]
    rows = {r["takeID"]: r for r in records}
    generated = {k for k, r in rows.items() if r["outcome"] == "generated"}
    if (manifest["arm"] != arm.name or scores["arm"] != arm.name or scores["planSHA256"] != plan["planSHA256"]
            or scores["takesSHA256"] != store.sha256_file(arm / "takes.json")
            or any(scores["runners"].get(k) != identities[k] for k in screen.ASR_MODELS)
            or len(rows) != len(records) or set(rows) != set(planned) or set(scores["scores"]) != generated):
        raise MultimodalError("screen score binding mismatch")
    groups, by_id = _screen_groups(plan, planned, rows)
    if len({t["takeID"] for t in takes}) != len(takes):
        raise MultimodalError("duplicate screen take")
    contexts = {}
    for take in takes:
        tid = take["takeID"]
        path = Path(take["audio"]).resolve()
        if (tid not in generated or not path.is_relative_to(arm) or path != (arm / rows[tid]["wav"]).resolve()
                or screen.pcm_digest(path) != rows[tid]["pcmSHA256"]
                or any(take.get(k) != planned[tid][k] for k in ("seed", "language", "text", "voice"))
                or take.get("mode") != (planned[tid].get("mode") or plan.get("mode"))
                or take.get("family") != planned[tid]["scriptID"]):
            raise MultimodalError("screen source mismatch")
        voice = voices.get(take["voice"]) or {}
        if (take.get("referenceSHA256") != voice.get("audioSHA256")
                or take.get("referenceText") != voice.get("transcript")):
            raise MultimodalError("screen conditioning mismatch")
        rates = scores["scores"][tid].get("errorRate") or {}
        pair, labels = [], []
        for name in screen.ASR_MODELS:
            key = store.take_variant(registry[name], take)
            result = store.read_result(layout, name, take["audioSHA256"], key, identities[name])
            output = (result or {}).get("outputs") or {}
            labels.append(output.get("language"))
            text = output.get("text")
            if not isinstance(text, str):
                continue
            rate = screen.error_rate(take["text"], text, take["language"])
            if rate != rates.get(name) or type(rates.get(name)) is bool:
                raise MultimodalError("screen edits do not reproduce from cached recognition")
            if rate is not None:
                pair.append(rate)
        conflict = "unavailable"
        if len(pair) == 2:
            conflict = ("both-high" if min(pair) >= screen.GROSS_ERROR_RATE else
                        "split" if max(pair) >= screen.GROSS_ERROR_RATE else
                        "divergent" if abs(pair[0] - pair[1]) >= 0.1 else "lower")
        matches = labels.count(take["language"])
        by_id[tid]["recognizerLabels"][("neitherTarget", "oneTarget", "bothTarget")[matches]
                                       if all(labels) else "unknown"] += 1
        by_id[tid]["edits"][conflict] += 1
        contexts[take["token"]] = {"asr": conflict, "errorRate": rates if len(pair) == 2 else {},
                                   "cross": planned[tid].get("crossLanguage") is True}
    return contexts, {"outcomes": Counter(r["outcome"] for r in records), "screenGroups": groups,
                      "planSHA256": plan["planSHA256"],
                      "scoresSHA256": store.sha256_file(arm / "scores.json")}


def select(takes: list[dict[str, Any]], flags: dict[str, Any], events: dict[str, Any],
           contexts: dict[str, Any], rng: random.Random, limit: int) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Sequential draws without replacement. Fractions are conditional on preceding draws."""
    if type(limit) is not int or limit < 1:
        raise MultimodalError("review limit must be positive")
    pool: dict[str, dict[str, Any]] = {}
    for take in sorted(takes, key=lambda t: t["token"]):
        pool.setdefault(take.get("reviewPCM", take["audioSHA256"]), take)
    remaining = {t["token"]: t for t in pool.values()}
    chosen: dict[str, Any] = {}
    draws = []

    def draw(reason: str, tokens: list[str], n: int) -> None:
        candidates = sorted(set(tokens).intersection(remaining))
        count = min(n, len(candidates), limit - len(chosen))
        if not count:
            return
        draw_info = {"reason": reason, "eligible": len(candidates), "selected": count,
                     "conditionalProbability": count / len(candidates)}
        draws.append(draw_info)
        for token in rng.sample(candidates, count):
            remaining.pop(token)
            chosen[token] = draw_info

    strata: dict[str, list[str]] = {"unflagged": [], "report-only": [], "qualified": []}
    for token in remaining:
        levels = {flag["level"] for flag in flags.get(token, {}).get("flags", [])}
        group = "qualified" if levels.intersection({"warn", "fail"}) else "report-only" if levels else "unflagged"
        strata[group].append(token)
    surveillance = min(8, max(1, (limit + 2) // 3))
    allocation = dict.fromkeys(strata, 0)
    for _ in range(surveillance):
        possible = [group for group in strata if allocation[group] < len(strata[group])]
        if not possible:
            break
        allocation[min(possible, key=lambda g: allocation[g])] += 1
    for group, tokens in strata.items():
        draw("random-" + group, tokens, allocation[group])
    conflict_budget = len(chosen) + 6
    for language, label in (("japanese", "japanese-high"), ("french", "french-cross-high")):
        draw(label, [k for k, t in remaining.items() if t.get("language") == language
                     and contexts.get(k, {}).get("asr") == "both-high"
                     and (language != "french" or contexts[k]["cross"])], 1)
    for category in ("both-high", "split", "divergent"):
        draw(category, [k for k in remaining if contexts.get(k, {}).get("asr") == category], conflict_budget - len(chosen))
    draw("local-event", [k for k in remaining if any(e["class"] in ("short-fragment", "boundary-pronunciation",
         "phonation-anomaly", "cutoff") for e in events.get(k, {}).get("events", []))], 4)
    focus_budget = len(chosen) + 4
    draw("cross-clone", [k for k in remaining if contexts.get(k, {}).get("cross")], 2)
    draw("clone-delivery", [k for k, t in remaining.items() if t.get("mode") in ("clone", "design")],
         focus_budget - len(chosen))
    draw("control", [k for k, t in remaining.items() if t.get("control") is True], 2)
    draw("random-fill", list(remaining), limit)
    selected = [take for take in pool.values() if take["token"] in chosen]
    rng.shuffle(selected)
    return selected, {"population": len(takes), "uniqueAudio": len(pool), "selected": len(selected),
                      "strata": {k: len(v) for k, v in strata.items()}, "draws": draws,
                      "asr": Counter(contexts[k]["asr"] for k in contexts),
                      "reviewResponses": 3 * len(selected) + sum(bool(t.get("reference")) for t in selected),
                      "selectedByToken": chosen}


def plan(layout: store.Layout, run_id: str, limit: int, seed: int, controls_run: str | None = None) -> dict[str, Any]:
    from telemetry_overhead import pcm_digest
    from qc.multimodal import validate_audio_source

    directory = layout.runs / run_id
    if not run_id or Path(run_id).name != run_id or run_id in (".", "..") or not (directory / "takes.json").is_file():
        raise MultimodalError("unknown QC run")
    takes = store.read_json(directory / "takes.json")["takes"]
    tokens = {t["token"]: t for t in takes}
    if not takes or len(tokens) != len(takes):
        raise MultimodalError("empty run or duplicate source token")
    eligible = []
    controls = []
    if controls_run:
        if Path(controls_run).name != controls_run or controls_run in (".", "..", run_id) or limit < 3:
            raise MultimodalError("a separate control run and a budget of at least three are required")
        control_pool = store.read_json(layout.runs / controls_run / "takes.json")["takes"]
        languages = {t["language"] for t in takes}
        excluded = {t["audioSHA256"] for t in takes}
        indexed = {t["audioSHA256"]: t for t in control_pool if t.get("control") is True and t["token"] not in tokens
                   and t["language"] in languages and t["audioSHA256"] not in excluded}
        eligible = sorted(indexed.values(), key=lambda t: t["token"])
        control_rng = random.Random(f"vocello.qc.control/2:{controls_run}:{seed}")
        control_rng.shuffle(eligible)
        controls = eligible[:2]
        if len(controls) != 2:
            raise MultimodalError("insufficient control coverage")
    for take in takes + controls:
        for field in ("audio", "reference"):
            if field == "reference" and not take.get(field):
                continue
            source = validate_audio_source(layout, take[field], take=take)
            if store.audio_sha256(source) != take[field + "SHA256"]:
                raise MultimodalError("changed source audio")
        take["reviewPCM"] = pcm_digest(Path(take["audio"]))
    tables = {}
    identities = set()
    model_ids = {}
    flag_document = None
    for name in ("features", "events", "flags"):
        path = directory / f"{name}.json"
        if not path.exists():
            tables[name] = {}
            continue
        doc = store.read_json(path)
        rows = {r["token"]: r for r in doc["takes"]}
        if (len(rows) != len(doc["takes"]) or set(rows) != set(tokens) or doc.get("run", run_id) != run_id
                or any(r.get("audioSHA256", tokens[k]["audioSHA256"]) != tokens[k]["audioSHA256"] for k, r in rows.items())):
            raise MultimodalError("inconsistent QC evidence")
        if name == "flags":
            model_ids = doc.get("modelIdentities", {})
            flag_document = doc
        identities.add(doc.get("scoringSHA256"))
        tables[name] = rows
    if len(identities) > 1:
        raise MultimodalError("mixed scoring identities")
    assessment = {"decision": "not-assessed", "reason": "missing-tables"}
    if tables["flags"] and tables["features"]:
        from qc import lanes

        report = lanes.report(layout, run_id)
        assessment = report["assessment"]
        if not report["currentScoringIdentity"] or str(assessment.get("reason", "")).startswith("stale"):
            raise MultimodalError("stale scoring or evaluator identity")
    elif tables["flags"]:
        raise MultimodalError("missing source features for flag evidence")
    contexts, screen = _screen_context(layout, takes)
    rng = random.Random(f"vocello.qc.queue/2:{run_id}:{seed}")
    chosen, summary = select(takes, tables["flags"], tables["events"], contexts, rng, limit - len(controls))
    reasons = summary.pop("selectedByToken")
    if controls:
        if len({t["reviewPCM"] for t in takes + controls}) != len({t["reviewPCM"] for t in takes}) + 2:
            raise MultimodalError("overlapping control audio")
        draw = {"reason": "blind-control", "eligible": len(eligible), "selected": 2,
                "conditionalProbability": 2 / len(eligible)}
        for control in controls:
            reasons[control["token"]] = draw
        chosen.extend(controls)
        rng.shuffle(chosen)
        summary["draws"].append(draw)
        summary["selected"] = len(chosen)
        summary["reviewResponses"] += sum(3 + int(bool(t.get("reference"))) for t in controls)
    minimum = 0.4
    if tables["features"]:
        minimum = store.read_json(layout.config / "detectors.json")["params"]["excerptMinGapSeconds"]
    summary.update(coverage(tables["flags"], tables["features"], minimum))
    if flag_document is not None and tables["flags"]:
        summary["calibrationContext"] = calibration_context(layout, flag_document)
    summary.update(screen)
    # Duration of the original selected takes only. No zooms, reading time or replays.
    durations = []
    for take in chosen:
        with wave.open(str(take["audio"]), "rb") as wav:
            durations.append(wav.getnframes() / wav.getframerate())
    summary["listeningSecondsPerPass"] = round(sum(durations), 3)
    summary["sourceAssessment"] = {k: assessment.get(k) for k in ("execution", "coverage", "decision", "reason")}
    summary.update({"neverGates": True, "seed": seed, "scoringSHA256": next(iter(identities), None),
                    "missingTables": [name for name, table in tables.items() if not table]})
    return {"summary": summary, "models": model_ids, "takes": chosen, "contexts": contexts, "reasons": reasons, **tables}


def alignment_summary(expected: list[str], heard: list[str]) -> dict[str, Any]:
    """Full edits alongside insertion/deletion only. Never emit words into the summary."""
    from qc.features import edit_alignment

    if not expected or (len(expected) + 1) * (len(heard) + 1) > 1_000_000:
        return {"status": "unassessed"}
    operations = edit_alignment(expected, heard)
    counts = Counter(op for op, _, _ in operations)
    run = longest = suffix = 0
    for op, _, _ in operations:
        run = run + 1 if op == "del" else 0
        longest = max(longest, run)
        suffix = suffix + 1 if op == "match" else 0
    return {"status": "available", "substitutions": counts["sub"], "insertions": counts["ins"],
            "deletions": counts["del"], "longestOmission": longest, "matchingSuffix": suffix,
            "units": len(expected), "fullErrorRate": (counts["sub"] + counts["ins"] + counts["del"]) / len(expected),
            "numericSequenceMatches": [w for w in expected if any(c.isdigit() for c in w)]
            == [w for w in heard if any(c.isdigit() for c in w)] if any(c.isdigit() for c in ''.join(expected)) else None}


def cached_alignments(layout: store.Layout, take: dict[str, Any], identities: dict[str, Any]) -> dict[str, Any]:
    """Inspect only retained, content-addressed recognizer output for this take."""
    from quality_screen import normalized_units

    from qc import models, numeric_sequence

    registry = {m["id"]: m for m in models.load_registry(layout)}
    result: dict[str, Any] = {}
    for role in ("asrA", "asrB"):
        result[role] = {"status": "unassessed"}
        meta = identities.get(role) or {}
        model = registry.get(meta.get("id"))
        if not model or not meta.get("runnerSHA256") or not take.get("text"):
            continue
        cached = store.read_result(layout, model["id"], take["audioSHA256"], store.take_variant(model, take),
                                   meta["runnerSHA256"])
        output = (cached or {}).get("outputs") or {}
        text = output.get("text")
        if isinstance(text, str) and text.strip() and output.get("truncated", False) is False:
            expected, lang = take["text"], take["language"]
            result[role] = {"literalWhitespace": alignment_summary(expected.split(), text.split()),
                            "screenNormalized": alignment_summary(normalized_units(expected, lang), normalized_units(text, lang))}
            # Normalization erases punctuation, signs and decimal separators.
            # Retain the literal edit counts, withhold numeric equivalence in prose.
            if any(c.isdigit() for c in expected):
                sequence = take.get("cell") == "numeric-sequence"
                observation = numeric_sequence.observe(expected, text, lang) if sequence else None
                result[role]["numericEvidence"] = observation or {"form": "requiresContext"}
                for key in ("literalWhitespace", "screenNormalized"):
                    if observation is None or observation["grouping"] == "needsReview":
                        result[role][key]["numericSequenceMatches"] = None
    return result
