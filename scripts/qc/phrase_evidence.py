"""Locate the latest shared words before comparing local Clone speaker embeddings."""
from __future__ import annotations

from dataclasses import dataclass
import math

from lib.language_metrics import (
    PRODUCT_LANGUAGES, WORD_BOUNDARY_SPAN_LIMIT, primary_accuracy_metric, scoring_units,
)
from qc import speech_support, text_coverage

# Single short controls only. Do not hunt for a matching utterance in a project.
_MAX_WORDS = 128
_MIN_SECONDS = 1.5


@dataclass(frozen=True)
class _Track:
    first: list[str]
    timed: list[str]
    starts: dict[int, float]
    ends: dict[int, float]
    support: list[bool]
    regrouped: bool


def _unique(sequence: list[str], part: list[str]) -> int | None:
    hits = [i for i in range(len(sequence) - len(part) + 1) if sequence[i:i + len(part)] == part]
    return hits[0] if len(hits) == 1 else None


def _track(language: str, seconds: float, outputs: dict) -> _Track | None:
    def units(text: str) -> list[str]:
        return scoring_units(text, language)[0]

    if not text_coverage.valid_time(seconds) or seconds > 60 or not isinstance(outputs, dict):
        return None
    if not all(text_coverage.usable(outputs.get(key), seconds) for key in ("asrA", "asrB")):
        return None
    first = units(outputs["asrA"]["text"])
    second = outputs["asrB"]
    timed = units(second["text"])
    words = second.get("words")
    if not words or not all(0 < len(row) <= _MAX_WORDS for row in (first, timed)):
        return None
    # Never invent a time inside a word. Place ticks at fragment boundaries in
    # the normalized character stream, then intersect them with word boundaries.
    fragments: list[str] = []
    starts, ends = {}, {}
    offset, previous = 0, 0.0
    for item in words:
        if not isinstance(item.get("text"), str) or not previous <= item["start"] < item["end"] <= seconds:
            return None
        previous = item["end"]
        tokens = units(item["text"])
        if tokens:
            starts[offset] = item["start"]
            fragments.extend(tokens)
            offset += sum(map(len, tokens))
            ends[offset] = previous
    if fragments != timed:
        # Whisper strips whitespace from fragments. Only rejoin literal
        # characters. Never repair a mismatch by substituting the target text.
        literal = "".join("".join(item["text"].split()) for item in words)
        if literal != "".join(second["text"].split()) or "".join(fragments) != "".join(timed):
            return None
    offsets = [0]
    for word in timed:
        offsets.append(offsets[-1] + len(word))
    boundaries = [i for i, offset in enumerate(offsets) if offset in starts or offset in ends]
    if fragments != timed:
        cuts, size = {}, 0
        for i, token in enumerate(fragments, 1):
            size += len(token)
            cuts[size] = i
        cuts[0] = 0
        for left, right in zip(boundaries, boundaries[1:]):
            if max(right - left, cuts[offsets[right]] - cuts[offsets[left]]) > WORD_BOUNDARY_SPAN_LIMIT:
                return None
    if not all(speech_support.track(outputs.get(k, {}), seconds) for k in ("phones", "phonesB")):
        return None
    mask = speech_support.phone_mask(outputs, math.ceil(seconds / speech_support.HOP))
    return _Track(first, timed, {i: starts[o] for i, o in enumerate(offsets) if o in starts},
                  {i: ends[o] for i, o in enumerate(offsets) if o in ends}, mask.tolist(), fragments != timed)


def _region(track: _Track, words: list[str]) -> dict | None:
    a = _unique(track.first, words)
    b = _unique(track.timed, words)
    if a is None or b is None:
        return None
    start, end = track.starts.get(b), track.ends.get(b + len(words))
    if start is None or end is None or end - start < _MIN_SECONDS - 1e-9:
        return None
    bins = track.support[math.floor(start / speech_support.HOP):math.ceil(end / speech_support.HOP)]
    if not bins or sum(bins) / len(bins) < speech_support.SCREEN["lowWindowPhoneFraction"]:
        return None
    return {"start": start, "end": end, "phoneFraction": sum(bins) / len(bins),
            "final": a + len(words) == len(track.first) and b + len(words) == len(track.timed)}


def shared_phrase(text: str, language: str, baseline: tuple[float, dict], candidate: tuple[float, dict]) -> dict:
    """Given verified same-request controls, return positions only, never a verdict.

    Look for two or more consecutive requested words occurring exactly once
    in all four transcripts. Prefer latest end, then shortest qualifying span.
    Keep strict and rejoined timing separate. A shared phrase can precede a
    missing ending. The caller must never count an earlier span as an ending.
    """
    if (not isinstance(language, str) or language not in PRODUCT_LANGUAGES
            or primary_accuracy_metric(language) != "wordErrorRate"
            or not isinstance(text, str)):
        raise ValueError("a word-language target is required")
    expected = scoring_units(text, language)[0]
    if not 0 < len(expected) <= _MAX_WORDS:
        raise ValueError("expected a short control")
    left, right = (_track(language, *arm) for arm in (baseline, candidate))
    result: dict = {"neverGates": True, "units": len(expected), "timing": None, "phrase": None}
    if left is None or right is None:
        return result
    result["timing"] = "regrouped" if left.regrouped or right.regrouped else "strict"
    for end in range(len(expected), 1, -1):
        for start in range(end - 2, -1, -1):
            part = expected[start:end]
            if _unique(expected, part) is None:
                continue
            x, y = _region(left, part), _region(right, part)
            if x is not None and y is not None:
                result["phrase"] = {"start": start, "end": end, "regions": [x, y],
                                    "final": end == len(expected) and x["final"] and y["final"]}
                return result
    return result


def paired_edges(text: str, language: str, baseline: tuple[float, dict], candidate: tuple[float, dict]) -> dict:
    """Locate disjoint openings and endings plus fixed-duration sensitivity windows.

    Require exact word boundaries. Never use a shared interior phrase as
    an edge. Fixed windows start with the opening or end with the ending,
    and may cut a word on the inner side. Only full phrases match words.
    """
    result = shared_phrase(text, language, baseline, candidate)
    result.update(opening=None, fixed=None)
    last = result["phrase"]
    if result["timing"] != "strict" or not last or not last["final"] or last["start"] < 2:
        return result
    expected = scoring_units(text, language)[0]
    left, right = (_track(language, *arm) for arm in (baseline, candidate))
    if left is None or right is None:
        return result
    for n in range(2, last["start"] + 1):
        words = expected[:n]
        if any(_unique(seq, words) != 0 for seq in (expected, left.first, left.timed, right.first, right.timed)):
            continue
        first, second = _region(left, words), _region(right, words)
        if first is None or second is None:
            continue
        regions = [first, second]
        edges = list(zip(regions, last["regions"], strict=True))
        if any(start["end"] > end["start"] for start, end in edges):
            continue
        result["opening"] = {"start": 0, "end": n, "regions": regions}
        result["fixed"] = [
            {"opening": [a["start"], a["start"] + _MIN_SECONDS],
             "ending": [b["end"] - _MIN_SECONDS, b["end"]]} for a, b in edges
        ]
        break
    return result
