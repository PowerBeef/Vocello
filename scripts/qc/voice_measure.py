"""Pairwise acoustic evidence. Never turn acoustic directions into perceptual labels."""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import median

import numpy as np

import quality_screen as screen
from qc import acoustics, calibrate, delivery, features, fidelity, speech_support, text_coverage
from qc.speech_cache import Cache, ROLES, check

EVALUATORS = ROLES + ("pitchA", "pitchB")
ASR = ("asrA", "asrB")


def _content(coverage: dict) -> str:
    details = list(coverage["recognizers"].values())
    if coverage["joint"] is None or not coverage["units"]:
        return delivery.UNAVAILABLE
    edits = [d["edits"] for d in details]
    if min(edits) * 2 >= coverage["units"]:
        return "dualSevere"
    if not any(edits):
        return "dualExact"
    return "dualEdited" if min(edits) else "singleEdited"


def _pitch(samples: np.ndarray, rate: int, outputs: dict) -> dict:
    if not all(role in outputs for role in ("pitchA", "pitchB")):
        return {}
    try:
        track, evidence = delivery.supported_pitch(samples, rate, outputs)
        flags = delivery.subharmonics(samples, rate, track)
    except (KeyError, TypeError, ValueError):
        return {}
    values = track.semitones[track.voiced & ~flags]
    result = {"trackerSupport": evidence, "subharmonicFrames": int(flags.sum()), "supported": len(values)}
    if len(values) >= 50 and len(values) >= .15 * len(track.f0):
        result.update(registerST=round(float(np.median(values)), 4),
                      rangeST=round(float(np.ptp(np.percentile(values, [10, 90]))), 4))
    return result


def _describe(cache: Cache, take: dict, outcome: dict, row_features: dict) -> tuple[dict, dict]:
    audio, rate = features.read_wav(take["audio"])
    seconds = len(audio) / rate
    metadata = outcome["result"]
    check(rate == 24000 and abs(seconds - metadata["durationSeconds"]) < .002)
    out = cache.read(take, seconds)
    comparison = text_coverage.compare(take["text"], take["language"], seconds, out)
    densities = {role: delivery.packing(out[role], seconds) for role in ("phones", "phonesB") if role in out}
    acoustics_summary = acoustics.analyze(audio, rate)["summary"]
    voice = out.get("speaker", {}).get("whole")
    similarity = fidelity.similarity(voice, out.get("speaker", {}).get("reference")) if "reference" in take else None
    windows = speech_support.acoustic(audio, rate, out)["speaker"]
    return {"outcome": "generated", "pcm": outcome["pcm"], "seconds": round(seconds, 5),
            "finishReason": metadata["finishReason"], "resolvedLanguage": metadata["finalModelLanguage"],
            "conditioningMode": metadata["conditioningMode"], "reference": outcome.get("reference"),
            "missing": sorted(set(EVALUATORS) - set(out)), "content": _content(comparison), "coverage": comparison,
            "phoneErrorRate": calibrate._value(row_features, "phones.per"), "packing": densities,
            "speaker": windows, "anchor": similarity, "acoustics": acoustics_summary,
            "languageAgreement": _language(out, take["language"]),
            **_pitch(audio, rate, out)}, {k: out.get(k, {}) for k in ("speaker", *ASR)} | {"seconds": seconds}


def _rank(test: list | None, key: str | int, anchors: dict, expected: int) -> dict | None:
    """A forced choice among all planned rivals. A missing rival cannot make identification easier."""
    if test is None or key not in anchors or len(anchors) != expected or expected < 2:
        return None
    scores = {k: fidelity.similarity(test, v) for k, v in anchors.items()}
    if any(v is None or not np.isfinite(v) for v in scores.values()):
        return None
    valid = {k: v for k, v in scores.items() if v is not None}
    target = valid.pop(key)
    gap = target - max(valid.values())
    return {"target": round(target, 6), "margin": round(gap, 6), "rivals": len(scores),
            "result": "correct" if gap > 1e-6 else "swapped" if gap < -1e-6 else "tie"}


def _language(outputs: dict, language: str) -> str:
    a, b = [features.asr_language(outputs.get(k, {}).get("language")) for k in ASR]
    if not a or not b:
        return delivery.UNAVAILABLE
    return "split" if a != b else "expected" if a == language else "other"


def _ngrams(text: str, language: str, width: int) -> set[tuple]:
    units = screen.normalized_units(text, language)
    return {tuple(units[i:i + width]) for i in range(len(units) - width + 1)}


def _shared(outputs: dict, seconds: float, language: str, width: int) -> set[tuple] | None:
    heard = []
    for role in ASR:
        data = outputs.get(role)
        if not data or not text_coverage.usable(data, seconds) or not data["text"].strip():
            return None
        heard.append(_ngrams(data["text"], language, width))
    return heard[0] & heard[1]


