"""Compare unmarked words to fixed natural anchors. Independent locked CPU process."""
from __future__ import annotations

import hashlib
import importlib
import json
from pathlib import Path
import sys

import numpy as np

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from qc import prosodic_frames as frames

CHUNK = 20
MIN = 1600
MAX = 12_800


def compare(anchors: list[np.ndarray], queries: list[np.ndarray]) -> list[list[float]]:
    """Use the same frame geometry and DTW as the earlier cropped-word study."""
    distances = np.empty((len(queries), len(anchors)))
    for q in range(0, len(queries), CHUNK):
        for k in range(0, len(anchors), CHUNK):
            a, x = anchors[k:k+CHUNK], queries[q:q+CHUNK]
            n = len(a) + len(x)
            mat = np.zeros((n, n))
            raw, = frames.distances([(v,) for v in a + x])
            mat[np.triu_indices(n, k=1)] = raw
            distances[q:q+len(x), k:k+len(a)] = mat[:len(a), len(a):].T
    return distances.tolist()


def collect(path: Path) -> None:
    t, hf = [importlib.import_module(k) for k in ("torch", "transformers")]
    t.set_num_threads(4)
    t.use_deterministic_algorithms(True)
    frames.require(path.name == frames.MODEL and path.absolute() == path.resolve())
    with (path / "pytorch_model.bin").open("rb") as f:
        frames.require(hashlib.file_digest(f, "sha256").hexdigest() ==
                       "04366b6c8d24099ef313cf02f0e58d26f5dddfda16edbfc8eb2c713d94a9f551")
    extractor = hf.Wav2Vec2FeatureExtractor.from_pretrained(str(path), local_files_only=True)
    model = hf.Wav2Vec2ForCTC.from_pretrained(str(path), local_files_only=True, weights_only=True).eval()
    frames.require(model.config.num_hidden_layers == 24 and model.config.hidden_size == 1024)
    groups = json.loads(sys.stdin.buffer.readline(100_000))
    frames.require(0 < len(groups) <= 61)

    def encode(size, layer):
        frames.require(isinstance(size, int) and MIN <= size <= MAX)
        raw = sys.stdin.buffer.read(2*size)
        frames.require(len(raw) == 2*size)
        x = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768
        v = extractor(x, sampling_rate=16_000, return_tensors="pt")
        with t.inference_mode():
            y = model(v.input_values, output_hidden_states=True, return_dict=True)
            return y.hidden_states[layer][0].numpy().copy()

    for index, (layer, known, unknown) in enumerate(groups, start=1):
        frames.require(layer in frames.LAYERS and 2 <= len(known) <= 40 and len(unknown) <= 40)
        bank = [encode(n, layer) for n in known]
        tests = [encode(n, layer) for n in unknown]
        # Recompute the entire anchor triangle before trusting any new distances.
        baseline, = frames.distances([(part,) for part in bank])
        print(json.dumps([baseline, compare(bank, tests)], allow_nan=False, separators=(",", ":")), flush=True)
        if index % 10 == 0:
            print(f"estimated intervals {index}/{len(groups)}", file=sys.stderr, flush=True)
    frames.require(not sys.stdin.buffer.read(1))


if __name__ == "__main__":
    try:
        frames.require(len(sys.argv) == 2)
        collect(Path(sys.argv[1]))
    except Exception:
        print("local word transfer failed", file=sys.stderr)
        sys.exit(2)
