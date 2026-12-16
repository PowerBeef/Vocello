"""Validate pitch and timing instruments on controlled changes to retained benchmark speech.

Every variant is private. Keep the original product delivery and quality gate intact.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path
import shutil
import subprocess

import numpy as np

from qc import delivery, features, instruments, korean_content, models, multimodal, pitch, store
from qc.multimodal_audio import read_wav_mono_float, resample_audio, write_wav_pcm16
from qc.speech_cache import Cache, check, identity, locked

RATE = 24_000
PITCH = ("pitchA", "pitchB")
PHONES = ("phones", "phonesB")
SPEED = 9 / 8
SHIFT = 1200 * np.log2(SPEED)


def _stretch(audio: np.ndarray, factor: float, binary: Path) -> np.ndarray:
    """Pitch-preserving tempo intervention. Only in-memory float PCM crosses the pipe."""
    check(factor in (1.5, .75) and 1.5 * RATE <= len(audio) <= 30 * RATE)
    command = [str(binary), "-v", "error", "-nostdin", "-f", "f32le", "-ar", str(RATE),
               "-ac", "1", "-i", "pipe:0", "-af", f"atempo={factor}", "-f", "f32le", "pipe:1"]
    try:
        result = subprocess.run(command, input=audio.astype("<f4").tobytes(), capture_output=True, timeout=20)
    except subprocess.TimeoutExpired as error:
        raise ValueError("tempo control failed") from error
    data = np.frombuffer(result.stdout, dtype="<f4").astype(float)
    check(result.returncode == 0 and abs(len(data) - len(audio) / factor) <= RATE * .1
          and bool(np.isfinite(data).all()))
    return data


def _variant(folder: Path, name: str, audio: np.ndarray, *, create: bool) -> dict:
    path = folder / (name + ".wav")
    check(not path.is_symlink())
    maximum = float(np.max(np.abs(audio)))
    if maximum > 1.:
        audio = audio * (.99 / maximum)
    if create:
        write_wav_pcm16(path, audio, RATE)
    pcm, rate = features.read_wav(path)
    check(rate == RATE and np.array_equal(pcm, np.rint(audio * 32767) / 32768))
    return {"audio": str(path), "token": store.take_token(folder.name, name), "takeID": name,
            "audioSHA256": store.audio_sha256(path)}


def _rows(layout: store.Layout, folder: Path, cache: Cache, runs: list[str], binary: Path, *, create: bool
          ) -> tuple[list[dict], list]:
    check(len(runs) == len(set(runs)) == 2)
    groups, sources = [], []
    for n, run in enumerate(runs):
        source, takes = cache.retained(run, "language-bench")
        sources.append(source)
        ordinary = [t for t in takes if not t.get("control") and t["languageBench"]["expectedOutcome"] == "pass"]
        check(len(ordinary) == 22 and len(takes) == 23 and {t["language"] for t in ordinary} == set(store.LANGUAGES))
        for index, take in enumerate(ordinary):
            wav = multimodal.validate_audio_source(layout, take["audio"], take=take)
            check(wav.is_relative_to((layout.root / "build/artifacts").resolve())
                  and take["mode"] in ("custom", "design") and not take.get("reference") and not take.get("referenceText")
                  and store.audio_sha256(wav) == take["audioSHA256"])
            audio, rate = read_wav_mono_float(wav)
            check(rate == RATE and abs(len(audio) / rate - take["languageBench"]["durationSeconds"]) < .002)
            split = len(audio) // 2
            quick = _stretch(audio[:split], 1.5, binary)
            slow = _stretch(audio[split:], .75, binary)
            variants = {"original": take}
            for key, pcm in (("gain", audio * .5), ("shift", resample_audio(audio, 27_000, RATE)),
                             ("packed", np.concatenate((quick, slow)))):
                variants[key] = _variant(folder, f"{n}-{index}-{key}", pcm, create=create)
            groups.append({"items": variants, "cut": len(quick), "originalCut": split, "arm": n})
    check(len({t["audioSHA256"] for group in groups for t in group["items"].values()}) == len(groups) * 4)
    return groups, sources


def _track(cache: Cache, item: dict) -> tuple[dict, dict[str, pitch.Track], dict]:
    check(store.audio_sha256(item["audio"]) == item["audioSHA256"])
    pcm, rate = features.read_wav(item["audio"])
    seconds = len(pcm) / rate
    readings = cache.read(item, seconds, roles=PITCH + PHONES)
    check(all(k in readings for k in PITCH + PHONES))
    supported, counts = delivery.supported_pitch(pcm, rate, readings)
    uncertain = delivery.subharmonics(pcm, rate, supported)
    selective = pitch.Track(delivery.STEP, np.where(uncertain, np.nan, supported.f0))
    tracks = {"supported": supported, "selective": selective}
    return readings, tracks, {"pcm": item["audioSHA256"], "seconds": seconds,
                              "pitch": counts, "flagged": int(uncertain.sum()),
                              "density": {k: delivery.packing(readings[k], seconds) for k in PHONES}}


def pitch_delta(first: pitch.Track, second: pitch.Track, factor: float) -> dict:
    check(factor in (1., SPEED) and first.hop == second.hop == delivery.STEP)
    pos = np.rint(first.times / factor / second.hop).astype(int)
    inside = pos < len(second.f0)
    src, dst = first.f0[inside], second.f0[pos[inside]]
    available = np.isfinite(src) & np.isfinite(dst)
    shift = 1200 * np.log2(dst[available] / src[available])
    delta = np.abs(shift - (0 if factor == 1. else SHIFT))
    return {"matched": int(available.sum()), "frames": len(pos), "gross": int((delta > 200).sum()),
            "within50": int((delta <= 50).sum()),
            "medianCents": round(float(np.median(shift)), 3) if len(delta) >= 50 else None}


def _movement(alignments: dict) -> str:
    """Directional control screen, not a calibrated cutoff for naturalness."""
    values = [alignments[k].get("normalizedShifts") for k in PHONES]
    if any(v is None for v in values):
        return delivery.UNAVAILABLE
    if all(v[1] < -.08 for v in values):
        return "early"
    if all(v[1] > .08 for v in values):
        return "late"
    if all(max(map(abs, v)) < .08 for v in values):
        return "stable"
    return "uncertain"


def _comparison(group: dict, cache: Cache) -> dict:
    takes = group["items"]
    left, base, info = _track(cache, takes["original"])
    measured = {}
    for key in ("gain", "shift", "packed"):
        right, variant, details = _track(cache, takes[key])
        pairs = {role: delivery.pace(left[role], right[role], info["seconds"], details["seconds"])
                 for role in PHONES}
        current = {"timing": pairs, "movement": _movement(pairs), "metrics": details}
        if key != "packed":
            current["pitch"] = {name: pitch_delta(track, variant[name], SPEED if key == "shift" else 1.)
                                for name, track in base.items()}
        else:
            current["actualHalfShift"] = round(group["cut"] / (RATE * details["seconds"])
                                                - group["originalCut"] / (RATE * info["seconds"]), 5)
        measured[key] = current
    return {"original": info, "arm": group["arm"], "language": takes["original"]["language"],
            "mode": takes["original"]["mode"], "variants": measured}


def _summary(results: list[dict]) -> dict:
    movement, transposition = {}, {}
    for key in ("gain", "shift", "packed"):
        group = [r["variants"][key] for r in results]
        movement[key] = dict(Counter(g["movement"] for g in group))
        if key == "packed":
            continue
        transposition[key] = {}
        for method in ("supported", "selective"):
            values = [g["pitch"][method] for g in group]
            metrics = {k: sum(t[k] for t in values) for k in ("frames", "matched", "within50", "gross")}
            medians = [v["medianCents"] for v in values if v["medianCents"] is not None]
            transposition[key][method] = metrics | {"assessed": len(medians),
                "within50Clips": sum(int(abs(v - (SHIFT if key == "shift" else 0.)) <= 50) for v in medians)}
    return {"clips": len(results), "movement": movement, "pitch": transposition,
            "originalSupportedFrames": sum(v["original"]["pitch"]["supported"] for v in results),
            "originalFlaggedFrames": sum(v["original"]["flagged"] for v in results)}


def _stress(layout: store.Layout, cache: Cache, instrument_session: str) -> dict:
    folder = multimodal.session_dir(layout, instrument_session)
    check(folder.resolve() == folder.absolute() and not (folder / "instruments.json").is_symlink())
    # Replay the frozen original separately. The new flag was designed after seeing the first stress results.
    ref = store.read_json(folder / "instruments.json")["analysis"]
    check(ref["models"] == {k: cache.runners[k] for k in PITCH})
    items = instruments._examples(folder, create=False)
    counts = {"ordinary": Counter(), "difficult": Counter(), "negative": Counter()}
    for item, previous in zip(items, ref["observations"], strict=True):
        check(previous["stimulus"] == item["audioSHA256"])
        pcm, rate = features.read_wav(item["audio"])
        raw = cache.read(item, instruments.DURATION, roles=PITCH)
        track, support = delivery.supported_pitch(pcm, rate, raw)
        check(support == previous["support"])
        suspect = delivery.subharmonics(pcm, rate, track)
        case = item["case"]
        group = "ordinary" if case in instruments.SHAPES else "negative" if case in instruments.NEGATIVE else "difficult"
        expected = instruments.truth(case, item["frequency"], track.times)
        inside = (track.times >= .12 - 1e-8) & (track.times < instruments.DURATION - .12 - 1e-8)
        voiced = inside & track.voiced
        error = np.abs(100 * (track.semitones - pitch.hz_to_semitones(expected)))
        gross = (error > 200) | (expected == 0)
        counts[group].update({"frames": int(inside.sum()), "usable": int(voiced.sum()),
                              "flagged": int((voiced & suspect).sum()), "grossBefore": int((voiced & gross).sum()),
                              "grossAfter": int((voiced & ~suspect & gross).sum()),
                              "correctFlagged": int((voiced & suspect & (error <= 50)).sum())})
    return {name: dict(v) for name, v in counts.items()}


def analyze(layout: store.Layout, runs: list[str], session: str, signals: str, *, fill: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    target = folder / "speech-controls.json"
    path = shutil.which("ffmpeg")
    if not path:
        raise ValueError("missing ffmpeg")
    binary = Path(path).resolve()
    with locked(layout, operation="speech-controls" if fill else "cache-only") as head:
        check(folder.resolve() == folder.absolute() and not target.is_symlink())
        digest = store.sha256_file(binary)
        cache = Cache(layout, ("asrA", "asrB") + PITCH + PHONES)
        if fill:
            verified = models.verify_models(layout, [cache.evaluators[k] for k in PITCH + PHONES])
            check(bool(verified) and all(r["status"] == "ok" for r in verified))
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        else:
            check(target.is_file() and store.read_json(target)["analysis"]["ffmpeg"] == digest)
        groups, sources = _rows(layout, folder, cache, runs, binary, create=fill)
        stress = _stress(layout, cache, signals)
        items = [t for group in groups for t in group["items"].values()]
        counts = korean_content._evaluate(layout, cache, PITCH + PHONES, items) if fill else {}
        results = [_comparison(group, cache) for group in groups]
        check(store.sha256_file(binary) == digest)
        summary = {"neverGates": True, "signalsAfterInspection": stress, "speech": _summary(results),
                   "naturalness": delivery.UNAVAILABLE}
        record = {"schema": "vocello.qc.speech-controls/1", "sources": sources, "ffmpeg": digest,
                  "cacheSHA256": identity(cache.digests), "models": cache.runners, "observations": results,
                  "summary": summary}
        if fill:
            store.write_json_atomic(target, {"commit": head, "analysis": record, "runnerCounts": counts})
        else:
            check(identity(store.read_json(target)["analysis"]) == identity(record))
    return summary
