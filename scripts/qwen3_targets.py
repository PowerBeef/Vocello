"""Explicit supervised positions for one 12 Hz group at a time. No automatic loss shifting."""
from __future__ import annotations

from collections.abc import Sequence
import re
from typing import NamedTuple

import numpy as np

from qwen3_dense import check

IGNORE = -100
EOS = 2150
RANK = 8
ADAPTER = re.compile(r"talker\.model\.layers\.(?:0|[1-9]|1\d|2[0-7])\.self_attn\.[qv]_proj\.weight")


class Targets(NamedTuple):
    primary: np.ndarray
    frame_positions: np.ndarray
    earlier: np.ndarray
    residual: np.ndarray


def targets(prefixes: Sequence[int], clips: list[np.ndarray]) -> Targets:
    """A prefix includes the final conditioning row. It predicts code zero of the first new frame."""
    check(bool(clips) and len(prefixes) == len(clips)
          and all(type(n) is int and 1 <= n <= 8192 for n in prefixes)
          and all(c.ndim == 2 and c.shape[1] == 16 and c.dtype.kind in "iu" and 0 < len(c) <= 4096
                  and int(c.min()) >= 0 and int(c.max()) < 2048 for c in clips), "invalid teacher batch")
    size = max(p + len(c) for p, c in zip(prefixes, clips, strict=True))
    primary = np.full((len(clips), size), IGNORE, dtype=np.int64)
    positions = []
    for i, (p, c) in enumerate(zip(prefixes, clips, strict=True)):
        start, stop = p - 1, p - 1 + len(c)
        primary[i, start:stop] = c[:, 0]
        primary[i, stop] = EOS
        positions.extend((i, j) for j in range(start, stop))
    codes = np.concatenate(clips).astype(np.int64)
    return Targets(primary, np.asarray(positions, dtype=np.int64), codes[:, :-1].copy(), codes[:, 1:].copy())


def adapters(header: dict) -> dict[str, tuple[int, int]]:
    found = {key.removeprefix("talker.").removesuffix(".weight"): tuple(v["shape"]) for key, v in header.items()
             if ADAPTER.fullmatch(key) and v.get("dtype") == "BF16"}
    expected = {f"model.layers.{i}.self_attn.{part}_proj": (width, 2048)
                for i in range(28) for part, width in (("q", 2048), ("v", 1024))}
    check(found == expected and sum((a + b) * RANK for a, b in expected.values()) == 1_605_632,
          "adapter list differs from the frozen 1.7B Talker contract")
    return expected
