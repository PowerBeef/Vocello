"""Estimate a marked word's boundaries using other readings of the same carrier.

Use only waveform features for the transfer. Never use a query's label
or boundary for its own estimate. A closed-set clock cannot recognize
an omission or check the surrounding words.
"""
from __future__ import annotations

from collections import defaultdict
from statistics import median

import numpy as np

from qc import prosodic_frames as frames
from qc.speech_cache import check

RATE = 16_000
HOP = 320
MAX_FRAMES = 300


def spectrum(audio: np.ndarray) -> np.ndarray | None:
    """Log-mel shape, with equal contribution for each non-silent frame."""
    if audio.ndim != 1 or not 2400 <= len(audio) <= RATE * 6 or not np.isfinite(audio).all():
        return None
    x = frames.spectral(audio)
    # Remove the average spectral envelope to reduce channel and timbre effects.
    features = x - x.mean(axis=0, keepdims=True)
    norms = np.linalg.norm(features, axis=1, keepdims=True)
    if not (norms > .01).any():
        return None
    return (features / np.maximum(.01, norms)).astype(np.float32)


def project(local: np.ndarray, lengths: np.ndarray, cuts: np.ndarray) -> np.ndarray:
    """Map two reference cuts to the midpoint of each visited range on one lowest-cost path.

    Rows are reference frames, columns are probe frames. Break equal-cost
    ties with the diagonal, then advancement of the reference only.
    """
    p, n, m = local.shape
    check(0 < p <= 64 and 0 < n <= MAX_FRAMES and 0 < m <= MAX_FRAMES and local.size <= 4_000_000 and
          bool(np.isfinite(local).all()) and cuts.shape == (p, 2) and lengths.shape == (p, 2)
          and bool(((0 < lengths) & (lengths <= [n, m])).all())
          and bool(((0 <= cuts) & (cuts <= lengths[:, :1])).all() and (cuts[:, 0] <= cuts[:, 1]).all()))
    cost = np.full((p, n+1, m+1), np.inf, dtype=np.float64)
    step = np.zeros(cost.shape, dtype=np.uint8)
    cost[:, 0, 0] = 0.
    for diag in range(2, n+m+1):
        i = np.arange(max(1, diag-m), min(n+1, diag))
        j = diag-i
        a, b, c = cost[:, i-1, j-1], cost[:, i-1, j], cost[:, i, j-1]
        first = np.minimum(a, b)
        cost[:, i, j] = np.minimum(first, c) + local[:, i-1, j-1]
        step[:, i, j] = (c < first)*2 + ((b < a) & (first <= c))
    i, j = lengths.T.copy()
    left = np.full_like(cuts, m+1)
    right = np.full_like(cuts, -1)
    for _ in range(n+m+1):
        match = cuts == i[:, None]
        left = np.minimum(left, np.where(match, j[:, None], m+1))
        right = np.maximum(right, np.where(match, j[:, None], -1))
        if not i.any() and not j.any():
            break
        move = step[np.arange(p), i, j]
        i -= (i > 0) & (move != 2)
        j -= (j > 0) & (move != 1)
    check(not i.any() and not j.any() and bool((left <= right).all()))
    return (left + right) / 2


def _locate(controls: list[dict], probes: list[dict], bank: dict, size: dict) -> dict:
    predictions = defaultdict(list)
    keys = list(dict.fromkeys(row["name"] for row in controls + probes if row["name"] in bank))
    if not keys:
        return {}
    lengths = {k: len(bank[k]) for k in keys}
    # At most ten speakers per script and two readings per Japanese carrier.
    check(len(keys) <= 40 and max(lengths.values()) <= MAX_FRAMES)
    tasks = []
    for probe in probes:
        x = probe["name"]
        if x not in bank:
            continue
        for ref in controls:
            k = ref["name"]
            if k in bank and k != x and ref["speaker"] != probe.get("speaker"):
                tasks.append((k, x, ref))
    if not tasks:
        return {}
    width = max(lengths.values())
    batch = min(64, 4_000_000 // width**2)
    for start in range(0, len(tasks), batch):
        group = tasks[start:start+batch]
        spans = np.asarray([[lengths[k], lengths[x]] for k, x, _ in group])
        n, m = spans.max(axis=0)
        costs = np.zeros((len(group), n, m), dtype=np.float32)
        for u, (k, x, _) in enumerate(group):
            costs[u, :lengths[k], :lengths[x]] = np.clip(1 - bank[k] @ bank[x].T, 0, 2)
        cuts = np.asarray([[round(r[s]*RATE/HOP) for s in ("start", "end")] for _, _, r in group])
        moved = project(costs, spans, np.minimum(cuts, spans[:, :1]))
        for (k, x, r), est in zip(group, moved, strict=True):
            simple = [r[s] * size[x] / size[k] for s in ("start", "end")]
            aligned = [min(size[x]/RATE, float(v)*HOP/RATE) for v in est]
            predictions[x].append((r["speaker"], simple, aligned))
    return {key: combine(vals) for key, vals in predictions.items()}


def combine(values: list) -> dict:
    """Median within speaker first, then across speakers for equal weight."""
    people = sorted({v[0] for v in values})
    check(bool(people))
    result: dict = {"people": len(people)}
    for index, name in ((1, "relative"), (2, "aligned")):
        pairs = np.stack([np.median([v[index] for v in values if v[0] == speaker], axis=0) for speaker in people])
        center = np.median(pairs, axis=0)
        result[name] = {"start": float(center[0]), "end": float(center[1]),
                        "spread": float(np.median(np.abs(pairs-center), axis=0).max())}
    return result


def transfer(controls: list[dict], probes: list[dict], audios: dict) -> dict:
    """Match by carrier ID only. Never pair two readings by the same person."""
    sizes = {k: len(x) for k, x in audios.items()}
    bank = {k: v for k, x in audios.items() if (v := spectrum(x)) is not None}
    out = {}
    for carrier in sorted({v["carrier"] for v in probes}):
        refs = [a for a in controls if a["carrier"] == carrier]
        unknown = [a for a in probes if a["carrier"] == carrier]
        out.update(_locate(refs, unknown, bank, sizes))
    return out


def compare(measurements: dict, rows: list[dict]) -> dict:
    summary: dict = {"attempted": len(rows)}
    for method in ("relative", "aligned"):
        errors = []
        for row in rows:
            if row["name"] in measurements:
                est = measurements[row["name"]][method]
                errors.append([1000*abs(est[k]-row[k]) for k in ("start", "end")])
        check(bool(errors))
        worst = [max(z) for z in errors]
        summary[method] = {"measured": len(errors), "medianStartMs": float(median(z[0] for z in errors)),
                           "medianEndMs": float(median(z[1] for z in errors)),
                           "medianWorstMs": float(median(worst)), "p90WorstMs": float(np.quantile(worst, .90)),
                           "withinMs": {str(n): sum(x <= n+1.e-9 for x in worst) for n in (20, 40, 80, 120)}}
    return summary
