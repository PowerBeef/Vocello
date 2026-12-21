"""Compare readings and inspect a required phone on both tracks. Development evidence only."""
from __future__ import annotations

from collections.abc import Callable
from functools import lru_cache
from math import fsum, inf, isclose
from pathlib import Path

from lib.language_metrics import PRODUCT_LANGUAGES
from qc import phones, speech_support, text_coverage


def _hypothesis(record: dict, language: str) -> tuple[list[str], list[bool]]:
    """Keep the optional flags when narrowing, expanding or dropping phones."""
    if not isinstance(record, dict):
        raise ValueError("invalid reading")
    values = record.get("phones")
    words = record.get("words")
    if (not isinstance(values, list) or not values or not isinstance(words, list)
            or not all(isinstance(p, str) and p.strip() for p in values)):
        raise ValueError("invalid reading")
    flags: list[bool] = []
    for word in words:
        if not isinstance(word, dict) or not isinstance(word.get("phones"), list):
            raise ValueError("invalid reading word")
        part = word["phones"]
        optional = word.get("optional", [])
        if (values[len(flags):len(flags) + len(part)] != part or not isinstance(optional, list)
                or any(type(i) is not int or not 0 <= i < len(part) for i in optional)):
            raise ValueError("inconsistent reading word")
        flags.extend(i in optional for i in range(len(part)))
    if len(flags) != len(values):
        raise ValueError("incomplete reading")
    sequence, owners = phones.normalize_with_owners(values, language=language)
    if not sequence or all(flags[i] for i in owners):
        raise ValueError("no required sounds")
    return sequence, [flags[i] for i in owners]


def contrast(language: str, seconds: float, outputs: dict, alternative: dict, model_dir: Path) -> dict:
    """Compare two G2P hypotheses on the same two phone tracks.

    Supply complete readings differing only at the intended site. A lower
    unnormalized alignment cost favors that hypothesis. Dividing by each
    hypothesis length would give an advantage to longer alternatives.
    A direction is descriptive, never a pronunciation verdict.
    """
    if (not isinstance(language, str) or language not in PRODUCT_LANGUAGES
            or not text_coverage.valid_time(seconds) or not 0 < seconds <= 60):
        raise ValueError("expected a short recording in a supported language")
    result: dict = {"neverGates": True, "direction": None, "deltas": None}
    if not isinstance(outputs, dict) or not outputs.get("g2p") or not alternative:
        return result
    base, other = (_hypothesis(g, language) for g in (outputs["g2p"], alternative))
    result["equivalent"] = base == other
    roles = ("phones", "phonesB")
    if not all(speech_support.track(outputs.get(r, {}), seconds) for r in roles):
        return result
    distance, source = phones.default_distance(model_dir)
    if source != "panphon":
        return result
    deltas = []
    for role in roles:
        track = phones.recognized_phones(outputs[role]["phones"], language=language)
        if (not track or max(len(base[0]), len(other[0]), len(track)) > text_coverage.MAX_UNITS
                or max(len(base[0]), len(other[0])) * len(track) > text_coverage.MAX_CELLS):
            return result
        costs = []
        for seq, flags in (base, other):
            ops = phones.align(seq, track, distance=distance, optional=flags)
            # Alignment reports round each substitution for display. Re-evaluate
            # those terms before summing so a rounding artifact cannot win.
            costs.append(fsum(distance(op["expected"], op["recognized"]) if op["op"] == "sub"
                              else op["cost"] for op in ops))
        deltas.append(round(costs[1] - costs[0], 6))
    result["deltas"] = deltas
    result["direction"] = ("equivalent" if base == other else "target" if min(deltas) > 0
                           else "alternative" if max(deltas) < 0 else "inconclusive")
    return result


def _site_operations(expected: list[str], optional: list[bool], heard: list[str], index: int,
                     distance: Callable[[str, str], float]) -> list[str]:
    """Retain all optimal ways to cross one required phone, using the costs in phones.align."""
    # The surrounding phones may realign. A deletion consumes no heard phone and
    # a match or substitution consumes exactly one. Both allow adjacent insertions.
    cost = lru_cache(maxsize=8192)(distance)

    def frontier(positions: range, track: list[str]) -> list[float]:
        previous = [float(i) for i in range(len(track) + 1)]
        for i in positions:
            deletion = 0.0 if optional[i] else 1.0
            row = [previous[0] + deletion]
            for j, phone in enumerate(track):
                row.append(min(row[-1] + 1.0, previous[j + 1] + deletion,
                               previous[j] + cost(expected[i], phone)))
            previous = row
        return previous

    left = frontier(range(index), heard)
    right = frontier(range(len(expected) - 1, index, -1), heard[::-1])[::-1]
    best = {"match": inf, "sub": inf,
            "delete": min(x + 1.0 + y for x, y in zip(left, right, strict=True))}
    target = expected[index]
    for j, phone in enumerate(heard):
        op = "match" if target == phone else "sub"
        best[op] = min(best[op], left[j] + cost(target, phone) + right[j + 1])
    minimum = min(best.values())
    return [op for op, value in best.items() if isclose(value, minimum, abs_tol=1e-9)]


def site_operations(language: str, seconds: float, outputs: dict, index: int, model_dir: Path) -> dict:
    """Inspect one *normalized* G2P position on both tracks, independently of any alternative.

    The cheaper of two whole readings need not describe the sound at this position.
    Only a singleton operation is forced. Unknown tracks withhold both observations.
    """
    if (not isinstance(language, str) or language not in PRODUCT_LANGUAGES
            or not text_coverage.valid_time(seconds) or not 0 < seconds <= 60
            or type(index) is not int or index < 0):
        raise ValueError("invalid phone site")
    result: dict = {"neverGates": True, "operations": None}
    if not isinstance(outputs, dict) or not outputs.get("g2p"):
        return result
    expected, optional = _hypothesis(outputs["g2p"], language)
    if index >= len(expected) or optional[index]:
        raise ValueError("expected a required normalized phone")
    distance, source = phones.default_distance(model_dir)
    if source != "panphon":
        return result
    operations = {}
    for role in ("phones", "phonesB"):
        track = outputs.get(role, {})
        if not speech_support.track(track, seconds):
            return result
        heard = [item["phone"] for item in phones.recognized_phones(track["phones"], language=language)]
        if (not heard or max(len(expected), len(heard)) > text_coverage.MAX_UNITS
                or len(expected) * len(heard) > text_coverage.MAX_CELLS):
            return result
        operations[role] = _site_operations(expected, optional, heard, index, distance)
    result["operations"] = operations
    return result
