#!/usr/bin/env python3
"""A throwaway local gradient and label diagnostic. Accepts no audio, text or training dataset."""
from __future__ import annotations

import argparse
import importlib
import io
import json
import os
from pathlib import Path
import sys
from typing import Any

import numpy as np

from qc import multimodal, runtime, store
from qc.speech_cache import locked
import qwen3_factors as factors
from qwen3_dense import CASES, Weights, check, prompt, softmax
from qwen3_export import PARENTS, verify
from qwen3_packing import ARITHMETIC
from qwen3_precision import Parent, history, residual, states
from qwen3_reference import digest, models
from qwen3_targets import EOS, IGNORE, RANK, targets
from qwen3_teacher import Teacher
from qwen3_transfer import compare, gradient_check

STEPS = 25
CASE = "custom-dialect"
SEED = 122026
RECIPES = {"exercise": (8, .0002), "small": (16, .00001), "slow": (8, .00001), "scaled": (16, .0002)}


def _batch(w: Weights, cases: list[str], frames: list[np.ndarray]):
    values = [states(w, k, np.vstack((c, np.zeros_like(c[:1])))) for k, c in zip(cases, frames, strict=True)]
    plan = targets([length for _, length in values], frames)
    padded = np.zeros((*plan.primary.shape, 2048), dtype="<f4")
    for i, (inputs, _) in enumerate(values):
        padded[i, :len(inputs)] = inputs
    return padded, plan


def _movement(a: np.ndarray, b: np.ndarray) -> dict:
    check(a.shape == b.shape and a.size > 0 and bool(np.isfinite(a).all() and np.isfinite(b).all()), "bad logits")
    x, y = softmax(a.astype(float)), softmax(b.astype(float))
    return {"maxAbs": float(np.max(np.abs(a - b))), "maxTV": float(.5 * np.abs(x - y).sum(axis=-1).max()),
            "top1Changes": int(np.count_nonzero(a.argmax(-1) != b.argmax(-1)))}


def _audit(t, parent: Parent, cases: list[str]) -> dict:
    """Compare complete short teacher rows with the independent forward calculation for each route."""
    codes = [(303 + np.arange(16) + np.arange(5 + i)[:, None] * 53) % 2048 for i in range(len(cases))]
    inputs, plan = _batch(parent, cases, codes)
    expected, details = [], []
    for i, seq in enumerate(codes):
        prefix = int(plan.frame_positions[plan.frame_positions[:, 0] == i, 1][0])
        hidden = parent.stack(inputs[i, :prefix + len(seq) + 1])[prefix:]
        expected.append(parent.linear(hidden, "codec_head"))
        details.extend(residual(parent, h, c) for h, c in zip(hidden[:-1], seq, strict=True))
    engine = Teacher(t, parent)
    with t.no_grad():
        scores = engine.outputs(inputs, plan)
        primary, other = (a.numpy() for a in scores)
        leading = _movement(primary, np.vstack(expected))
        remaining = _movement(other, np.stack(details))
        check(max(leading["maxTV"], remaining["maxTV"]) < .001, "teacher logits disagree")
        check(np.count_nonzero(plan.primary == EOS) == len(cases)
              and np.count_nonzero(plan.primary != IGNORE) == len(cases) + sum(map(len, codes)),
              "target counts differ")
        changed = [c.copy() for c in codes]
        for x in changed:
            x[0, -1] += 1
        shifted, altered = _batch(parent, cases, changed)
        after, extra = engine.outputs(shifted, altered)
        cursor = row = 0
        for seq in codes:
            # The last code affects the next primary, never any current-frame prediction.
            check(t.equal(scores[0][cursor], after[cursor]) and t.equal(scores[1][row], extra[row])
                  and not t.equal(scores[0][cursor + 1], after[cursor + 1]), "current target reached its own state")
            row += len(seq)
            cursor += len(seq) + 1
        direct, detail = (float(x) for x in engine.losses(scores, plan))
        check(np.isfinite([direct, detail]).all().item(), "nonfinite supervision loss")
    return {"cases": cases, "primary": leading, "residual": remaining, "primaryTargets": int(len(primary)),
            "eosTargets": len(cases), "residualTargets": int(other.shape[0] * other.shape[1]),
            "masked": int(np.count_nonzero(plan.primary == IGNORE)), "causal": True}


