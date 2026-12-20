"""Paired reading diagnostics. No release or generation decisions. No text in results."""
from __future__ import annotations

from collections import Counter
from dataclasses import dataclass

from lib.language_metrics import (
    ACCURACY_METRIC_VERSION, PRODUCT_LANGUAGES, WORD_BOUNDARY_SPAN_LIMIT,
    primary_accuracy_metric, scoring_units, segmentation_aware_distance,
)
from qc import text_coverage as coverage


def _word_path(expected: list[str], heard: list[str]) -> tuple[int, bytearray]:
    """Union of edits over all best paths, including v4 splits, merges and moved boundaries.

    A bit mask stores three edit bits per reference word. In a tie, union the
    predecessor masks. A zero-cost block accounts for every word in that span.
    Only the last few rows can be predecessors of the next row.
    """
    span = WORD_BOUNDARY_SPAN_LIMIT
    blocks: dict[str, list[tuple[int, int]]] = {}
    for end in range(1, len(heard) + 1):
        for size in range(1, min(span, end) + 1):
            blocks.setdefault("".join(heard[end - size:end]), []).append((end, size))

    rows = [[(j, 0) for j in range(len(heard) + 1)]]
    for i, token in enumerate(expected, 1):
        shift = 3 * (i - 1)
        previous = rows[-1]
        credits: dict[int, list[tuple[int, int]]] = {}
        matches = 0
        for size in range(1, min(span, i) + 1):
            matches |= coverage.MATCH << (3 * (i - size))
            for end, width in blocks.get("".join(expected[i - size:i]), []):
                if size == width == 1:
                    continue
                cost, mask = rows[-size][end - width]
                credits.setdefault(end, []).append((cost, mask | matches))
        current = [(i, previous[0][1] | (coverage.DELETE << shift))]
        for j, other in enumerate(heard, 1):
            cost, mask = previous[j - 1]
            edit = coverage.MATCH if token == other else coverage.SUBSTITUTE
            best, options = cost + (token != other), mask | (edit << shift)
            candidates = [
                (previous[j][0] + 1, previous[j][1] | (coverage.DELETE << shift)),
                (current[-1][0] + 1, current[-1][1]),
                *credits.get(j, []),
            ]
            for cost, mask in candidates:
                if cost < best:
                    best, options = cost, mask
                elif cost == best:
                    options |= mask
            current.append((best, options))
        rows.append(current)
        if len(rows) > span:
            rows.pop(0)
    distance, mask = rows[-1][-1]
    if distance != segmentation_aware_distance(expected, heard):
        raise ValueError("reading alignment disagrees with the accuracy metric")
    return distance, bytearray((mask >> (3 * i)) & 7 for i in range(len(expected)))


def _path(expected: list[str], heard: list[str], character: bool) -> tuple[int, bytearray]:
    if character:
        path = coverage.Alignment(expected, heard)
        return path.distance, path.options
    return _word_path(expected, heard)


