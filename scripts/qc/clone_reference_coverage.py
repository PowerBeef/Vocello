"""Local, cache-only localization of a possible partial MLS Clone transcript.

The caller chooses two fixed sample offsets and binds the original public
control. Never search offsets, alter the reference or return recognized text.
"""
from __future__ import annotations

import hashlib
import io
import wave

from lib.language_metrics import ACCURACY_METRIC_VERSION, PRODUCT_LANGUAGES, primary_accuracy_metric, scoring_units
from qc import multimodal, store, text_coverage
from qc.speech_cache import Cache, check, identity

_ROLES = ("asrA", "asrB")
_RATE = 16_000


def _segment_digest(frames: bytes) -> str:
    """Match the unmodified mono PCM16 WAV slices scored by the offline runners."""
    output = io.BytesIO()
    with wave.open(output, "wb") as stream:
        stream.setparams((1, 2, _RATE, 0, "NONE", "not compressed"))
        stream.writeframes(frames)
    return hashlib.sha256(output.getvalue()).hexdigest()


def inspect(cache: Cache, reference: dict, *, split: int, end: int) -> dict:
    """Check a public 16 kHz source using an opening, continuation and their exact concatenation.

    Read under speech_cache.locked. Require both recognizers to reproduce the
    supplied opening and each one's own continuation. Disagreement between
    recognizers about its wording is retained. Even agreement cannot establish
    a replacement transcript. None means evidence is missing or unusable.
    """
    check(reference.get("source") == "mls" and reference.get("personal", False) is False
          and isinstance(reference.get("audio"), str) and isinstance(reference.get("transcript"), str)
          and isinstance(reference.get("language"), str) and reference["language"] in PRODUCT_LANGUAGES
          and type(split) is int and type(end) is int and 0 < split < end)
    layout = cache.layout
    path = multimodal.validate_audio_source(layout, reference["audio"], take=reference)
    check(path.is_relative_to((layout.root / "build/cache/audio-qc-corpora").resolve())
          and store.audio_sha256(path) == reference.get("audioSHA256"))
    with wave.open(str(path), "rb") as stream:
        count = stream.getnframes()
        check((stream.getnchannels(), stream.getsampwidth(), stream.getframerate()) == (1, 2, _RATE)
              and end <= count <= 60 * _RATE)
        frames = stream.readframes(count)
    check(len(frames) == 2 * count and store.audio_sha256(path) == reference["audioSHA256"])
    language, text = reference["language"], reference["transcript"]
    axis = int(primary_accuracy_metric(language) == "characterErrorRate")
    expected = scoring_units(text, language)[axis]
    check(0 < len(expected) <= text_coverage.MAX_UNITS)
    regions = {
        "original": (reference["audioSHA256"], count),
        "opening": (_segment_digest(frames[:2 * split]), split),
        "continuation": (_segment_digest(frames[2 * split:2 * end]), end - split),
        "combined": (_segment_digest(frames[:2 * end]), end),
    }
    observed: dict[str, list[list[str]]] = {}
    lengths: dict[str, list[int | None]] = {}
    for label, (digest, size) in regions.items():
        seconds = size / _RATE
        record = cache.read({"audioSHA256": digest, "language": language, "text": text}, seconds, roles=_ROLES)
        observed[label], lengths[label] = [], []
        for role in _ROLES:
            output = record.get(role)
            tokens = scoring_units(output["text"], language)[axis] if (
                output is not None and text_coverage.usable(output, seconds)
            ) else []
            valid = 0 < len(tokens) <= text_coverage.MAX_UNITS
            lengths[label].append(len(tokens) if valid else None)
            if valid:
                observed[label].append(tokens)
    supported = all(len(readings) == 2 for readings in observed.values())
    evidence = agreement = original = None
    if supported:
        extra = observed["continuation"]
        evidence = all(observed["opening"][i] == expected and observed["combined"][i] == expected + extra[i]
                       for i in range(2))
        agreement = extra[0] == extra[1]
        original = [observed["original"][i] == observed["combined"][i] for i in range(2)]
    return {"version": ACCURACY_METRIC_VERSION, "metric": primary_accuracy_metric(language),
            "sourceSHA256": identity(regions), "suppliedUnits": len(expected), "observedUnits": lengths,
            "possibleExtraSpeech": evidence, "continuationsAgree": agreement,
            "originalMatchesCombined": original, "neverGates": True}