def _training_fixture(parent: Parent) -> np.ndarray:
    # Two valid greedy parent groups, followed by a deliberately artificial stop supervision target.
    x, tail, _ = prompt(parent, CASE)
    codes = []
    for i in range(2):
        state = parent.stack(x)[-1]
        chosen, _ = parent.greedy(state, parent.linear(state, "codec_head"))
        codes.append(chosen)
        if i == 0:
            x = np.vstack((x, parent.frames(np.array([chosen])) + tail[0]))
    return np.asarray(codes, dtype=np.int64)



def _inspect(engine: Teacher, batch: tuple) -> tuple[dict, tuple]:
    with engine.t.no_grad():
        out = engine.outputs(*batch)
        first, rest = (float(x) for x in engine.losses(out, batch[1]))
        leading, residuals = (x.numpy() for x in out)
        ids = batch[1].primary[batch[1].primary != IGNORE]
        check(ids[-1] == EOS and leading.shape[0] == 3, "expected a two-group fixture")
        mask = [*range(2048), EOS]
        result = {"primaryCE": first, "residualCE": rest, "objective": first + .3 * rest,
                  "primaryHits": int((leading[:-1, :2048].argmax(-1) == ids[:-1]).sum()),
                  "residualHits": int((residuals.argmax(-1) == batch[1].residual).sum()),
                  "stopGreedy": bool(leading[-1, mask].argmax() == 2048),
                  "stopProbability": float(softmax(leading[-1, mask].astype(float))[-1])}
    return result, (leading, residuals)


def _delta(left: tuple, right: tuple) -> dict:
    return {"primary": _movement(left[0], right[0]), "residual": _movement(left[1], right[1])}


def _train(engine: Teacher, batch: tuple, lr: float) -> dict:
    """Bounded plumbing test with one replay after restoring a serialized optimizer and random state."""
    t = engine.t
    params = engine.parameters
    optimizer = t.optim.AdamW(list(params.values()), lr=lr, weight_decay=0., foreach=False)
    schedule = t.optim.lr_scheduler.CosineAnnealingLR(optimizer, T_max=STEPS, eta_min=lr / 10)
    rows = []
    phases = []

    def step(n):
        optimizer.zero_grad(set_to_none=True)
        first, rest = engine.losses(engine.outputs(*batch), batch[1])
        objective = first + .3 * rest
        check(t.isfinite(objective).item(), "nonfinite dry-run objective")
        objective.backward()
        check(all(p.grad is not None and t.all(t.isfinite(p.grad)).item() for p in params.values()),
              "missing or nonfinite gradient")
        active = {k for k, p in params.items() if t.count_nonzero(p.grad).item()}
        if n < 2:
            expected = {k for k in params if n == 1 or k.endswith(".B")}
            check(active == expected, "wrong gradient coverage")
            phases.append(len(active))
        norm = t.nn.utils.clip_grad_norm_(list(params.values()), 1., error_if_nonfinite=True)
        lr = optimizer.param_groups[0]["lr"]
        optimizer.step()
        schedule.step()
        return {"index": n, "gradientNorm": float(norm), "lr": lr, "objective": float(objective.detach())}

    for i in range(STEPS):
        if i == 2:
            buf = io.BytesIO()
            t.save({"state": optimizer.state_dict(), "parameters": {k: p.detach() for k, p in params.items()},
                    "schedule": schedule.state_dict(), "rng": t.get_rng_state(), "index": i}, buf)
            control = step(i)
            uninterrupted = {k: p.detach().clone() for k, p in params.items()}
            buf.seek(0)
            memory = t.load(buf, weights_only=True, map_location="cpu")
            with t.no_grad():
                for k, p in params.items():
                    p.copy_(memory["parameters"][k])
            optimizer.load_state_dict(memory["state"])
            schedule.load_state_dict(memory["schedule"])
            t.set_rng_state(memory["rng"])
            row = step(memory["index"])
            check(control == row and all(t.equal(p.detach(), uninterrupted[k]) for k, p in params.items()),
                  "resumed optimizer disagrees")
        else:
            row = step(i)
        rows.append(row)
        if (i + 1) % 5 == 0:
            print(f"synthetic steps {i + 1}/{STEPS}", file=sys.stderr, flush=True)
    optimizer.zero_grad(set_to_none=True)
    return {"steps": rows, "resumedBitIdentical": True, "nonzeroGradients": phases}



