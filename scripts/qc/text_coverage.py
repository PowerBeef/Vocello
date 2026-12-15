"""Offline script coverage across all minimum-cost Levenshtein paths.

Unit edits are diagnostic, independent of QC v2's insertion/deletion features.
Never expose either string or choose one arbitrary traceback in a report.
"""

from __future__ import annotations

import math
import re
from typing import TypeGuard

import quality_screen as screen

MATCH, SUBSTITUTE, DELETE, INSERT = 1, 2, 4, 8
MAX_CELLS = 1_000_000
MAX_UNITS = 4096


class Alignment:
    """Keep only the optimal predecessor edges that can reach the terminal cell."""

    def __init__(self, expected: list[str], heard: list[str]):
        n, m = len(expected), len(heard)
        if not n or not m or max(n, m) > MAX_UNITS or n * m > MAX_CELLS:
            raise ValueError("empty or oversized script alignment")
        edges = [bytearray(m + 1) for _ in range(n + 1)]
        edges[0][1:] = bytes([INSERT]) * m
        previous = list(range(m + 1))
        for i, unit in enumerate(expected, 1):
            row = [i]
            edges[i][0] = DELETE
            for j, other in enumerate(heard, 1):
                same = unit == other
                d, ins, diag = previous[j] + 1, row[-1] + 1, previous[j - 1] + (not same)
                best = min(d, ins, diag)
                row.append(best)
                edges[i][j] = ((DELETE if d == best else 0) | (INSERT if ins == best else 0)
                               | ((MATCH if same else SUBSTITUTE) if diag == best else 0))
            previous = row
        self.distance = previous[-1]
        self.m, self.n = m, n
        self.options = bytearray(n)
        self.columns: list[list[int]] = [[] for _ in range(n + 1)]
        self.edges = edges
        active = {m}
        for i in range(n, -1, -1):
            above = set()
            for j in range(max(active), -1, -1):
                if j not in active:
                    continue
                mask = edges[i][j]
                if mask & INSERT:
                    active.add(j - 1)
                if mask & DELETE:
                    above.add(j)
                if mask & (MATCH | SUBSTITUTE):
                    above.add(j - 1)
                if i:
                    self.options[i - 1] |= mask & (MATCH | SUBSTITUTE | DELETE)
            self.columns[i] = sorted(active)
            active = above

    def bounds(self, start: int, end: int) -> dict[str, list[int]]:
        """Exact joint bounds on a reference interval, with tied insertions at either cut.

        At an internal start any optimal node is a legal cut. A chain of insertions
        along that row can equally belong to this interval. At an internal end take
        the extrema over all reachable exits. Force both outside edges of the file.
        """
        if not 0 <= start < end <= self.n:
            raise ValueError("invalid reference span")
        previous: dict[int, tuple[int, int, int, int]] = {}
        for i in range(start, end + 1):
            current = {}
            for j in self.columns[i]:
                mask = self.edges[i][j]
                candidates = []
                if i == start and (start or j == 0):
                    candidates.append((0, 0, 0, 0))
                if mask & INSERT:
                    a, b, c, d = current[j - 1]
                    candidates.append((a + 1, b + 1, c, d))
                if i > start and mask & DELETE:
                    a, b, c, d = previous[j]
                    candidates.append((a + 1, b + 1, c + 1, d + 1))
                if i > start and mask & (MATCH | SUBSTITUTE):
                    a, b, c, d = previous[j - 1]
                    cost = int(bool(mask & SUBSTITUTE))
                    candidates.append((a + cost, b + cost, c, d))
                current[j] = (min(v[0] for v in candidates), max(v[1] for v in candidates),
                              min(v[2] for v in candidates), max(v[3] for v in candidates))
            previous = current
        exits = [previous[self.m]] if end == self.n else list(previous.values())
        return {"edits": [min(v[0] for v in exits), max(v[1] for v in exits)],
                "deletions": [min(v[2] for v in exits), max(v[3] for v in exits)]}

    def summary(self, spans: dict[str, tuple[int, int]]) -> dict:
        deletions = self.bounds(0, self.n)["deletions"]
        # For every optimal path I - D = m - n, and S + I + D = distance.
        insertions = [v + self.m - self.n for v in deletions]
        substitutions = [self.distance - v - w for v, w in zip(deletions, insertions, strict=True)][::-1]
        return {"edits": self.distance, "deletions": deletions, "insertions": insertions,
                "substitutions": substitutions, "recognizedUnits": self.m,
                "spans": {key: self.bounds(*span) for key, span in spans.items()}}


