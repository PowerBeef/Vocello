"""Measure lexical cues on checked, public natural speech. No thresholds enter the product."""
from __future__ import annotations

from collections import defaultdict
from statistics import mean, median

import numpy as np

from qc import delivery, features, instruments, korean_content, models, multimodal, prosodic_inputs as inputs, store
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.prosodic-controls/1"
ROLES = instruments.ROLES
SHIFTS = (-120, -40, 0, 40, 120)


def interval(audio: np.ndarray, f0: np.ndarray, start: float, end: float) -> tuple[float | None, float | None]:
    """A median of at least three supported 10 ms frames. Return waveform level separately."""
    if not 0 <= start < end <= len(audio)/inputs.RATE:
        return None, None
    lo, hi = np.ceil(np.array([start, end]) / delivery.STEP - 1.e-8).astype(int)
    track = f0[lo:hi]
    observed = track[np.isfinite(track)]
    pitch = float(np.median(observed)) if len(observed) >= 3 else None
    segment = audio[round(start * inputs.RATE):round(end * inputs.RATE)]
    power = float(np.mean(segment.astype(float)**2)) if len(segment) else 0.
    return pitch, float(10 * np.log10(power)) if power > 0 else None


def measure(audio: np.ndarray, f0: np.ndarray, row: dict, index: int, shift: int) -> dict:
    """Use equal slices of the marked word. A final fall may require the following context."""
    width = (row["end"] - row["start"]) / row["units"]
    onset = row["start"] + shift/1000.
    a, b = (interval(audio, f0, onset + (i + .20)*width, onset + (i + .95)*width)
            for i in (index - 1, index))
    return {key: round(x - y, 6) if x is not None and y is not None else None
            for key, x, y in zip(("pitch", "level"), a, b, strict=True)}


def _examine(rows: list, files: list, cache: Cache) -> list[dict]:
    out = []
    for row, item in zip(rows, files, strict=True):
        samples, rate = features.read_wav(item["audio"])
        check(rate == inputs.RATE and row["samples"] == len(samples))
        result = cache.read(item, len(samples)/rate, roles=ROLES)
        track, counts = delivery.supported_pitch(samples, rate, result)
        invalid = delivery.subharmonics(samples, rate, track)
        f0 = np.where(invalid, np.nan, track.semitones)
        observed = {str(i): {str(s): measure(samples, f0, row, i, s) for s in SHIFTS} for i in (1, 2)}
        out.append({**row, "periodicity": counts, "rejected": int(invalid.sum()), "observed": observed})
    return out


def _paired(rows: list[dict]) -> list[dict]:
    groups, labels = defaultdict(list), defaultdict(set)
    for r in rows:
        groups[r["speaker"], r["context"]].append(r)
        labels[r["context"]].add(r["label"])
    out = []
    for (speaker, context), group in sorted(groups.items()):
        # For 1 vs 2 use the first boundary. For 2 vs no fall use the second.
        boundary = min(i for i in labels[context] if i)
        other, = labels[context] - {boundary}
        pair = [[r for r in group if r["label"] == value] for value in (boundary, other)]
        if not all(pair):
            continue
        effects = {}
        for metric in ("pitch", "level"):
            shifts = {}
            for s in SHIFTS:
                # Never substitute a different subset of recordings when the marked interval moves.
                values = [[r["observed"][str(boundary)][str(s)][metric] for r in half] for half in pair]
                shifts[str(s)] = (median(values[0]) - median(values[1])
                                  if not any(None in side for side in values) else None)
            effects[metric] = shifts
        out.append({"speaker": speaker, "lexical": group[0]["lexical"], "pair": f"{boundary}-{other}", **effects})
    return out


def _direction(values: list) -> dict:
    return {"pairs": len(values), "higher": sum(v > 0 for v in values), "ties": sum(v == 0 for v in values),
            "median": float(median(values)) if values else None}


def _paired_summary(items: list[dict]) -> dict:
    result: dict = {"eligible": len(items)}
    for key in ("pitch", "level"):
        observed = [r for r in items if r[key]["0"] is not None]
        paired = [r for r in observed if None not in r[key].values()]
        result[key] = {"all": _direction([r[key]["0"] for r in observed]),
                       "shifts": {str(s): _direction([r[key][str(s)] for r in paired]) for s in SHIFTS}}
        for group in ("speaker", "lexical"):
            members = defaultdict(list)
            for r in observed:
                members[r[group]].append(r[key]["0"])
            result[key][group] = _direction([median(vals) for vals in members.values()])
    return result