def _greedy(engine: Teacher, weights: Weights, fixture: np.ndarray) -> dict:
    """Let predictions feed back. Check legal EOS after two groups. No decoding to speech or file."""
    x, tail, pad = prompt(weights, CASE)
    matches, stop = [], False
    with engine.t.no_grad():
        for i in range(4):
            state = engine.stack(engine.t.from_numpy(x[None]))[0, -1].numpy()
            first = weights.linear(state, "codec_head")
            if i >= 2 and first[EOS] > np.max(first[:2048]):
                stop = True
                break
            group, _ = weights.greedy(state, first)
            if i < len(fixture):
                matches.append(int((np.array(group) == fixture[i]).sum()))
            next_text = tail[i] if i < len(tail) else pad
            x = np.vstack((x, weights.frames(np.asarray([group])) + next_text))
    return {"stopped": stop, "groups": i if stop else 4, "matchedCodes": matches}


def _prior(layout: store.Layout, name: str, expected: dict, recipe: str) -> tuple[str, dict]:
    path = layout.private / "supervision" / multimodal.validate_session_name(name) / "result.json"
    check(path.resolve() == path.absolute(), "unexpected factor baseline")
    digest = store.sha256_file(path)
    receipt = store.read_json(path)
    check(digest == store.sha256_file(path) and "factors" not in receipt
          and all(receipt[k] == expected[k] for k in
                  ("schema", "seed", "torchLock", "device", "audioQuality", "checks", "transport"))
          and receipt["synthetic"]["recipe"]["name"] == recipe, "incompatible factor baseline")
    return digest, receipt["synthetic"]


def _factor_trial(engine: Teacher, installed: Weights, codes: np.ndarray, probes: dict, fixture: tuple,
                  initial: tuple, converted: tuple, baseline: dict, holdout: str) -> dict:
    t = engine.t
    check(not t.is_grad_enabled() and engine.mode == "hybrid" and holdout != CASE, "unverified inputs")
    alternate = _batch(installed, [holdout], [history(holdout)[1][:6]])
    bare = Teacher(t, installed)
    default, default_logits = _inspect(bare, fixture)
    check(default == {k: v for k, v in baseline.items() if k != "freeRun"}
          and all(np.array_equal(a, b) for a, b in zip(default_logits, initial, strict=True)),
          "packed starting point changed")
    anchor = factors.read_logits(bare, alternate)
    repacked = factors.read_logits(engine, alternate)
    fp32, full = factors.independent_student(engine, installed, half=False)
    fp16, small = factors.independent_student(engine, installed, half=True)
    result: dict[str, Any] = {"testOnly": True, "audioQuality": "NOT_ASSESSED", "otherCase": holdout,
                              "merged": factors.stability(anchor, repacked),
                              "actions": factors.project(fp32, fp16, probes, engine.parent.header)}
    logits = []
    other = []
    for name, candidate, payload in (("fp32", fp32, full), ("fp16", fp16, small)):
        metrics, output = _inspect(candidate, fixture)
        metrics["freeRun"] = _greedy(candidate, installed, codes)
        trial = factors.read_logits(candidate, alternate)
        result[name] = {**payload, "exercise": metrics, "effect": compare(baseline, metrics),
                        "repackedDifference": _delta(converted, output), "untouchedCase": factors.stability(anchor, trial)}
        logits.append(output)
        other.append(trial)
    result["storageDrift"] = _delta(*logits)
    result["otherDrift"] = factors.stability(*other)
    return result


