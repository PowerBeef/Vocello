"""Private, in-memory localization study on a frozen synthetic speech panel."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
import qwen3_reference as reference
from lib.audio_qc import FASTQC
from qc import detectors, features, impulses, multimodal, speech_trace, store, waveform_events
from qc.impulses import RATE
from qc.speech_cache import check, identity, locked

_TEST = "Metal4HostIntegrationTests/testMetal4SpeechTraceWithLocalFixture"
_STAGES = ("decoder", "limited", "marked")
_SITES = ("peak", "unvoiced", "voiced", "silence")
_HEIGHTS = (.95, .25)
_TOLERANCE = RATE // 200


def _source(layout: store.Layout, root: Path, rule: dict) -> Path:
    """Pin the optimized receipt and exact distinct outputs before reading samples."""
    native = root / "native"
    check(root.resolve() == root.absolute() and native.resolve() == native.absolute())
    files = ["source.json", "speech-plan.json", "native/complete.sha256"]
    for i in range(12):
        files.extend([f"native/original-{i}.f32", f"native/decoder-{i}.wav", f"native/marked-{i}.wav",
                      f"native/control-qc-{i}.json", f"native/trace-{i}.json"])
    check(all((root / key).resolve() == root / key for key in files))
    source = store.read_json(root / "source.json")
    receipt = reference.native_receipt(reference.captured_test(layout, root), source["commit"], selection=_TEST)
    hashes = {key: store.sha256_file(root / key) for key in files}
    check(identity({"files": hashes, "receipt": receipt}) == rule["panelSHA256"])
    return native


def _pcm16(x: np.ndarray) -> np.ndarray:
    scaled = (x * np.float32(32767)).astype(float)
    return np.sign(scaled) * np.floor(np.abs(scaled) + .5) / 32768


def _limit(x: np.ndarray) -> tuple[np.ndarray, int]:
    """Replay this panel's below-ceiling float32 steps and ties-away PCM16 conversion."""
    check(x.dtype == np.float32 and bool(np.max(np.abs(x)) < FASTQC["ceiling"]))
    step = np.float32(FASTQC["maxSingleSampleStep"])
    y = x.copy()
    start = 1
    while start < len(x):
        end = min(start + 4096, len(x))
        hits = np.flatnonzero(np.abs(y[start:end] - y[start - 1:end - 1]) > step)
        if not hits.size:
            start = end
            continue
        k = start + int(hits[0])
        y[k] = y[k - 1] + np.copysign(step, y[k] - y[k - 1])
        start = k + 1
    delta = np.abs(y - x)
    peak = int(np.argmax(delta)) if delta.any() else int(np.argmax(np.abs(np.diff(x)))) + 1
    return _pcm16(y), peak


