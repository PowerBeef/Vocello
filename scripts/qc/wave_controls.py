"""Paired in-memory signal interventions on public controls. No fit or change to QC decisions."""
from __future__ import annotations

from collections import Counter
from pathlib import Path

import numpy as np

from qc import calibrate, detectors, features, fleurs, lanes, multimodal, review_coverage, store
from qc.speech_cache import check, identity, locked

PEAK = "signal.clipping_fraction"
DROP = "signal.dropout_seconds"
CLICK = "signal.clicks"
PAUSE = "pause.longest_gap_seconds"


def _plateau(x: np.ndarray) -> int:
    """Length of the longest repeated near-peak value. Flat peaks do not establish audibility."""
    peak = float(np.max(np.abs(x)))
    if peak <= 1e-5:
        return 0
    flat = (x[1:] == x[:-1]) & (np.abs(x[1:]) >= .98 * peak)
    return max((b - a + 1 for a, b in features._runs(flat)), default=0)


def _overlap(row: dict, start: float, seconds: float) -> bool:
    a, b = row["start"], row["end"]
    if a is None or b is None or b <= a:
        return False
    intersection = min(start + seconds, b) - max(start, a)
    return intersection >= .5 * (max(b, start + seconds) - min(a, start))


def _interior(x: np.ndarray, rate: int) -> int:
    """Cover an actual high-energy 80 ms interval, with signal remaining on both sides."""
    n = round(.08 * rate)
    check(len(x) >= 8 * n)
    blocks = x[:len(x) // n * n].reshape(-1, n)
    rms = np.sqrt(np.mean(np.square(blocks, dtype=float), axis=1))
    locations = np.flatnonzero(rms >= .05 * np.max(rms))
    check(len(locations) >= 3)
    index = int(locations[1:-1][np.argmax(rms[locations[1:-1]])])
    return n * index


def _measure(samples: np.ndarray, rate: int, params: dict) -> dict:
    profile = features.frame_profile(samples, rate)
    values = features.signal_features(samples, rate, params, profile=profile)
    values.update(features.pause_features(samples, rate, profile=profile))
    return {k: values[k] for k in (PEAK, DROP, CLICK, PAUSE)}


def _study(x: np.ndarray, rate: int, params: dict, baseline: dict) -> dict:
    check(x.ndim == 1 and bool(np.isfinite(x).all()))
    peak = float(np.max(np.abs(x)))
    check(1e-5 < peak)
    start = _interior(x, rate)
    width = round(.08 * rate)
    stop = start + width
    middle = start + width // 2
    check(0 < start < stop < len(x) and bool(np.any(np.abs(x[start:stop]) >= .0005)))
    # These are floating-point operations only. The linear gain control never saturates a sample.
    normalized = x * (.9995 / peak)
    backed_off = x * (.5 / peak)
    limited = np.clip(normalized, -.65, .65) * .5
    check(.999 <= float(np.max(np.abs(normalized))) < 1 and bool(np.any(limited != .5 * normalized)))

    def peak_summary(v: np.ndarray) -> dict:
        return {"anyNearFull": float(np.max(np.abs(v))) >= .999, "longestPlateau": _plateau(v)}

    variants = {"original": peak_summary(x), "normalized": peak_summary(normalized),
                "reduced": peak_summary(backed_off), "limited": peak_summary(limited)}
    fraction = calibrate._value(baseline, PEAK)
    check(fraction is not None and variants["original"]["anyNearFull"] == (fraction > 0))
    gap = np.concatenate((x[:middle], np.zeros(round(.6 * rate), dtype=x.dtype), x[middle:]))
    interruption = x.copy()
    interruption[start:stop] = 0
    spike = backed_off.copy()
    spike[middle] = -.95 if x[middle] > 0 else .95
    padding = np.pad(x, width)
    a = _measure(interruption, rate, params)
    b = _measure(gap, rate, params)
    c = _measure(spike, rate, params)
    d = _measure(padding, rate, params)
    check(d[DROP]["value"] == baseline[DROP]["value"])
    return {"peak": variants, "at": round(middle / rate, 6),
            "dropLocated": _overlap(a[DROP], start / rate, width / rate),
            "gapLocated": _overlap(b[PAUSE], middle / rate, .6),
            "spikeLocated": c[CLICK]["start"] is not None and abs(c[CLICK]["start"] - middle / rate) <= .005,
            "dropMeasured": a[DROP], "gapMeasured": b[PAUSE], "spikeMeasured": c[CLICK],
            "paddingStable": True}


def _summary(records: list[dict]) -> dict:
    summary = {}
    for lang in fleurs.LANGUAGES.values():
        group = [r for r in records if r["language"] == lang]
        check(len(group) == fleurs.PER_SPLIT)
        counts = Counter({k: sum(r[k] for r in group) for k in
                          ("dropLocated", "gapLocated", "spikeLocated", "paddingStable")})
        rates = {}
        for part in ("original", "normalized", "reduced", "limited"):
            variants = [row["peak"][part] for row in group]
            rates[part] = {"nearFull": sum(v["anyNearFull"] for v in variants),
                           "plateau3": sum(v["longestPlateau"] >= 3 for v in variants)}
        summary[lang] = {"files": len(group), "peaks": rates, **dict(counts)}
    return {"groups": summary, "neverGates": True, "audibility": "NOT_ASSESSED"}


def analyze(layout: store.Layout, source: str, original: str, session: str, *, create: bool) -> dict:
    base = multimodal.session_dir(layout, original)
    folder = multimodal.session_dir(layout, session)
    path, study = folder / "wave-controls.json", base / "study.json"
    inputs = layout.private / multimodal.validate_session_name(source) / "fleurs" / "data"
    check(all(p.resolve() == p.absolute() for p in (path, study, inputs, base / "takes.json"))
          and (not create or not folder.exists()))
    with locked(layout, operation="wave-controls") as head:
        manifest = fleurs._manifest(layout, inputs, base, create=False)
        previous = store.read_json(study)["analysis"]
        run = previous["run"]
        review_coverage._private_run(layout, run)
        check(run.startswith(fleurs.LANE + "-") and Path(run).name == run
              and manifest == store.load_takes(base / "takes.json")
              and identity(fleurs._analyze(layout, manifest, run)) == identity(previous))
        _, _, rows, current, _ = lanes._load_run(layout, run, fleurs.LANE)
        check(current)
        params = detectors.load_config(layout)["params"]
        records = []
        for r in manifest["takes"]:
            if r["split"] == "test":
                audio, rate = features.read_wav(r["audio"])
                check(rate == 16000 and store.audio_sha256(r["audio"]) == r["audioSHA256"])
                metrics = _study(audio, rate, params, rows[r["token"]]["features"])
                records.append({"language": r["language"], "source": r["audioSHA256"], **metrics})
        analysis = {"schema": "vocello.qc.wave-controls/1", "original": store.sha256_file(study),
                    "records": records, "summary": _summary(records)}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": analysis})
        else:
            check(identity(analysis) == identity(store.read_json(path)["analysis"]))
    return analysis["summary"]
