"""Compare a requested reading to one specific alternative. Development evidence only."""
from __future__ import annotations

from math import fsum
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
