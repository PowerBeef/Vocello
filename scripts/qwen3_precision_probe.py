"""Locate the cost of changing Qwen3 precision, on fixed histories only.

Selection uses the four positions in the parent sensitivity study. Check
selected assignments at four other positions on each of the same histories.
The repeated speakers and scripts do not constitute an independent sample.
"""
from __future__ import annotations

from itertools import combinations
from pathlib import Path
from statistics import mean
import sys

import numpy as np

from qc import multimodal, store
from qwen3_dense import CP, Weights, check
import qwen3_history as history
from qwen3_precision import residual
import qwen3_reference as reference

MIB = 2**20
BUDGETS = (1, 3, 5, 8, 10, 15, 22.5, 37.5, 53.5)
ATTENTION = ("q", "k", "v", "o")
MLP = ("gate", "up", "down")
STAGES = (0, 1, 2, 3, 4)


def inventory() -> dict[str, frozenset[str]]:
    def mats(layers=STAGES, kinds=ATTENTION):
        return frozenset(f"{CP}model.layers.{n}." + ("self_attn" if k in ATTENTION else "mlp") + f".{k}_proj"
                         for k in kinds for n in layers)

    labels = {"installed": frozenset(), "attention": mats(), "feedForward": mats(kinds=MLP),
              "layers": mats(kinds=ATTENTION + MLP), "projection": frozenset({CP + "small_to_mtp_projection"}),
              "heads": frozenset(CP + f"lm_head.{i}" for i in range(15))}
    labels["predictor"] = labels["layers"] | labels["heads"] | labels["projection"]
    for size in range(1, len(STAGES)):
        for group in combinations(STAGES, size):
            name = "".join(str(i + 1) for i in group)
            labels["attention-" + name] = mats(group)
    for family, axes in (("attention", ATTENTION), ("mlp", MLP)):
        for size in range(1, len(axes)):
            for group in combinations(axes, size):
                labels[family + "-" + "-".join(group)] = mats(kinds=group)
    for n in STAGES:
        labels[f"block-{n+1}"] = mats((n,), ATTENTION + MLP)
        labels[f"mlp-{n+1}"] = mats((n,), MLP)
        for axis in ATTENTION + MLP:
            labels[f"only-{n+1}-{axis}"] = mats((n,), (axis,))
    check(len(labels) == len(set(labels.values())), "duplicated precision choices")
    return labels


def payload(header: dict, keys: frozenset[str]) -> int:
    total = 0
    for name in keys:
        record = header["talker." + name + ".weight"]
        rows, width = record["shape"]
        check(record["dtype"] == "BF16" and width % 64 == 0, "unexpected predictor layout")
        total += rows * width // 2
    return total


