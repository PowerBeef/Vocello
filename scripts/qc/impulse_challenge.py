"""Independent retained consonant and short corruption checks. No scoring changes."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
import qwen3_reference as reference
from qc import detectors, impulse_controls as controls, impulses, multimodal, review_reserve, speech_support, store
from qc.impulses import RATE
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

_ROLES = ("phones", "phonesB")
_CLASSES = ("sibilant", "stop")
_WIDTHS = {"strong": 1, "weak": 1, "bipolar": 2, "noise12": 12, "noise48": 48, "noise120": 120,
           "gap48": 48, "gap120": 120}
_TRACE = {0: None, 2: None, 5: "mac-bridge-dec14-01/candidate/09.wav",
          8: "mac-japanese-dec14-01/candidate/03.wav"}


def _select(takes: list[dict]) -> list[dict]:
    """Rotate the voice by language and text. Do not select on signal or detector values."""
    chosen = []
    for i, language in enumerate(store.LANGUAGES):
        for j, suffix in enumerate(("-neutral", "-second")):
            pool = sorted((t for t in takes if t["mode"] == "custom" and t["language"] == language
                           and t["takeID"].endswith(suffix)), key=lambda t: t["takeID"])
            check(bool(pool))
            chosen.append(pool[(i + 4 * j) % len(pool)])
    return chosen


def _sources(layout: store.Layout, cache: Cache, rule: dict) -> list[dict]:
    base = layout.private / "multimodal"
    voices = base / "dec16-voices-02/voices"
    trace = base / "trace-dec14-01"
    reference_dir = layout.private / "qwen3-reference/dec15-01"
    paths = [reference_dir / "result.json", trace / "speech-plan.json", trace / "native-index.json",
             voices / "analysis.json", voices / "takes.json", base / "dec18-zh-panel-01/speech-plan.json",
             base / "dec18-zh-slew-01/speech-plan.json"]
    check(all(f.resolve() == f for f in paths) and identity([store.sha256_file(f) for f in paths]) == rule["sourcesSHA256"])
    result, plan, index, analysis, manifest, previous, pilot = map(store.read_json, paths)
    check(result["native"] == reference.native_receipt(reference.captured_test(layout, reference_dir), result["commit"]))
    record = analysis["record"]
    receipt, takes = cache.retained(record["run"], "voice-matrix")
    check(receipt["documentsSHA256"] == record["sources"] and takes == manifest["takes"]
          and store.sha256_file(voices / "render.json") == record["render"])
    build = store.read_json(voices / "render.json")["build"]
    check(build["optimization"] == "-O" and build["dirtyPaths"] == 0)
    primary = _select(takes)
    repeat = [t for t in takes if t["mode"] == "custom" and t["language"] == "chinese"
              and t["takeID"].endswith(("-neutral", "-second")) and t not in primary]
    check(len(primary) == 20 and len(repeat) == 16)
    for t in primary + repeat:
        check(Path(t["audio"]).resolve() == voices / (t["takeID"] + ".wav"))
    rows = [dict(t, group="marked") for t in primary]
    for i, bridge in _TRACE.items():
        take = plan["takes"][i]
        codec = result["codec"][i]
        check(codec["traceSHA256"] == index["rows"][i]["traceSHA256"])
        # The bridge and trace WAV headers can differ. Only the original
        # cache key is used and the entire marked PCM must be identical.
        wav = trace / "native" / f"marked-{i}.wav"
        original = base / bridge if bridge else wav
        check(wav.resolve() == wav and original.resolve() == original
              and screen.pcm_digest(wav) == take["expectedPCM"] == screen.pcm_digest(original))
        raw = reference_dir / "native" / f"decoder-{i}-fp16.f32"
        limited = trace / "native" / f"decoder-{i}.wav"
        check(raw.resolve() == raw and limited.resolve() == limited
              and store.sha256_file(raw) == codec["rawSHA256"]["fp16"])
        rows.append(dict(take, group="decoder", audio=str(original), audioSHA256=store.audio_sha256(original),
                         raw=raw, limited=limited))
    rows.extend(dict(t, group="repeat") for t in repeat)
    hashes = [store.audio_sha256(t["audio"]) for t in rows]
    check(len(set(hashes)) == len(rows) and hashes == [t["audioSHA256"] for t in rows]
          and identity(hashes) == rule["audioSHA256"])
    earlier = [review_reserve._compact(t["text"], "chinese") for t in previous["takes"] + pilot["takes"]]
    used: dict[str, list[str]] = {}
    for t in rows:
        language = t["language"]
        key = review_reserve._compact(t["text"], language)
        seen = used.setdefault(language, [])
        if t["group"] == "repeat":
            check(key in seen)
        else:
            check(bool(key) and not any(review_reserve._overlap(key, s) for s in seen))
            if language == "chinese":
                check(not any(review_reserve._overlap(key, s) for s in earlier))
            seen.append(key)
    return rows


def _class(phone: str) -> str | None:
    if any(c in phone for c in "sʃɕʒʂzʑʐɧ"):
        return "sibilant"
    return "stop" if phone and phone[0] in "ptkbdgɡʈɖ" else None


def _sites(x: np.ndarray, outputs: dict) -> dict[str, int]:
    """Strongest step strictly inside a shared broad phone interval, with no fallback."""
    duration = len(x) / RATE
    check(all(speech_support.track(outputs.get(role, {}), duration) for role in _ROLES))
    a, b = (outputs[k]["phones"] for k in _ROLES)
    j = 0
    best: dict[str, tuple[float, int]] = {}
    for left in a:
        kind = _class(left["phone"])
        if kind is None:
            continue
        while j < len(b) and b[j]["end"] <= left["start"]:
            j += 1
        for k in range(j, len(b)):
            right = b[k]
            if right["start"] >= left["end"]:
                break
            if kind != _class(right["phone"]):
                continue
            start = max(240, int(np.ceil(RATE * max(left["start"], right["start"]))))
            end = min(len(x) - 240, int(RATE * min(left["end"], right["end"])))
            if end - start < 120:
                continue
            # Keep the longest edit within the interval, including both endpoints.
            steps = np.abs(np.diff(x[start + 59:end - 59]))
            offset = int(np.argmax(steps))
            strength = float(steps[offset])
            if strength > best.get(kind, (0., 0))[0]:
                best[kind] = strength, start + 60 + offset
    return {kind: pair[1] for kind, pair in best.items()}


def _edit(x: np.ndarray, position: int, kind: str) -> tuple[np.ndarray, int, int]:
    width = _WIDTHS[kind]
    start = position - width // 2
    end = start + width
    check(0 <= start < end <= len(x))
    y = x.copy()
    if kind.startswith("gap"):
        y[start:end] = 0
    elif kind.startswith("noise"):
        # Fixed random signs at the same absolute level for every recording.
        y[start:end] = np.random.default_rng(19790618).choice([-.25, .25], size=width)
    elif kind == "bipolar":
        y[position] = -.25 if x[position] > 0 else .25
        y[start] = -y[position]
    else:
        level = .95 if kind == "strong" else .25
        y[position] = -level if x[position] > 0 else level
    return y, start, end


def _trial(x: np.ndarray, position: int, kind: str, prior: dict, params: dict) -> dict:
    y, start, end = _edit(x, position, kind)
    changed = np.flatnonzero(x[start:end] != y[start:end])
    if not len(changed):
        return {"status": "unchanged"}
    # Count only changes actually present in the waveform. An existing
    # event near any changed sample makes the comparison inconclusive.
    first = start + int(changed[0]) - controls._TOLERANCE
    last = start + int(changed[-1]) + controls._TOLERANCE
    if any(first <= k <= last for points in prior.values() for k in points):
        return {"status": "overlap"}
    observed = controls._detect(y, params)
    return {"status": "paired", "hits": {name: any(first <= k <= last for k in points)
                                         for name, points in observed.items()}}


def _measure(take: dict, cache: Cache, params: dict) -> dict:
    x, rate = read_wav_mono_float(take["audio"])
    check(rate == RATE)
    if take["group"] == "decoder":
        raw = np.fromfile(take["raw"], dtype="<f4")
        limited, hz = read_wav_mono_float(take["limited"])
        check(len(raw) == len(x) and hz == RATE and np.array_equal(controls._limit(raw)[0], limited))
        x = raw.astype(float)
    outputs = cache.read(take, len(x) / RATE, roles=_ROLES)
    sites = _sites(x, outputs)
    prior = controls._detect(x, params)
    trials = [{"class": key, "edit": label, **_trial(x, pos, label, prior, params)}
              for key, pos in sites.items() for label in _WIDTHS]
    return {"group": take["group"], "language": take["language"], "samples": len(x),
            "sites": sites, "background": prior, "trials": trials}


def _summary(rows: list[dict]) -> dict:
    trials = [t for row in rows for t in row["trials"]]
    return {"takes": len(rows), "samples": sum(row["samples"] for row in rows),
            "background": {name: sum(len(r["background"][name]) for r in rows)
                           for name in ("click", "curvature", "prediction")},
            "missingSites": {name: sum(name not in r["sites"] for r in rows) for name in _CLASSES},
            "byClass": {name: controls._counts([t for t in trials if t["class"] == name]) for name in _CLASSES},
            "byEdit": {name: controls._counts([t for t in trials if t["edit"] == name]) for name in _WIDTHS}}


def analyze(layout: store.Layout, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "transients.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="transients" if create else "cache-only") as head:
        rule = store.read_json(screen.CONFIG)["diagnostics"]["independent-transients"]
        check(store.sha256_file(Path(impulses.__file__)) == rule["detectorSHA256"])
        cache = Cache(layout)
        sources = _sources(layout, cache, rule)
        params = detectors.load_config()["params"]
        rows = [_measure(t, cache, params) for t in sources]
        check(identity(cache.digests) == rule["phonesSHA256"])
        cohorts = {group: _summary([r for r in rows if r["group"] == group])
                   for group in ("marked", "decoder", "repeat")}
        summary = {**cohorts, "neverGates": True, "audibility": "NOT_ASSESSED", "naturalDefects": "NOT_ASSESSED"}
        result = {"schema": "vocello.qc.transients/1", "rule": identity(rule), "params": identity(params),
                  "rows": rows, "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
