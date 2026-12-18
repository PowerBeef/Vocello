"""Offline localization of the two retained Mandarin click warnings."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
from lib import audio_qc
from qc import brief_controls as brief, detectors, features, impulse_controls as impulse, matched_controls as matched
from qc import multimodal, speech_support, speech_trace, store
from qc.impulses import RATE
from qc.speech_cache import Cache, check, identity, locked

_ROLES = ("phones", "phonesB")
_HALF = RATE // 100  # 20 ms analysis windows
_RADIUS = RATE // 200
_STAGES = ("decoder", "rounded", "limited", "marked")
_EDITS = {"impulse": "spike", "burst": "short15", "gap": "zero48"}


def _sources(layout: store.Layout, rules: dict, rule: dict) -> list[tuple[str, bool, dict, list[list[int]], dict]]:
    """Accept only the original unfiltered pilot and panel, including other seeds."""
    modules = (impulse, impulse.impulses, brief.brief, matched.pulse_review, matched.extra, matched)
    check(identity([store.sha256_file(Path(m.__file__ or "")) for m in modules]) == rule["detectorsSHA256"])
    base = layout.private
    original = base / "mac-qualification-39719393-01/custom-zh-pinned.wav"
    files = [original, original.with_suffix(".json")]
    batch = []
    cache = Cache(layout)
    for label, count in (("slew", 2), ("panel", 12)):
        session = f"dec18-zh-{label}-01"
        root = multimodal.session_dir(layout, session)
        panel = label == "panel"
        native = impulse._source(layout, root, rules["chinese-impulses"]) if panel else root / "native"
        control = base / f"zh-{label}-dec18-01/control"
        info = store.read_json(control / "score.json")
        source, takes = cache.retained(info["run"], "quality-screen")
        check(identity(source) == rule[label + "SHA256"] and len(takes) == count)
        files.extend([control / "score.json", control / "takes.json"])
        for i, take in enumerate(takes):
            raw = (native / f"original-{i}.f32" if panel else
                   base / "qwen3-reference" / session / "native" / f"decoder-{i}-fp16.f32")
            report = native / f"control-qc-{i}.json" if panel else control / f"{i}.json"
            wav = control / f"{i}.wav"
            files.extend([raw, native / f"decoder-{i}.wav", native / f"marked-{i}.wav", report, wav])
            check(Path(take["audio"]).resolve() == wav and take["language"] == "chinese"
                  and take["mode"] == "custom" and take["finishReason"] == "eos")
            batch.append((label, take, wav, raw, native, report, i))
    check(all(f.resolve() == f for f in files)
          and identity([store.sha256_file(f) for f in files]) == rule["filesSHA256"])
    result = []
    for label, take, wav, raw, native, report, i in batch:
        x = np.fromfile(raw, dtype="<f4")
        limited = speech_trace._stage(native, f"decoder-{i}.wav", len(x))[1]
        meta, marked = speech_trace._stage(native, f"marked-{i}.wav", len(x))
        check(np.array_equal(limited, impulse._limit(x)[0]) and meta["pcmSHA256"] == screen.pcm_digest(wav)
              and store.audio_sha256(wav) == take["audioSHA256"])
        qc = store.read_json(report)
        if label == "slew":
            qc = qc["result"]["audioQC"]
            if i == 0:
                baseline = store.read_json(original.with_suffix(".json"))["result"]
                check(screen.pcm_digest(original) == meta["pcmSHA256"] and qc == baseline["audioQC"]
                      and baseline["completionReceipt"]["outputWAVDigest"] == store.sha256_file(original))
        phones = cache.read(take, len(x) / RATE, roles=_ROLES)
        check(all(speech_support.track(phones.get(k, {}), len(x) / RATE) for k in _ROLES))
        mirror = audio_qc.fast_qc(x, text=take["text"], slew_positions=True, signal=False)
        check(all(qc[k] == mirror[k] for k in ("clickEvents", "clickEventCount", "lowEnergyClickEventCount",
                                               "instabilityVerdict")))
        warning = "clicks" in qc["flags"]
        check(warning == ("clicks" in mirror["flags"]))
        points = np.array(mirror["slewLimitedSampleIndices"], dtype=int)
        cuts = np.flatnonzero(np.diff(points) > audio_qc.FASTQC["clickEventGapSamples"]) + 1
        groups = [g.tolist() for g in np.split(points, cuts) if len(g)]
        check(len(groups) == qc["clickEventCount"] and len(points) == qc["clickEvents"])
        signals = dict(decoder=x, rounded=impulse._pcm16(x), limited=limited, marked=marked)
        result.append((label, warning, signals, groups, phones))
    check(identity(cache.digests) == rule["phonesSHA256"])
    return result


def _near_sibilants(phones: dict, size: int) -> np.ndarray:
    both = np.ones(size, dtype=bool)
    for k in _ROLES:
        mask = np.zeros(size, dtype=bool)
        for p in phones[k]["phones"]:
            if brief.old._class(p["phone"]) == "sibilant":
                a = max(0, int(np.ceil((p["start"] - .04) * RATE)))
                mask[a:int((p["end"] + .04) * RATE) + 1] = True
        both &= mask
    return both


def _match(x: np.ndarray, groups: list[list[int]], mask: np.ndarray, both: np.ndarray) -> list[dict]:
    """Select a unique untreated neighbor without using any detector results."""
    centers = [(g[0] + g[-1]) // 2 for g in groups]
    free = mask.copy()
    free[:_HALF] = free[-_HALF:] = False
    for group in groups:
        # Keep the entire control window away from all corrections.
        free[max(0, group[0] - _HALF - _RADIUS):group[-1] + _HALF + _RADIUS + 1] = False
    grid = np.flatnonzero(free[::24]) * 24
    pos = np.array(centers + grid.tolist(), dtype=int)
    check(bool(np.all((pos >= _HALF) & (pos + _HALF <= len(x)))))
    frames = np.lib.stride_tricks.sliding_window_view(x, 2 * _HALF)[pos - _HALF]
    db = 10 * np.log10(np.mean(frames.astype(float) ** 2, axis=1) + 1.e-16)
    power = np.abs(np.fft.rfft(frames * np.hanning(2 * _HALF), axis=1)) ** 2
    high = power[:, np.fft.rfftfreq(2 * _HALF, 1 / RATE) > 4000].sum(axis=1) / (power.sum(axis=1) + 1.e-16)
    choices = []
    for i, center in enumerate(centers):
        options = []
        if mask[center]:
            for j in np.flatnonzero((np.abs(grid - center) <= RATE) & (both[grid] == both[center])):
                other = int(grid[j])
                k = len(centers) + int(j)
                level, band = abs(float(db[i] - db[k])), abs(float(high[i] - high[k]))
                if level <= 3 and band <= .1:
                    cost = level / 3 + band / .1 + abs(center - other) / RATE
                    options.append((cost, other, level, band))
        choices.append(sorted(options))
    rows = [{"center": c, "dual": bool(both[c]), "unvoiced": bool(mask[c]), "control": None} for c in centers]
    used = []
    for i in sorted(range(len(rows)), key=lambda j: len(choices[j])):
        for _, other, level, band in choices[i]:
            if all(abs(other - u) >= 2 * _HALF for u in used):
                rows[i].update(control=other, levelDB=level, highFraction=band)
                used.append(other)
                break
    return rows


def _events(x: np.ndarray, kind: str, params: dict) -> dict:
    if kind == "impulse":
        return {k: [(p, p + 1) for p in offsets] for k, offsets in impulse._detect(x, params).items()}
    return {kind + "-" + k: intervals for k, intervals in matched._events(x, kind).items()}


def _near(events: dict, points: list[int]) -> list[str]:
    return [key for key, intervals in events.items()
            if any(a - _RADIUS <= pos < b + _RADIUS for a, b in intervals for pos in points)]


def _trial(signals: dict, alerts: dict, pos: int, kind: str, seed: int, params: dict) -> dict:
    x = signals["decoder"]
    if kind == "impulse":
        y, a, b = impulse._inject(x, pos, .95), pos, pos + 1
    else:
        # The generator seeds on position too. Use a fixed template position
        # so the warning and its neighbor receive identical noise samples.
        template, first, last = matched._variant(np.zeros(96), 48, _EDITS[kind], seed)
        a, b = pos + first - 48, pos + last - 48
        y = x.copy()
        y[a:b] = template[first:last]
    out = {}
    for stage, after in (("decoder", y), ("limited", impulse._limit(y)[0])):
        changed = np.flatnonzero(signals[stage] != after)
        if not changed.size:
            out[stage] = "unchanged"
            continue
        # The limiter can change a few following samples. Use the actual span.
        start, end = int(changed[0]), int(changed[-1]) + 1
        check(a <= start < b and end <= len(x))
        if any(brief._near(intervals, start, end) for intervals in alerts[stage][kind].values()):
            out[stage] = "overlap"
            continue
        localized = brief._near if kind == "impulse" else brief._localized
        hit = any(localized(events, start, end) for events in _events(after, kind, params).values())
        out[stage] = "hit" if hit else "miss"
    return out


def _row(label: str, warning: bool, signals: dict, groups: list[list[int]], phones: dict,
         seed: int, params: dict) -> dict:
    audio = signals["marked"]
    mask = features._loud_unvoiced_samples(audio, features.frame_profile(audio, RATE), RATE)
    dual = _near_sibilants(phones, len(audio))
    pairs = _match(signals["decoder"], groups, mask, dual) if warning else []
    alerts = {stage: {k: _events(x, k, params) for k in _EDITS} for stage, x in signals.items()}
    events = {s: {k: v for family in kinds.values() for k, v in family.items()} for s, kinds in alerts.items()}
    clusters = [{s: _near(e, group) for s, e in events.items()} for group in groups]
    for i, pair in enumerate(pairs):
        for key in ("center", "control"):
            pos = pair[key]
            if pos is None:
                continue
            pair[key + "Hits"] = {s: _near(e, [pos]) for s, e in events.items()}
            pair[key + "Tests"] = {k: _trial(signals, alerts, pos, k, seed + i, params) for k in _EDITS}
    return {"label": label, "warning": warning, "samples": len(audio), "limited": sum(map(len, groups)),
            "clusters": clusters, "pairs": pairs, "events": events}


def _summary(rows: list[dict]) -> dict:
    pairs = [p for r in rows for p in r["pairs"]]
    controls = [p for p in pairs if p["control"] is not None]
    clusters = [g for r in rows for g in r["clusters"]]
    out = {"takes": len(rows), "samples": sum(r["samples"] for r in rows),
           "limited": sum(r["limited"] for r in rows), "clusters": len(clusters),
           "unvoiced": sum(p["unvoiced"] for p in pairs), "dual": sum(p["dual"] for p in pairs),
           "matched": len(controls), "matchedDual": sum(p["dual"] for p in controls),
           "nearCluster": {s: sum(bool(g[s]) for g in clusters) for s in _STAGES},
           "background": {s: {k: sum(len(r["events"][s][k]) for r in rows)
                              for k in rows[0]["events"][s]} for s in _STAGES}}
    for key, subset in (("center", pairs), ("control", controls)):
        out[key + "Hits"] = {s: sum(bool(p[key + "Hits"][s]) for p in subset) for s in _STAGES}
        out[key + "Tests"] = {
            k: {s: {status: sum(p[key + "Tests"][k][s] == status for p in subset)
                    for status in ("hit", "miss", "overlap", "unchanged")} for s in ("decoder", "limited")}
            for k in _EDITS}
    return out


def analyze(layout: store.Layout, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "mandarin-warnings.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="mandarin-warnings" if create else "cache-only") as head:
        rules = store.read_json(screen.CONFIG)["diagnostics"]
        rule = rules["mandarin-warnings"]
        params = detectors.load_config()["params"]
        sources = _sources(layout, rules, rule)
        rows = [_row(label, warning, signals, groups, phones, 3000 + i * 100, params)
                for i, (label, warning, signals, groups, phones) in enumerate(sources)]
        summaries = {}
        for label in ("slew", "panel"):
            selected = [r for r in rows if r["label"] == label and r["warning"]]
            check(len(selected) == 1)
            summaries[label] = _summary(selected)
        summaries["other"] = _summary([r for r in rows if not r["warning"]])
        summary = {**summaries, "neverGates": True, "audibility": "NOT_ASSESSED", "naturalDefects": "NOT_ASSESSED"}
        result = {"schema": "vocello.qc.mandarin-warnings/1", "rule": identity(rule), "params": identity(params),
                  "rows": rows, "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
