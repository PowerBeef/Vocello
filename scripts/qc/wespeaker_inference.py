"""Private CPU subprocess for the optional speaker comparison.

Use two existing locked environments. Pass only numeric features between
them, via the caller's anonymous temporary file. Do not use a model hub,
load a Python object from a checkpoint or store filterbanks in the cache.
"""
from __future__ import annotations

import hashlib
import importlib
import io
import json
from pathlib import Path
import sys
import wave

import numpy as np

MODEL = "voxceleb_resnet34_LM.onnx"
SHA256 = "7bb2f06e9df17cdf1ef14ee8a15ab08ed28e8d0ef5054ee135741560df2ec068"
SIZE = 26_530_309
DIMENSION = 256
RATE = 16_000


def require(ok: bool) -> None:
    if not ok:
        raise ValueError("unexpected speaker input")


def signal(path: Path, digest: str) -> tuple[np.ndarray, int]:
    require(path.absolute() == path.resolve() and path.suffix == ".wav" and path.stat().st_size < 4_000_000)
    audio = path.read_bytes()
    require(hashlib.sha256(audio).hexdigest() == digest)
    with wave.open(io.BytesIO(audio), "rb") as source:
        n, rate = source.getnframes(), source.getframerate()
        require(source.getnchannels() == 1 and source.getsampwidth() == 2 and rate in (RATE, 24_000)
                and rate // 2 <= n <= 60 * rate)
        pcm = np.frombuffer(source.readframes(n), dtype="<i2").astype(np.float32)
    require(len(pcm) == n and bool(np.any(pcm)))
    return pcm, rate


def front_end() -> None:
    """Same unnormalized PCM, resampler and inference fbank settings as upstream."""
    t = importlib.import_module("torch")
    torchaudio = importlib.import_module("torchaudio")
    t.set_num_threads(2)
    t.use_deterministic_algorithms(True)
    resample = torchaudio.transforms.Resample(24_000, RATE)
    for index, (digest, filename) in enumerate(json.load(sys.stdin)):
        data, rate = signal(Path(filename), digest)
        x = t.from_numpy(data)[None, :]
        if rate != RATE:
            x = resample(x)
        features = torchaudio.compliance.kaldi.fbank(
            x, num_mel_bins=80, frame_length=25., frame_shift=10., dither=0.,
            sample_frequency=RATE, window_type="hamming", snip_edges=True)
        values = (features - features.mean(dim=0)).numpy()
        require(values.shape == (1 + (x.shape[-1] - 400) // 160, 80))
        np.save(sys.stdout.buffer, values, allow_pickle=False)
        if (index + 1) % 250 == 0:
            print(f"speaker features {index+1}", file=sys.stderr, flush=True)


def encode(path: Path, count: int) -> None:
    ort = importlib.import_module("onnxruntime")
    require(path.absolute() == path.resolve() and path.name == MODEL and path.stat().st_size == SIZE)
    raw = path.read_bytes()
    require(hashlib.sha256(raw).hexdigest() == SHA256 and 0 < count < 5000)
    settings = ort.SessionOptions()
    settings.intra_op_num_threads = 4
    settings.inter_op_num_threads = 1
    model = ort.InferenceSession(raw, providers=["CPUExecutionProvider"], sess_options=settings)
    require(model.get_providers() == ["CPUExecutionProvider"])
    entry, = model.get_inputs()
    output, = model.get_outputs()
    require(entry.name == "feats" and entry.type == "tensor(float)" and entry.shape[-1] == 80
            and output.name == "embs" and output.type == "tensor(float)")
    for i in range(count):
        x = np.load(sys.stdin.buffer, allow_pickle=False)
        require(x.dtype == np.float32 and x.ndim == 2 and x.shape[1] == 80 and 48 <= len(x) <= 6000
                and bool(np.isfinite(x).all()) and float(np.abs(x.mean(axis=0)).max()) < .0001)
        y, = model.run(["embs"], {"feats": x[None]})
        require(y.dtype == np.float32 and y.shape == (1, DIMENSION) and bool(np.isfinite(y).all())
                and 0 < float(np.linalg.norm(y)) < 1.e6)
        if i in (0, count - 1):
            require(np.array_equal(y, model.run(["embs"], {"feats": x[None]})[0]))
        sys.stdout.buffer.write(y.astype("<f4", copy=False).tobytes())
        if (i + 1) % 250 == 0:
            print(f"speaker embeddings {i+1}", file=sys.stderr, flush=True)
    require(not sys.stdin.buffer.read(1))


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["features"]:
            front_end()
        elif len(sys.argv) == 4 and sys.argv[1] == "vectors":
            encode(Path(sys.argv[2]), int(sys.argv[3]))
        else:
            raise ValueError("unknown stage")
    except Exception:
        print("local speaker instrument failed", file=sys.stderr)
        sys.exit(2)
