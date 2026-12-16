"""Prepare only the two pinned, natural Prosodic ABX control sets. No arbitrary audio or network input."""
from __future__ import annotations

from collections import Counter
import importlib
import io
from pathlib import Path
import sys
import unicodedata
import wave
import zipfile

import numpy as np

from qc import multimodal, store
from qc.speech_cache import check, identity

DATASET = "HaitongSUN/prosodic-abx"
REVISION = "d607806619aba678030dac10ea086fb19347205a"
TABLES = {
    "japanese": ("japanese_pitch_accent", 909, 213_257_838,
                 "38f50187296269d92e374c2d624e4473678a4ea95591a71b78e84e2e03bd2490"),
    "english": ("english_stress", 598, 161_853_858,
                "062bba8dac1c4c97f1206f04cb6abdb499a3bed97817dcb5dda172009923fa37"),
}
WHEEL = "pyarrow-26.0.1-cp314-cp314-macosx_12_0_arm64.whl"
DIGEST = "15435b595c14583f6ac8495c3ef89ac3fed6bc94f168467bfd3b6ba53ad3a643"
RATE = 16_000
SCHEMA = "vocello.qc.prosodic-inputs/1"


def _reader(root: Path):
    """The optional wheel stays outside the repository's Python environment."""
    wheel, reader = root / WHEEL, root / "reader"
    check(wheel.resolve() == wheel.absolute() and wheel.stat().st_size == 37_334_639
          and store.sha256_file(wheel) == DIGEST and sys.version_info[:2] == (3, 14))
    check(reader.resolve() == reader.absolute() and "pyarrow" not in sys.modules
          and not any(v.name not in {".lock", "pyarrow", "pyarrow-26.0.1.dist-info"} or v.is_symlink()
                      for v in reader.iterdir()))
    actual = {v.relative_to(reader).as_posix() for v in (reader / "pyarrow").rglob("*") if v.is_file()}
    with zipfile.ZipFile(wheel) as archive:
        check(actual == {s for s in archive.namelist() if s.startswith("pyarrow/") and not s.endswith("/")})
        for name in sorted(actual):
            src = reader / name
            check(src.resolve() == src.absolute() and src.read_bytes() == archive.read(name))
    sys.path.insert(0, str(reader))
    write = sys.dont_write_bytecode
    sys.dont_write_bytecode = True
    try:
        mod = importlib.import_module("pyarrow.parquet")
        check(mod.__file__ is not None and Path(mod.__file__).resolve().is_relative_to(reader))
        return mod
    finally:
        sys.dont_write_bytecode = write
        sys.path.remove(str(reader))


def _source(layout: store.Layout, source: str) -> tuple[Path, dict]:
    root = layout.private / multimodal.validate_session_name(source) / "prosodic"
    pins = {}
    for language, (base, _, size, digest) in TABLES.items():
        path = root / (base + ".parquet")
        check(path.resolve() == path.absolute() and path.stat().st_size == size and store.sha256_file(path) == digest)
        pins[language] = digest
    return root, {"dataset": DATASET, "revision": REVISION, "files": pins, "wheel": DIGEST}


def convert(blob: bytes, width: int) -> tuple[np.ndarray, int]:
    """Fixed 48 to 16 kHz decimation. Remove filter delay and preserve the source time origin."""
    check(0 < len(blob) < 2_000_000 and width in (2, 3))
    with wave.open(io.BytesIO(blob), "rb") as source:
        n = source.getnframes()
        check(48_000//2 < n < 10 * 48_000 and source.getsampwidth() == width
              and source.getframerate() == 48_000 and source.getnchannels() == 1)
        raw = source.readframes(n)
    check(len(raw) == width * n)
    if width == 3:
        a, b, c = np.frombuffer(raw, dtype=np.uint8).astype(np.int32).reshape(n, 3).T
        x = ((a + 256*b + 65536*c) ^ (1 << 23)) - (1 << 23)
        samples = x.astype(float) / 256
    else:
        samples = np.frombuffer(raw, dtype="<i2").astype(float)
    offsets = np.arange(-128, 129)
    ratio = 7200 / 24000
    kernel = ratio * np.sinc(ratio * offsets) * np.kaiser(len(offsets), 9)
    y = np.convolve(np.pad(samples, 128, mode="reflect"), kernel / kernel.sum(), mode="valid")[::3]
    rounded = np.rint(y)
    clipped = int(np.count_nonzero((rounded < -32768) | (rounded > 32767)))
    return np.clip(rounded, -32768, 32767).astype("<i2"), clipped


def moras(raw: str) -> int:
    kana = unicodedata.normalize("NFKC", raw)
    check(bool(kana) and all(unicodedata.name(c, "").startswith("HIRAGANA") for c in kana))
    return sum(c not in "ゃゅょぁぃぅぇぉゎ" for c in kana)


