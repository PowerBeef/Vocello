"""Offline FP32 teacher, frozen matrices streamed during forward and backward. No runtime dependency."""
from __future__ import annotations

from typing import Any

import numpy as np

from qwen3_dense import CP, Weights, check
from qwen3_packing import compact, encode, expand
from qwen3_targets import IGNORE, RANK, Targets, adapters
from qwen3_transfer import transport


def _frozen(torch: Any, base: Weights) -> Any:
    """Only the input needs a gradient. Re-read each matrix to bound resident activation memory."""
    class Frozen(torch.autograd.Function):
        @staticmethod
        def forward(ctx, inputs, name):
            ctx.name = name
            return inputs @ torch.from_numpy(base.matrix(name)).T

        @staticmethod
        def backward(ctx, gradient):
            return gradient @ torch.from_numpy(base.matrix(ctx.name)), None

    return Frozen.apply


class Teacher:
    def __init__(self, torch: Any, parent: Weights, *, alpha: int = RANK):
        check(alpha in (RANK, 2 * RANK), "invalid synthetic adapter scale")
        self.scale = alpha / RANK
        self.t = torch
        self.parent = parent
        self.frozen = _frozen(torch, parent)
        self.parameters: dict[str, Any] = {}
        self.mode = "base"
        self.arithmetic = "division"

    def initialize(self) -> None:
        t = self.t
        check(not self.parameters, "duplicate injection")
        for name, (out_size, in_size) in adapters(self.parent.header).items():
            self.parameters[name + ".A"] = t.nn.Parameter(t.randn(RANK, in_size) * .01)
            self.parameters[name + ".B"] = t.nn.Parameter(t.zeros(out_size, RANK))
        check(sum(v.numel() for v in self.parameters.values() if v.requires_grad) == 1605632,
              "unexpected gradient count")
        self.mode = "adapter"

    def linear(self, x, name: str, *, bias: bool = False):
        a = self.parameters.get(name + ".A")
        if a is None or self.mode == "base":
            y = self.frozen(x, name)
        else:
            b = self.parameters[name + ".B"]
            if self.mode == "adapter":
                y = self.frozen(x, name) + ((x @ a.T) @ b.T) * self.scale
            else:
                check(self.mode in ("merged", "bf16", "hybrid") and not self.t.is_grad_enabled(), "invalid merge")
                merged = self.t.from_numpy(self.parent.matrix(name)) + (b @ a) * self.scale
                if self.mode != "merged":
                    value = expand(compact(merged.numpy()))
                    if self.mode == "hybrid":
                        value = encode(value, 8, self.arithmetic).decode(8)
                    merged = self.t.from_numpy(value)
                y = x @ merged.T
        return y + self.t.from_numpy(self.parent.tensor(name + ".bias")) if bias else y

    def _norm(self, x, key):
        gain = self.t.from_numpy(self.parent.tensor(key + ".weight"))
        return (x / self.t.sqrt((x * x).mean(dim=-1, keepdim=True) + 1e-6)) * gain

    def stack(self, inputs, *, predictor: bool = False, probes: dict | None = None):
        t = self.t
        batch, length, _ = inputs.shape
        x = inputs
        # Matching temporal, height and width coordinates for a single text/codec stream.
        phase = np.outer(np.arange(length), 1e6 ** (-np.arange(0, 128, 2) / 128))
        co, si = (t.from_numpy(f(phase).astype("<f4")) for f in (np.cos, np.sin))
        mask = t.triu(t.ones((length, length), dtype=t.bool), diagonal=1)

        def rotate(value):
            left, right = value.chunk(2, dim=-1)
            return t.cat((left * co - right * si, right * co + left * si), dim=-1)

        root = (CP if predictor else "") + "model."
        for i in range(5 if predictor else 28):
            layer = f"{root}layers.{i}."
            key = layer + "self_attn."
            normalized = self._norm(x, layer + "input_layernorm")
            if probes is not None:
                check(not predictor and not t.is_grad_enabled() and batch == 1 and self.mode == "base",
                      "capture only fixed parent activations")
                probes[key] = normalized[0].numpy().copy()
            q, k, v = (self.linear(normalized, key + p + "_proj").reshape(batch, length, -1, 128).transpose(1, 2)
                       for p in "qkv")
            q = rotate(self._norm(q, key + "q_norm"))
            k = rotate(self._norm(k, key + "k_norm")).repeat_interleave(2, dim=1)
            v = v.repeat_interleave(2, dim=1)
            logits = (q @ k.transpose(-2, -1)) / (128 ** .5)
            mixed = t.softmax(logits.masked_fill(mask, -t.inf), dim=-1) @ v
            x = x + self.linear(mixed.transpose(1, 2).reshape(batch, length, -1), key + "o_proj")
            post = self._norm(x, layer + "post_attention_layernorm")
            gate = t.nn.functional.silu(self.linear(post, layer + "mlp.gate_proj"))
            product = gate * self.linear(post, layer + "mlp.up_proj")
            x = x + self.linear(product, layer + "mlp.down_proj")
        return self._norm(x, root + "norm")


    def compression(self, installed: Weights, policy: str, probes: dict) -> dict:
        """Compare every adapted Q8 payload to its own zero-delta re-export before measuring F."""
        self.frozen = _frozen(self.t, installed)
        self.arithmetic = policy
        summary: dict[str, Any] = {"zeroMatches": 0, "matrices": 0, "matrix": {}}
        for name in adapters(self.parent.header):
            x = self.parent.matrix(name)
            base = encode(x, 8, policy)
            exact = all(np.array_equal(v, raw) for v, raw in zip(
                base, [installed.tensor(name + ".weight"), compact(installed.tensor(name + ".scales")),
                       compact(installed.tensor(name + ".biases"))], strict=True))
            summary["zeroMatches"] += int(exact)
            a, b = (self.parameters[name + suffix] for suffix in (".A", ".B"))
            merged = x + (b @ a).detach().numpy() * self.scale
            probe = probes[name.rsplit(".", 1)[0] + "."]
            summary["matrix"][name] = transport(base, x, merged, probe, policy)
            summary["matrices"] += 1
        for key in ("elements", "changed", "groups", "changedCodes", "changedScales", "changedOffsets",
                    "changedDespiteNoRoundChange"):
            summary[key] = sum(row[key] for row in summary["matrix"].values())
        return summary

    def outputs(self, inputs: np.ndarray, plan: Targets):
        t = self.t
        check(inputs.shape[:2] == plan.primary.shape, "training shape drift")
        states = self.stack(t.from_numpy(inputs))
        supervised = states[t.from_numpy(plan.primary != IGNORE)]
        primary = self.linear(supervised, "codec_head")
        samples, indices = plan.frame_positions.T
        hidden = states[t.from_numpy(samples), t.from_numpy(indices)]
        coded = np.stack([self.parent.codec(ids.tolist(), i) for i, ids in enumerate(plan.earlier.T)], axis=1)
        rows = t.cat((hidden[:, None, :], t.from_numpy(coded)), dim=1)
        conditioned = self.linear(rows, CP + "small_to_mtp_projection", bias=True)
        steps = self.stack(conditioned, predictor=True)
        scores = t.stack([self.linear(steps[:, j + 1], CP + f"lm_head.{j}") for j in range(15)], dim=1)
        return primary, scores

    def losses(self, outputs, plan: Targets):
        targets = self.t.from_numpy(plan.primary[plan.primary != IGNORE])
        residual = self.t.from_numpy(plan.residual)
        primary, detail = outputs
        check(primary.shape[0] == targets.numel() and detail.shape[:2] == residual.shape, "missing loss row")
        loss = self.t.nn.functional.cross_entropy
        return loss(primary, targets), loss(detail.reshape(-1, detail.shape[-1]), residual.reshape(-1))