def _overlap(take: dict, output: dict, seconds: float, ref: dict, reference: dict, ref_seconds: float) -> dict:
    """Compare a reference-only phrase with what both ASRs recovered. Never return the phrases."""
    lang = ref["language"]
    width = 6 if lang in screen.CHARACTER_LANGUAGES else 3
    reading = _shared(reference, ref_seconds, lang, width)
    query = _shared(output, seconds, lang, width)
    info = {"width": width, "result": delivery.UNAVAILABLE}
    if reading is None or query is None:
        return info
    possible = (reading & _ngrams(ref["text"], lang, width)) - _ngrams(take["text"], lang, width)
    if not possible:
        return info
    matches = len(possible & query)
    return {"width": width, "assessable": len(possible), "matches": matches,
            "result": "review" if matches else "noSharedPhrase"}


def _window_ranks(output: dict, seconds: float, key: str | int, bank: dict, expected: int) -> dict | None:
    scored = []
    prior = -1.
    for row in output.get("windows") or []:
        lo, hi = row.get("start"), row.get("end")
        if not (text_coverage.valid_time(lo) and text_coverage.valid_time(hi)
                and prior < lo < hi <= seconds + .001):
            return None
        prior = lo
        if abs(hi - lo - 4.) > .001:
            continue
        rank = _rank(row.get("embedding"), key, bank, expected)
        if rank is None:
            return None
        scored.append({"start": lo, "end": hi, **rank})
    if not scored:
        return None
    return {"windows": len(scored), "counts": dict(Counter(r["result"] for r in scored)),
            "first": scored[0], "last": scored[-1], "weakestMargin": min(scored, key=lambda r: r["margin"])}


def galleries(planned: list[dict], outcomes: dict, takes: dict) -> dict:
    """Freeze enrollment IDs before choosing an embedding model. Keep absent alternatives visible."""
    choices = {}
    banks = defaultdict(dict)
    for row in planned:
        if row["id"] not in outcomes:
            continue
        if row["stage"] == "references" and row["order"] == 0:
            banks[("design", row["language"], row.get("repetition"))][row["profile"]] = row["id"]
        elif row["cell"] == "second":
            banks[row["language"]][row["speaker"]] = row["id"]
        elif row["mode"] == "clone":
            ref = outcomes[row["id"]]["reference"]
            banks[(row["refLanguage"], row["route"], row.get("repetition"))][row["profile"]] = ref
    for row in planned:
        key = row["id"]
        if key not in takes:
            continue
        if row["stage"] == "references" and row["order"] != 0:
            target, bank, size = row["profile"], banks[("design", row["language"], row.get("repetition"))], 2
        elif row["mode"] == "custom" and row["cell"] != "second":
            target, bank, size = row["speaker"], banks[row["language"]], 9
        elif row["mode"] == "clone":
            name = (row["refLanguage"], row["route"], row.get("repetition"))
            target, bank, size = row["profile"], banks[name], 2
        else:
            continue
        choices[key] = target, bank, size
    return choices


def measure(cache: Cache, planned: list[dict], outcomes: dict, takes: dict, features_by_token: dict,
            reference_takes: dict) -> dict:
    results, vectors, signals = {}, {}, {}
    for key, record in outcomes.items():
        if key not in takes:
            results[key] = {"outcome": record["outcome"]}
            continue
        take = takes[key]
        features_for_take = features_by_token[take["token"]]["features"]
        results[key], signals[key] = _describe(cache, take, record, features_for_take)
        vectors[key] = signals[key]["speaker"].get("whole")
    for key, ref in reference_takes.items():
        pcm, rate = features.read_wav(ref["audio"])
        out = cache.read(ref, len(pcm) / rate, roles=("speaker", *ASR))
        signals[key] = out | {"seconds": len(pcm) / rate}
        vectors[key] = out.get("speaker", {}).get("whole")
    choices = galleries(planned, outcomes, takes)
    for row in planned:
        key = row["id"]
        if key not in choices:
            continue
        target, identifiers, size = choices[key]
        bank = {k: vectors.get(v) for k, v in identifiers.items()}
        test = vectors.get(key)
        if row["mode"] == "clone":
            if "repetition" in row:
                from qc import crossed_clone
                labels = crossed_clone.labels_for(row, signals[key])
                results[key].update(votes="/".join(labels), sourceLabel="source" in labels)
            ref = outcomes[key]["reference"]
            results[key]["overlap"] = _overlap(takes[key], signals[key], signals[key]["seconds"],
                                                reference_takes[ref], signals[ref], signals[ref]["seconds"])
        results[key]["rank"] = _rank(test, target, bank, size)
        results[key]["windowRanks"] = _window_ranks(signals[key]["speaker"], signals[key]["seconds"],
                                                    target, bank, size)
    return results



