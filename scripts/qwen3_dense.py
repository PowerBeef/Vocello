"""Independent, small Qwen3-TTS 1.7B forward calculation for the three pinned hybrids.

The CPU recomputes synthetic causal prefixes without using the product's KV
cache, kernels or model parser. Only for the installed quantized checkpoints.
"""
from __future__ import annotations

from collections.abc import Callable
from pathlib import Path

import numpy as np

from build_hybrid_model import read_header

CASES = {
    "custom-dialect": "pro_custom",
    "custom-trailing": "pro_custom",
    "design": "pro_design",
    "speaker-only": "pro_clone",
    "icl": "pro_clone",
}
CP = "code_predictor."


class ReferenceFailure(ValueError):
    """Fixed diagnostics with no private inputs."""


def check(condition: bool, reason: str) -> None:
    if not condition:
        raise ReferenceFailure(reason)


def unpack(words: np.ndarray, scales: np.ndarray, offsets: np.ndarray, bits: int) -> np.ndarray:
    """Little-endian affine groups. Unpack 4/8-bit unsigned values in input-column order."""
    check(bits in (4, 8) and scales.shape == offsets.shape and words.ndim == scales.ndim == 2
          and words.shape == (len(scales), scales.shape[1] * 2 * bits), "incorrect affine group layout")
    lanes = np.arange(0, 32, bits, dtype=np.uint32)
    values = (words[..., None] >> lanes) & ((1 << bits) - 1)
    matrix = values.reshape(*scales.shape, 64).astype(np.float32)
    matrix *= scales[..., None]
    matrix += offsets[..., None]
    return matrix.reshape(len(words), -1)


def norm(x: np.ndarray, gain: np.ndarray) -> np.ndarray:
    return x / np.sqrt(np.mean(x * x, axis=-1, keepdims=True) + 1e-6) * gain


def silu(x: np.ndarray) -> np.ndarray:
    return x / (1 + np.exp(-x))


def rotary(x: np.ndarray) -> np.ndarray:
    # The three Talker position axes coincide for an ordinary unpadded text/speech row.
    dim = x.shape[-1]
    phase = np.outer(np.arange(len(x)), 1e6 ** (-np.arange(0, dim, 2) / dim))[:, None, :]
    c, s = np.cos(phase).astype(np.float32), np.sin(phase).astype(np.float32)
    a, b = np.split(x, 2, axis=-1)
    return np.concatenate((a * c - b * s, b * c + a * s), axis=-1)


def softmax(scores: np.ndarray) -> np.ndarray:
    e = np.exp(scores - scores.max(axis=-1, keepdims=True))
    return e / e.sum(axis=-1, keepdims=True)


Observer = Callable[[int, np.ndarray], None]


def attention(q: np.ndarray, k: np.ndarray, v: np.ndarray, *,
              layer: int = 0, observe: Observer | None = None) -> np.ndarray:
    """Causal GQA with two consecutive queries per KV head. No paged or incremental state."""
    k, v = (np.repeat(a, 2, axis=1).transpose(1, 0, 2) for a in (k, v))
    scores = q.transpose(1, 0, 2) @ k.transpose(0, 2, 1) / np.float32(q.shape[-1] ** .5)
    upper = np.triu_indices(len(q), 1)
    scores[:, upper[0], upper[1]] = -np.inf
    weights = softmax(scores)
    out = weights @ v
    if observe is not None:
        weights.flags.writeable = False
        observe(layer, weights)
    return out.transpose(1, 0, 2).reshape(len(q), -1)


