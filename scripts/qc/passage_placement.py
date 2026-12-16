"""Look for a passage anywhere before interpreting an omission flag.

Independent local intervals can overlap. They neither allocate speech to
a target nor certify pronunciation. Keep ties and disagreements visible.
"""
from __future__ import annotations

from itertools import combinations, pairwise

import numpy as np

from qc import korean_content, korean_subsets as subsets, multimodal, omission_controls as control
from qc import store, text_coverage
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.passage-placement/1"
ROLES = (*control.ASR, *korean_content.ROLES)


def _bounds(part: np.ndarray, decoded: np.ndarray) -> tuple[int, int, int]:
    """Minimum edit cost and the widest possible interval over all tied substrings.

    An initial row of zeros allows skipping any prefix for free. The earliest
    start comes from the last minimizing column on the reversed problem.
    """
    m = len(decoded)
    axis = np.arange(m + 1, dtype=np.int32) * subsets.UNIT
    initial = np.zeros((1, m + 1), dtype=np.int32)
    a = subsets._advance(initial, part, decoded, axis)[0]
    b = subsets._advance(initial, part[::-1], decoded[::-1], axis)[0]
    best = int(a.min())
    check(best == b.min() and best % subsets.UNIT == 0)
    return best // subsets.UNIT, m - int(np.flatnonzero(b == best)[-1]), int(np.flatnonzero(a == best)[-1])


def locate(targets: list[list[str]], heard: list[str]) -> list[tuple[int, int, int]] | None:
    n = sum(map(len, targets))
    if (not targets or not all(targets) or not heard or max(n, len(heard)) > text_coverage.MAX_UNITS
            or max(n * len(heard), len(targets) ** 2) > text_coverage.MAX_CELLS):
        return None
    ids = {s: k for k, s in enumerate(sorted(set(heard).union(*targets)))}

    def encode(raw):
        return np.asarray([ids[s] for s in raw], dtype=np.int32)

    observed = encode(heard)
    return [_bounds(encode(part), observed) for part in targets]


def signals(targets: list[list[str]], heard: list[str], rule: dict | None = None) -> dict | None:
    """Independent passage support, definite inversions and unclaimed internal spans."""
    regions = locate(targets, heard)
    if regions is None or (rule is not None and not rule["usable"]):
        return None
    sizes = list(map(len, targets))
    if rule is None:
        found = [i for i, (cost, _, _) in enumerate(regions) if 2 * cost < sizes[i]]
    else:
        a, b = rule["limit"]
        check(0 <= a <= b and b > 0)
        found = [i for i, (cost, _, _) in enumerate(regions) if b * cost <= a * sizes[i]]
    absent = [i for i in range(len(targets)) if i not in found]
    swaps = [(i, j) for i, j in combinations(found, 2) if regions[j][2] <= regions[i][1]]
    gaps = []
    frontier = 0
    for i, j in pairwise(sorted(found, key=lambda n: regions[n][1])):
        frontier = max(frontier, regions[i][2])
        span = regions[j][1] - frontier
        # Compare only the gap that survives every optimal boundary choice.
        # A missing passage with a long gap may have been replaced or moved.
        scale = sum(sizes[k] for k in absent if i < k < j) or min(sizes[i], sizes[j])
        if 2 * span >= scale:
            gaps.append((i, j))
    return {"absent": absent, "found": found, "swaps": swaps, "gaps": gaps}


def agree(rows: list[dict | None]) -> dict | None:
    check(len(rows) in (2, 4))
    usable = [r for r in rows if r is not None]
    if len(rows) != len(usable):
        return None
    result = {k: sorted(set.intersection(*(set(v[k]) for v in usable))) for k in usable[0]}
    total = len(usable[0]["absent"]) + len(usable[0]["found"])
    result["mixed"] = [k for k in range(total) if k not in result["absent"] and k not in result["found"]]
    return result


def trial(group: list, items: list, reference: dict | None = None) -> dict:
    limits = {} if reference is None else reference["languages"][group[0]["language"]]["roles"]
    per = [signals([r["words" if k in control.ASR else "phones"] for r in group[:4]],
                   control._observed(items, k), limits.get(k)) for k in ROLES]
    return {"words": agree(per[:2]), "phones": agree(per[2:]), "both": agree(per)}


