"""Development-only evidence for Clone enrollment. No transcript or product policy changes."""

from __future__ import annotations

import math
import unicodedata

import numpy as np

import quality_screen as screen
from qc import bridge_panel, speech_support, store, text_coverage
from qc.speech_cache import check


def calibration_text(raw: str) -> str:
    """SpokenTextPlanning punctuation and NFC for simple, unprotected single-paragraph controls."""
    punctuation = dict.fromkeys("‘’ʼ", "'") | dict.fromkeys("“”", '"')
    return unicodedata.normalize("NFC", " ".join(raw.split()).translate(str.maketrans(punctuation)))


def verified_text(spec: dict, receipt: dict) -> str:
    """Only recognize the changes needed by the frozen corpus. Require the native digest."""
    raw = spec["text"]
    for candidate in (raw, calibration_text(raw)):
        if (len(candidate) == receipt["normalizedTargetTextCharacters"]
                and store.sha256_text(candidate) == receipt["normalizedTargetTextDigest"]):
            return candidate
    raise ValueError("unbound normalized target")


def trim_edges(samples: np.ndarray) -> tuple[int, int]:
    """Replay Metal4Qwen3ReferenceAudio's 24 kHz trim bounds, before the in-place fades."""
    seq = np.asarray(samples, dtype=np.float32)
    check(seq.ndim == 1 and bool(seq.size) and bool(np.isfinite(seq).all()))
    n = len(seq)
    if n < 480:
        return 0, n
    padded = np.pad(seq, (0, (-n) % 240)).reshape(-1, 240)
    # cumsum preserves the sequential Float reduction in the Swift loop.
    power = np.cumsum(padded * padded, axis=1, dtype=np.float32)[:, -1]
    size = np.minimum(240, np.arange(n, 0, -240, dtype=np.float32))
    rms = np.sqrt(power / size)
    floor = max(max(rms) * np.float32(10 ** -2.5), np.float32(10 ** -3.5))
    ix = np.flatnonzero(rms >= floor)
    if not len(ix):
        return 0, n
    return int(max(0, ix[0] * 240 - 2400)), int(min(n, (ix[-1] + 1) * 240 + 2400))


def _voiced_after(data: dict, cut: float, seconds: float) -> float | None:
    hop, threshold = data.get("hopSeconds"), data.get("threshold")
    if not text_coverage.valid_time(hop) or not 0 < hop <= 0.1 or not text_coverage.valid_time(threshold):
        return None
    f0, c = (np.asarray(data.get(key), dtype=float) for key in ("f0Hz", "confidence"))
    if (f0.ndim != 1 or c.shape != f0.shape or not f0.size or abs(len(f0) * hop - seconds) > 0.12
            or not np.isfinite(c).all()):
        return None
    active = (np.arange(len(f0)) * hop >= cut) & (np.isfinite(f0)) & (f0 > 0) & (c >= threshold)
    return round(float(active.sum()) * hop, 4)


def edges(x: np.ndarray, rate: int, outputs: dict) -> dict:
    """Mirror VoiceClipTranscriber audibleSpan + transcriptCoverage with Whisper timestamps.

    The two phone models and F0 estimates are corroboration, never a new transcript.
    The 250 ms guard avoids counting the immediate release of the last detected word.
    """
    check(rate > 0 and rate % 50 == 0 and x.ndim == 1 and bool(x.size) and bool(np.isfinite(x).all()))
    seconds, size = len(x) / rate, rate // 50
    start = np.arange(0, len(x), size)
    powers = np.add.reduceat(np.square(x, dtype=float), start) / np.minimum(size, len(x) - start)
    audible = np.flatnonzero(powers >= powers.max() / 1000)
    data = outputs.get("asrB", {})
    words = data.get("words") if text_coverage.usable(data, seconds) else None
    if (not words or not powers.max() or any(w["start"] >= w["end"] for w in words)
            or any(a["end"] > b["end"] for a, b in zip(words, words[1:]))):
        return {"edges": "unknown"}
    begin, end = float(audible[0] / 50), min(seconds, float((audible[-1] + 1) / 50))
    allowance = min(2.5, max(1.0, (end - begin) * 0.15))
    first, last = words[0]["start"], words[-1]["end"]
    both = first <= begin + allowance and last >= end - allowance
    cut = last + 0.25
    post = powers[start / rate >= cut]
    result = {"edges": "whole" if both else "partial", "audible": [begin, end],
              "wordSpan": [first, last], "allowance": allowance,
              "activeAfterSeconds": {str(db): round(float(np.count_nonzero(post > 10 ** (db / 10))) / 50, 3)
                                     for db in (-50, -40)},
              "voicedAfterSeconds": {role: _voiced_after(outputs.get(role, {}), cut, seconds)
                                     for role in ("pitchA", "pitchB")}}
    phones = {}
    for role in ("phones", "phonesB"):
        record = outputs.get(role, {})
        track = speech_support.track(record, seconds)
        if not track:
            phones[role] = None
            continue
        late = [p for p in record["phones"] if p["start"] >= cut]
        probs = [p.get("prob") for p in late]
        strong = sum(p >= 0.5 for p in probs) if all(text_coverage.valid_time(p) and p <= 1 for p in probs) else None
        phones[role] = {"last": track["lastEnd"], "after": len(late), "confidentAfter": strong}
    return {**result, "phones": phones}


def recognition(take: dict, seconds: float, outputs: dict, *, source: str | None = None) -> dict:
    lang = take["language"]
    recognized, ids = [], []
    for role in ("asrA", "asrB"):
        v = outputs.get(role, {})
        heard = v.get("text") if text_coverage.usable(v, seconds) else None
        ok = bool(heard and screen.normalized_units(heard, lang))
        recognized.append(heard if ok else None)
        label = v.get("language")
        ids.append(label if ok and isinstance(label, str) and label.strip() and label != "unknown" else None)
    rates = [screen.error_rate(take["text"], v, lang) if v else None for v in recognized]
    supported = [v for v in rates if v is not None and math.isfinite(v)]
    return {"rates": rates, "identifiedTarget": [v == lang if v else None for v in ids],
            "bothOther": all(ids) and all(v != lang for v in ids),
            "sameOther": all(ids) and ids[0] == ids[1] != lang,
            "bothSource": bool(source and source != lang and all(v == source for v in ids)),
            "usable": len(supported), "truncated": [outputs.get(k, {}).get("truncated") is True
                                                  for k in ("asrA", "asrB")],
            "trigrams": bridge_panel.overlap(take, recognized)}