def _sites(marked: np.ndarray, peak: int) -> dict[str, int]:
    profile = features.frame_profile(marked, RATE)
    mask = features._loud_unvoiced_samples(marked, profile, RATE)
    speech, _ = features._speech_frames(profile)
    mid = np.rint((profile["time"] + profile["window"] / 2) * RATE).astype(int)
    voiced = mid[speech & ~mask[mid]]
    check(len(voiced) > 0 and 240 < peak < len(marked) - 240)
    voice = int(voiced[len(voiced) // 2])
    away = (np.abs(mid - peak) > 2 * _TOLERANCE) & (np.abs(mid - voice) > 2 * _TOLERANCE)
    other = mid[away & mask[mid]]
    check(len(other) > 0 and abs(voice - peak) > 2 * _TOLERANCE)
    return {"peak": peak, "unvoiced": int(other[len(other) // 2]), "voiced": voice,
            "silence": len(marked) + RATE // 2}


def _detect(x: np.ndarray, params: dict) -> dict[str, list[int]]:
    y = x.astype(float, copy=False)
    strongest = features.click_features(y, RATE, params)["start"]
    return {"click": [] if strongest is None else [round(strongest * RATE)],
            "curvature": waveform_events._impulses(y, RATE), "prediction": impulses.locate(y, RATE)}


def _inject(x: np.ndarray, position: int, level: float) -> np.ndarray:
    changed = x.copy()
    changed[position] = -level if x[position] > 0 else level
    return changed


def _trial(before: np.ndarray, after: np.ndarray, prior: dict, position: int, params: dict) -> dict:
    def near(events: list[int]) -> bool:
        return any(abs(k - position) <= _TOLERANCE for k in events)

    if np.array_equal(before, after):
        return {"status": "unchanged"}
    observed = _detect(after, params)
    return {"status": "overlap" if any(near(points) for points in prior.values()) else "paired",
            "hits": {name: near(points) for name, points in observed.items()}}


def _measure(native: Path, i: int, params: dict) -> dict:
    x = np.fromfile(native / f"original-{i}.f32", dtype="<f4")
    limited, peak = _limit(x)
    original = speech_trace._stage(native, f"decoder-{i}.wav", len(x))[1]
    marked = speech_trace._stage(native, f"marked-{i}.wav", len(x))[1]
    check(np.array_equal(limited, original) and bool(np.max(np.abs(marked)) > 0))
    sites = _sites(marked, peak)
    signals = {"decoder": x, "limited": limited, "marked": marked * .5 / np.max(np.abs(marked))}
    clean = {key: _detect(y, params) for key, y in signals.items()}
    clean["originalMarked"] = _detect(marked, params)
    results = []
    for site, pos in sites.items():
        base = signals
        prior = clean
        if site == "silence":
            base = {key: np.pad(y, (0, RATE)) for key, y in signals.items()}
            prior = {key: _detect(y, params) for key, y in base.items()}
        for height in _HEIGHTS:
            raw = _inject(base["decoder"], pos, height)
            changes = {"decoder": raw, "limited": _limit(raw)[0],
                       "marked": _inject(base["marked"], pos, height)}
            for stage, y in changes.items():
                result = _trial(base[stage], y, prior[stage], pos, params)
                results.append({"stage": stage, "site": site, "level": height, **result})
    return {"sites": sites, "background": clean, "trials": results}


def _counts(trials: list[dict]) -> dict:
    hits = [t["hits"] for t in trials if t["status"] == "paired"]
    return {"attempts": len(trials), "paired": len(hits),
            "overlap": sum(t["status"] == "overlap" for t in trials),
            "unchanged": sum(t["status"] == "unchanged" for t in trials),
            "click": sum(h["click"] for h in hits), "curvature": sum(h["curvature"] for h in hits),
            "prediction": sum(h["prediction"] for h in hits),
            "added": sum(h["prediction"] and not (h["click"] or h["curvature"]) for h in hits),
            "legacyOnly": sum(not h["prediction"] and (h["click"] or h["curvature"]) for h in hits),
            "missedByAll": sum(not any(h.values()) for h in hits)}


def _summary(rows: list[dict]) -> dict:
    def background(stage: str) -> dict:
        return {detector: sum(len(row["background"][stage][detector]) for row in rows)
                for detector in ("click", "curvature", "prediction")}

    trials = [t for row in rows for t in row["trials"]]
    result = {"takes": len(rows), "background": {s: background(s) for s in (*_STAGES, "originalMarked")}}
    for stage in _STAGES:
        group = [t for t in trials if t["stage"] == stage]
        result[stage] = {"overall": _counts(group),
                         **{name: _counts([t for t in group if t["site"] == name]) for name in _SITES}}
    return result


def _exchange(rounded: np.ndarray, limited: np.ndarray, position: int) -> dict:
    """Test both directions at one site without touching the saved arrays."""
    changes = np.flatnonzero(rounded != limited)
    local = changes[np.abs(changes - position) <= _TOLERANCE]

    def present(base: np.ndarray, donor: np.ndarray) -> bool:
        variant = base.copy()
        variant[local] = donor[local]
        return any(abs(k - position) <= _TOLERANCE for k in impulses.locate(variant, RATE))

    return {"positions": int(len(local)), "roundedOnly": present(rounded, rounded),
            "inserted": present(rounded, limited), "restored": present(limited, rounded)}


def _attribute(native: Path, rows: list[dict]) -> list[dict]:
    """Post hoc evidence for untouched pre-mark alerts. Never affects the paired counts."""
    found = []
    for i, row in enumerate(rows):
        background = row["background"]
        positions = background["limited"]["prediction"]
        if not positions:
            continue
        raw = np.fromfile(native / f"original-{i}.f32", dtype="<f4")
        rounded = _pcm16(raw)
        limited = speech_trace._stage(native, f"decoder-{i}.wav", len(raw))[1]
        marked = speech_trace._stage(native, f"marked-{i}.wav", len(raw))[1]
        mask = features._loud_unvoiced_samples(marked, features.frame_profile(marked, RATE), RATE)
        for k in positions:
            nearby = {s: any(abs(j - k) <= _TOLERANCE for j in background[s]["prediction"])
                      for s in ("decoder", "originalMarked")}
            found.append({"loudUnvoiced": bool(mask[k]), "nearby": nearby, **_exchange(rounded, limited, k)})
    return found


def analyze(layout: store.Layout, trace: str, session: str, *, create: bool, attribute: bool = False) -> dict:
    check(not (create and attribute))
    folder = multimodal.session_dir(layout, session)
    path = folder / "impulses.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="impulses" if create else "cache-only") as head:
        rule = store.read_json(screen.CONFIG)["diagnostics"]["chinese-impulses"]
        native = _source(layout, multimodal.session_dir(layout, trace), rule)
        params = detectors.load_config()["params"]
        rows = [_measure(native, i, params) for i in range(12)]
        summary = {"development": _summary(rows[:4]), "heldOut": _summary(rows[4:]),
                   "neverGates": True, "audibility": "NOT_ASSESSED", "naturalDefects": "NOT_ASSESSED"}
        result = {"schema": "vocello.qc.impulses/1", "rule": identity(rule), "params": identity(params),
                  "detector": store.sha256_file(Path(impulses.__file__)), "rows": rows, "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
            if attribute:
                return {**summary, "limitedAlertReview": _attribute(native, rows)}
        return summary
