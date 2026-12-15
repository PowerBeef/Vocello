"""Audit the four retained Built-in excerpt pairs, with no playback, new media or network use."""
from __future__ import annotations

import hashlib
from pathlib import Path
import wave

import numpy as np

from qc import korean_content, speech_support, store
from qc.speech_cache import check, identity

# (one-based project, one-based section, recipe) fixed before the two-order pilot.
PILOT = ((2, 1, "middle"), (4, 2, "end"), (5, 1, "end"), (7, 1, "middle"))
RATE = 24_000
SIZE = RATE * 16
HOP = RATE // 50
GUARD = 3 * HOP
FLOOR = -45
MAX_ADDED = 2 * RATE


def _edge(pcm: np.ndarray, position: int, trim: int, frames: int, tracks: dict) -> dict:
    if position in (0, len(pcm)):
        return {"status": "originalEdge"}
    pos = position - trim
    if not GUARD <= pos <= frames - GUARD or not GUARD <= position <= len(pcm) - GUARD:
        return {"status": "unknown"}
    touched, near = [], []
    for role in korean_content.ROLES:
        # Phone observations are relative to the verified *assembled* interval.
        rows = tracks[role]["phones"]
        touched.append(any(p["start"] <= pos / RATE <= p["end"] for p in rows))
        near.append(any(p["start"] < (pos + GUARD) / RATE and (pos - GUARD) / RATE < p["end"] for p in rows))
    samples = pcm[position - GUARD:position + GUARD].reshape(-1, HOP)
    peak = float(10 * np.log10(max(float(np.square(samples, dtype=float).mean(axis=1).max()), 1e-12)))
    return {"touching": touched, "guard": near, "loudestDBFS": round(peak, 2),
            "status": "hold" if any(near) or peak >= FLOOR else "clear"}


def _window(pcm: np.ndarray, trim: int, frames: int, tracks: dict, recipe: str) -> dict:
    check(pcm.ndim == 1 and bool(np.isfinite(pcm).all()) and len(pcm) >= SIZE and 0 <= trim < trim + frames <= len(pcm)
          and recipe in ("middle", "end") and all(speech_support.track(tracks.get(k, {}), frames / RATE)
                                                  for k in korean_content.ROLES))
    offset = (len(pcm) - SIZE) // 2 if recipe == "middle" else len(pcm) - SIZE
    def edges(at: int) -> list[dict]:
        return [_edge(pcm, x, trim, frames, tracks) for x in (at, at + SIZE)]

    def clear(pair: list[dict]) -> bool:
        return all(v["status"] in ("clear", "originalEdge") for v in pair)

    initial = edges(offset)
    # Do not trim an ending or change the length. For middle excerpts, retain
    # at least the central 14 s. Resolve equally close options toward earlier audio.
    shift = 0 if clear(initial) else None
    if shift is None and recipe == "middle":
        for distance in range(HOP, RATE + 1, HOP):
            for change in (-distance, distance):
                pos = offset + change
                if 0 <= pos <= len(pcm) - SIZE and clear(edges(pos)):
                    shift = change
                    break
            if shift is not None:
                break
    return {"offset": offset, "original": initial, "clear": clear(initial), "suggestedShiftFrames": shift}


def _extensions(pcm: np.ndarray, trim: int, frames: int, tracks: dict, offset: int) -> tuple[set[int], set[int]]:
    # Search outwards only. No padding, gain change, shortening or movement
    # of an original ending. Unknown coverage is never considered a gap.
    def side(pos: int, sign: int) -> set[int]:
        return {n for n in range(0, MAX_ADDED + 1, HOP) if 0 <= pos + sign * n <= len(pcm)
                and _edge(pcm, pos + sign * n, trim, frames, tracks)["status"] in ("clear", "originalEdge")}
    return side(offset, -1), side(offset + SIZE, 1)


def _match(options: list[tuple[set[int], set[int]]]) -> dict | None:
    """Shortest common duration, then nearest to centered, then earlier."""
    check(len(options) == 2)
    for added in range(0, MAX_ADDED + 1, HOP):
        margins = []
        for left, right in options:
            possible = [v for v in left if added - v in right]
            if not possible:
                break
            lead = min(possible, key=lambda v: (abs(2 * v - added), -v))
            margins.append({"before": lead, "after": added - lead})
        if len(margins) == 2:
            return {"frames": SIZE + added, "addedFrames": margins}
    return None


def _read(path: Path, meta: dict, trim: int, frames: int, tracks: dict,
          recipe: str) -> tuple[dict, tuple[set[int], set[int]]]:
    check(store.audio_sha256(path) == meta["wavSHA256"])
    with wave.open(str(path), "rb") as wav:
        check(wav.getparams()[:4] == (1, 2, RATE, meta["frames"]))
        raw = wav.readframes(meta["frames"])
    check(len(raw) == 2 * meta["frames"])
    pcm = np.frombuffer(raw, dtype="<i2").astype(float) / 32768
    window = _window(pcm, trim, frames, tracks, recipe)
    start = window["offset"]
    digest = hashlib.sha256(raw[2 * start:2 * (start + SIZE)]).hexdigest()
    return ({**window, "inputSHA256": meta["wavSHA256"], "excerptSHA256": digest},
            _extensions(pcm, trim, frames, tracks, start))


def audit(plan: dict, paired: list, content: korean_content.Sections) -> dict:
    check(len(paired) == len(plan["pairs"]) == len(PILOT))
    rows = []
    for (number, section, mode), pair, planned in zip(PILOT, paired, plan["pairs"], strict=True):
        check(number == planned["ordinal"] + 1)
        results, options = [], []
        j = section - 1
        for arm, original in zip(("control", "noise"), pair, strict=True):
            source = original.saved
            item = source.snapshot["saved"][j]
            frames, tracks = content.tracks[arm, number - 1, j]
            step = source.document["assembly"]["segments"][j]
            span = step["contentOutputRange"]
            check(span["upperBound"] - span["lowerBound"] == frames)
            result, margins = _read(source.paths[j], item, step["trimmedLeadingFrames"], frames, tracks, mode)
            results.append(result)
            options.append(margins)
        rows.append({"project": number, "section": section, "mode": mode, "originals": results,
                     "outwardPair": _match(options),
                     "bothClear": all(v["clear"] for v in results),
                     "bothHaveOption": all(v["suggestedShiftFrames"] is not None for v in results)})
    return {"schema": "vocello.qc.korean-cuts/1", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
            "contentSHA256": identity(content.analysis), "planSHA256": identity(plan), "rows": rows,
            "guardMS": 60, "floorDBFS": FLOOR, "lengthSeconds": 16, "maxMiddleShiftSeconds": 1,
            "maxExtraFrames": MAX_ADDED, "sampleRate": RATE}