def partition(rows: list[dict]) -> tuple[list, list]:
    """Use disjoint halves of speakers and forms. Mixed cases inform only the separate within-speaker comparison."""
    bins = {}
    for key in ("speaker", "lexical"):
        ordered = sorted({r[key] for r in rows}, key=lambda item: identity([SCHEMA, key, item]))
        bins[key] = set(ordered[:len(ordered)//2])

    def include(train: bool) -> list:
        return [r for r in rows if all((r[k] in ids) == train for k, ids in bins.items())]

    return include(True), include(False)


def _accuracy(positive: list[float], negative: list[float], cut: float) -> dict:
    check(bool(positive and negative))
    tp = sum(x > cut for x in positive)
    tn = sum(x <= cut for x in negative)
    return {"positive": len(positive), "negative": len(negative), "correctPositive": tp, "correctNegative": tn,
            "balanced": .5 * (tp/len(positive) + tn/len(negative))}


def _decide(rows: list, metric: str, cut: float | None) -> dict:
    """Distinguish first position from all other labels on a single recording."""
    sides = [[r["observed"]["1"]["0"][metric] for r in rows if (r["label"] == 1) == yes] for yes in (True, False)]
    x, y = ([v for v in side if v is not None] for side in sides)
    check(bool(x and y))
    if cut is None:
        candidates = sorted(set([0., *x, *y]))
        cut = max(candidates, key=lambda z: (_accuracy(x, y, z)["balanced"], -abs(z), -z))
    auc = mean(.5 if a == b else float(a > b) for a in x for b in y)
    return {"cut": cut, "auc": auc, "zero": _accuracy(x, y, 0.), "frozen": _accuracy(x, y, cut),
            "missing": len(rows) - len(x) - len(y)}


def analyze_language(rows: list[dict]) -> dict:
    pairs = _paired(rows)
    contexts = len({(r["speaker"], r["context"]) for r in rows})
    fit, test = partition(rows)
    trials = {}
    for key in ("pitch", "level"):
        reference = _decide(fit, key, None)
        trials[key] = {"development": reference, "check": _decide(test, key, reference["cut"])}
    return {"clips": len(rows), "groups": contexts, "missingContrast": contexts-len(pairs),
            "complete": _paired_summary(pairs),
            "byContrast": {k: _paired_summary([r for r in pairs if r["pair"] == k])
                           for k in sorted({r["pair"] for r in pairs})},
            "disjoint": trials, "other": len(rows) - len(fit) - len(test),
            "fit": len(fit), "check": len(test), "split": identity([[v["name"] for v in part] for part in (fit, test)])}


def analyze(layout: store.Layout, source: str, session: str, step: str, *,
            abx_session: str | None = None, measure_abx: bool = False,
            word_session: str | None = None, measure_words: bool = False) -> dict:
    check((word_session is None and not measure_words) or (bool(word_session) and bool(abx_session)
          and not measure_abx and word_session not in (source, session, abx_session)))
    check((abx_session is None and not measure_abx) or
          (bool(abx_session) and step == "report" and abx_session not in (source, session)))
    folder = multimodal.session_dir(layout, session)
    path = folder / "prosodic.json"
    check(step in ("prepare", "score", "report") and path.resolve() == path.absolute())
    operation = "prosodic-controls" if step != "report" or measure_abx or measure_words else "cache-only"
    with locked(layout, operation=operation) as head:
        check(path.is_file() if step == "report" else not path.exists())
        manifest, files = inputs.records(layout, source, folder, head, step=step)
        if step == "prepare":
            return {"pins": manifest["pins"], "inputs": identity(manifest), "counts": manifest["counts"],
                    "neverGates": True}
        cache = Cache(layout, ("asrA", "asrB", *ROLES))
        counts = {}
        if step == "score":
            verified = models.verify_models(layout, [cache.evaluators[k] for k in ROLES])
            check(bool(verified) and all(v["status"] == "ok" for v in verified))
            counts = korean_content._evaluate(layout, cache, ROLES, files)
        measured = _examine(manifest["rows"], files, cache)
        summary = {"languages": {k: analyze_language([r for r in measured if r["language"] == k]) for k in inputs.TABLES},
                   "neverGates": True, "generatedAccuracy": "NOT_ASSESSED"}
        record = {"schema": SCHEMA, "inputs": identity(manifest), "cache": identity(cache.digests),
                  "runners": {k: cache.runners[k] for k in ROLES}, "rows": measured, "summary": summary}
        if step == "score":
            store.write_json_atomic(path, {"commit": head, "analysis": record, "work": counts})
        else:
            check(identity(record) == identity(store.read_json(path)["analysis"]))
            if abx_session is not None:
                from qc import prosodic_abx
                return prosodic_abx.analyze_locked(layout, folder, abx_session, head, record, manifest["rows"],
                                                    measure=measure_abx, word_session=word_session,
                                                    measure_words=measure_words)
        return summary