def unit_observations(text: str, language: str, seconds: float, outputs: dict[str, dict]) -> dict:
    """Only localize a shared edit forced on every optimal alignment for both recognizers.

    Word times are separate evidence. Keep exact boundaries only when the timed words
    reconstruct the same exact units. Never infer individual times inside a grouped word.
    """
    if not isinstance(language, str) or language not in PRODUCT_LANGUAGES or not isinstance(text, str):
        raise ValueError("unsupported reading input")
    metric = primary_accuracy_metric(language)
    axis = int(metric == "characterErrorRate")

    def units(value: str) -> list[str]:
        return scoring_units(value, language)[axis]

    intended = units(text)
    n = len(intended)
    if not 0 < n <= coverage.MAX_UNITS:
        raise ValueError("invalid reading length")
    result: dict = {"version": ACCURACY_METRIC_VERSION, "metric": metric, "units": n, "neverGates": True,
                    "forced": None, "boundaries": {}, "exact": None, "edits": None}
    if not isinstance(outputs, dict):
        return result
    pair = [outputs.get(key) for key in ("asrA", "asrB")]
    if not all(coverage.usable(out, seconds) for out in pair):
        return result
    heard = [units(out["text"]) for out in pair if out is not None]
    if any(not tokens or len(tokens) > coverage.MAX_UNITS or n * len(tokens) > coverage.MAX_CELLS
           for tokens in heard):
        return result
    paths = [_path(intended, tokens, bool(axis)) for tokens in heard]
    result["edits"] = [p[0] for p in paths]
    result["exact"] = all(p[0] == 0 for p in paths)
    mismatches: dict[str, list[int]] = {"deleted": [], "substituted": [], "unmatched": []}
    for index, (a, b) in enumerate(zip(paths[0][1], paths[1][1], strict=True)):
        if not (a | b) & coverage.MATCH:
            mismatches["unmatched"].append(index)
            if a == b == coverage.DELETE:
                mismatches["deleted"].append(index)
            elif a == b == coverage.SUBSTITUTE:
                mismatches["substituted"].append(index)
    result["forced"] = mismatches
    if result["exact"]:
        times: dict[str, dict[str, float]] = {}
        for role in ("asrA", "asrB"):
            words = outputs[role].get("words")
            if not words:
                continue
            sequence: list[str] = []
            boundaries: dict[int, float] = {}
            last = 0.0
            for word in words:
                if (not isinstance(word.get("text"), str) or not last <= word["start"] < word["end"] <= seconds):
                    break
                last = word["end"]
                part = units(word["text"])
                if part:
                    sequence.extend(part)
                    boundaries[len(sequence)] = last
            else:
                if sequence == intended:
                    times[role] = {str(p): boundaries[i] for p in (25, 50, 75, 90, 100)
                                   if (i := (p * n + 99) // 100) in boundaries}
        result["boundaries"] = times
    return result


@dataclass(frozen=True)
class ReadingTake:
    """One preselected slot. The caller verifies receipts, PCM and the conditioning identity."""

    conditioning: str
    seed: int
    language: str
    text: str
    outcome: str
    seconds: float | None = None
    outputs: dict[str, dict] | None = None


def repeated_readings(
    planned_seeds: list[int], baseline: list[ReadingTake], candidate: list[ReadingTake],
) -> dict:
    """Compare exactly one request on its original seeds. Keep abstentions in the denominator.

    An unmatched unit cannot match in either transcript on any optimal path.
    Two recognizers can disagree about how it changed. Counts describe evidence
    of a discrepancy, never proof that a particular sound is missing.
    """
    if (not planned_seeds or any(type(s) is not int or not 0 <= s < 2**64 for s in planned_seeds)
            or len(set(planned_seeds)) != len(planned_seeds)):
        raise ValueError("invalid or duplicate planned seeds")
    expected = set(planned_seeds)
    if any(len(arm) != len(expected) or any(type(t.seed) is not int for t in arm)
           or {t.seed for t in arm} != expected for arm in (baseline, candidate)):
        raise ValueError("incomplete or duplicated comparison")
    first = baseline[0]
    condition = (first.conditioning, first.language, first.text)
    if (not isinstance(first.conditioning, str) or not first.conditioning.strip()
            or not isinstance(first.language, str) or first.language not in PRODUCT_LANGUAGES
            or not isinstance(first.text, str) or not first.text.strip()
            or any((t.conditioning, t.language, t.text) != condition for t in baseline + candidate)):
        raise ValueError("different conditioning")

    def read(arm: list[ReadingTake]) -> tuple[dict, dict]:
        by_seed = {}
        outcomes: Counter[str] = Counter()
        for take in arm:
            if take.outcome != "generated":
                if take.outcome not in ("refused", "missingReference", "failed", "interrupted"):
                    raise ValueError("unknown outcome")
                if take.outputs is not None or take.seconds is not None:
                    raise ValueError("ambiguous non-delivery")
                outcomes[take.outcome] += 1
                continue
            outcomes["generated"] += 1
            if take.seconds is None or take.outputs is None:
                continue
            row = unit_observations(take.text, take.language, take.seconds, take.outputs)
            if row["exact"] is not None:
                by_seed[take.seed] = row
        return by_seed, dict(outcomes)

    left, a = read(baseline)
    right, b = read(candidate)
    eligible = left.keys() & right.keys()
    complete = len(eligible) == len(planned_seeds)
    indices = {name: [Counter(i for s in eligible for i in arm[s]["forced"][name])
                      for arm in (left, right)] for name in ("deleted", "substituted", "unmatched")}
    # A substitution becoming a deletion is still a previously disputed site.
    # A single-recognizer error can also occur at a candidate-only shared site.
    recurring = None
    if complete:
        prior = indices["unmatched"][0]
        recurring = {name: sorted(i for i, count in observed.items() if count >= 2 and not prior[i])
                     for name, (_, observed) in indices.items()}
    return {"planned": len(planned_seeds), "paired": len(eligible), "outcomes": [a, b],
            "unassessed": [len(expected) - len(arm) for arm in (left, right)],
            "bothExact": [sum(arm[s]["exact"] for s in eligible) for arm in (left, right)],
            "losses": sum(left[s]["exact"] and not right[s]["exact"] for s in eligible),
            "gains": sum(not left[s]["exact"] and right[s]["exact"] for s in eligible),
            "sharedIndices": {name: [{str(i): c[i] for i in sorted(c)} for c in pair]
                              for name, pair in indices.items()},
            "recurringCandidateOnly": recurring, "version": ACCURACY_METRIC_VERSION, "neverGates": True}
