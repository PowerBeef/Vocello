"""Sentence omissions can occur in runs. Let other sentences drop from either side.

Dynamic programming over the sentence alternatives gives the same minimum as
testing every subset. Keep the minimum cost under each decision separately.
All word-recognizer information stays outside the alignment.
"""
from __future__ import annotations

from collections import Counter
from typing import Any

import numpy as np

from qc import multimodal, store, text_coverage
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.korean-subsets/1"
PRICES = (0, 10, 25, 50, 75, 90)
UNIT = 100


def _advance(row: np.ndarray, sequence: np.ndarray, heard: np.ndarray, axis: np.ndarray) -> np.ndarray:
    """Batched prefix costs at a fixed price per omitted phone. Integer arithmetic preserves ties."""
    for unit in sequence:
        after = row + UNIT
        after[:, 1:] = np.minimum(after[:, 1:], row[:, :-1] + UNIT * (heard != unit))
        row = np.minimum.accumulate(after - axis, axis=1) + axis
    return row


def costs(targets: list[list[str]], others: list[list[str]], heard: list[str]) -> list[dict] | None:
    """Return the constrained cost of retaining minus dropping a sentence, in hundredths of an edit.

    The extra test inserts one rival in the script, before the corresponding
    target. In both continuations that target and all other original sentences
    remain optional. Use a single forward and reverse pass for all positions.
    """
    check(len(targets) == len(others) > 0)
    n, m = len(targets), len(heard)
    limits = (m, sum(map(len, targets)), sum(map(len, others)))
    if (not m or not all(targets) or not all(others) or max(limits) > text_coverage.MAX_UNITS
            or len(PRICES) * (n + 1) * (m + 1) > text_coverage.MAX_CELLS):
        return None
    symbols = sorted(set(heard).union(*targets, *others))
    ids = {k: i for i, k in enumerate(symbols)}

    def vector(seq):
        return np.asarray([ids[t] for t in seq], dtype=np.int32)

    axis = np.arange(m + 1, dtype=np.int32) * UNIT
    track = vector(heard)
    prices = np.asarray(PRICES, dtype=np.int32)[:, None]
    start = np.broadcast_to(axis, (len(PRICES), m + 1))
    right = [start]
    for part in reversed(targets):
        keep = _advance(right[-1], vector(part)[::-1], track[::-1], axis)
        skip = right[-1] + len(part) * prices
        right.append(np.minimum(keep, skip))
    right = [r[:, ::-1] for r in reversed(right)]
    best = right[0][:, 0]
    left = start
    results = []
    for i, (part, rival) in enumerate(zip(targets, others, strict=True)):
        keep = _advance(left, vector(part), track, axis)
        skip = left + len(part) * prices
        with_target = (keep + right[i + 1]).min(axis=1)
        dropped = (skip + right[i + 1]).min(axis=1)
        check(np.array_equal(np.minimum(with_target, dropped), best))
        # With the rival omitted, the original graph is unchanged.
        added = (_advance(left, vector(rival), track, axis) + right[i]).min(axis=1)
        margin = with_target - dropped
        extra = added - (best + len(rival) * prices[:, 0])
        results.append({"target": margin.tolist(), "rival": extra.tolist(), "best": best.tolist()})
        left = np.minimum(keep, skip)
    check(np.array_equal(left[:, -1], best))
    return results


def agreement(scores: dict) -> dict:
    check(len(scores) == 4)
    if any(v is None for v in scores.values()):
        return {"target": ["missing"] * len(PRICES), "rival": ["missing"] * len(PRICES)}
    result = {}
    for field in ("target", "rival"):
        values = np.asarray([r[field] for r in scores.values()])
        check(values.shape == (4, len(PRICES)))
        result[field] = ["omit" if min(x) > 0 else "keep" if max(x) < 0 else "mixed" for x in values.T]
    return result


def _report(rows: list[dict]) -> dict:
    total: dict[str, Any] = {"sentences": len(rows), "projects": len({r["project"] for r in rows})}
    for i, price in enumerate(PRICES):
        total[str(price)] = {k: dict(Counter(r["votes"][k][i] for r in rows)) for k in ("target", "rival")}
    return total


def analyze_locked(layout: store.Layout, parent: dict, sentences: dict, sequences: list, head: str,
                   session: str, *, create: bool, placement_session: str | None = None,
                   record_placement: bool = False, phone_reference: str | None = None) -> dict:
    from qc import korean_omissions as single

    folder = multimodal.session_dir(layout, session)
    path = folder / "subsets.json"
    check(path.resolve() == path.absolute() and (not folder.exists() if create else path.is_file()))
    check(len(sequences) == len(sentences["rows"]) == parent["summary"]["sections"])
    affected = {(r["project"], r["section"]) for r in parent["rows"] if r["alert"]}
    rows = []
    for source, (script, rivals, heard) in zip(sentences["rows"], sequences, strict=True):
        tracks = {key: costs(script, rivals, v) for key, v in heard.items()}
        for i, (a, b) in enumerate(zip(source["joined"], source["isolated"], strict=True)):
            prior = parent["rows"][len(rows)]
            check((prior["project"], prior["section"], prior["sentence"]) ==
                  (source["ordinal"] + 1, source["segment"] + 1, i + 1))
            scores = {k: v[i] if v is not None else None for k, v in tracks.items()}
            rows.append({"project": prior["project"], "section": prior["section"], "sentence": i + 1,
                         "alert": prior["alert"], "single": single._joint(prior)["pattern"],
                         "sameSection": (prior["project"], prior["section"]) in affected,
                         "noJointMismatch": a["unmatchedBoth"] == b["unmatchedBoth"] == 0,
                         "tracks": scores, "votes": agreement(scores)})
    check(len(rows) == len(parent["rows"]))
    unflagged = [r for r in rows if not r["alert"]]
    single_only = [r for r in unflagged if r["single"] == "omit"]
    summary = {"all": _report(rows), "flagged": _report([r for r in rows if r["alert"]]),
               "unflagged": _report(unflagged), "noJointMismatch": _report([r for r in rows if r["noJointMismatch"]]),
               "otherSingle": _report(single_only),
               "neighbors": _report([r for r in single_only if r["sameSection"]]),
               "elsewhere": _report([r for r in single_only if not r["sameSection"]]),
               "neverGates": True, "humanVerification": "NOT_ASSESSED"}
    content = {"schema": SCHEMA, "analysis": identity(parent), "sequences": identity(sequences),
               "prices": list(PRICES), "rows": rows, "summary": summary}
    if create:
        folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        store.write_json_atomic(path, {"commit": head, "analysis": content})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(content))
        if placement_session is not None:
            from qc import passage_placement, phone_reference_controls
            reference = phone_reference_controls.learn(layout, phone_reference) if phone_reference else None
            return passage_placement.korean(layout, placement_session, head, content, sequences,
                                            record=record_placement, reference=reference)
    return summary
