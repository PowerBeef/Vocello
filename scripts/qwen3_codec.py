"""Optional 40 ms measurement on verified, generated Korean and Japanese histories.

No text, external inference or free-form inputs. A cepstral peak is not evidence of
audibility. Keep this out of the production evaluator and all acceptance decisions.
"""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import speech_dynamics, speech_trace, store
from qc.multimodal_audio import read_wav_mono_float
from qwen3_dense import check


def traces(layout: store.Layout, sessions: list[str], folder: Path, *, prepare: bool) -> list[dict]:
    """Bind only the registered synthetic trace sessions. Copy no scripts or WAV files."""
    check(len(sessions) <= 2 and len(set(sessions)) == len(sessions), "duplicate or excess trace sessions")
    bound = []
    sources = set()
    for name in sessions:
        origin, source, _, capture, _ = speech_dynamics._restore(layout, name)
        four = "secondary" in source or "firstSections" in source
        check(four not in sources and len(capture["rows"]) == (4 if four else 23),
              "unexpected trace source")
        sources.add(four)
        for row in capture["rows"]:
            original = speech_trace._file(origin / "native", f"trace-{row['index']}.json")
            dest = folder / f"trace-{len(bound)}.json"
            if prepare:
                with dest.open("xb") as output:
                    output.write(original.read_bytes())
            check(dest.resolve() == dest and store.sha256_file(dest) == row["traceSHA256"]
                  and store.sha256_file(original) == row["traceSHA256"], "changed codec history")
            bound.append({"session": name, "index": row["index"], "traceSHA256": row["traceSHA256"],
                          "frames": row["stats"]["frames"], "stages": row["stages"]})
    return bound


def cepstrum(samples: np.ndarray, anchor: np.ndarray, size: int) -> dict:
    """At 24 kHz one group is 1,920 samples. Compare a half group to its neighbors.

    As in QwenLM/Qwen3-TTS issue 386, use the log magnitude and a 1,024-sample hop.
    Select identical frames across stages using the limited, unmarked waveform.
    """
    check(size in (4096, 8192) and samples.ndim == 1 and samples.shape == anchor.shape
          and bool(np.isfinite(samples).all() and np.isfinite(anchor).all()), "invalid stage pair")
    window = np.hanning(size)
    total = np.zeros(size)
    count = 0
    for start in range(0, samples.size - size + 1, 1024):
        idx = slice(start, start + size)
        if np.mean((anchor[idx] * window) ** 2) < .02 ** 2:
            continue
        magnitude = np.abs(np.fft.rfft(samples[idx] * window))
        total += np.fft.irfft(np.log(magnitude + 1e-9))
        count += 1
    if not count:
        return {"windows": 0}
    total /= count
    background = float(np.median(np.abs(total[360:2880])))
    if not background:
        return {"windows": count, "background": 0.0}
    return {"windows": count, "lag960": float(total[960]), "background": background,
            "ratio": float(total[960]) / background,
            "peakSample36to44ms": int(864 + np.argmax(total[864:1057]))}


def analyze(layout: store.Layout, folder: Path, histories: list[dict]) -> list[dict]:
    rows = []
    for i, item in enumerate(histories):
        samples = item["frames"] * 1920
        current = folder / "native"
        original = layout.private / "multimodal" / item["session"] / "native"
        limited = speech_trace._file(current, f"limited-{i}.wav")
        check(screen.pcm_digest(limited) == item["stages"]["decoder"]["pcmSHA256"],
              "current limited PCM differs from the saved decoder stage")
        anchor, rate = read_wav_mono_float(limited)
        marked = speech_trace._file(original, f"marked-{item['index']}.wav")
        check(store.audio_sha256(marked) == item["stages"]["marked"]["sha256"], "changed marked stage")
        final, final_rate = read_wav_mono_float(marked)
        check(rate == final_rate == 24000 and len(anchor) == len(final) == samples, "changed stage lengths")
        data = {"limited": anchor, "marked": final}
        hashes = {}
        for precision in ("fp32", "fp16"):
            path = speech_trace._file(current, f"decoder-{i}-{precision}.f32")
            check(path.stat().st_size == samples * 4, "incomplete decoder samples")
            data[precision] = np.fromfile(path, dtype="<f4").astype(np.float64)
            hashes[precision] = store.sha256_file(path)
        delta = data["fp16"] - data["fp32"]
        rows.append({"traceSHA256": item["traceSHA256"], "rawSHA256": hashes, "frames": item["frames"],
                     "rmsDelta": float(np.sqrt(np.mean(delta * delta))), "maxAbsDelta": float(np.abs(delta).max()),
                     "stages": {k: {str(n): cepstrum(x, anchor, n) for n in (4096, 8192)} for k, x in data.items()}})
    return rows