def _count(rows: list, arm: str, key: str) -> dict:
    actual = set(control.FULL) - set(control.ARMS[arm])
    swaps = [(1, 2)] if arm == "reordered" else []
    gaps = {"extra": [(0, 1)], "replacement": [(0, 2)]}.get(arm, [])
    results = [r[arm][key] for r in rows if r[arm][key] is not None]
    return {"planned": len(rows), "measured": len(results),
            "missingCorrect": sum(set(r["absent"]) == actual and not r["mixed"] for r in results),
            "mixed": sum(bool(r["mixed"]) for r in results), "anySwap": sum(bool(r["swaps"]) for r in results),
            "anyGap": sum(bool(r["gaps"]) for r in results),
            "exact": sum(set(r["absent"]) == actual and not r["mixed"] and
                         r["swaps"] == swaps and r["gaps"] == gaps for r in results)}


def _summary(items: list, language: str | None = None) -> dict:
    rows = [r["views"] for r in items if not language or r["language"] == language]
    check(bool(rows))
    return {arm: {key: _count(rows, arm, key) for key in ("words", "phones", "both")} for arm in rows[0]}


def _save(layout: store.Layout, session: str, head: str, source: dict, examples: list, summary: dict, *,
          record: bool) -> dict:
    path = multimodal.session_dir(layout, session) / "placement.json"
    check(path.absolute() == path.resolve() and (not path.parent.exists() if record else path.is_file()))
    report = {**summary, "neverGates": True, "readingAccuracy": "NOT_ASSESSED"}
    analysis = {"schema": SCHEMA, "source": identity(source), "examples": examples, "summary": report}
    if record:
        path.parent.mkdir(mode=0o700, exist_ok=False, parents=True)
        store.write_json_atomic(path, {"commit": head, "analysis": analysis})
    else:
        check(identity(analysis) == identity(store.read_json(path)["analysis"]))
    return report


def _condition(summary: dict, reference: dict | None) -> dict:
    return summary if reference is None else {**summary, "development": reference["languages"],
                                               "phoneReference": identity(reference)}


def public(layout: store.Layout, session: str, head: str, parent: dict, packets: list, *, record: bool,
           reference: dict | None = None) -> dict:
    check(identity(packets) == parent["inputs"])
    items = []
    for lang in store.LANGUAGES:
        groups, _ = control.groups([r for r in packets if r["language"] == lang])
        for group in groups:
            views = {key: trial(group, [group[i] for i in order], reference) for key, order in control.ARMS.items()}
            items.append({"language": lang, "views": views})
    check(len(items) == parent["summary"]["groups"])
    return assembled(layout, session, head, parent, items, record=record, reference=reference)


def assembled(layout: store.Layout, session: str, head: str, parent: dict, items: list, *, record: bool,
              reference: dict | None = None) -> dict:
    report = {"total": _summary(items), "languages": {k: _summary(items, k) for k in store.LANGUAGES}}
    return _save(layout, session, head, parent, items, _condition(report, reference), record=record)


def korean(layout: store.Layout, session: str, head: str, parent: dict, sequences: list, *, record: bool,
           reference: dict | None = None) -> dict:
    """Use four phone tracks per section. The word flags only group completed measurements."""
    rows, sentences = [], []
    check(parent["sequences"] == identity(sequences))
    for targets, _, streams in sequences:
        check(len(streams) == 4)
        limits = {} if reference is None else reference["languages"]["korean"]["roles"]
        verdict = agree([signals(targets, v, limits.get(key.rsplit("-", 1)[-1])) for key, v in streams.items()])
        rows.append(verdict)
        for i in range(len(targets)):
            ref = parent["rows"][len(sentences)]
            check(ref["sentence"] == i + 1)
            state = "unavailable" if verdict is None else next(k for k in ("absent", "found", "mixed") if i in verdict[k])
            sentences.append({"status": state, "alert": ref["alert"]})
    check(len(sentences) == len(parent["rows"]))
    report = {"sections": len(rows), "unavailable": sum(v is None for v in rows),
              "orderSignals": sum(bool(v and v["swaps"]) for v in rows),
              "gapSignals": sum(bool(v and v["gaps"]) for v in rows),
              "alerts": counts(sentences, True), "others": counts(sentences, False)}
    return _save(layout, session, head, parent, rows, _condition(report, reference), record=record)


def counts(sentences: list[dict], flag: bool) -> dict:
    selected = [s for s in sentences if s["alert"] is flag]
    return {k: sum(s["status"] == k for s in selected) for k in ("absent", "found", "mixed", "unavailable")}
