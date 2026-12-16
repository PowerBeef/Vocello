"""One changed broad sound per alternative, scored against all raw CTC alignments.

A path contains exactly one emitting token covering the changed character. Its first
and last frame separate a common prefix and a common suffix. Share those two tables
across all probes. Exclude the token ID from adjacent frames so no run is counted twice.
"""
from __future__ import annotations

from collections import Counter, defaultdict
import math
from pathlib import Path

import numpy as np

from qc import phones, regional_likelihood as ctc, sound_choices as choices, store
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.sound-likelihood/2"


def _before(table: dict, boundary: int, exclude: int) -> np.ndarray:
    """Mass ending on a folded token or a different emitting raw ID."""
    total = table["blank"][:, boundary].copy()
    for i in table["ends"][boundary]:
        if table["tokens"][i] != exclude:
            np.logaddexp(total, table["active"][:, i], out=total)
    return total


def _spans(labels: list[str], text: str, probes: list[tuple[int, str]], frames: int) -> list | None:
    by_char = defaultdict(list)
    if sum(map(len, labels)) > ctc.CELLS // max(1, len(probes)):
        return None
    for token, label in enumerate(labels):
        for offset, char in enumerate(label):
            by_char[char].append((token, offset))
    spans = []
    for owner, (index, other) in enumerate(probes):
        check(0 <= index < len(text) and len(other) == 1 and other != text[index])
        for token, offset in by_char[other]:
            label = labels[token]
            a = index - offset
            b = a + len(label)
            if a >= 0 and b <= len(text) and text[a:index] == label[:offset] and text[index + 1:b] == label[offset + 1:]:
                spans.append((owner, a, b, token))
                if len(spans) * frames > ctc.CELLS:
                    return None
    return spans


def changes(scores: np.ndarray, labels: list[str], folded: list[int], text: str,
            probes: list[tuple[int, str]], *, compact: bool = True) -> tuple[list[float | None], str]:
    """Natural log mass of the original minus the substituted candidate. Only finite pairs vote."""
    n, t = len(probes), len(scores)
    absent: list[float | None] = [None] * n
    check(0 < n <= 256)
    left, right = {}, {}
    total, reason = ctc._mass(scores, labels, folded, text, prefixes=left, compact=compact)
    if total is None:
        return absent, reason
    reverse, reason = ctc._mass(scores[::-1], [s[::-1] for s in labels], folded, text[::-1], prefixes=right,
                                compact=compact)
    if reverse is None:
        check(reason == "budget")
        return absent, reason
    check(math.isclose(reverse, total, rel_tol=1e-10, abs_tol=1e-8))
    spans = _spans(labels, text, probes, t)
    if not spans:
        return absent, "budget" if spans is None else "unavailable-alternatives"
    owners, starts, ends, ids = np.asarray(spans, dtype=np.intp).T
    # Entry and exit are disjoint adjacent-frame requirements, not a best alignment.
    entry = np.empty((t, len(ids)))
    tail = np.empty_like(entry)
    for j, (a, b, token) in enumerate(zip(starts, ends, ids, strict=True)):
        entry[:, j] = _before(left, a, token)
        tail[:, j] = _before(right, len(text) - b, token)[::-1]
    current = np.full(len(ids), -np.inf)
    complete = np.full(len(ids), -np.inf)
    for frame, before, after in zip(scores, entry, tail, strict=True):
        current = frame[ids] + np.logaddexp(before, current)
        np.logaddexp(complete, current + after, out=complete)
    mass = np.full(n, -np.inf)
    np.logaddexp.at(mass, owners, complete)
    return [round(float(total - v), 7) if np.isfinite(v) else None for v in mass], "compared"


def _vote(margin: float | None) -> int | None:
    if margin is None:
        return None
    return 1 if margin > 0 else -1 if margin < 0 else 0


def _matched(first: list[dict], second: list[dict]) -> dict:
    """Use an identical denominator before balancing cells and contrast directions."""
    saved, replaced, moves = [], [], defaultdict(Counter)
    for a, b in zip(first, second, strict=True):
        check(a["language"] == b["language"] and a["input"] == b["input"])
        x, y = [], []
        for p, q in zip(a["probes"], b["probes"], strict=True):
            check(all(p[k] == q[k] for k in ("pair", "side", "index", "other")))
            u, v = (choices._response(item, "joint") for item in (p, q))
            if "missing" not in (u, v):
                x.append(p)
                y.append(q)
                moves[u][v] += 1
        saved.append({"language": a["language"], "probes": x})
        replaced.append({"language": b["language"], "probes": y})

    def compare(one: list[dict], other: list[dict]) -> dict:
        return {"decoded": choices._summarize(one, "joint"), "posterior": choices._summarize(other, "joint")}

    by_language = {k: compare([r for r in saved if r["language"] == k], [r for r in replaced if r["language"] == k])
                   for k in store.LANGUAGES}
    return {"all": compare(saved, replaced), "languages": by_language,
            "transitions": {k: dict(v) for k, v in moves.items()}}


class Comparison:
    def __init__(self, path: Path, *, create: bool):
        self.schema, self.compact = ctc.revision(SCHEMA, path, create=create)
        self.revised: list[dict] = []
        self.inputs: list[dict] = []
        self.vocabularies: dict[str, str] = {}
        self.status: dict[str, Counter] = {r: Counter() for r in choices.ROLES}

    def add(self, cache: Cache, row: dict, script: dict | None, outputs: dict, samples: int, rate: int) -> None:
        probes = [dict(p) for p in row["probes"]]
        self.revised.append(dict(row, probes=probes))
        if not probes:
            return
        check(script is not None)
        expected = phones.normalize((script or {})["phones"], keep_rhotics=True, language=row["language"])
        text = "".join(expected)
        offsets = []
        for p in probes:
            i = p["index"]
            check(expected[i] == p["pair"][p["side"]] and len(expected[i]) == 1)
            offsets.append((len("".join(expected[:i])), p["other"]))
        for role in choices.ROLES:
            post, details = ctc.saved(cache, role, row["input"], outputs.get(role, {}), samples, rate)
            values: list[float | None] = [None] * len(probes)
            status = "missing"
            if post is not None:
                vocab = identity(post["vocab"])
                check(self.vocabularies.setdefault(role, vocab) == vocab)
                values, status = changes(*ctc.inputs(post), text, offsets, compact=self.compact)
            self.inputs.append({"role": role, "evidence": details, "reason": status, "logRatios": values})
            self.status[role][status] += 1
            for p, value in zip(probes, values, strict=True):
                p[role] = _vote(value)

    def finish(self, base: dict, rows: list[dict]) -> dict:
        original = base["summary"]
        result = choices._summary(self.revised)
        check(original["all"]["joint"]["directions"] == result["all"]["joint"]["directions"])
        result.update(matched=_matched(rows, self.revised), binding="observed-cache-bytes-not-runner-attested",
                      coverage={k: dict(v) for k, v in self.status.items()})
        return {"schema": self.schema, "base": identity(base), "summary": result, "vocabularies": self.vocabularies,
                "inputs": identity(self.inputs), "revised": identity(self.revised)}
