"""Counterfactual storage of a synthetic rank-eight update. Only return numerical summaries."""
from __future__ import annotations

import numpy as np

from qwen3_dense import Weights, check, softmax
from qwen3_targets import EOS, RANK, adapters
from qwen3_teacher import Teacher
from qwen3_transfer import response


def independent_student(trained: Teacher, installed: Weights, *, half: bool) -> tuple[Teacher, dict]:
    """Apply the same frozen update on the installed hybrid, without changing its weights.

    Only storage changes between the variants. Restore both factors to FP32
    before the two products. No dynamic quantization and no runtime path.
    """
    t = trained.t
    check(not t.is_grad_enabled(), "inference only")
    engine = Teacher(t, installed, alpha=int(trained.scale * RANK))
    count, underflow = 0, 0
    for name, (rows, width) in adapters(trained.parent.header).items():
        for suffix, shape in ((".A", (RANK, width)), (".B", (rows, RANK))):
            key = name + suffix
            x = trained.parameters[key].detach()
            check(x.dtype == t.float32 and tuple(x.shape) == shape, "wrong factors")
            stored = x.half() if half else x
            y = stored.float()
            check(bool(t.isfinite(y).all()), "invalid factors")
            underflow += int(((x != 0) & (y == 0)).sum())
            count += stored.numel() * stored.element_size()
            engine.parameters[key] = y
    check(set(engine.parameters) == set(trained.parameters) and count == 1_605_632 * (2 if half else 4),
          "incomplete factors")
    engine.mode = "adapter"
    return engine, {"bytesPerParent": count, "nonzeroLost": underflow}


def project(trained: Teacher, narrowed: Teacher, probes: dict, header: dict) -> dict:
    """Compare retained low-rank actions on the same normalized inputs as the repacked matrices."""
    check(not trained.t.is_grad_enabled() and trained.scale == narrowed.scale, "invalid projection")
    rows = {}
    for name in adapters(header):
        x = trained.t.from_numpy(probes[name.rsplit(".", 1)[0] + "."])
        signals = []
        for teacher in (trained, narrowed):
            a, b = (teacher.parameters[name + suffix] for suffix in (".A", ".B"))
            signals.append((((x @ a.T) @ b.T) * teacher.scale).numpy())
        rows[name] = response(*signals)
    return rows


def _compare(before: np.ndarray, after: np.ndarray) -> dict:
    check(before.ndim == 2 and before.shape == after.shape and before.size > 0
          and bool(np.isfinite(before).all() and np.isfinite(after).all()), "invalid control")
    p = softmax(before.astype(float))
    q = softmax(after.astype(float))
    tv = .5 * np.abs(p - q).sum(axis=1)
    return {"positions": len(before), "changed": int(np.count_nonzero(before.argmax(1) != after.argmax(1))),
            "maxTV": float(tv.max()), "meanTV": float(tv.mean())}


def stability(before: tuple, after: tuple) -> dict:
    """No loss targets here. Check legal primary and residual choices on the same trailing-text history."""
    x, z = before
    y, w = after
    check(x.shape == y.shape and x.ndim == 2 and x.shape[1] > EOS and z.shape == w.shape
          and z.shape == (6, 15, 2048) and len(x) == 7, "missing trailing-text control")
    # Same two-group minimum as the exercise. Ignore other non-speech classes.
    a, b = [v[:, [*range(2048), EOS]].copy() for v in (x, y)]
    for v in (a, b):
        v[:2, -1] = np.finfo(v.dtype).min
    return {"leading": _compare(a.astype(float), b.astype(float)),
            "details": _compare(z.reshape(-1, 2048), w.reshape(-1, 2048)),
            "stop": [{"count": int((v.argmax(1) == 2048).sum()),
                      "maxProbability": float(softmax(v[2:].astype(float))[:, -1].max())} for v in (a, b)]}


def read_logits(engine: Teacher, batch: tuple) -> tuple:
    check(not engine.t.is_grad_enabled(), "inference only")
    return tuple(v.numpy() for v in engine.outputs(*batch))