def new_positions(groups: int, previous: list[int]) -> list[int]:
    other = [(i * groups) // 8 for i in (1, 3, 5, 7)]
    check(len(previous) == len(other) == 4 and len(set(other + previous)) == 8
          and all(0 <= v < groups for v in previous + other), "overlapping history probe")
    return other


def pick(scores: dict, costs: dict) -> dict:
    """Choose by mean total variation only. Resolve ties in favor of the smaller file."""
    check(set(scores) == set(costs) and costs["installed"] == 0, "missing baseline")
    result = {}
    for budget in BUDGETS:
        eligible = [k for k, n in costs.items() if n <= budget * MIB]
        result[str(budget)] = min(eligible, key=lambda k: (scores[k]["meanTV"], costs[k], k))
    return result


class _Probe(Weights):
    def __init__(self, path: Path, base: Weights, high: Weights):
        super().__init__(path)
        self.base = base
        self.high = high
        self.selection: frozenset[str] = frozenset()

    def matrix(self, name: str, rows: list[int] | None = None) -> np.ndarray:
        check(name.startswith(CP) and rows is None, "predictor weights only")
        return (self.high if name in self.selection else self.base).matrix(name)


def summary(rows: list[dict]) -> dict:
    check(bool(rows), "empty precision summary")
    result = {}
    for key in rows[0]:
        costs = [r[key]["meanTV"] for r in rows]
        gains = [r[key]["meanTV"] < r["installed"]["meanTV"] for r in rows]
        result[key] = {"meanTV": mean(costs), "closer": sum(gains), "histories": len(gains),
                       "different": sum(r[key]["different"] for r in rows), "steps": 60 * len(gains)}
    return result


def _leading(rows: list[dict]) -> dict:
    result = {}
    for name in rows[0]:
        current = [r[name] for r in rows]
        steps = sum(v["steps"] for v in current)
        result[name] = {"steps": steps, "differentDraws": sum(v["differentDraws"] for v in current),
                        "meanSampleTV": sum(v["steps"] * v["sampleTV"]["mean"] for v in current) / steps,
                        "differentTop": sum(v["differentRawBest"] for v in current),
                        "differentEnd": sum(v["paths"][0]["finalDrawEOS"] != v["paths"][1]["finalDrawEOS"]
                                            for v in current)}
    return result


def _compact(scores: dict) -> dict:
    probs = np.asarray(scores["tv"])
    check(probs.shape == (4, 15) and bool(np.isfinite(probs).all()), "incomplete predictor scores")
    return {"different": int(np.sum(scores["changed"])), "meanTV": float(np.mean(probs))}


class Study:
    def __init__(self, layout: store.Layout, prior: str, directory: Path, path: Path, base: Weights, high: Weights,
                 parent: Weights, capture: str, export: str, q8: str, sizes: dict):
        source = layout.private / "sensitivity" / multimodal.validate_session_name(prior)
        receipt = source / "result.json"
        check(receipt.resolve() == receipt.absolute() and directory != source, "invalid comparison")
        self.signature = store.sha256_file(receipt)
        self.original = store.read_json(receipt)
        check(self.original["schema"] == "vocello.qwen3.sensitivity/1"
              and self.original["neverGates"] and self.original["capture"] == capture
              and self.original["uniformSHA256"] == q8 and self.original["export"] == export
              and self.original["additionalPackedBytesPerParent"] == sizes
              and self.original["summary"]["primary"]["nativeFP32ControlDrawChanges"] == 0,
              "different parent comparison")
        self.path = directory / "options.json"
        self.engine = _Probe(path, base, high)
        self.parent = parent
        self.masks = inventory()
        check(len(self.masks["predictor"]) == 51 and set(self.masks["predictor"]) == set(base.predictor),
              "unexpected predictor layout")
        self.costs = {k: payload(parent.header, v) for k, v in self.masks.items()}
        check(all(sizes[k] == self.costs[k] for k in sizes if k not in ("talker", "uniform")), "size mismatch")
        text = frozenset({"text_projection.linear_fc1", "text_projection.linear_fc2"})
        head = frozenset({"codec_head"})
        for k in text | head:
            check(base.header["talker." + k + ".weight"]["dtype"] == "U32", "expected packed weight")
        front, final = payload(parent.header, text), payload(parent.header, head)
        self.leading = {"primary": 0, "front": front, "final": final, "both": front + final,
                        "exceptFinal": sizes["talker"] - final, "higher": sizes["talker"]}
        self.first: list[dict] = []
        self.retest: list[tuple] = []
        self.heads: list[dict] = []
        self.positions: list[list[int]] = []

    def add(self, row: dict, seed: int, codes: np.ndarray, full: np.ndarray, base: np.ndarray, high: np.ndarray,
            front: np.ndarray, logits: np.ndarray) -> None:
        check(row["index"] == len(self.first), "non-contiguous records")
        first = row["frames"]
        other = new_positions(len(codes), first)
        self.positions.append(other)
        self.first.append({k: _compact(row["residual"][k]) for k in self.masks if k in row["residual"]})
        self.retest.append(tuple(np.stack([a[first], a[other]]) for a in (codes, full, base)))
        heads = {"primary": row["primary"], "higher": row["higher"]}
        for key, state, weight in (("front", front, self.engine.base), ("final", base, self.engine.high),
                                    ("both", front, self.engine.high), ("exceptFinal", high, self.engine.base)):
            heads[key] = history.compare(logits, weight.linear(state, "codec_head"), codes[:, 0], seed)
        self.heads.append(heads)

    def _score(self, index: int, secondary: bool, choices: list[str], distance) -> dict:
        codes, bf16, installed = (x[int(secondary)] for x in self.retest[index])

        def predict(w: Weights, hidden: np.ndarray) -> np.ndarray:
            return np.stack([residual(w, x, c) for x, c in zip(hidden, codes, strict=True)])

        result = {} if secondary else self.first[index].copy()
        expected = predict(self.parent, bf16)
        for k in choices:
            if k in result and k not in ("installed", "attention"):
                continue
            self.engine.selection = self.masks[k]
            d = _compact(distance(expected, predict(self.engine, installed)))
            check(k not in result or result[k] == d, "precision control did not reproduce")
            result[k] = d
        return result

    def finish(self, rows: list[dict], distance) -> dict:
        check(len(rows) == len(self.retest) == 27 and reference.digest(rows) == self.original["rows"],
              "sensitivity replay mismatch")
        measured = []
        for i in range(len(rows)):
            measured.append(self._score(i, False, list(self.masks), distance))
            print(f"precision sweep {i+1}/{len(rows)}", file=sys.stderr, flush=True)
        initial = summary(measured)
        selected = pick(initial, self.costs)
        check_set = sorted(set(selected.values()) | set(self.first[0]))
        retest = [self._score(i, True, check_set, distance) for i in range(len(rows))]
        results = {"size": self.costs, "search": initial, "selected": selected, "newPositions": summary(retest),
                   "leadingSize": self.leading, "leading": _leading(self.heads)}
        for lang in ("korean", "japanese"):
            group = [i for i, v in enumerate(rows) if v["language"] == lang]
            results[lang] = {"newPositions": summary([retest[i] for i in group]),
                             "leading": _leading([self.heads[i] for i in group])}
        store.write_json_atomic(self.path, {"schema": "vocello.qwen3.options/1", "prior": self.signature,
                                          "assignments": {k: sorted(v) for k, v in self.masks.items()},
                                          "search": measured, "positions": self.positions, "retest": retest,
                                          "leading": self.heads, "summary": results,
                                          "neverGates": True, "audioQuality": "NOT_ASSESSED"})
        return results
