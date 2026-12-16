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


# Fixed separately from the spectra used while writing the subharmonic filter.
PROBE_HZ = (78, 116, 139, 194, 232, 275, 348)
ORDINARY = ("resonance", "vibrato", "sweep", "pulse")
ADVERSE = ("damped", "dampedSweep", "missingTwo", "aspirated")
NULLS = ("broadband", "bandNoise", "bursts")


def probe_pitch(case: str, hz: int, t: np.ndarray) -> np.ndarray:
    check(case in ORDINARY + ADVERSE + NULLS)
    if case in NULLS:
        return np.zeros(len(t))
    movement = np.zeros(len(t))
    if case in ("sweep", "dampedSweep"):
        movement = 5 * (t / DURATION - .5)
    elif case == "vibrato":
        movement = .45 * np.sin(2 * np.pi * 5.4 * t)
    return hz * np.exp2(movement / 12)


def probe_wave(case: str, hz: int) -> np.ndarray:
    t = np.arange(round(RATE * DURATION)) / RATE
    rng = np.random.default_rng(int(identity(["pitch-challenge/1", case, hz])[:12], 16))
    audio = np.zeros(len(t))
    if case in NULLS:
        audio = rng.standard_normal(len(t))
        if case == "bandNoise":
            bins = np.fft.rfftfreq(len(t), 1 / RATE)
            gain = np.exp(-.5 * ((bins - 950) / 190) ** 2)
            audio = np.fft.irfft(np.fft.rfft(audio) * gain)
        if case == "bursts":
            audio *= np.maximum(0., np.sin(2 * np.pi * 3.67 * t)) ** 4
    else:
        f0 = probe_pitch(case, hz, t)
        phase = 2 * np.pi * (np.cumsum(f0) - .5 * f0) / RATE
        for k in range(1, 21):
            if case == "missingTwo" and k < 3:
                continue
            partial = f0 * k
            gain = np.full(len(t), .5)
            for center, width in ((560, 100), (1460, 160), (2230, 200)):
                gain += 2 * np.exp(-.5 * ((partial - center) / width) ** 2)
            if case in ("damped", "dampedSweep") and k % 2:
                gain *= .025
            audio += gain / k ** 1.15 * np.sin(k * phase + rng.uniform(-np.pi, np.pi))
        if case == "pulse":
            audio *= .55 + .45 * np.sin(2 * np.pi * 3.67 * t)
        if case == "aspirated":
            hiss = np.diff(rng.standard_normal(len(t) + 1))
            audio += hiss * np.sqrt(np.mean(audio ** 2) / (4 * np.mean(hiss ** 2)))
    audio *= np.minimum(1., np.minimum(t, DURATION - t) / .04)
    return .5 * audio / np.max(np.abs(audio))


def _probes(folder: Path, *, create: bool) -> list[dict]:
    examples = []
    for case in ORDINARY + ADVERSE + NULLS:
        for hz in ((0,) if case in NULLS else PROBE_HZ):
            key = f"{case}-{hz}"
            path = folder / (key + ".wav")
            check(path.absolute() == path.resolve())
            pcm = probe_wave(case, hz)
            if create:
                write_wav_pcm16(path, pcm, RATE)
            read, rate = features.read_wav(path)
            check(rate == RATE and np.array_equal(read, np.rint(pcm * 32767) / 32768))
            examples.append({"takeID": key, "token": store.take_token(folder.name, key), "case": case,
                             "frequency": hz, "audioSHA256": store.audio_sha256(path), "audio": str(path)})
    check(len({t["audioSHA256"] for t in examples}) == len(examples) == 59)
    return examples


def _tally(track: pitch.Track, flags: np.ndarray, case: str, hz: int) -> dict:
    f0 = probe_pitch(case, hz, track.times)
    interior = (track.times >= .12 - 1e-8) & (track.times < DURATION - .12 - 1e-8)
    usable = track.voiced & interior
    keep = usable & ~flags
    cents = np.full(len(f0), np.nan)
    valid = usable & (f0 > 0)
    cents[valid] = np.abs(1200 * np.log2(track.f0[valid] / f0[valid]))
    octave = np.abs(cents - 1200) <= 100
    return {"frames": int(interior.sum()), "supported": int(usable.sum()), "retained": int(keep.sum()),
            "falseVoicedRetained": int((keep & (f0 == 0)).sum()), "correctDropped": int(((cents <= 50) & flags).sum()),
            "within50Retained": int(((cents <= 50) & keep).sum()), "grossBefore": int((cents > 200).sum()),
            "grossAfter": int((keep & (cents > 200)).sum()), "octaveBefore": int(octave.sum()),
            "octaveAfter": int((keep & octave).sum())}


def _probe_results(items: list[dict], cache: Cache) -> tuple[list[dict], dict]:
    rows, groups = [], {}
    for item in items:
        wav, rate = features.read_wav(item["audio"])
        out = cache.read(item, DURATION, roles=ROLES)
        track, _ = delivery.supported_pitch(wav, rate, out)
        flags = delivery.subharmonics(wav, rate, track)
        case = item["case"]
        tally = _tally(track, flags, case, item["frequency"])
        rows.append({"stimulus": item["audioSHA256"], "case": case, "frequency": item["frequency"], "metrics": tally})
        for k in (case, "ordinary" if case in ORDINARY else "adverse" if case in ADVERSE else "null"):
            groups.setdefault(k, Counter()).update(tally)
    return rows, {"groups": {k: dict(v) for k, v in groups.items()}, "neverGates": True,
                  "cases": len(rows), "lexicalTone": delivery.UNAVAILABLE}


def analyze(layout: store.Layout, session: str, *, fill: bool = False, challenge: bool = False) -> dict:
    folder = multimodal.session_dir(layout, session)
    target = folder / ("challenge.json" if challenge else "instruments.json")
    with locked(layout, operation="pitch-controls" if fill else "cache-only") as head:
        check(folder.resolve() == folder.absolute() and not target.is_symlink())
        cache = Cache(layout, roles=("asrA", "asrB") + ROLES)
        if fill:
            verified = models.verify_models(layout, [cache.evaluators[k] for k in ROLES])
            check(bool(verified) and all(r["status"] == "ok" for r in verified))
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
        else:
            check(target.is_file())
        items = (_probes if challenge else _examples)(folder, create=fill)
        counts = korean_content._evaluate(layout, cache, ROLES, items) if fill else {}
        if challenge:
            observations, summary = _probe_results(items, cache)
        else:
            observations = [_observe(item, cache) for item in items]
            summary = _summary(observations)
        schema = "vocello.qc.pitch-challenge/1" if challenge else "vocello.qc.instruments/1"
        result = {"schema": schema, "models": {k: cache.runners[k] for k in ROLES},
                  "cacheSHA256": identity(cache.digests), "observations": observations,
                  "summary": summary}
        if fill:
            store.write_json_atomic(target, {"commit": head, "analysis": result, "runnerCounts": counts})
        else:
            check(identity(store.read_json(target)["analysis"]) == identity(result))
    return result["summary"]
