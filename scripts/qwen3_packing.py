"""Offline reproduction of affine MLX payloads. Does not load the MLX runtime or write a model."""
from __future__ import annotations

from typing import NamedTuple

import numpy as np

from qwen3_dense import check, unpack

GROUP = 64
# The reference and reciprocal variants differ only in how the FP32 quotients are computed.
ARITHMETIC = ("division", "reciprocal", "mixed", "away")


class Affine(NamedTuple):
    words: np.ndarray
    scales: np.ndarray
    offsets: np.ndarray

    def decode(self, bits: int) -> np.ndarray:
        return unpack(self.words, expand(self.scales), expand(self.offsets), bits)


def expand(raw: np.ndarray) -> np.ndarray:
    check(raw.dtype == "<u2", "expected little-endian bfloat16")
    return (raw.astype("<u4") << 16).view("<f4")


def compact(x: np.ndarray) -> np.ndarray:
    """Round finite FP32 to BF16 once, breaking ties toward an even retained bit."""
    check(x.dtype == "<f4" and bool(np.isfinite(x).all()), "expected finite fp32 input")
    u = x.view("<u4")
    rounded = ((u + 32767 + ((u >> 16) & 1)) >> 16).astype("<u2")
    check(bool(np.isfinite(expand(rounded)).all()), "bf16 overflow")
    return rounded


def encode(x: np.ndarray, bits: int, arithmetic: str = "division") -> Affine:
    """Unsigned codes in increasing column order, with exact zero on the FP32 grid when possible."""
    check(x.dtype == "<f4" and x.ndim == 2 and 0 < x.size and x.shape[1] % GROUP == 0
          and bits in (4, 8) and arithmetic in ARITHMETIC and bool(np.isfinite(x).all()), "invalid affine input")
    block = x.reshape(len(x), -1, GROUP)
    low = block.min(axis=-1)
    high = block.max(axis=-1)
    edge = np.where(np.abs(low) > np.abs(high), low, high)
    top = (1 << bits) - 1

    def divide(a: np.ndarray, b: np.ndarray, final: bool = False) -> np.ndarray:
        if arithmetic == "reciprocal" or arithmetic == "mixed" and final:
            return a * np.reciprocal(b)
        return a / b

    def nearest(v: np.ndarray) -> np.ndarray:
        if arithmetic == "away":
            return np.copysign(np.floor(np.abs(v) + .5), v)
        return np.rint(v)

    width = divide(high - low, np.asarray(top, dtype=np.float32))
    initial = np.copysign(np.maximum(width, 1e-7), -edge)
    zero = nearest(divide(edge, initial))
    usable = zero != 0
    scale = np.where(usable, divide(edge, np.where(usable, zero, 1)), initial)
    offset = np.where(usable, edge, 0)
    codes = nearest(divide(block - offset[..., None], scale[..., None], final=True))
    lanes = np.clip(codes, 0, top).reshape(len(x), -1, 32 // bits).astype("<u4")
    shifts = np.arange(0, 32, bits, dtype="<u4")
    words = np.bitwise_or.reduce(lanes << shifts, axis=-1)
    return Affine(words, compact(scale), compact(offset))


def recipe(config: dict, tensors: dict) -> dict[str, int]:
    standard = {"group_size": 64, "mode": "affine", "bits": 4}
    promoted = {"model.text_embedding"} | {
        f"model.layers.{i}.self_attn.{suffix}_proj" for i in range(28) for suffix in "qkvo"}
    complete = standard | {name: {**standard, "bits": 8} for name in promoted}
    check(config["quantization_config"] == standard and config["quantization"] == complete,
          "different mixed-precision metadata")
    modules = {k.removesuffix(".weight") for k, v in tensors.items() if k.endswith(".weight") and v["dtype"] == "U32"}
    overrides = {"talker." + name for name in promoted}
    check(len(modules) == 251 and overrides <= modules and all(name.startswith("talker.") for name in modules),
          "unexpected quantized modules")
    return {name: (8 if name in overrides else 4) for name in sorted(modules)}