def _count(rows: list[dict]) -> dict:
    delivered = [r for r in rows if r["outcome"] == "generated"]
    per = [r["phoneErrorRate"] for r in delivered if r.get("phoneErrorRate") is not None]
    return {"attempts": len(rows), "outcomes": dict(Counter(r["outcome"] for r in rows)),
            "content": dict(Counter(r["content"] for r in delivered)),
            "language": dict(Counter(r["languageAgreement"] for r in delivered)),
            "referenceOverlap": dict(Counter(r["overlap"]["result"] for r in delivered if "overlap" in r)),
            "takesWithWindowRank": sum(r.get("windowRanks") is not None for r in delivered),
            "withWindowRival": sum(bool(r.get("windowRanks"))
                                   and r["windowRanks"]["weakestMargin"]["result"] != "correct" for r in delivered),
            "finish": dict(Counter(r.get("finishReason") or "unknown" for r in delivered)),
            "rank": dict(Counter((r.get("rank") or {}).get("result", delivery.UNAVAILABLE) for r in delivered)),
            "inputGaps": dict(Counter(k for r in delivered for k in r.get("missing", []))),
            "availablePhoneRates": len(per), "medianPhoneErrorRate": round(median(per), 5) if per else None,
            "registerAvailable": sum("registerST" in r for r in delivered)}


def _difference(a: dict, b: dict, trait: str) -> float | None:
    """One prespecified proxy per trait. No acoustic shortcut for regional authenticity."""
    if not a.get("content") == b.get("content") == "dualExact" or trait == "accent":
        return None
    if trait == "pitch":
        x, y = a.get("registerST"), b.get("registerST")
    elif trait == "pace":
        return 100 * (a["seconds"] / b["seconds"] - 1)
    else:
        # Neither microphone gain nor periodicity independently establishes the requested style.
        key = {"energy": "medianLevelDbfs", "air": "medianNormalizedAutocorrelation"}[trait]
        x, y = a.get("acoustics", {}).get(key), b.get("acoustics", {}).get(key)
    if x is None or y is None:
        return None
    return (y - x) * (-1 if trait == "air" else 1)


def _direction(values: list) -> dict:
    measured = [v for v in values if v is not None]
    return {"planned": len(values), "available": len(measured), "unavailable": len(values) - len(measured),
            "positive": sum(v > 0 for v in measured), "negative": sum(v < 0 for v in measured),
            "zero": sum(v == 0 for v in measured), "median": round(median(measured), 5) if measured else None}


def summarize(draws: list[dict], scores: dict) -> dict:
    groups, views = defaultdict(dict), defaultdict(list)
    for row in draws:
        if row["id"] not in scores:
            continue
        data = scores[row["id"]]
        groups[row["pair"]][row["cell"]] = (row, data)
        mode = row["mode"]
        for key in (mode, row["language"] + "-" + mode, row["stage"] + "-" + mode):
            views[key].append(data)
        if mode == "clone":
            label = row["route"] + ("-cross" if row["cross"] else "-same")
            views[label].append(data)
            views[row["language"] + "-" + label].append(data)
        elif mode == "custom":
            views[mode + "-" + row["cell"]].append(data)
            views[mode + "-" + row["speaker"]].append(data)
        elif row["stage"] == "references":
            views["design-order" + str(row["order"])].append(data)
    deltas, repeats, auto = defaultdict(list), Counter(), Counter()
    for pairs in groups.values():
        if "instructed" in pairs:
            desc, b = pairs["instructed"]
            a = pairs["neutral"][1]
            direction = 2 * desc["side"] - 1
            other = pairs["auto"][1]
            auto["planned"] += 1
            if a.get("pcm") and other.get("pcm"):
                auto["deliveredPairs"] += 1
                auto["pcmIdentical"] += a["pcm"] == other["pcm"]
                auto["resolvedDifferent"] += a["resolvedLanguage"] != other["resolvedLanguage"]
        elif "0" in pairs:
            desc, b = pairs["1"]
            a = pairs["0"][1]
            direction = 1
        else:
            continue
        value = _difference(a, b, desc["trait"])
        key = desc["mode"] + "-" + desc["trait"]
        deltas[key].append(direction * value if value is not None else None)
        if "repeat" in pairs:
            repeat = pairs["repeat"][1]
            repeats["planned"] += 1
            if a.get("pcm") and repeat.get("pcm"):
                repeats["deliveredPairs"] += 1
                repeats["pcmIdentical"] += a["pcm"] == repeat["pcm"]
    return {"views": {k: _count(v) for k, v in views.items()},
            "directions": {k: _direction(v) for k, v in deltas.items()}, "repeats": dict(repeats),
            "auto": dict(auto), "perceptualQuality": delivery.UNAVAILABLE, "accentAuthenticity": delivery.UNAVAILABLE,
            "neverGates": True}
