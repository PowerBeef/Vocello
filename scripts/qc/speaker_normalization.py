"""Challenge a single cross-language speaker boundary with score normalization.

Use only the development half to form comparison groups and thresholds.
The evaluation half previously exposed false accepts. This is follow-up evidence
on the same people, not independent qualification. No submission to a service.
"""
from __future__ import annotations

from collections import Counter

import numpy as np

from qc import calibrate, speaker_controls as sc
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.speaker-normalization/1"
COHORT = 12
METHODS = ("raw", "centered", "symmetric")
LIMITS = (0, 1, 5)


def cohort_ids(speakers: set[str], assigned: list[str], language: str) -> list[str]:
    """Exclude the correct speaker and every distractor even when calibrating."""
    check(len(assigned) == len(set(assigned)) == 1 + sc.RIVALS)
    pool = sorted(speakers.difference(assigned), key=lambda k: identity([SCHEMA, language, k]))
    return pool[:COHORT] if len(pool) >= COHORT else []


def scores(test: np.ndarray, clips: list[np.ndarray], cohort: list[np.ndarray]) -> dict | None:
    """Return one value per candidate. Apply both sides of S-norm to each pair."""
    if not clips or len(cohort) != COHORT:
        return None
    vectors = [test, *clips, *cohort]
    if any(v is None or v.ndim != 1 or v.shape != test.shape or
           not np.isfinite(v).all() or abs(np.linalg.norm(v) - 1.) > 1.e-6 for v in vectors):
        return None
    raw = np.asarray([float(test @ x) for x in clips])
    background = np.asarray([test, *clips]) @ np.stack(cohort).T
    location = background.mean(axis=1)
    scale = background.std(axis=1)
    if np.any(scale < 1.e-6):
        return None
    a, b = raw - location[0], raw - location[1:]
    changes = {"raw": raw, "centered": (a + b) * .5, "symmetric": (a / scale[0] + b / scale[1:]) * .5}
    return {k: [round(float(r), 7) for r in v] for k, v in changes.items()}


def _trials(samples: dict, reverse: bool) -> list[dict]:
    rows = []
    side = int(reverse)
    for (language, split), data in samples.items():
        dev = samples[language, calibrate.CALIBRATION]
        # One fixed enrollment per development speaker in either direction.
        pool = {k: pair[0]["whole"] for k, pair in dev.items()}
        for person, pair in data.items():
            rivals = sorted((s for s in data if s != person),
                            key=lambda k: identity([sc.SCHEMA, person, k]))[:sc.RIVALS]
            assigned = [person, *rivals]
            group = cohort_ids(set(pool), assigned, language) if len(rivals) == sc.RIVALS else []
            trial = scores(pair[1 - side]["whole"], [data[s][side]["whole"] for s in assigned],
                           [pool[k] for k in group])
            rows.append({"language": language, "person": person, "split": split, "assignment": identity(assigned),
                         "group": identity(group), "scores": trial})
    return rows


def _cuts(trials: list[dict]) -> dict:
    """Global calibration from the strongest of eight wrong answers. A tie cannot pass."""
    dev = [r["scores"] for r in trials if r["split"] == calibrate.CALIBRATION and r["scores"]]
    check(len(dev) >= 100)
    out = {}
    for method in METHODS:
        values = sorted((max(r[method][1:]) for r in dev), reverse=True)
        out[method] = {str(n): values[n * len(values) // 100] for n in LIMITS}
    return out


def _decision(values: list[float], cut: float) -> dict[str, bool]:
    true, wrong = values[0], max(values[1:])
    return {"first": true > wrong, "tied": true == wrong, "acceptedAbsent": wrong > cut,
            "acceptedCorrect": true > wrong and true > cut, "missedTarget": true <= cut,
            "wrongPresent": wrong > true and wrong > cut and values[1:].count(wrong) == 1}


def _report(rows: list[dict], cuts: dict) -> dict:
    shared = [x["scores"] for x in rows if x["scores"]]
    rates = {}
    for method in METHODS:
        levels = {}
        for label, cut in cuts[method].items():
            tally = Counter()
            for trial in shared:
                a = _decision(trial["raw"], cuts["raw"][label])
                b = _decision(trial[method], cut)
                tally.update({k: int(v) for k, v in b.items()})
                for k in ("acceptedAbsent", "acceptedCorrect"):
                    tally[k + "New"] += int(b[k] and not a[k])
                    tally[k + "Lost"] += int(a[k] and not b[k])
            levels[label] = dict(tally)
        rates[method] = levels
    return {"pairs": len(rows), "assessed": len(shared), "methods": rates}


def evidence(samples: dict, source: dict) -> dict:
    """Use the original calibration for the reverse arm. No new fit on the test speakers."""
    front = _trials(samples, False)
    back = _trials(samples, True)
    check(len(front) == len(back) == len(source["trials"]))
    for a, b, previous in zip(front, back, source["trials"], strict=True):
        check(all(a[k] == b[k] == previous[k] for k in ("language", "person", "split")))
        check(a["group"] == b["group"] and a["assignment"] == b["assignment"])
        if a["scores"]:
            z = previous["whole"]
            raw = a["scores"]["raw"]
            check(z is not None and raw[0] == z["match"] and max(raw[1:]) == z["strongestRival"])
    thresholds = _cuts(front)
    summary = {}
    for name, rows in (("original", front), ("reverse", back)):
        held = [r for r in rows if r["split"] == calibrate.CHECK]
        dev = [r for r in rows if r["split"] == calibrate.CALIBRATION]
        by_language = {k: _report([r for r in held if r["language"] == k], thresholds)
                       for k in sorted({r["language"] for r in held})}
        summary[name] = {"calibration": _report(dev, thresholds), "held": _report(held, thresholds),
                         "languages": by_language}
    prior = source["summary"]["views"]["whole"]
    if summary["original"]["calibration"]["assessed"] == prior["calibration"]["assessed"]:
        check(prior["cutExclusive"] == thresholds["raw"]["5"])
    summary.update(thresholds=thresholds, cohortSize=COHORT, neverGates=True, perceivedIdentity="NOT_ASSESSED")
    return {"schema": SCHEMA, "source": identity(source), "assignments": identity([front, back]), "summary": summary}
