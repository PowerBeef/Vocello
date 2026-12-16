"""Numerical survival of a synthetic adapter. No speech, learned tensors or samples leave the process."""
from __future__ import annotations

from typing import Any

import numpy as np

from qwen3_dense import check
from qwen3_packing import Affine, compact, encode, expand


def response(intended: np.ndarray, delivered: np.ndarray) -> dict:
    """Use FP64 reductions even with FP32 operands. Keep a zero denominator undefined."""
    check(intended.shape == delivered.shape and intended.ndim == 2 and intended.size > 0
          and intended.dtype == delivered.dtype == np.float32
          and bool(np.isfinite(intended).all() and np.isfinite(delivered).all()), "invalid update")

    def inner(x: np.ndarray, y: np.ndarray) -> float:
        return float(np.einsum("ij,ij->", x, y, dtype=np.float64))

    a = inner(intended, intended) ** .5
    b = inner(delivered, delivered) ** .5
    diff = delivered - intended
    c = inner(diff, diff) ** .5
    check(np.isfinite([a, b, c]).all().item(), "invalid reduction")
    return {"intendedNorm": a, "deliveredNorm": b, "errorNorm": c,
            "ratio": b / a if a else None,
            "cosine": float(np.clip(inner(intended, delivered) / (a * b), -1., 1.)) if a and b else None,
            "relativeError": c / a if a else None}


def transport(base: Affine, x: np.ndarray, merged: np.ndarray, probes: np.ndarray, policy: str) -> dict:
    """Report both rounding stages and their action on unused, frozen normalized inputs."""
    check(x.shape == merged.shape and probes.ndim == 2 and probes.shape[1] == x.shape[1]
          and x.dtype == merged.dtype == probes.dtype == np.float32, "incompatible matrix probes")
    rounded = expand(compact(merged))
    packed = encode(rounded, 8, policy)
    intended = merged - x
    q_delta = packed.decode(8) - base.decode(8)
    moved = q_delta != 0
    before, after = base.words.view("u1"), packed.words.view("u1")
    check(before.shape == after.shape == x.shape, "expected a Q8 matrix")
    return {"elements": int(x.size), "groups": int(base.scales.size), "rows": len(probes),
            "changed": int(moved.sum()), "changedCodes": int(np.count_nonzero(before != after)),
            "changedScales": int(np.count_nonzero(base.scales != packed.scales)),
            "changedOffsets": int(np.count_nonzero(base.offsets != packed.offsets)),
            "changedDespiteNoRoundChange": int(np.count_nonzero(moved & (rounded == x))),
            "rounding": response(intended, rounded - x), "packing": response(intended, q_delta),
            "projections": response(probes @ intended.T, probes @ q_delta.T)}


def compare(before: dict, after: dict) -> dict:
    """One artificial two-group exercise. Improvements here have no product-quality implication."""
    result: dict[str, Any] = {key: after[key] - before[key] for key in
                              ("primaryCE", "residualCE", "objective", "primaryHits", "residualHits")}
    warnings = [key for key in ("primaryHits", "residualHits") if result[key] < 0]
    for field in ("primaryCE", "residualCE", "objective"):
        if result[field] > 0:
            warnings.append(field)
    if not after["stopGreedy"]:
        warnings.append("teacherStop")
    free = after["freeRun"]
    if not (free["stopped"] and free["groups"] == 2):
        warnings.append("freeStop")
    if free["matchedCodes"] != [16, 16]:
        warnings.append("freeCodes")
    return {"change": result, "exceptions": warnings,
            "objectiveOnlyWouldMiss": bool(warnings) and result["objective"] < 0}



def slopes(gradient: float, probes: list[tuple[float, float, float]]) -> dict:
    """Central differences on a unit direction. Require agreement at both step sizes."""
    check(np.isfinite(gradient).item() and gradient > 0 and len(probes) == 2, "missing gradient evidence")
    errors, numerical = [], []
    for step, minus, plus in probes:
        check(step > 0 and np.isfinite([step, minus, plus]).all().item(), "invalid directional derivatives")
        slope = (plus - minus) / (2 * step)
        numerical.append(slope)
        errors.append(abs(slope - gradient) / gradient)
    check(probes[0][0] == 2 * probes[1][0] and max(errors) <= .03, "directional derivative mismatch")
    return {"norm": gradient, "central": numerical, "steps": [p[0] for p in probes], "relativeErrors": errors}


def gradient_check(engine: Any, batch: tuple) -> dict:
    """At zero initialization only B can carry gradients. Probe each loss before clipping or optimization."""
    t = engine.t
    active = [p for name, p in engine.parameters.items() if name.endswith(".B")]
    check(len(active) == 56 and all(t.count_nonzero(p).item() == 0 for p in active), "requires a fresh adapter")
    results = {}
    for i, label in enumerate(("primary", "residual")):
        losses = engine.losses(engine.outputs(*batch), batch[1])
        derivatives = t.autograd.grad(losses[i], active)
        del losses
        check(all(t.isfinite(x).all().item() and t.count_nonzero(x).item() for x in derivatives),
              "loss did not reach every adapter")
        norm = float(sum((x.double() ** 2).sum().item() for x in derivatives) ** .5)
        check(norm > 0 and np.isfinite(norm).item(), "invalid derivative")
        probes = []
        with t.no_grad():
            try:
                for radius in (.004, .002):
                    step = radius / norm
                    y = []
                    for sign in (-1., 1.):
                        for parameter, derivative in zip(active, derivatives, strict=True):
                            parameter.copy_(derivative * (sign * step / norm))
                        y.append(float(engine.losses(engine.outputs(*batch), batch[1])[i]))
                    probes.append((step, y[0], y[1]))
            finally:
                for parameter in active:
                    parameter.zero_()
        results[label] = slopes(norm, probes)
    check(all(p.grad is None for p in engine.parameters.values()), "probe accumulated a gradient")
    return results
