"""Offline choice among fixed-seed performances. No human labels or product decisions."""
from __future__ import annotations

from collections import Counter, defaultdict
from math import isfinite, sqrt

from qc.speech_cache import check


def interval(k: int, n: int) -> list[float] | None:
    """Wilson interval for a descriptive control proportion."""
    check(0 <= k <= n)
    if not n:
        return None
    p, z = k / n, 1.96
    centre = p + z*z / (2*n)
    width = z * sqrt((p * (1-p) + z*z / (4*n)) / n)
    return [round((centre + sign * width) / (1 + z*z / n), 5) for sign in (-1, 1)]


def nominate(rows: list[dict]) -> int | None:
    """Only A, endpoint and Fast QC may nominate. Do not resolve ties by seed or duration."""
    eligible = [i for i, r in enumerate(rows) if r["status"] == "ok" and r["a"] == 0]
    return eligible[0] if len(eligible) == 1 else None


def evaluate(rows: list[dict]) -> dict:
    """A screen for exact wording recoveries. A failed audit cannot cause reselection."""
    check(len(rows) in (2, 4) and len({r["slot"] for r in rows}) == len(rows))
    check({r["slot"] for r in rows} == set(range(1, len(rows) + 1)))
    check(len({r["group"] for r in rows}) == 1)
    check(all(r["status"] in ("missing", "refused", "blocked", "ok") for r in rows))
    for r in rows:
        if r["status"] == "ok":
            check(bool(r["pcm"]) and isfinite(r["seconds"]) and r["seconds"] > 0)
            for field in ("a", "b"):
                check(r[field] is None or (type(r[field]) is int and r[field] >= 0))
    candidate = nominate(rows)
    usable = [r for r in rows if r["status"] == "ok"]
    # The blind audit asks only whether B matches. Preserve the compound outcome separately.
    def audit(r: dict):
        return r["b"] == 0 if r["status"] == "ok" and r["b"] is not None else None
    base = next(r for r in rows if r["slot"] == 1)
    selected = rows[candidate] if candidate is not None else base
    result = {"outcome": "abstain", "reason": "incomplete", "candidate": selected["slot"] if candidate is not None else None,
              "slots": len(rows), "valid": len(usable), "exact": sum(r["a"] == r["b"] == 0 for r in usable),
              "firstExact": base in usable and base["a"] == base["b"] == 0,
              "firstAudit": audit(base), "selectionAudit": audit(selected),
              "anyAudit": any(audit(r) for r in usable)}
    if not usable and all(r["status"] in ("blocked", "refused") for r in rows):
        return dict(result, outcome="rejectBoth", reason="noUsableTake")
    if len(usable) != len(rows) or any(r["a"] is None or r["b"] is None for r in usable):
        return result
    if len({r["pcm"] for r in rows}) == 1:
        return dict(result, outcome="tie", reason="identical")
    if len({r["pcm"] for r in rows}) < len(rows):
        return dict(result, reason="duplicate")
    if all(r["a"] == r["b"] == 0 for r in rows):
        return dict(result, outcome="tie", reason="sameWords")
    if candidate is None or not audit(selected) or any(audit(r) for r in rows if r != selected):
        return dict(result, reason="ambiguous")
    if max(r["seconds"] for r in rows) > 1.25 * min(r["seconds"] for r in rows):
        return dict(result, reason="duration")
    if not all(r["guard"] is True for r in rows):
        return dict(result, reason="guard")
    return dict(result, outcome="prefer", reason="wordingOnly")


def summarize(groups: dict[str, list[dict]]) -> dict:
    cells: dict[str, Counter] = defaultdict(Counter)
    choices = {}
    for name, rows in groups.items():
        check(all(r["group"] == name and r["cell"] == rows[0]["cell"] for r in rows))
        decision = evaluate(rows)
        choices[name] = decision
        counts = cells[rows[0]["cell"]]
        counts.update(["groups", decision["outcome"], decision["reason"]])
        counts.update({key: int(decision[key]) for key in ("slots", "valid", "exact", "firstExact", "anyAudit")})
        counts["anyExact"] += int(bool(decision["exact"]))
        counts["nominated"] += int(decision["candidate"] is not None)
        a, b = decision["firstAudit"], decision["selectionAudit"]
        counts["auditMissing" if a is None or b is None else "stable" if a == b else "gain" if b else "loss"] += 1
    return {"groups": choices, "cells": dict(cells), "total": dict(sum(cells.values(), Counter()))}