def sentences(text: str, language: str) -> list[tuple[int, int]]:
    """Sentence boundaries in normalized units. Abstain if splitting changes the sequence."""
    ranges = []
    joined: list[str] = []
    for piece in re.split(r"[.?!。？！]+", text):
        units = screen.normalized_units(piece, language)
        if units:
            ranges.append((len(joined), len(joined) + len(units)))
            joined.extend(units)
    return ranges if joined == screen.normalized_units(text, language) else []


def regions(text: str, language: str) -> dict[str, tuple[int, int]]:
    """Thirds by script progress and terminal sentence spans, fixed before looking at any audio."""
    n = len(screen.normalized_units(text, language))
    spans: dict[str, tuple[int, int]] = {}
    if n >= 3:
        spans.update(first=(0, n // 3), middle=(n // 3, 2 * n // 3), last=(2 * n // 3, n))
    ranges = sentences(text, language)
    if ranges:
        spans["lastSentence"] = ranges[-1]
        if len(ranges) >= 3:
            spans["lastThree"] = (ranges[-3][0], n)
    return spans


def valid_time(value: object) -> TypeGuard[float | int]:
    return ((type(value) is int and value >= 0)
            or (isinstance(value, float) and math.isfinite(value) and value >= 0))


def usable(output: dict | None, seconds: float) -> bool:
    """Words may be absent. Available times must be ordered and stay inside the recording."""
    if (not isinstance(output, dict) or not isinstance(output.get("text"), str)
            or not valid_time(seconds) or not seconds or output.get("truncated", False) is not False):
        return False
    for name in ("words", "languageWindows"):
        records = output.get(name)
        if records is None:
            continue
        if not isinstance(records, list):
            return False
        previous = 0.0
        for record in records:
            if not isinstance(record, dict) or not all(valid_time(record.get(k)) for k in ("start", "end")):
                return False
            if not previous <= record["start"] <= record["end"] <= seconds + 0.02:
                return False
            previous = record["start"]
        if name == "languageWindows" and (not records or abs(records[-1]["end"] - seconds) > 0.02):
            return False
    return True


def compare(text: str, language: str, seconds: float, outputs: dict[str, dict],
            extra: dict[str, tuple[int, int]] | None = None) -> dict:
    """Count the intersection of the two fixed ASR families, once per expected unit."""
    expected = screen.normalized_units(text, language)
    spans = regions(text, language) | (extra or {})
    details, alignments = {}, []
    for role in ("asrA", "asrB"):
        output = outputs.get(role, {})
        heard = screen.normalized_units(output["text"], language) if usable(output, seconds) else []
        try:
            alignment = Alignment(expected, heard)
        except ValueError:
            details[role] = None
            continue
        details[role] = alignment.summary(spans)
        alignments.append(alignment)
    def overlap(start: int, end: int) -> dict:
        left, right = alignments
        pairs = list(zip(left.options[start:end], right.options[start:end], strict=True))
        return {"units": end - start, "unmatchedBoth": sum(not (a | b) & MATCH for a, b in pairs),
                "forcedDeletionBoth": sum(a == b == DELETE for a, b in pairs),
                "forcedSubstitutionBoth": sum(a == b == SUBSTITUTE for a, b in pairs)}
    joint = None
    if len(alignments) == 2:
        joint = {key: overlap(*span) for key, span in {"all": (0, len(expected)), **spans}.items()}
    return {"units": len(expected), "recognizers": details, "joint": joint}