class Weights:
    """Input must already have passed the repository production-catalog digest check."""

    def __init__(self, path: Path):
        self.header, self.start = read_header(path)
        self.raw = np.memmap(path, dtype=np.uint8, mode="r")
        self.predictor: dict[str, np.ndarray] = {}

    def tensor(self, name: str, rows: list[int] | None = None) -> np.ndarray:
        t = self.header["talker." + name]
        a, b = t["data_offsets"]
        check(t["dtype"] in ("U32", "BF16"), "unexpected Talker tensor format")
        packed = t["dtype"] == "U32"
        data = self.raw[self.start + a:self.start + b].view("<u4" if packed else "<u2").reshape(t["shape"])
        if rows is not None:
            data = data[rows]
        return data if packed else (data.astype("<u4") << 16).view("<f4")

    def matrix(self, name: str, rows: list[int] | None = None) -> np.ndarray:
        if name in self.predictor:
            return self.predictor[name]
        bits = 8 if name == "model.text_embedding" or name.startswith("model.layers.") and ".self_attn." in name else 4
        result = unpack(self.tensor(name + ".weight", rows), self.tensor(name + ".scales", rows),
                        self.tensor(name + ".biases", rows), bits)
        if name.startswith(CP + "model.layers."):
            self.predictor[name] = result
        return result

    def linear(self, x: np.ndarray, name: str, *, bias: bool = False) -> np.ndarray:
        y = x @ self.matrix(name).T
        return y + self.tensor(name + ".bias") if bias else y

    def text(self, ids: list[int]) -> np.ndarray:
        t = self.matrix("model.text_embedding", ids)
        first = self.linear(t, "text_projection.linear_fc1", bias=True)
        return self.linear(silu(first), "text_projection.linear_fc2", bias=True)

    def codec(self, ids: list[int], level: int = 0) -> np.ndarray:
        prefix = f"{CP}model.codec_embedding.{level - 1}" if level else "model.codec_embedding"
        return self.tensor(prefix + ".weight", ids)

    def frames(self, codes: np.ndarray) -> np.ndarray:
        return np.sum([self.codec(row.tolist(), i) for i, row in enumerate(codes.T)], axis=0)

    def stack(self, x: np.ndarray, *, predictor: bool = False, observe: Observer | None = None) -> np.ndarray:
        root = (CP if predictor else "") + "model."
        for i in range(5 if predictor else 28):
            layer = f"{root}layers.{i}."
            att = layer + "self_attn."
            n = norm(x, self.tensor(layer + "input_layernorm.weight"))
            q, k, v = (self.linear(n, att + a + "_proj").reshape(len(x), -1, 128) for a in "qkv")
            q = rotary(norm(q, self.tensor(att + "q_norm.weight")))
            k = rotary(norm(k, self.tensor(att + "k_norm.weight")))
            x = x + self.linear(attention(q, k, v, layer=i, observe=observe), att + "o_proj")
            n = norm(x, self.tensor(layer + "post_attention_layernorm.weight"))
            gate = silu(self.linear(n, layer + "mlp.gate_proj"))
            x = x + self.linear(gate * self.linear(n, layer + "mlp.up_proj"), layer + "mlp.down_proj")
        return norm(x, self.tensor(root + "norm.weight"))

    def greedy(self, hidden: np.ndarray, logits: np.ndarray) -> tuple[list[int], float]:
        # No EOS on frame zero. Each residual is conditioned on the whole shorter prefix.
        codes = [int(logits[:2048].argmax())]
        rows = [hidden, self.codec(codes)[0]]
        gaps = []
        for i in range(15):
            x = self.linear(np.stack(rows), CP + "small_to_mtp_projection", bias=True)
            scores = self.linear(self.stack(x, predictor=True)[-1], f"{CP}lm_head.{i}")
            check(bool(np.isfinite(scores).all()), "nonfinite predictor logits")
            top = np.partition(scores, -2)[-2:]
            gaps.append(float(top[-1] - top[-2]))
            codes.append(int(np.argmax(scores)))
            if i < 14:
                rows.append(self.codec([codes[-1]], i + 1)[0])
        return codes, min(gaps)


def prompt(w: Weights, case: str) -> tuple[np.ndarray, np.ndarray, np.ndarray]:
    """Assemble the dual tracks from known Qwen token IDs, independently of Swift."""
    check(case in CASES, "unknown reference case")
    pad, bos, eos = w.text([151671, 151672, 151673])
    blank, start = w.codec([2148, 2149])
    pieces = []
    if case in ("custom-dialect", "design"):
        pieces.append(w.text([151644, 872, 198, 33, 151645, 198]))
    pieces.append(w.text([151644, 77091, 198]))
    language = {"custom-dialect": 2062, "custom-trailing": 2064, "design": 2058, "icl": 2050}.get(case)
    tags = [2154, 2156, language, 2157] if language is not None else [2155, 2156, 2157]
    pieces.append(w.codec(tags) + pad)
    if case.startswith("custom"):
        pieces.append(w.codec([2875 if case == "custom-dialect" else 2864]) + pad)
    if case in ("speaker-only", "icl"):
        speaker = ((np.arange(2048) % 17 - 8) / 128).astype(np.float32)
        pieces.append((speaker + pad)[None])
    pieces.append((blank + bos)[None])
    ids = [32, 16, 17, 18] if case != "icl" else [33, 362, 16, 17, 18]
    target = w.text(ids)
    if case in ("speaker-only", "custom-trailing"):
        pieces.append(target[:1] + start)
        trailing = np.vstack((target[1:], eos))
    else:
        pieces.extend([np.vstack((target, eos)) + blank, (start + pad)[None]])
        if case == "icl":
            pieces.append(w.frames(np.arange(32).reshape(2, 16)) + pad)
        trailing = pad[None]
    return np.vstack(pieces), trailing, pad


def calculate(w: Weights, case: str) -> dict:
    prefix, tail, pad = prompt(w, case)
    # Cross the end of trailing text and exercise longer KV state on both
    # a short prefix and a transcript-backed prefix. Every entry is synthetic.
    steps = [0, 1, 4, 5, 16, 64, 128] if case in ("custom-trailing", "icl") else [0, 1]
    count = steps[-1]
    history = (100 + np.arange(16) + 193 * np.arange(count)[:, None]) % 2048
    text = np.vstack((tail[:count], np.tile(pad, (max(0, count - len(tail)), 1))))
    forced = w.frames(history) + text
    full = w.stack(np.vstack((prefix, forced)))
    hidden = full[len(prefix) - 1 + np.array(steps)]
    logits = w.linear(hidden, "codec_head")

    # Independently predict two whole groups, including the feedback path into
    # the next step. Never use these draws to drive the fixed history above.
    first, gap = w.greedy(hidden[0], logits[0])
    feedback = w.frames(np.array([first])) + tail[0]
    last = w.stack(np.vstack((prefix, feedback)))[-1]
    second, other = w.greedy(last, w.linear(last, "codec_head"))
    return {"prefix": prefix, "tail": tail, "pad": pad, "steps": steps,
            "forced": forced[np.array(steps[1:]) - 1], "hidden": hidden,
            "logits": logits, "codes": [first, second], "minResidualGap": min(gap, other)}
