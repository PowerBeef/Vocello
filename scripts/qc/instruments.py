"""Positive, null and hard pitch controls, evaluated offline under a new private session."""
from __future__ import annotations

from collections import Counter
from pathlib import Path

import numpy as np

from qc import delivery, features, korean_content, models, multimodal, pitch, store
from qc.multimodal_audio import write_wav_pcm16
from qc.speech_cache import Cache, check, identity, locked

RATE = 24_000
DURATION = 2.4
ROLES = ("pitchA", "pitchB")
# Deliberately different registers, harmonic roll-off, phase and noise in the held-out set.
REGISTERS = {"development": (90, 150, 250), "check": (105, 170, 310)}
SHAPES = ("level", "rise", "fall", "peak", "dip")
DIFFICULT = ("weakOdd", "missingFundamental", "sine", "noise10dB", "noise0dB")
NEGATIVE = ("noise", "silence")


def truth(case: str, frequency: float, t: np.ndarray) -> np.ndarray:
    check(case in SHAPES + DIFFICULT + NEGATIVE)
    phase = t / DURATION
    change = np.zeros(len(t))
    if case in ("rise", "fall"):
        change = (phase - .5) * (8 if case == "rise" else -8)
    if case in ("dip", "peak"):
        change = (np.abs(phase - .5) - .25) * (12 if case == "dip" else -12)
    return frequency * np.exp2(change / 12) if case not in NEGATIVE else np.zeros(len(t))


def _signal(case: str, frequency: int, panel: str) -> np.ndarray:
    t = np.arange(round(RATE * DURATION)) / RATE
    f0 = truth(case, frequency, t)
    seed = int(identity([case, frequency, panel, "pitch/1"])[:8], 16)
    rng = np.random.default_rng(seed)
    phase = 2 * np.pi * (np.cumsum(f0) - f0 / 2) / RATE
    audio = np.zeros(len(t))
    for k in range(1, 11):
        if (k == 1 and case == "missingFundamental") or (k > 1 and case == "sine"):
            continue
        gain = k ** (-1.1 if panel == "development" else -1.35)
        audio += (.03 if case == "weakOdd" and k % 2 else 1.) * gain * np.sin(k * phase + rng.uniform(-.4, .4))
    if case in NEGATIVE:
        audio = rng.standard_normal(len(t)) if case == "noise" else np.zeros(len(t))
    elif case in ("noise10dB", "noise0dB"):
        audio += rng.normal(0, np.sqrt(np.mean(audio ** 2) / (10 if case == "noise10dB" else 1)), len(t))
    audio *= np.minimum(1., np.minimum(t, DURATION - t) / .025)
    return .4 * audio / max(1e-10, float(np.max(np.abs(audio))))


def _examples(folder: Path, *, create: bool) -> list[dict]:
    items = []
    for panel, frequencies in REGISTERS.items():
        for case in SHAPES + DIFFICULT + NEGATIVE:
            if panel == "check" and case == "silence":
                continue  # one unique silence
            for frequency in (frequencies[:1] if case in NEGATIVE else frequencies):
                key = f"{panel}-{case}-{frequency}"
                path = folder / (key + ".wav")
                check(not path.is_symlink())
                pcm = _signal(case, frequency, panel)
                if create:
                    write_wav_pcm16(path, pcm, RATE)
                wave, rate = features.read_wav(path)
                check(rate == RATE and np.array_equal(wave, np.rint(pcm * 32767) / 32768))
                items.append({"takeID": key, "token": store.take_token(folder.name, key),
                              "audioSHA256": store.audio_sha256(path), "audio": str(path),
                              "case": case, "frequency": frequency, "panel": panel})
    check(len({t["audioSHA256"] for t in items}) == len(items))
    return items

def _observe(take: dict, cache: Cache) -> dict:
    audio, rate = features.read_wav(take["audio"])
    outputs = cache.read(take, DURATION, roles=ROLES)
    reliable, counts = delivery.supported_pitch(audio, rate, outputs)
    a, b = [pitch.as_track(outputs[k]) for k in ROLES]
    tracks = {"first": a, "second": b, "pair": pitch.agreeing_frames(a, b, hop=.01).consensus,
              "supported": reliable}
    case = take["case"]
    result = {}
    for key, track in tracks.items():
        f0 = truth(case, take["frequency"], track.times)
        interior = (track.times >= .12 - 1e-8) & (track.times < DURATION - .12 - 1e-8)
        usable = interior & track.voiced
        valid = usable & (f0 > 0)
        delta = np.abs(1200 * np.log2(track.f0[valid] / f0[valid]))
        result[key] = {"frames": int(interior.sum()), "voiced": int(usable.sum()),
                       "falseVoiced": int((usable & (f0 == 0)).sum()),
                       "within50": int((delta <= 50).sum()), "gross": int((delta > 200).sum()),
                       "octave": int((np.abs(delta - 1200) <= 100).sum())}
    reading = delivery.contour(reliable, .12, DURATION - .12)
    return {"stimulus": take["audioSHA256"], "panel": take["panel"], "case": case,
            "frequency": take["frequency"], "metrics": result, "support": counts, "reading": reading}


def _summary(observations: list[dict]) -> dict:
    result = {}
    for panel in REGISTERS:
        group = [r for r in observations if r["panel"] == panel]
        ordinary = [r for r in group if r["case"] in SHAPES]
        counts = Counter("abstained" if r["reading"]["shape"] == delivery.UNAVAILABLE
                         else "correct" if r["reading"]["shape"] == r["case"] else "wrong" for r in ordinary)
        cells: dict = {"shape": dict(counts)}
        for name, labels in (("ordinary", SHAPES), ("difficult", DIFFICULT), ("negative", NEGATIVE)):
            cells[name] = {}
            for method in ("first", "second", "pair", "supported"):
                metrics = Counter()
                for r in group:
                    if r["case"] in labels:
                        metrics.update(r["metrics"][method])
                cells[name][method] = dict(metrics)
        result[panel] = cells
    return {"neverGates": True, "lexicalTone": delivery.UNAVAILABLE, "cases": len(observations), "panels": result}


def analyze(layout: store.Layout, session: str, *, fill: bool = False) -> dict:
    folder = multimodal.session_dir(layout, session)
    target = folder / "instruments.json"
    with locked(layout, operation="pitch-controls" if fill else "cache-only") as head:
        check(folder.resolve() == folder.absolute() and not target.is_symlink())
        cache = Cache(layout, roles=("asrA", "asrB") + ROLES)
        if fill:
            verified = models.verify_models(layout, [cache.evaluators[k] for k in ROLES])
            check(bool(verified) and all(r["status"] == "ok" for r in verified))
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
        else:
            check(target.is_file())
        items = _examples(folder, create=fill)
        counts = korean_content._evaluate(layout, cache, ROLES, items) if fill else {}
        observations = [_observe(item, cache) for item in items]
        result = {"schema": "vocello.qc.instruments/1", "models": {k: cache.runners[k] for k in ROLES},
                  "cacheSHA256": identity(cache.digests), "observations": observations,
                  "summary": _summary(observations)}
        if fill:
            store.write_json_atomic(target, {"commit": head, "analysis": result, "runnerCounts": counts})
        else:
            check(identity(store.read_json(target)["analysis"]) == identity(result))
    return result["summary"]