def _rows(root: Path, folder: Path, *, create: bool) -> list:
    reader = _reader(root)
    records = []
    for language, (base, _, _, _) in TABLES.items():
        japanese = language == "japanese"
        cols = ["audio", "speaker", "target_onset", "target_offset", "label"]
        cols.extend(["surface_kana", "context_id"] if japanese else ["target", "text"])
        data = reader.ParquetFile(root / (base + ".parquet"), pre_buffer=False)
        for batch in data.iter_batches(columns=cols, batch_size=24, use_threads=False):
            for item in batch.to_pylist():
                word = item["surface_kana"] if japanese else item["target"].casefold()
                lexical = identity([SCHEMA, language, word])
                name = f"control-{len(records):04d}"
                path = folder / (name + ".wav")
                signal, clipped = convert(item["audio"]["bytes"], 3 if japanese else 2)
                stream = io.BytesIO()
                with wave.open(stream, "wb") as out:
                    out.setnchannels(1)
                    out.setsampwidth(2)
                    out.setframerate(RATE)
                    out.writeframes(signal.tobytes())
                check(path.resolve() == path.absolute())
                if create:
                    with path.open("xb") as target:
                        target.write(stream.getvalue())
                else:
                    check(path.stat().st_size == len(stream.getvalue()) and path.read_bytes() == stream.getvalue())
                records.append({"name": name, "language": language, "samples": len(signal), "clipped": clipped,
                                "speaker": identity([SCHEMA, language, item["speaker"]]), "lexical": lexical,
                                "context": identity([lexical, item.get("context_id")]),
                                "carrier": identity([lexical, item["context_id"] if japanese else item["text"]]),
                                "units": moras(word) if japanese else 2,
                                "start": item["target_onset"], "end": item["target_offset"], "label": item["label"],
                                "audioSHA256": store.audio_sha256(path)})
    return records


def validate(items: list[dict]) -> dict:
    stats = {}
    check(Counter(r["language"] for r in items) == {k: v[1] for k, v in TABLES.items()})
    check(len({r["audioSHA256"] for r in items}) == len(items))
    for language in TABLES:
        rows = [r for r in items if r["language"] == language]
        people = {r["speaker"] for r in rows}
        lexical = {r["lexical"] for r in rows}
        contexts = {r["context"] for r in rows}
        check((len(people), len(lexical), len(contexts)) == ((10, 24, 46) if language == "japanese" else (10, 15, 15)))
        check(len({r["carrier"] for r in rows}) == (46 if language == "japanese" else 60))
        check(all(0 <= r["start"] < r["end"] <= r["samples"]/RATE + .001 and 2 <= r["units"] <= 4 for r in rows))
        labels = {k: sorted({r["label"] for r in rows if r["context"] == k}) for k in contexts}
        check(all(len(v) == 2 and set(v).issubset((0, 1, 2) if language == "japanese" else (1, 2))
                  for v in labels.values()))
        stats[language] = {"clips": len(rows), "speakers": len(people), "groups": len(lexical),
                           "contexts": len(contexts), "clippedSamples": sum(r["clipped"] for r in rows),
                           "labels": {str(k): v for k, v in Counter(r["label"] for r in rows).items()}}
    return stats


def records(layout: store.Layout, source: str, folder: Path, head: str, *, step: str) -> tuple[dict, list[dict]]:
    check(step in ("prepare", "score", "report"))
    create = step == "prepare"
    path = folder / "controls.json"
    check(path.resolve() == path.absolute() and (not folder.exists() if create else path.is_file()))
    root, pins = _source(layout, source)
    if create:
        folder.mkdir(parents=True, exist_ok=False, mode=0o700)
    if step in ("prepare", "score"):
        # Lazy imports can occur on the first read as well as at import time.
        previous = sys.dont_write_bytecode
        sys.dont_write_bytecode = True
        try:
            rows = _rows(root, folder, create=create)
        finally:
            sys.dont_write_bytecode = previous
        check(_source(layout, source)[1] == pins)
    else:
        prior = store.read_json(path)["analysis"]
        rows = prior["rows"]
    counts = validate(rows)
    files = []
    for i, row in enumerate(rows):
        name = f"control-{i:04d}"
        clip = folder / (name + ".wav")
        check(row["name"] == name and clip.resolve() == clip.absolute() and clip.stat().st_size == 44 + 2*row["samples"]
              and store.audio_sha256(clip) == row["audioSHA256"])
        files.append({"takeID": name, "token": store.take_token(folder.name, name), "audio": str(clip),
                      "language": row["language"], "mode": "human", "control": True,
                      "audioSHA256": row["audioSHA256"]})
    check(len(list(folder.glob("*.wav"))) == len(rows))
    payload = {"schema": SCHEMA, "pins": pins, "rows": rows, "counts": counts, "neverGates": True}
    if create:
        store.write_json_atomic(path, {"commit": head, "analysis": payload})
    else:
        check(identity(payload) == identity(store.read_json(path)["analysis"]))
    return payload, files
