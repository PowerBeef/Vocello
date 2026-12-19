"""Exploratory readout of fixed prefixes. Never score a take, move a stop or change the sampler."""
from __future__ import annotations

import base64
from dataclasses import dataclass
import hashlib

import numpy as np

from qc import multimodal, store, text_influence
from qwen3_dense import check
from qwen3_history import EOS, distribution, draw, uniform_draw, uniforms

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


def progress(positions: np.ndarray, widths: list[int]) -> dict:
    """Describe sustained text progress, independent of the stop decision or audio quality."""
    check(positions.ndim == 1 and positions.size > 0 and bool(widths)
          and all(type(w) is int and w > 0 for w in widths) and sum(widths) > 1
          and np.all(np.isnan(positions) | ((positions >= 0) & (positions <= sum(widths) - 1))),
          "invalid progress positions")
    # A jump can cross several thresholds while skipping an entire sentence.
    # Require three consecutive visits *inside* each sentence to credit entry.
    start = 0
    entries = []
    for width in widths:
        inside = (positions >= start) & (positions < start + width)
        entries.append(crossing(inside, 1))
        start += width
    milestones = {str(percent): crossing(positions, (start - 1) * (percent / 100))
                  for percent in (10, 25, 50, 75, 90)}
    late = milestones["90"]
    return {"crossings": milestones, "sentenceEntries": entries,
            "framesAfter90": None if late is None else int(positions.size) - late}


# Three frames confirm a crossing. The extra two frames matter for prefix decisions.
_WINDOW = 50  # Four seconds of 12.5 Hz codec frames.
_MILESTONES = ("25", "50", "75", "90")


def _supported(pos: np.ndarray, trailing: bool) -> bool:
    # Trailing text is initially hidden by the feedback mask. Allow at most
    # one second of acquisition, never trim a gap at the end.
    if trailing:
        observed = np.flatnonzero(np.isfinite(pos))
        if observed.size:
            pos = pos[min(12, int(observed[0])):]
    missing = np.isnan(pos)
    return bool(pos.size >= 3 and 10 * missing.sum() <= pos.size and not missing[-1]
                and crossing(missing, 1) is None)


def detect_progress(positions: np.ndarray, widths: list[int], *, trailing: bool, finished: bool) -> dict:
    """Prefix alarms plus separate end-of-history observations. Never decide EOS."""
    check(type(trailing) is bool and type(finished) is bool, "invalid reading state")
    timing = progress(positions, widths)
    holds: dict[str, int | None] = {"before90": None, "from90": None}
    if len(positions) >= _WINDOW + 2:
        # A new high needs three successive votes. The value at t uses only
        # rows t-2 through t. A missing row cannot be a vote or a new high.
        windows = np.lib.stride_tricks.sliding_window_view
        floor = windows(positions, 3).min(axis=1)
        high = np.maximum.accumulate(np.where(np.isnan(floor), -1., floor))
        spans = windows(high, _WINDOW)
        valid = np.isfinite(floor)
        eligible = valid[:len(spans)] & valid[_WINDOW - 1:] & (spans[:, -1] - spans[:, 0] <= 1)
        late = .9 * (sum(widths) - 1)
        # Don't use time on opposite sides of the boundary to make a hold.
        for label, phase in (("before90", spans[:, -1] < late), ("from90", spans[:, 0] >= late)):
            for start in np.flatnonzero(eligible & phase):
                end = int(start) + _WINDOW + 1
                if _supported(positions[start:end + 1], False):
                    holds[label] = end
                    break
    terminal = None
    if finished and _supported(positions, trailing):
        terminal = {"unreached90": timing["crossings"]["90"] is None,
                    "unvisitedSentences": [i for i, value in enumerate(timing["sentenceEntries"]) if value is None]}
    return {"holdConfirmedAt": holds, "terminal": terminal, "neverGates": True}


@dataclass(frozen=True)
class ReadingSample:
    """One head selection on one verified conditioning history, with no audio or stop logits."""

    conditioning: str
    seed: int
    widths: tuple[int, ...]
    trailing: bool
    positions: np.ndarray


