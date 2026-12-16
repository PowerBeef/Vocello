"""Local waveform witnesses. Preserve every event rather than only the largest in a file.

This is a private instrument check, not a change to the online guard, event thresholds or a QC lane.
"""
from __future__ import annotations

from collections import Counter, defaultdict

import numpy as np

from qc import features, fleurs, multimodal, repeat_controls, store, voice_matrix, wave_controls
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.waveform-events/1"
LEVELS = {"mild": .85, "hard": .65, "strong": .4}


def _cuts(x: np.ndarray, rate: int) -> list[tuple[int, int]]:
    """Require nearby energy on both sides of a quiet interval. Ignore padding and a soft fade."""
    quiet = np.abs(x) < .0005
    edges = np.diff(quiet.view(np.int8), prepend=0, append=0)
    starts, ends = np.flatnonzero(edges > 0), np.flatnonzero(edges < 0)
    width = rate // 100
    eligible = (starts >= width) & (ends <= len(x) - width) & (ends - starts >= rate // 50)
    result = []

    def close(segment: np.ndarray) -> bool:
        power = segment ** 2
        level = float(np.mean(power))
        return level >= 1.e-5 and float(np.mean(power[:rate // 1000])) >= .08 * level

    for left, right in zip(starts[eligible], ends[eligible], strict=True):
        if close(x[left - width:left][::-1]) and close(x[right:right + width]):
            result.append((int(left), int(right)))
    return result


def _impulses(x: np.ndarray, rate: int) -> list[int]:
    """An isolated excursion must dominate its neighboring curvature, including in noisy speech."""
    peak = float(np.max(np.abs(x)))
    second = np.abs(np.diff(x, n=2))
    choices = ((second[1:-1] > max(.12, .45 * peak)) & (second[1:-1] >= second[2:])
               & (second[1:-1] > second[:-2]))
    candidates = np.flatnonzero(choices) + 1
    width = round(.002 * rate)
    positions = []
    for k in candidates[(candidates >= width) & (candidates + width < len(second))]:
        nearby = np.concatenate((second[k - width:k - 1], second[k + 2:k + width + 1]))
        if second[k] > 2.5 * np.max(nearby) and second[k] ** 2 > 64. * np.mean(nearby ** 2):
            positions.append(int(k + 1))
    return positions


def _at(intervals: list[tuple[int, int]], start: int, n: int) -> bool:
    return any(wave_controls._overlap({"start": a, "end": b}, start, n) for a, b in intervals)


def _probe(samples: np.ndarray, rate: int) -> dict:
    """Preserve digital values in the clean arm. Only synthetic interventions change samples."""
    check(samples.ndim == 1 and bool(np.isfinite(samples).all()) and rate in (16000, 24000))
    if len(samples) < round(.08 * rate) * 8 or np.max(np.abs(samples)) < .0005:
        return {"unavailable": True}
    x = samples.astype(np.float64)
    try:
        start = wave_controls._interior(x, rate)
    except multimodal.MultimodalError:
        return {"unavailable": True}
    count = round(.08 * rate)
    middle = start + count // 2
    stop = start + count
    check(start > 0 and stop < len(x))
    peak = float(np.max(np.abs(x)))
    u = x / peak
    out: dict[str, int | bool] = {"plateau": wave_controls._plateau(x) >= 3, "nearFull": peak >= .999}
    for tag, level in LEVELS.items():
        # Compare once-quantized PCM at the same final peak, regardless of input amplitude.
        limited = np.rint(np.clip(u, -level, level) * (16384 / level))
        out[tag] = wave_controls._plateau(limited) >= 3
    out["gain"] = wave_controls._plateau(np.rint(u * 16384)) >= 3
    intervals = _cuts(x, rate)
    out["cuts"] = len(intervals)
    out["impulses"] = len(_impulses(x, rate))
    out["attenuatedImpulses"] = len(_impulses(u * .5, rate))
    for label, n, offset in (("drop", count, start), ("gap", round(.6 * rate), middle)):
        end = stop if label == "drop" else offset
        inserted = np.concatenate((x[:offset], np.zeros(n), x[end:]))
        out[label] = _at(_cuts(inserted, rate), offset, n)
        out[label + "Soft"] = _at(_cuts(_fade(inserted, rate, offset, n), rate), offset, n)
    for tag, height in (("spike", .95), ("quietSpike", .25)):
        damaged = u * .5
        damaged[middle] = -height if x[middle] > 0 else height
        out[tag] = any(abs(k - middle) <= .005 * rate for k in _impulses(damaged, rate))
    return out


def _fade(samples: np.ndarray, rate: int, offset: int, count: int) -> np.ndarray:
    """Same gap, now with a gradual 30 ms fade on either side."""
    w = round(.03 * rate)
    check(offset >= w and len(samples) >= offset + count + w)
    y = samples.copy()
    ramp = np.sin(np.linspace(0., np.pi / 2, w)) ** 2
    y[offset - w:offset] *= ramp[::-1]
    y[offset + count:offset + count + w] *= ramp
    return y


def _report(data: list[dict]) -> dict:
    valid = [r for r in data if not r.get("unavailable")]
    flags = ("nearFull", "plateau", "mild", "hard", "strong", "gain", "drop", "gap", "spike",
             "dropSoft", "gapSoft", "quietSpike", "cuts", "impulses")
    counts = {k: sum(bool(r[k]) for r in valid) for k in flags}
    counts["attenuatedImpulses"] = sum(bool(r["attenuatedImpulses"]) for r in valid)
    return {"attempts": len(data), "assessed": len(valid), "unavailable": len(data) - len(valid), **counts}


def analyze(layout: store.Layout, source: str, signals: str, voices: str, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "events.json"
    check(path.absolute() == path.resolve() and (not create or not folder.exists()))
    with locked(layout, operation="waveform-events" if create else "cache-only") as head:
        archive = {}
        plan = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, archive)
        study = multimodal.session_dir(layout, signals) / "study.json"
        controls, pins = repeat_controls.public_rows(layout, Cache(layout, repeat_controls.ASR), study)
        rows, skipped = [], Counter()
        groups = defaultdict(list)

        def measure(take: dict, cohort: str) -> None:
            check(store.audio_sha256(take["audio"]) == take["audioSHA256"])
            row = _probe(*features.read_wav(take["audio"]))
            groups[cohort].append(row)
            rows.append({"cohort": cohort, "language": take["language"], "source": take["audioSHA256"], **row})

        for item in controls["held"]:
            cohort = "earlier" if item["language"] in fleurs.LANGUAGES.values() else "other"
            measure(item, cohort)
        for stage in archive.values():
            for name, outcome in stage["outcomes"].items():
                if outcome["outcome"] != "generated":
                    skipped[outcome["outcome"]] += 1
                else:
                    measure(stage["takes"][name], "generated")
        check(set(groups) == {"earlier", "other", "generated"}
              and len(groups["earlier"]) == 2 * fleurs.PER_SPLIT and sum(skipped.values()) + len(groups["generated"]) == 620)
        summary = {"studies": {k: _report(group) for k, group in groups.items()}, "skipped": dict(skipped),
                   "languages": {k: _report([r for r in rows if r["language"] == k and r["cohort"] != "generated"])
                                 for k in store.LANGUAGES},
                   "neverGates": True, "severity": "NOT_ASSESSED", "audibility": "NOT_ASSESSED"}
        result = {"schema": SCHEMA, "records": rows, "source": pins, "panel": identity(plan), "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
