"""Exploratory readout of fixed prefixes. Never score a take, move a stop or change the sampler."""
from __future__ import annotations

import numpy as np

from qwen3_dense import check
from qwen3_history import EOS, distribution, draw, uniforms

# Frozen on four other Japanese texts. Order matters for the sensitivity checks.
HEADS = ((3, 0), (3, 1), (3, 13), (3, 12), (1, 5), (18, 2), (2, 11), (17, 9), (14, 14))


def sentence_widths(parts: list[str], token_bytes: list[int]) -> list[int]:
    """Map complete sentences to token ranges. Keep spaces and reject a straddling merge."""
    check(bool(parts) and all(parts) and bool(token_bytes) and all(type(n) is int and n > 0 for n in token_bytes),
          "incomplete reading boundaries")
    ends = np.cumsum([len(p.encode()) for p in parts])
    stops = np.cumsum(token_bytes)
    idx = np.searchsorted(stops, ends)
    check(stops[-1] == ends[-1] and np.array_equal(stops[idx], ends), "sentence boundary cuts a token")
    return np.diff(idx + 1, prepend=0).tolist()


def crossing(positions: np.ndarray, threshold: float) -> int | None:
    high = positions >= threshold
    starts = np.flatnonzero(high[:-2] & high[1:-1] & high[2:])
    return int(starts[0]) if starts.size else None


def visits(positions: np.ndarray, widths: list[int]) -> list[dict]:
    check(positions.ndim == 1 and bool(widths) and min(widths) > 0 and
          np.all(np.isnan(positions) | ((positions >= 0) & (positions < sum(widths)))), "invalid reading range")
    rows, start = [], 0
    for width in widths:
        active = (positions >= start) & (positions < start + width)
        edges = np.diff(active.astype(int), prepend=0, append=0)
        a, b = np.flatnonzero(edges == 1), np.flatnonzero(edges == -1)
        rows.append({"tokens": width, "frames": int(active.sum()), "longest": int((b - a).max(initial=0)),
                     "first": int(a[0]) if len(a) else None, "endExclusive": int(b[-1]) if len(b) else None})
        start += width
    return rows


class Reading:
    """Observe just the selected text columns. Discard attention matrices at each layer."""

    def __init__(self, first: int, frames: int, widths: list[int], trailing: bool):
        check(bool(widths) and all(type(n) is int and n > 0 for n in widths) and type(trailing) is bool,
              "invalid sentence widths or layout")
        self.tokens = sum(widths)
        check(self.tokens > 1 and frames >= 2 and
              first == (9 if trailing else 10 + self.tokens) and first + frames >= 9 + self.tokens,
              "unsupported reading layout")
        self.frames, self.widths, self.first = frames, widths, first
        self.trailing = trailing
        self.mass = np.full((len(HEADS), frames), np.nan, dtype=np.float32)
        self.winner = np.zeros((len(HEADS), frames), dtype=int)

    def __call__(self, layer: int, probabilities: np.ndarray) -> None:
        size = self.first + self.frames + 1  # Last row predicts stop. It produces no audio.
        check(probabilities.shape == (16, size, size), "unexpected attention shape")
        for i, (where, head) in enumerate(HEADS):
            if where != layer:
                continue
            check(np.isnan(self.mass[i]).all(), "duplicate reading layer")
            region = probabilities[head, self.first:-1, 9:9 + self.tokens]
            if self.trailing:
                # These keys also carry audio. Remove self plus four predecessors
                # *after* softmax, with no redistribution onto the remaining text.
                region = np.where(np.arange(self.tokens) + 5 <= np.arange(self.frames)[:, None], region, 0.)
            check(np.all((region >= 0) & (region <= 1)), "invalid target probability")
            self.mass[i] = region.sum(axis=1)
            self.winner[i] = region.argmax(axis=1)

    def describe(self, count: int) -> dict:
        check(count in (1, 5, 9) and np.all(self.mass <= 1.00001), "incomplete reading")
        mass = self.mass[:count]
        ok = mass >= .01
        available = ok.sum(axis=0)
        order = np.sort(np.where(ok, self.winner[:count], self.tokens), axis=0)
        j = np.arange(self.frames)
        middle = (order[np.maximum(0, available - 1) // 2, j] + order[available // 2, j]) / 2
        pos = np.where(available > count // 2, middle, np.nan)
        return {"meanMass": float(mass.mean(dtype=np.float64)), "missing": int(np.isnan(pos).sum()),
                "half": crossing(pos, .5 * (self.tokens - 1)), "late": crossing(pos, .9 * (self.tokens - 1)),
                "visits": visits(pos, self.widths)}

    def report(self, logits: np.ndarray, codes: np.ndarray, seed: int) -> dict:
        check(len(codes) == self.frames, "different reading length")
        heads = {str(k): self.describe(k) for k in (1, 5, 9)}
        raw, filtered = distribution(logits, codes)
        check(np.array_equal(draw(filtered, seed), np.append(codes, EOS)), "unreproduced stop history")
        p, u = filtered[:, -1], uniforms(seed, self.frames + 1)
        late = heads["5"]["late"]
        # The last twelve earlier choices could save at most 0.96 s.
        # Exclude them for a separate check of material overruns.
        earlier = opportunities(p[:-13], u[:-13], 0) if self.frames >= 13 else None
        return {"frames": self.frames, "trailing": self.trailing, "heads": heads,
                "stop": {"final": float(p[-1]), "finalRaw": float(raw[-1, -1]),
                         "prior": opportunities(p[:-1], u[:-1], 0), "atLeastSecondEarlier": earlier,
                         "fromLate": opportunities(p[late:-1], u[late:-1], late) if late is not None else None}}


def opportunities(p: np.ndarray, u: np.ndarray, offset: int) -> dict:
    """EOS is last in ID order. Test its odds in isolation at each *recorded* prefix.

    A factor f would put u in the EOS interval iff f > (1-u)(1-p)/(u*p).
    No re-ranking, top-k expansion or rollout. A different draw could change all later logits.
    """
    check(p.ndim == 1 and len(p) > 0 and p.shape == u.shape and np.all((u > 0) & (u < 1)) and
          np.all((p >= 0) & (p < 1) & (u <= 1 - p + 1e-12)), "invalid nonterminal choices")
    on = np.flatnonzero(p)
    factors = (1 - u[on]) * (1 - p[on]) / (u[on] * p[on])
    return {"frames": len(p), "supported": len(on), "max": float(p.max()),
            "maxAt": offset + int(p.argmax()) if len(on) else None,
            "minOddsFactor": float(factors.min()) if len(on) else None,
            "minAt": offset + int(on[factors.argmin()]) if len(on) else None}