def _dry_run(t: Any, path: Path, installed: Weights, reconstructed: Weights, policy: str, recipe: str,
             prior: tuple[str, dict] | None) -> tuple[dict, dict | None]:
    parent = Parent(path)
    codes = _training_fixture(parent)
    batch = _batch(parent, [CASE], [codes])
    alpha, lr = RECIPES[recipe]
    engine = Teacher(t, parent, alpha=alpha)
    before, base = _inspect(engine, batch)
    before["freeRun"] = _greedy(engine, parent, codes)
    probes = {}
    holdout = "custom-trailing"
    x, _ = states(parent, holdout, history(holdout)[1][:6])
    with t.no_grad():
        engine.stack(t.from_numpy(x[None]), probes=probes)
    check(len(probes) == 28, "incomplete activation capture")
    engine.initialize()
    _, zero = _inspect(engine, batch)
    check(all(np.array_equal(x, y) for x, y in zip(base, zero, strict=True)), "zero adapter changed logits")
    derivative = gradient_check(engine, batch)
    _, restored_base = _inspect(engine, batch)
    check(all(np.array_equal(x, y) for x, y in zip(base, restored_base, strict=True)), "probe changed logits")
    result = _train(engine, batch, lr)
    after, tuned = _inspect(engine, batch)
    after["freeRun"] = _greedy(engine, parent, codes)
    engine.mode = "merged"
    merged, dense = _inspect(engine, batch)
    merged["freeRun"] = _greedy(engine, parent, codes)
    agreement = _delta(tuned, dense)
    check(max(x["maxTV"] for x in agreement.values()) < .001, "merge drift")
    engine.mode = "bf16"
    rounded, narrowed = _inspect(engine, batch)
    rounded["freeRun"] = _greedy(engine, parent, codes)
    with t.no_grad():
        factors = engine.compression(installed, policy, probes)
    check(factors["zeroMatches"] == 56, "unmodified adapter targets differ from installed weights")
    engine.mode = "base"
    packed_batch = _batch(installed, [CASE], [codes])
    packed, initial = _inspect(engine, packed_batch)
    packed["freeRun"] = _greedy(engine, installed, codes)
    copy, restored = _control(t, reconstructed, codes)
    check(copy == packed and all(np.array_equal(x, y) for x, y in zip(initial, restored, strict=True)),
          "installed and reconstructed exercise disagree")
    higher, q8 = _control(t, Parent(path, policy), codes)
    engine.mode = "hybrid"
    final, converted = _inspect(engine, packed_batch)
    final["freeRun"] = _greedy(engine, installed, codes)
    conditions = {"A": "hybridParent", "B": "original", "C": "reconstructed", "D": "uniformQ8",
                  "E": ["trained", "merged", "mergedBF16"], "F": "hybridUpdated"}
    trial = {**result, "original": before, "zeroAdapterEqual": True, "trained": after, "merged": merged,
            "directionalChecks": derivative,
            "recipe": {"name": recipe, "alpha": alpha, "rank": RANK, "startLR": lr, "updates": STEPS},
            "conditions": conditions, "actualNativeBackend": False, "testOnly": True,
            "reconstructed": copy, "reproduced": True, "uniformQ8": higher, "probeSource": holdout,
            "parentEffect": compare(before, after), "deliveredEffect": compare(copy, final),
            "q8Drift": _delta(base, q8), "initialDrift": _delta(base, initial),
            "mergedBF16": rounded, "hybridParent": packed, "hybridUpdated": final, "q8": factors,
            "mergeDrift": agreement, "bf16Drift": _delta(dense, narrowed),
            "hybridEffect": _delta(initial, converted),
            "trainingObjectiveFell": after["objective"] < before["objective"],
            "packedObjectiveFell": final["objective"] < packed["objective"]}
    if prior is None:
        return trial, None
    check(digest(prior[1]) == digest(trial), "synthetic update did not reproduce")
    with t.no_grad():
        delivery = _factor_trial(engine, installed, codes, probes, packed_batch, initial, converted, packed, holdout)
    return trial, {"sourceSHA256": prior[0], "reproduced": True, **delivery}


def _control(t: Any, weights: Weights, codes: np.ndarray) -> tuple[dict, tuple]:
    engine = Teacher(t, weights)
    metrics, logits = _inspect(engine, _batch(weights, [CASE], [codes]))
    metrics["freeRun"] = _greedy(engine, weights, codes)
    return metrics, logits


