"""Locate shared losses on retained Korean sections. Never use these observations to choose EOS."""
from __future__ import annotations

from collections.abc import Callable
import re

import quality_screen as screen
from qc import korean_endings, korean_omissions, text_coverage as tc


def _words(sentence: str) -> list[tuple[int, int]]:
    """Offsets in the original sentence. Keep each whitespace-delimited word intact."""
    result = []
    rebuilt = []
    for part in re.finditer(r"\S+", sentence):
        units = screen.normalized_units(part.group(), "korean")
        if units:
            result.append(part.span())
            rebuilt.extend(units)
    if not result or rebuilt != screen.normalized_units(sentence, "korean"):
        raise ValueError("undefined Korean word partition")
    return result


def phone_cuts(sentence: str, reading: Callable[[str], list[str] | None]) -> list[int | None]:
    """Map word cuts into a broad phone sequence. The caller supplies a private cache lookup.

    A word count alone cannot pair a Korean spelling with its G2P segments.
    Require both original fragments to reconstruct the sentence pronunciation.
    Withhold a word if either of its boundaries is missing.
    """
    words = _words(sentence)
    full = reading(sentence)
    unavailable: list[int | None] = [None] * (len(words) + 1)
    if not full:
        return unavailable
    cuts: list[int | None] = [0]
    for start, _ in words[1:]:
        left, right = reading(sentence[:start].strip()), reading(sentence[start:].strip())
        cuts.append(len(left) if left and right and left + right == full else None)
    cuts.append(len(full))
    present = [v for v in cuts if v is not None]
    if any(a >= b for a, b in zip(present, present[1:])):
        return unavailable
    return cuts


def localize(text: str, seconds: float, outputs: dict | None) -> dict:
    """Count only unavoidable edits under both complete alignments. Return positions, never strings.

    The suffix length is in normalized units. It may start inside a word.
    One ambiguous unit can break the suffix even with extensive losses before it.
    """
    if not isinstance(text, str) or not tc.valid_time(seconds) or seconds <= 0:
        raise ValueError("invalid Korean recording")
    target = screen.normalized_units(text, "korean")
    if not 0 < len(target) <= tc.MAX_UNITS:
        raise ValueError("invalid Korean section")
    result: dict = {"neverGates": True, "units": len(target), "observations": None}
    if not isinstance(outputs, dict):
        return result
    paths = []
    for role in ("asrA", "asrB"):
        out = outputs.get(role)
        if not isinstance(out, dict) or not tc.usable(out, seconds):
            return result
        try:
            paths.append(tc.Alignment(target, screen.normalized_units(out["text"], "korean")))
        except ValueError:
            return result
    masks = list(zip(paths[0].options, paths[1].options, strict=True))
    absent = [i for i, (a, b) in enumerate(masks) if not (a | b) & tc.MATCH]
    deleted = [i for i, (a, b) in enumerate(masks) if a == b == tc.DELETE]
    substitutions = [i for i, (a, b) in enumerate(masks) if a == b == tc.SUBSTITUTE]
    first = len(target)
    for i in reversed(deleted):
        if i != first - 1:
            break
        first -= 1
    rows = []
    cursor = 0
    for j, piece in enumerate(korean_omissions._parts(text)):
        for k, (a, b) in enumerate(_words(piece)):
            end = cursor + len(screen.normalized_units(piece[a:b], "korean"))
            segment = masks[cursor:end]
            rows.append({"sentence": j, "word": k, "start": cursor, "end": end,
                         "matched": segment.count((tc.MATCH, tc.MATCH)),
                         "unsupported": sum(not (x | y) & tc.MATCH for x, y in segment),
                         "substituted": segment.count((tc.SUBSTITUTE, tc.SUBSTITUTE)),
                         "deleted": segment.count((tc.DELETE, tc.DELETE)),
                         "bounds": [path.bounds(cursor, end)["deletions"] for path in paths]})
            cursor = end
    if cursor != len(target):
        raise ValueError("incomplete Korean alignment")
    result["observations"] = {"unmatched": absent, "deleted": deleted, "substituted": substitutions,
                              "suffix": len(target) - first, "words": rows}
    return result


def prefix_costs(words: list[list[str]], heard: list[str]) -> dict:
    """Compare every whole-word prefix to the *entire* ASR or phone track.

    Index by the number of words retained, including zero. Keep every tie.
    The best prefix can miss words even on a complete reading.
    """
    costs = [len(heard), *reversed(korean_endings._costs([], words, [], heard))]
    lowest = min(costs)
    return {"neverGates": True, "best": [i for i, cost in enumerate(costs) if cost == lowest],
            "full": costs[-1], "delta": costs[-1] - lowest, "all": costs}