def matched_delays(sample: ReadingSample, peers: list[ReadingSample]) -> dict:
    """Use a fixed, independent set of complete seeds. Fail closed on a mixed baseline."""
    group = [sample, *peers]
    check(bool(sample.conditioning) and all(
        (s.conditioning, s.widths, s.trailing) == (sample.conditioning, sample.widths, sample.trailing)
        and type(s.seed) is int and 0 <= s.seed < 2**64 for s in group)
        and len({s.seed for s in group}) == len(group), "unmatched or duplicate reading controls")
    widths = list(sample.widths)
    times = [progress(s.positions, widths) for s in group]
    result: dict = {"peers": len(peers), "milestones": None, "neverGates": True}
    if len(peers) < 3:
        return {**result, "reason": "insufficientPeers"}
    if any(not _supported(s.positions, s.trailing) or t["crossings"]["90"] is None
           or None in t["sentenceEntries"] for s, t in zip(peers, times[1:], strict=True)):
        return {**result, "reason": "incompletePeer"}
    milestones = {}
    for key in _MILESTONES:
        latest = max(t["crossings"][key] for t in times[1:])
        # Check after the last on-time onset can be confirmed.
        decision = latest + max(13, latest // 4) + 2
        if decision >= len(sample.positions) or not _supported(sample.positions[:decision + 1], sample.trailing):
            continue
        threshold = (sum(widths) - 1) * (int(key) / 100)
        onset = crossing(sample.positions[:decision + 1], threshold)
        milestones[key] = {"checkedAt": decision, "late": onset is None}
    result["milestones"] = milestones
    return result


def draw_interval(probabilities: np.ndarray, column: int, uniform: float) -> dict:
    """Locate a recorded choice under one policy, including when it would no longer be drawn."""
    check(probabilities.shape == (2049,) and np.isfinite(probabilities).all()
          and np.all(probabilities >= 0) and abs(float(probabilities.sum(dtype=np.float64)) - 1) < 1e-7
          and 0 <= column < probabilities.size and 0 < uniform < 1, "invalid categorical interval")
    cumulative = probabilities.cumsum(dtype=np.float64)
    left = float(cumulative[column - 1]) if column else 0.0
    right = float(cumulative[column])
    # draw() counts entries strictly below the uniform. Left is open, right closed.
    return {"left": left, "right": right, "mass": float(probabilities[column]),
            "selected": left < uniform <= right, "margin": float(min(uniform - left, right - uniform))}


def draw_trial(codes: np.ndarray, seed: int, step: int, probabilities: np.ndarray, replacements: list[int]) -> dict:
    """Build only the private XCTest intervention. Never change a generation request's seed.

    Supply the filtered native Talker distribution at the selected frame, and the distinct
    alternative speech codes observed when replaying the same prefix with other arithmetic.
    Use a separate key only for that frame, well inside the desired interval. The native
    fixture verifies the full control, the prefix and the actual selection independently.
    """
    check(codes.ndim == 2 and codes.shape[1] == 16 and codes.dtype.kind in "iu"
          and type(step) is int and 2 <= step < len(codes) <= 2048
          and type(seed) is int and 0 <= seed < 2**64 and bool(np.all((codes >= 0) & (codes < 2048))),
          "invalid trial history")
    original = int(codes[step, 0])
    check(1 <= len(replacements) <= 3 and all(type(c) is int and 0 <= c < 2048 and c != original
                                            for c in replacements)
          and len(set(replacements)) == len(replacements), "invalid replacement codes")
    uniform = uniform_draw(seed, step)
    check(draw_interval(probabilities, original, uniform)["selected"], "original choice does not replay")
    alternatives = []
    for code in sorted(replacements):
        bounds = draw_interval(probabilities, code, uniform)
        check(bounds["mass"] > 0, "replacement outside native support")
        middle = (bounds["left"] + bounds["right"]) / 2
        quarter = bounds["mass"] / 4
        # Bounded diagnostic key search. Do not substitute another code if this fails.
        key = next((i for i in range(500_000) if i != seed
                    and abs(uniform_draw(i, step) - middle) < quarter), None)
        check(key is not None, "no interior draw found for this intervention")
        alternatives.append({"code": code, "key": key})
    digest = hashlib.sha256(codes.astype("<i4").tobytes()).digest()
    return {"step": step, "original": original, "controlDigest": base64.b64encode(digest).decode("ascii"),
            "alternatives": alternatives}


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


def influences(layout: store.Layout, names: list[str], selected: list[str]) -> dict:
    """Match by trace contents. Trace ordinals restart in each source session."""
    found = {}
    for name in names:
        folder = multimodal.session_dir(layout, name)
        _, bound, report, vectors = text_influence.verified_vectors(layout, folder)
        used = 0
        for take, row, a in zip(bound["takes"], report["rows"], vectors, strict=True):
            key = take["traceSHA256"]
            if key not in selected:
                continue
            check(key not in found, "duplicate influence trace")
            found[key] = {"language": bound["language"], "resultsSHA256": report["resultsSHA256"],
                          "saved": row["saved"], "ranges": [s["tokensChangedRange"] for s in row["sentences"]],
                          "tv": a}
            used += 1
        check(used > 0, "unused influence session")
    check(len(selected) == len(found) and set(selected) == found.keys(), "missing or ambiguous influence trace")
    return found


def responses(pos: np.ndarray, widths: list[int], probe: dict, late: int | None) -> dict:
    """Compare only the same steps. A visit need not be a spoken word or a causal dependency."""
    tv = probe["tv"]
    ends = np.cumsum(widths)
    ranges = [[int(b) - n + 1, int(b) - 1] for b, n in zip(ends, widths, strict=True)]
    check(probe["ranges"] == ranges and tv.shape == (len(widths), len(pos)), "different sentence boundaries or frames")
    rows = []
    for i, (width, end) in enumerate(zip(widths, ends, strict=True)):
        mask = (pos >= end - width) & (pos < end)
        own = tv[i, mask]
        counts = {"frames": int(own.size), "meanTV": float(own.mean()) if own.size else None,
                  "strongest": None, "meanLead": None}
        if own.size and len(widths) > 1:
            rival = np.delete(tv[:, mask], i, axis=0).max(axis=0)
            counts.update(strongest=int((own > rival).sum()), meanLead=float((own - rival).mean()))
        rows.append(counts)
    split = None
    if late is not None and 0 < late < len(pos):
        split = {"before": tv[:, :late].mean(axis=1).tolist(), "fromLate": tv[:, late:].mean(axis=1).tolist()}
    return {"resultsSHA256": probe["resultsSHA256"], "saved": probe["saved"], "visits": rows, "splitTV": split}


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

    def positions(self, count: int) -> np.ndarray:
        check(count in (1, 5, 9) and np.all(self.mass <= 1.00001), "incomplete reading")
        mass = self.mass[:count]
        ok = mass >= .01
        available = ok.sum(axis=0)
        order = np.sort(np.where(ok, self.winner[:count], self.tokens), axis=0)
        j = np.arange(self.frames)
        middle = (order[np.maximum(0, available - 1) // 2, j] + order[available // 2, j]) / 2
        return np.where(available > count // 2, middle, np.nan)

    def describe(self, count: int, probe: dict | None = None) -> dict:
        pos = self.positions(count)
        mass = self.mass[:count]
        timing = progress(pos, self.widths)
        result = {"meanMass": float(mass.mean(dtype=np.float64)), "missing": int(np.isnan(pos).sum()),
                  "half": timing["crossings"]["50"], "late": timing["crossings"]["90"],
                  "detector": detect_progress(pos, self.widths, trailing=self.trailing, finished=True),
                  "progress": timing, "visits": visits(pos, self.widths)}
        if probe is not None:
            result["influence"] = responses(pos, self.widths, probe, result["late"])
        return result

    def report(self, logits: np.ndarray, codes: np.ndarray, seed: int, probe: dict | None = None) -> dict:
        check(len(codes) == self.frames, "different reading length")
        heads = {str(k): self.describe(k, probe) for k in (1, 5, 9)}
        raw, filtered = distribution(logits, codes)
        check(np.array_equal(draw(filtered, seed), np.append(codes, EOS)), "unreproduced stop history")
        p, u = filtered[:, -1], uniforms(seed, self.frames + 1)
        # Exclude the terminal EOS. Every remaining observation corresponds to 80 ms.
        intervals = [draw_interval(row, int(code), float(value))
                     for row, code, value in zip(filtered[:-1], codes, u[:-1], strict=True)]
        closest = min(range(self.frames), key=lambda i: intervals[i]["margin"])
        rarest = min(range(self.frames), key=lambda i: intervals[i]["mass"])
        late = heads["5"]["late"]
        # The last twelve earlier choices could save at most 0.96 s.
        # Exclude them for a separate check of material overruns.
        earlier = opportunities(p[:-13], u[:-13], 0) if self.frames >= 13 else None
        return {"frames": self.frames, "trailing": self.trailing, "heads": heads,
                "closestBoundary": {"frame": closest, **intervals[closest]},
                "leastLikelyChoice": {"frame": rarest, **intervals[rarest]},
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
