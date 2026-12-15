"""Replay the existing review queue on held-out human controls without fitting or changing it."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path
import wave

from qc import calibrate, controls, detectors, fit, review_content, review_coverage, store
from qc.speech_cache import Cache, check, identity, locked


def _check_n(hits: int, limits: dict) -> int:
    """Smallest hypothetical check population under the current recording-level warning rule."""
    rate, bound = limits["warnFalseAlarmRate"], limits["warnFalseAlarmUpper"]
    check(0 < rate <= bound < 1 and type(hits) is int and hits >= 0)
    def passes(n: int) -> bool:
        _, upper = fit.clopper_pearson(hits, n)
        return upper is not None and round(hits / n, 4) <= rate and upper <= bound
    low, high = max(0, hits - 1), max(1, hits)
    while not passes(high):
        check(high < 1_000_000)
        low, high = high, 2 * high
    while high > low + 1:
        mid = (low + high) // 2
        if passes(mid):
            high = mid
        else:
            low = mid
    return high


def _planning(coverage: dict, limits: dict, minimum: int) -> dict:
    counts = Counter()
    upper = {}
    for name, group in coverage["byLanguageAndDetector"].items():
        reason = group["reason"]
        counts[reason] += group["required"]
        if reason != "upperBoundOnly":
            continue
        history = group["controls"]
        n, hits = history["check"]["n"], history["flagged"]
        upper[name] = {"observed": n, "alerts": hits, "upper": history["check"]["upper"],
                       "fixedAlertsMinimumN": _check_n(hits, limits),
                       "oneMoreAlertMinimumN": _check_n(hits + 1, limits)}
    return {"decisions": counts, "upperBoundOnly": upper, "minimumTotalForNewLanguage": minimum,
            "hypotheticalCheckSizes": [_check_n(n, limits) for n in range(4)]}


def _row(category: str, other: bool, terminal: str, *, current: bool | None, family: str) -> dict:
    missing = category in ("truncated", "unavailable")
    check(category in ("below", "split", "bothHigh", "truncated", "unavailable"))
    if missing:
        check(not other and terminal == "unavailable")
    return {"bothHigh": category == "bothHigh", "split": category == "split", "unavailable": category == "unavailable",
            "truncated": category == "truncated", "bothNonTarget": other, "bothHighNonTarget": other and category == "bothHigh",
            "ending": terminal == "review",
            "union": missing or category == "bothHigh" or other or terminal == "review", "current": current,
            "family": family}


def _summarize(rows: list[dict]) -> dict:
    counts: Counter = Counter()
    speakers, alerts = set(), Counter()
    available, high = 0, 0
    for r in rows:
        family = r["family"]
        speakers.add(family)
        for k in ("bothHigh", "split", "truncated", "unavailable", "bothNonTarget", "bothHighNonTarget", "ending", "union"):
            counts[k] += int(r[k])
        if r["union"]:
            alerts[family] += 1
        counts["unionWithoutCurrentScore"] += int(r["current"] is None and r["union"])
        counts["noCurrentScore"] += int(r["current"] is None)
        counts["currentFlags"] += int(r["current"] is True)
        counts["unionWithoutCurrentFlag"] += int(r["current"] is False and r["union"])
        counts["bothHighWithoutCurrentFlag"] += int(r["current"] is False and r["bothHigh"])
        if not (r["truncated"] or r["unavailable"]):
            available += 1
            high += int(r["bothHigh"])
    return {"rows": len(rows), "events": dict(counts), "families": len(speakers),
            "familiesWithAlerts": len(alerts), "largestFamilyAlertCount": max(alerts.values(), default=0),
            "reviewRate": fit.weighted_rate([r["union"] for r in rows], [1.0] * len(rows)),
            "twoUsable": available, "bothHighRateWhenUsable": fit.weighted_rate(
                [True] * high + [False] * (available - high), [1.0] * available)}


def _inventory(used: set, recorded: set) -> dict:
    """Count manifest candidates only. Do not draw, open or score new material."""
    result = {}
    for source, lang in controls._parse_sources(controls.DEFAULT_SOURCES):
        manifest, _ = controls._manifest(source)
        candidates = Counter()
        for row in manifest["clips"]:
            if (store.normalize_language(row.get("language") or "") != lang or not row.get("text")
                    or not row.get("speaker") or row.get("clippedSamples") or row["wavSHA256"] in recorded
                    or not controls.MIN_SECONDS <= float(row.get("durationSeconds") or 0) <= controls.MAX_SECONDS):
                continue
            family = f"human:{source}:{row['speaker']}"
            if calibrate.half_for_family(family) == calibrate.CHECK:
                candidates[family] += 1
        novel = candidates.keys() - used
        result[lang] = {"otherClipsOnCheckSide": sum(candidates.values()), "newCheckSpeakers": len(novel),
                        "clipsFromNewCheckSpeakers": sum(candidates[k] for k in novel)}
    return result


def _measure(take: dict, cache: Cache, current: bool | None) -> dict:
    path = Path(take["audio"])
    check(path.resolve() == path.absolute() and take["audioSHA256"] == store.audio_sha256(path))
    try:
        with wave.open(str(path), "rb") as clip:
            seconds = clip.getnframes() / clip.getframerate()
    except (wave.Error, EOFError, ZeroDivisionError) as error:
        raise ValueError("invalid local speech recording") from error
    classification = review_content.classify(take, seconds, cache.read(take, seconds))
    return _row(*classification, current=current, family=take["family"])


def _population(rows: dict[str, list]) -> dict:
    return {"summary": _summarize([r for group in rows.values() for r in group]),
            "languages": {language: _summarize(group) for language, group in sorted(rows.items())}}


def _human(layout: store.Layout, fitted: dict, rule: dict, cache: Cache) -> tuple[dict, set, list]:
    ids = fitted["controls"]["runs"]
    controls, models, scoring = calibrate.load_controls(layout, ids)
    check(models == fitted["models"] and scoring == fitted["scoringSHA256"]
          and calibrate._controls_summary(controls, ids, scoring) == fitted["controls"])
    checks = {row["token"]: row for row in controls if row["half"] == calibrate.CHECK}
    train = {row["family"] for row in controls if row["half"] == calibrate.CALIBRATION}
    check(not train.intersection(row["family"] for row in checks.values()))
    reference = fitted["detectors"]["content.asr"]["languages"]
    rows = defaultdict(list)
    unique, families, inputs = set(), defaultdict(list), []
    for name in ids:
        proof, takes = cache.retained(name, "controls")
        inputs.append(proof)
        for t in takes:
            check(t["control"] is True and t["mode"] == "human" and t["audioSHA256"] not in unique)
            unique.add(t["audioSHA256"])
            if t["token"] not in checks:
                continue
            row = checks.pop(t["token"])
            lang = row["language"]
            check(t["language"] == lang and t["family"] == row["family"])
            families[lang].append(row)
            ref = reference.get(lang)
            best = detectors.human_reference_best(rule, row["features"], ref) if ref else None
            rows[lang].append(_measure(t, cache, best[0] >= ref["cut"] if best else None))
    check(not checks and len(unique) == len(controls))
    for lang, group in families.items():
        if lang in reference:
            measured = review_coverage._drivers(rule, reference[lang], group)
            check(measured["flagged"] == sum(r["current"] is True for r in rows[lang]))
    return {**_population(rows), "inventory": _inventory({r["family"] for r in controls}, unique)}, unique, inputs


def analyze(layout: store.Layout, runs: list[str]) -> dict:
    with locked(layout):
        coverage = review_coverage._summarize(layout, runs, explain=True, pause_plan=False)
        config = detectors.load_config(layout)
        rules = {r["id"]: r for r in config["detectors"]}
        path = fit.latest_thresholds(layout)
        if path is None:
            raise ValueError("missing calibration")
        check(store.sha256_file(path) == coverage["thresholdsSHA256"])
        fitted = store.read_json(path)
        limits = config["levels"]["humanReference"]
        plan = _planning(coverage, limits, fitted["minControls"])
        cache = Cache(layout, review_content.ROLES)
        human, unique, proofs = _human(layout, fitted, rules["content.asr"], cache)
        generated = defaultdict(list)
        for name in runs:
            receipt, takes = cache.retained(name, "quality-screen")
            proofs.append(receipt)
            flags = store.read_json(layout.runs / name / "flags.json")
            records = {v["token"]: v for v in flags["takes"]}
            check(len(records) == len(flags["takes"]) == len(takes))
            for take in takes:
                check(not take.get("control") and take["audioSHA256"] not in unique)
                unique.add(take["audioSHA256"])
                row = records.pop(take["token"])
                check(row["language"] == take["language"])
                decision = row["assessment"]["content.asr"]["decision"]
                observed = True if decision in ("warn", "fail") else False if decision == "pass" else None
                generated[take["language"]].append(_measure(take, cache, observed))
            check(not records)
        return {"schema": "vocello.qc.review-cost/1", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                "sourceSHA256": identity([proofs, coverage]), "cacheSHA256": identity(cache.digests),
                "controlPlanning": plan, "humanCheck": human, "generated": _population(generated),
                "generatedLanguagesWithoutHumanChecks": sorted(set(generated) - set(human["languages"]))}
