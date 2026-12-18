"""Reject-only phase dispersion experiment on retained, unmarked decoder signals."""
from __future__ import annotations

import numpy as np

import quality_screen as screen
from lib import audio_qc
from qc import detectors, features, impulse_controls as impulse, mandarin_controls as parent, multimodal, store
from qc.speech_cache import check, identity, locked

RATE = 24_000


def _phase(x: np.ndarray) -> np.ndarray:
    """H(z) = (a + z^-1)/(1 + az^-1). Discard the tail instead of wrapping it into speech."""
    check(x.ndim == 1 and x.size > 0 and x.dtype == np.float32 and bool(np.all(np.isfinite(x))))
    a = .5
    kernel = np.r_[a, (1 - a*a) * (-a)**np.arange(63)]
    return np.convolve(x, kernel)[:len(x)].astype(np.float32)


def _levels(x: np.ndarray, points: list[int]) -> np.ndarray:
    """20 ms Hann windows centered on the original clusters, in dB above 4 kHz."""
    if not points:
        return np.empty(0)
    check(min(points) >= 240 and max(points) + 240 <= len(x))
    windows = np.lib.stride_tricks.sliding_window_view(x, 480)[np.array(points) - 240]
    power = abs(np.fft.rfft(windows * np.hanning(480)))**2
    return 10 * np.log10(np.maximum(power[:, 81:].sum(axis=1), 1e-20))


def _spikes(x: np.ndarray, pcm: np.ndarray, points: list[int], params: dict, *, phase: bool) -> list[str]:
    prior = impulse._detect(pcm, params)
    results = []
    for site in points:
        edited = impulse._inject(x, site, .95)
        if phase:
            edited = _phase(edited)
        if np.max(np.abs(edited)) >= audio_qc.FASTQC["ceiling"]:
            results.append("ceiling")
            continue
        trial = impulse._trial(pcm, impulse._limit(edited)[0], prior, site, params)
        results.append(("hit" if any(trial["hits"].values()) else "miss")
                       if trial["status"] == "paired" else trial["status"])
    return results


def _new_alerts(old: np.ndarray, new: np.ndarray, params: dict) -> int:
    def events(x):
        return {k: v for family in parent._EDITS for k, v in parent._events(x, family, params).items()}
    a, b = events(old), events(new)
    # One original event may account for at most one response of the same kind.
    unmatched = 0
    for key, spans in b.items():
        previous = sorted((i+j)//2 for i, j in a[key])
        for center in sorted((i+j)//2 for i, j in spans):
            while previous and previous[0] < center - parent._RADIUS:
                previous.pop(0)
            if previous and previous[0] <= center + parent._RADIUS:
                previous.pop(0)
            else:
                unmatched += 1
    return unmatched


def _row(label: str, warning: bool, signals: dict, groups: list[list[int]], phones: dict, params: dict) -> dict:
    x = signals["decoder"]
    y = _phase(x)
    check(np.array_equal(y, _phase(x)))
    old = signals["limited"]
    if np.max(np.abs(y)) >= audio_qc.FASTQC["ceiling"]:
        return {"label": label, "warning": warning, "reject": ["ceiling"]}
    new = impulse._limit(y)[0]
    centers = [(g[0]+g[-1])//2 for g in groups]
    controls = []
    if warning:
        audio = signals["marked"]
        mask = features._loud_unvoiced_samples(audio, features.frame_profile(audio, RATE), RATE)
        pairs = parent._match(x, groups, mask, parent._near_sibilants(phones, len(audio)))
        controls = [p["control"] for p in pairs if p["control"] is not None]
    sites = centers + controls
    change = _levels(new, sites) - _levels(old, sites)
    before, after = (audio_qc.fast_qc(z, signal=False) for z in (x, y))
    check(("clicks" in before["flags"]) == warning and before["clickEvents"] == sum(map(len, groups)))
    a, b = features.integrated_loudness(old, RATE), features.integrated_loudness(new, RATE)
    if a is None or b is None:
        return {"label": label, "warning": warning, "reject": ["missingLoudness"]}
    tests = []
    if warning:
        original = _spikes(x, old, sites, params, phase=False)
        filtered = _spikes(x, new, sites, params, phase=True)
        tests = list(zip(original, filtered, strict=True))
    new_alerts = _new_alerts(old, new, params)
    regressions = {"newAlerts": new_alerts > 0,
                   "clicks": "clicks" in after["flags"],
                   "moreLimited": after["clickEvents"] > before["clickEvents"],
                   "moreQuiet": after["lowEnergyClickEventCount"] > before["lowEnergyClickEventCount"],
                   "band": bool(np.any(np.abs(change) > 1)), "loudness": abs(b-a) >= .2,
                   "lostHit": any(left == "hit" and right != "hit" for left, right in tests),
                   "incomplete": any({left, right} - {"hit", "miss"} for left, right in tests)}
    return {"label": label, "warning": warning, "limited": [before["clickEvents"], after["clickEvents"]],
            "newAlerts": new_alerts, "centers": len(centers), "controls": len(controls), "spikes": tests,
            "bandDeltaDB": change.tolist(), "deltaLU": b-a,
            "reject": [key for key, failed in regressions.items() if failed]}


def analyze(layout: store.Layout, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "phase.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="mandarin-phase" if create else "cache-only") as head:
        rules = store.read_json(screen.CONFIG)["diagnostics"]
        rule = rules["mandarin-phase"]
        for key, rel in (("pilot", "zh-slew-dec18-01/baseline.json"), ("panel", "zh-panel-dec18-01/floor.json")):
            receipt = layout.private / rel
            check(receipt.resolve() == receipt and store.sha256_file(receipt) == rule[key + "FloorSHA256"])
        sources = parent._sources(layout, rules, rules["mandarin-warnings"])
        params = detectors.load_config()["params"]
        rows = [_row(*s, params) for s in sources]
        check(len(rows) == 14 and sum(r["warning"] for r in rows) == 2)
        summary = {"recordings": len(rows), "rejected": sum(bool(r["reject"]) for r in rows),
                   "neverGates": True, "speechAccuracy": "NOT_ASSESSED", "audioQuality": "NOT_ASSESSED"}
        result = {"summary": summary, "rule": identity(rule), "params": identity(params), "rows": rows}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
