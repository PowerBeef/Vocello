"""Bind private long-form segments to unchanged source ranges and assembled PCM."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
import math
from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import project_evidence, store
from qc.multimodal_audio import read_wav_mono_float
from qc.review_contract import MultimodalError


def _check(condition: bool) -> None:
    if not condition:
        raise MultimodalError("invalid long-form source, seed or assembly binding")


def digest(*parts: object) -> str:
    """Swift SpokenTextCanonical serialization uses UTF-8 byte counts."""
    return store.sha256_text("|".join(f"{len(str(v).encode())}:{v}" for v in parts))


def _range(bounds: dict, size: int) -> tuple[int, int]:
    a, b = bounds["lowerBound"], bounds["upperBound"]
    _check(type(a) is int and type(b) is int and 0 <= a <= b <= size)
    return a, b


@dataclass(frozen=True)
class Span:
    text: str
    start: int
    end: int
    seed: int
    segment_id: str


def bind(plan: dict, text: str, language: str, seed: int, saved: project_evidence.Saved) -> list[Span]:
    """Only unchanged input. A normalized or revised script needs its own verified map.

    A completed sibling may supply boundaries for a recovery index. A legacy
    unindexed partial remains inferred even if the repeated PCM agrees.
    """
    source = text.encode()
    sha = hashlib.sha256(source).hexdigest()
    _check(plan["schemaVersion"] == 1 and plan["lineage"] == {"revision": 1}
           and len(plan["segments"]) == plan["segmentCount"] > 0
           and plan["originalTextDigest"] == plan["spokenTextDigest"] == sha)
    common = (plan["plannerAlgorithmVersion"], plan["tokenEstimatorVersion"], sha, sha)
    steps = plan["segments"]
    planned = digest("long-form-plan-v1", *common, plan["runtimeTokenLimit"], seed, 1, "", "",
                     *[s["segmentID"] for s in steps])
    kind = saved.snapshot["source"]
    if kind in ("assembly", "recovery"):
        _check(saved.snapshot["planDigest"] == planned)
    if kind == "assembly":
        _check(saved.document["plan"] == plan)
    _check(all(0 <= k < len(steps) for k in saved.paths))
    result = []
    cursor = 0
    units: list[str] = []
    for i, segment in enumerate(steps, 1):
        _check(segment["index"] == i and segment["originalRange"] == segment["spokenRange"]
               and segment["spokenRange"]["textDigest"] == sha and segment["lineage"] == plan["lineage"])
        a, b = _range(segment["spokenRange"]["range"], len(source))
        _check(cursor <= a < b and not source[cursor:a].decode().strip())
        value = source[a:b].decode()
        key = digest("long-form-segment-v1", *common, i, a, b, a, b, segment["boundary"])
        segment_id = "lfseg_" + key[:24]
        _check(segment["segmentDigest"] == key and segment["segmentID"] == segment_id)
        sub = int(digest("long-form-subseed-v1", seed, segment_id)[:16], 16)
        if kind == "assembly":
            _check(type(segment["effectiveSubseed"]) is int and segment["effectiveSubseed"] == sub)
        start = len(units)
        units.extend(screen.normalized_units(value, language))
        _check(len(units) > start)
        result.append(Span(value, start, len(units), sub, segment_id))
        cursor = b
    _check(not source[cursor:].decode().strip() and units == screen.normalized_units(text, language))
    if kind == "recovery":
        for row in saved.document["segments"]:
            span = result[row["index"]]
            _check(span.segment_id == row["segmentID"] and row["effectiveSeed"] == str(span.seed))
    return result


def verify_assembly(saved: project_evidence.Saved, wav: Path) -> tuple[tuple[int, int], ...]:
    """Reconcile trims, gain, documented linear fades, inserted silence and every output frame."""
    assembly = saved.document["assembly"]
    samples, rate = read_wav_mono_float(wav)
    _check(assembly["schemaVersion"] == 1 and assembly["algorithmVersion"] == 3
           and rate == assembly["sampleRate"] == 24000 and assembly["outputReadable"] is True
           and len(samples) == assembly["outputFrameCount"])
    cursor = 0
    pauses = []
    for i, segment in enumerate(assembly["segments"]):
        raw, hz = read_wav_mono_float(saved.paths[i])
        a, b = _range(segment["contentOutputRange"], len(samples))
        left, right = _range(segment["insertedPauseOutputRange"], len(samples))
        before, after, fade_in, fade_out = [segment[k] for k in (
            "trimmedLeadingFrames", "trimmedTrailingFrames",
            "verifiedNonSpeechFadeInFrames", "verifiedNonSpeechFadeOutFrames")]
        gain = segment["appliedGain"]
        _check(all(type(v) is int and v >= 0 for v in (before, after, fade_in, fade_out))
               and type(gain) in (int, float) and math.isfinite(gain) and gain > 0)
        _check(hz == rate and a == cursor and b == left and b - a == len(raw) - before - after
               and fade_in + fade_out < b - a and max(fade_in, fade_out) <= rate // 100)
        content = raw[before:len(raw) - after] * gain
        if fade_in:
            content[:fade_in] *= np.arange(1, fade_in + 1) / fade_in
        if fade_out:
            content[-fade_out:] *= np.arange(fade_out, 0, -1) / fade_out
        # Half a 16-bit step allows ties in either rounding direction.
        scaled = np.clip(content, -1, 32767 / 32768)
        _check(np.max(np.abs(scaled - samples[a:b])) <= 0.500001 / 32768)
        pause_ms = saved.document["plan"]["segments"][i]["intendedPauseMilliseconds"]
        _check(right - left == pause_ms * (rate // 1000) and not np.any(samples[left:right]))
        pauses.append((left, right))
        cursor = right
    _check(cursor == len(samples))
    return tuple(pauses)
