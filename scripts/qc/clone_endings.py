"""Offline speaker comparison on identical final words. No voice or quality verdict."""
from __future__ import annotations

import math

from lib.language_metrics import PRODUCT_LANGUAGES, primary_accuracy_metric, scoring_units
from qc import phrase_evidence as phrases, speech_support, text_coverage


def _support(outputs: dict, region: dict) -> list[float]:
    """Use the same 20 ms bins as the phrase check, now counting each decoder separately."""
    first = math.floor(region["start"] / speech_support.HOP)
    end = math.ceil(region["end"] / speech_support.HOP)
    rates = []
    for role in ("phones", "phonesB"):
        bins = set()
        for item in outputs[role]["phones"]:
            a = max(first, math.floor(item["start"] / speech_support.HOP))
            b = min(end, math.ceil(item["end"] / speech_support.HOP))
            bins.update(range(a, b))
        rates.append(len(bins) / (end - first))
    return rates


def shared_ending(text: str, language: str, baseline: tuple[float, dict], candidate: tuple[float, dict],
                  *, minimum: float) -> dict:
    """Find the shortest shared suffix meeting the duration in both recordings.

    Use complete words, fixed final boundaries and all four transcripts. Preserve
    regrouped timings separately. Never fall back to an interior match or trim
    the longer reading to match the shorter one's elapsed time.
    """
    if (not text_coverage.valid_time(minimum) or not phrases._MIN_SECONDS <= minimum <= 60
            or not isinstance(language, str) or language not in PRODUCT_LANGUAGES
            or primary_accuracy_metric(language) != "wordErrorRate" or not isinstance(text, str)):
        raise ValueError("invalid word-language ending request")
    expected = scoring_units(text, language)[0]
    if not 0 < len(expected) <= phrases._MAX_WORDS:
        raise ValueError("expected a short control")
    result: dict = {"neverGates": True, "minimum": minimum, "units": len(expected), "timing": None, "ending": None}
    left, right = (phrases._track(language, *arm) for arm in (baseline, candidate))
    if left is None or right is None:
        return result
    result["timing"] = "regrouped" if left.regrouped or right.regrouped else "strict"
    for start in range(len(expected) - 2, -1, -1):
        part = expected[start:]
        if phrases._unique(expected, part) != start:
            continue
        regions = []
        for track, outputs in ((left, baseline[1]), (right, candidate[1])):
            region = phrases._region(track, part)
            if not region or not region["final"] or region["end"] - region["start"] < minimum - 1e-9:
                break
            rates = _support(outputs, region)
            if min(rates) < speech_support.SCREEN["lowWindowPhoneFraction"]:
                break
            regions.append({**region, "byTrack": rates})
        if len(regions) == 2:
            result["ending"] = {"start": start, "end": len(expected), "regions": regions}
            break
    return result
