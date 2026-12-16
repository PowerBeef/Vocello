"""Exact full-path contrasts for the two regional dictionaries, using saved CTC emissions.

Collapse original token IDs before projecting onto broad characters. Keep distinct IDs even
when they map to the same characters. All segmentations, repeated frames and valid blanks
contribute. This is a dictionary preference on a fixed recording, never an accent classifier.
"""
from __future__ import annotations

from collections import Counter
import math

import numpy as np

from qc import evidence, features, long_phones, phones, pronunciation, sound_choices, store
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.regional-likelihood/1"
CELLS = pronunciation.DEFAULT_LIMITS["cells"]


def _mass(scores: np.ndarray, labels: list[str], folded: list[int], text: str,
          *, prefixes: dict | None = None) -> tuple[float | None, str]:
    """Log sum over the CTC paths spelling text after the declared broad projection.

    One blank state per character boundary and one emitting state per (start, token).
    A repeated token needs an intervening blank to emit twice. Two distinct raw tokens
    may emit the same character consecutively. Every folded token interrupts repetition.
    """
    frames = len(scores)
    if (not text or not frames or len(text) > 2048 or len(text) * len(labels) > CELLS
            or frames * (1 + len(text)) > CELLS):
        return None, "budget"
    by_initial: dict[str, list[int]] = {}
    for index, label in enumerate(labels):
        if label:
            by_initial.setdefault(label[0], []).append(index)
    ends: list[list[int]] = [[] for _ in range(len(text) + 1)]
    edges: list[tuple[int, int, int]] = []
    links: list[tuple[int, int]] = []
    for pos, char in enumerate(text):
        if pos and not ends[pos]:
            continue
        for token in by_initial.get(char, ()):
            if text.startswith(labels[token], pos):
                j = pos + len(labels[token])
                target = len(edges)
                if frames * (1 + len(text) + target + 1 + len(links) + len(ends[pos])) > CELLS:
                    return None, "budget"
                edges.append((pos, j, token))
                ends[j].append(target)
                links.extend((target, i) for i in ends[pos] if token != edges[i][2])
    if not ends[-1]:
        return None, "unsupported"
    start, end, tokens = np.array(edges, dtype=np.intp).T
    dest, prev = np.array(links, dtype=np.intp).reshape(-1, 2).T
    blank = np.full(len(text) + 1, -np.inf)
    blank[0] = 0.
    active = np.full(len(edges), -np.inf)
    empty = np.logaddexp.reduce(scores[:, folded], axis=1)
    if prefixes is not None:
        check(not prefixes)
        prefixes.update(ends=ends, tokens=tokens, blank=np.empty((frames, len(blank))),
                        active=np.empty((frames, len(active))))
    for t, (row, skip) in enumerate(zip(scores, empty, strict=True)):
        if prefixes is not None:
            # Before frame t, including the empty prefix at t=0.
            prefixes["blank"][t] = blank
            prefixes["active"][t] = active
        # Stay on the current symbol, arrive from blank, or skip from a distinct ID.
        incoming = np.logaddexp(active, blank[start])
        np.logaddexp.at(incoming, dest, active[prev])
        np.logaddexp.at(blank, end, active)
        blank += skip
        active = incoming + row[tokens]
    score = float(np.logaddexp(blank[-1], np.logaddexp.reduce(active[ends[-1]])))
    return (score, "complete") if math.isfinite(score) else (None, "impossible")


def inputs(post: dict) -> tuple[np.ndarray, list[str], list[int]]:
    scores = np.asarray(post["logprobs"], dtype=np.float64)
    vocab = post["vocab"]
    check(scores.ndim == 2 and 0 < scores.size <= CELLS and len(vocab) == scores.shape[1] == len(set(vocab))
          and all(vocab) and np.isfinite(scores.max(axis=1)).all().item() and scores.max() <= .001)
    # Rows are stored in half precision. Apply the same normalization to both paths.
    sums = np.logaddexp.reduce(scores, axis=1)
    check(bool(np.max(np.abs(sums)) < .02))
    names, groups, folded = phones.ctc_labels(vocab, keep_rhotics=True)
    labels = [""] * len(vocab)
    for name, group in zip(names, groups, strict=True):
        for index in group:
            labels[index] = name
    check(set(folded) == {i for i, label in enumerate(labels) if not label})
    return scores - sums[:, None], labels, folded


def contrast(post: dict, paths: list[list[str]]) -> tuple[float | None, str]:
    a, b = ("".join(p) for p in paths)
    if not a or not b or a == b:
        return None, "indistinguishable"
    matrix, labels, folded = inputs(post)
    first, why = _mass(matrix, labels, folded, a)
    if first is None:
        return None, why
    second, why = _mass(matrix, labels, folded, b)
    if second is None:
        return None, why
    return round((second - first) / len(matrix), 9), "complete"


def saved(cache: Cache, role: str, digest: str, out: dict, samples: int, rate: int) -> tuple[dict | None, dict]:
    post, details = evidence.load_posteriors(cache.layout, cache.runners[role]["id"], digest, out)
    if post is not None:
        check(not out.get("truncated") and post["frameSeconds"] == out["frameSeconds"] == .02
              and out["frames"] == len(post["logprobs"]) == long_phones._frames(role, samples, rate))
    return post, details


class PosteriorScores:
    """Pin the actual local bytes, including cases where a path cannot be represented."""

    def __init__(self):
        self.bindings: dict[str, dict] = {}
        self.vocabularies: dict[str, str] = {}
        self.counts: dict[str, Counter] = {k: Counter() for k in sound_choices.ROLES}

    def __call__(self, cache: Cache, paths: list[list[str]], row: dict | None) -> dict:
        if row is None:
            return {k: None for k in sound_choices.ROLES}
        digest = row["audioSHA256"]
        check(store.audio_sha256(row["audio"]) == digest)
        samples, rate = features.read_wav(row["audio"])
        outputs = cache.read(row, len(samples) / rate, roles=sound_choices.ROLES)
        result = {}
        for k in sound_choices.ROLES:
            out = outputs.get(k, {})
            post, details = saved(cache, k, digest, out, len(samples), rate)
            why = "missing"
            value = None
            if post is not None:
                vocab = identity(post["vocab"])
                check(self.vocabularies.setdefault(k, vocab) == vocab)
                value, why = contrast(post, paths)
            key = identity([digest, paths, k])
            row_info = {"evidence": details, "status": why, "score": value}
            check(self.bindings.setdefault(key, row_info) == row_info)
            self.counts[k][why] += 1
            result[k] = value
        return result


def matched(first: dict, second: dict, language: str) -> dict:
    """Compare methods on texts with usable outputs at both speeds and both settings."""
    check(set(first) == set(second))
    rows = [(x["controls"]["aboveRate"], second[key]["controls"]["aboveRate"])
            for key, x in first.items() if x["language"] == language]
    shared = [(x, y) for x, y in rows if x is not None and y is not None]
    return {"texts": len(rows), "shared": len(shared), "excluded": len(rows) - len(shared),
            "both": sum(a and b for a, b in shared), "neither": sum(not a and not b for a, b in shared),
            "decodedOnly": sum(a and not b for a, b in shared), "posteriorOnly": sum(b and not a for a, b in shared)}