def run(layout: store.Layout, source: str, session: str, transport: str | None, recipe: str = "exercise",
        factors_from: str | None = None) -> dict:
    check(recipe in RECIPES and bool(transport or (recipe == "exercise" and factors_from is None))
          and session != factors_from, "invalid recipe or missing comparison")
    directory = layout.private / "supervision" / multimodal.validate_session_name(session)
    check(directory.resolve() == directory.absolute(), "unexpected supervision directory")
    with locked(layout, operation="qwen3-supervision") as head:
        check(not runtime.verify_runtime(layout, "torch"), "invalid local torch environment")
        check(Path(sys.prefix) == runtime.runtime_dir(layout, "torch"), "wrong interpreter")
        t = importlib.import_module("torch")
        t.manual_seed(SEED)
        t.set_num_threads(4)
        t.use_deterministic_algorithms(True)
        sources = verify(layout, source)
        directory.mkdir(parents=True, exist_ok=False, mode=0o700)
        result: dict[str, Any] = {"schema": "vocello.qwen3.supervision/1", "commit": head, "seed": SEED,
                                  "torchLock": runtime.environment_identity(layout, "torch"),
                                  "device": "cpu", "audioQuality": "NOT_ASSESSED", "checks": {}}
        for key, path in sources.items():
            tests = [case for case, mode in CASES.items() if key == mode]
            result["checks"][key] = _audit(t, Parent(path / "model.safetensors"), tests)
            store.write_json_atomic(directory / "checks.json", result)
            print(f"checked {key}", file=sys.stderr, flush=True)
        if transport is not None:
            receipt = layout.private / "transport" / multimodal.validate_session_name(transport) / "transport.json"
            check(receipt.resolve() == receipt.absolute(), "unexpected export")
            data = store.read_json(receipt)["data"]
            _, installed = models(layout)
            check(data["mode"] == "export" and data["policy"] in ARITHMETIC
                  and data["parents"] == {k: list(v) for k, v in PARENTS.items()}, "incompatible export")
            for mid in PARENTS:
                model = data["models"][mid]
                path = receipt.parent / (mid + ".safetensors")
                check(path.resolve() == path.absolute() and store.sha256_file(path) == model["reconstructed"]
                      == model["installed"] == store.sha256_file(installed[mid] / "model.safetensors"),
                      "different export baseline")
            result["transport"] = store.sha256_file(receipt)
            prior = _prior(layout, factors_from, result, recipe) if factors_from is not None else None
            result["synthetic"], storage = _dry_run(t, sources["pro_custom"] / "model.safetensors",
                                                    Weights(installed["pro_custom"] / "model.safetensors"),
                                                    Weights(receipt.parent / "pro_custom.safetensors"),
                                                    data["policy"], recipe, prior)
            if storage is not None:
                result["factors"] = storage
        store.write_json_atomic(directory / "result.json", result)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True)
    parser.add_argument("--session", required=True)
    parser.add_argument("--transport", help="also check synthetic updates after a byte-identical export")
    parser.add_argument("--recipe", choices=sorted(RECIPES), default="exercise")
    parser.add_argument("--factors-from", help="compare unmerged factors after reproducing an earlier exercise")
    args = parser.parse_args()
    try:
        layout = store.Layout()
        if Path(sys.prefix) != runtime.runtime_dir(layout, "torch"):
            python = runtime.runtime_python(layout, "torch")
            check(not runtime.verify_runtime(layout, "torch"), "install the approved torch runtime first")
            os.execv(str(python), [str(python), "-B", str(Path(__file__).resolve()), *sys.argv[1:]])
        result = run(layout, args.source, args.session, args.transport, args.recipe, args.factors_from)
        print(json.dumps(result, allow_nan=False))
        if "synthetic" in result:
            trial = result["synthetic"]
            return 0 if trial["trainingObjectiveFell"] and trial["packedObjectiveFell"] else 1
        return 0
    except (OSError, KeyError, TypeError, ValueError, AttributeError, RuntimeError, ArithmeticError):
        print("Qwen3 synthetic supervision needs pinned inputs and passing numerical checks", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
