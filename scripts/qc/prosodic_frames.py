"""Private CPU instrument for the two Prosodic ABX control sets.

The caller supplies only groups of cropped PCM16 words. No speaker ID,
sentence, source path or category is passed. Keep activations in memory
for one group and return distances, never embeddings or predicted text.
"""
from __future__ import annotations

import hashlib
import importlib
import json
from pathlib import Path
import sys

import numpy as np

MODEL = "phones.wav2vec2-xlsr-53-espeak-cv-ft"
REVISION = "2c733782da5604684829819a5eb744c193fe9398"
LAYERS = (0, 6, 12, 18, 24)
METHODS = ("spectrum", *(f"layer{i}" for i in LAYERS), "phones")


def require(ok: bool) -> None:
    if not ok:
        raise ValueError("invalid local word measurement")


def dtw(matrix: np.ndarray, lengths: list[int]) -> np.ndarray:
    """Every unordered pair. Choose the shortest path if summed costs tie.

    Each pair starts at its two first frames and ends at its two last
    frames. One anti-diagonal is independent. Never align past an edge.
    """
    size = len(lengths)
    total = sum(lengths)
    require(2 <= size <= 40 and min(lengths) > 0 and max(lengths) <= 40
            and matrix.shape == (total, total) and bool(np.isfinite(matrix).all())
            and matrix.min() >= 0 and matrix.max() <= 2)
    ids = np.triu_indices(size, k=1)
    offsets = np.cumsum([0, *lengths])
    a, b = [offsets[i] for i in ids]
    n, m = [np.asarray(lengths)[i] for i in ids]
    bound = max(lengths)
    cost = np.full((len(a), bound+1, bound+1), np.inf)
    steps = np.zeros(cost.shape, dtype=np.int16)
    cost[:, 0, 0] = 0.
    for diag in range(2, 2*bound+1):
        row = np.arange(max(1, diag-bound), min(diag, bound+1))
        col = diag-row
        idx, k = np.nonzero((row < n[:, None]+1) & (col < m[:, None]+1))
        i, j = row[k], col[k]
        best = cost[idx, i-1, j-1]
        count = steps[idx, i-1, j-1]
        for x, y in ((i-1, j), (i, j-1)):
            v = cost[idx, x, y]
            hops = steps[idx, x, y]
            use = (v < best) | ((v == best) & (hops < count))
            count = np.where(use, hops, count)
            best = np.where(use, v, best)
        steps[idx, i, j] = count + 1
        cost[idx, i, j] = best + matrix[a[idx]+i-1, b[idx]+j-1]
    val = cost[np.arange(len(a)), n, m] / steps[np.arange(len(a)), n, m]
    require(bool(np.isfinite(val).all()))
    return val


def spectral(samples: np.ndarray) -> np.ndarray:
    """40 log-mel bands on the same 25 ms windows and 20 ms hop as XLSR."""
    views = np.lib.stride_tricks.sliding_window_view(samples, 400)[::320]
    power = np.abs(np.fft.rfft(views * np.hanning(400), n=512))**2
    bins = np.linspace(0, 8000, 257)
    hz = 700 * ((1+8000/700)**np.linspace(0, 1, 42) - 1)
    ramps = (bins[:, None] - hz[:-1]) / np.diff(hz)
    mel = power @ np.maximum(0, np.minimum(ramps[:, :-1], 1-ramps[:, 1:]))
    raw = np.log(np.maximum(mel, 1.e-10))
    return raw - raw.mean(axis=1, keepdims=True)


def distances(block: list[tuple]) -> list[list[float]]:
    out = []
    lengths = [len(row[0]) for row in block]
    for items in zip(*block, strict=True):
        require([len(v) for v in items] == lengths)
        frames = np.concatenate(items).astype(np.float32)
        norms = np.linalg.norm(frames, axis=1, keepdims=True)
        unit = frames / np.maximum(norms, 1.e-9)
        matrix = np.clip(1. - unit @ unit.T, 0., 2.)
        out.append(dtw(matrix, lengths).round(8).tolist())
    return out


def collect(path: Path) -> None:
    t = importlib.import_module("torch")
    hf = importlib.import_module("transformers")
    t.set_num_threads(4)
    t.use_deterministic_algorithms(True)
    require(path.name == MODEL and path.absolute() == path.resolve())
    with (path / "pytorch_model.bin").open("rb") as f:
        require(hashlib.file_digest(f, "sha256").hexdigest() ==
                "04366b6c8d24099ef313cf02f0e58d26f5dddfda16edbfc8eb2c713d94a9f551")
    extractor = hf.Wav2Vec2FeatureExtractor.from_pretrained(str(path), local_files_only=True)
    model = hf.Wav2Vec2ForCTC.from_pretrained(str(path), local_files_only=True, weights_only=True).eval()
    require(model.config.num_hidden_layers == 24 and model.config.hidden_size == 1024)
    groups = json.loads(sys.stdin.buffer.readline(100_000))
    require(len(groups) == 61 and sum(map(len, groups)) == 1507 and all(2 <= len(g) <= 40 for g in groups))

    def encode(audio):
        inputs = extractor(audio, sampling_rate=16_000, return_tensors="pt")
        with t.inference_mode():
            result = model(inputs.input_values, output_hidden_states=True, return_dict=True)
            features = [result.hidden_states[i][0].numpy() for i in LAYERS]
            probs = result.logits[0].float().softmax(-1).sqrt().numpy()
        return (spectral(audio), *features, probs)

    for index, sizes in enumerate(groups):
        block = []
        for frames in sizes:
            require(isinstance(frames, int) and 2400 <= frames <= 12_000)
            raw = sys.stdin.buffer.read(2 * frames)
            require(len(raw) == 2 * frames)
            audio = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768
            bundle = encode(audio)
            if not block and index in (0, len(groups)-1):
                require(all(np.array_equal(a, b) for a, b in zip(bundle, encode(audio), strict=True)))
            block.append(bundle)
        print(json.dumps(distances(block), allow_nan=False, separators=(",", ":")), flush=True)
        if (index+1) % 10 == 0:
            print(f"word comparison {index+1}/{len(groups)}", file=sys.stderr, flush=True)
    require(not sys.stdin.buffer.read(1))


if __name__ == "__main__":
    try:
        require(len(sys.argv) == 2)
        collect(Path(sys.argv[1]))
    except Exception:
        print("local word comparison failed", file=sys.stderr)
        sys.exit(2)
