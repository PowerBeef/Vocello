"""Frozen, local validation of combined waveform diagnostics. No model execution."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import brief_defects as brief, detectors, features, impulse_challenge as old, impulse_controls as controls
from qc import impulses, multimodal, review_reserve, store
from qc.impulses import RATE
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

_EXTRA = {"soft18": 18, "soft60": 60, "soft96": 96, "gap24": 24, "floor36": 36, "floor96": 96}
_CHECKS = ("click", "curvature", "prediction", "burst", "dropout")


def _matrix(layout: store.Layout, cache: Cache, session: str) -> list[dict]:
    path = multimodal.session_dir(layout, session) / "voices"
    check(all((path / key).resolve() == path / key for key in ("analysis.json", "render.json", "takes.json")))
    record = store.read_json(path / "analysis.json")["record"]
    receipt, takes = cache.retained(record["run"], "voice-matrix")
    check(receipt["documentsSHA256"] == record["sources"] and takes == store.load_takes(path / "takes.json")["takes"]
          and store.sha256_file(path / "render.json") == record["render"])
    build = store.read_json(path / "render.json")["build"]
    check(build["optimization"] == "-O" and build["dirtyPaths"] == 0)
    return takes


def _fresh(layout: store.Layout, cache: Cache, earlier: list[dict], rule: dict) -> list[dict]:
    """Select only by text and voice rotation. Never replace missing measurements."""
    sessions = ("dec16-register-01", "dec16-voices-02")
    sources = [_matrix(layout, cache, session) for session in sessions]
    used = list(earlier)
    for session in ("dec18-zh-panel-01", "dec18-zh-slew-01", "trace-dec14-01"):
        used.extend(store.read_json(multimodal.session_dir(layout, session) / "speech-plan.json")["takes"])
    result = []
    for i, language in enumerate(store.LANGUAGES):
        seen = [review_reserve._compact(t["text"], language) for t in used if t["language"] == language]
        for j, (mode, suffix) in enumerate((("custom", "-plain"), ("custom", "-second"), ("design", "-0"))):
            source = int(mode == "design")
            pool = sorted((t for t in sources[source] if t["language"] == language and t["mode"] == mode
                           and t["takeID"].endswith(suffix)), key=lambda t: t["takeID"])
            check(bool(pool))
            start = (i + 4 * j) % len(pool)
            for t in pool[start:] + pool[:start]:
                key = review_reserve._compact(t["text"], language)
                if not key or any(review_reserve._overlap(key, other) for other in seen):
                    continue
                folder = multimodal.session_dir(layout, sessions[source]) / "voices"
                check(Path(t["audio"]).resolve() == folder / (t["takeID"] + ".wav")
                      and t["control"] is True and t["finishReason"] == "eos")
                result.append(dict(t, group=mode))
                seen.append(key)
                break
    hashes = [store.audio_sha256(t["audio"]) for t in result]
    check(len(result) == len(set(hashes)) == 30 and hashes == [t["audioSHA256"] for t in result]
          and identity(hashes) == rule["audioSHA256"] and not set(hashes).intersection(t["audioSHA256"] for t in earlier))
    return result


def _extra_sites(x: np.ndarray, sites: dict[str, int]) -> dict[str, int]:
    """Additional acoustic controls, never counted as agreed consonants."""
    out = dict(sites)
    profile = features.frame_profile(x, RATE)
    centers = np.rint((profile["time"] + profile["window"] / 2) * RATE).astype(int)
    speech, _ = features._speech_frames(profile)
    mask = features._loud_unvoiced_samples(x, profile, RATE)
    for name, eligible in (("voiced", speech & ~mask[centers]), ("unvoiced", mask[centers])):
        for pos in out.values():
            eligible &= np.abs(centers - pos) > 2 * RATE // 100
        which = np.flatnonzero(eligible)
        if len(which):
            out[name] = int(centers[which[np.argmax(profile["level"][which])]])
    return out


def _variant(x: np.ndarray, pos: int, kind: str, seed: int) -> tuple[np.ndarray, int, int]:
    if kind in old._WIDTHS:
        return old._edit(x, pos, kind)
    width = _EXTRA[kind]
    a = pos - width // 2
    b = a + width
    check(0 <= a < b <= len(x))
    rng = np.random.default_rng([seed, pos, width])
    y = x.copy()
    if kind.startswith("floor"):
        y[a:b] = rng.uniform(-.0004, .0004, width)
    elif kind.startswith("soft"):
        noise = rng.normal(size=width)
        y[a:b] = noise * (.10 / np.sqrt(np.mean(noise ** 2)))
    else:
        y[a:b] = 0.
    return y, a, b


def _events(x: np.ndarray, params: dict) -> dict[str, list[tuple[int, int]]]:
    result = {k: [(p, p + 1) for p in offsets] for k, offsets in controls._detect(x, params).items()}
    return {**result, "burst": brief.bursts(x, RATE), "dropout": brief.micro_dropouts(x, RATE)}


def _near(events: list[tuple[int, int]], a: int, b: int) -> bool:
    return any(left < b + controls._TOLERANCE and right > a - controls._TOLERANCE for left, right in events)


def _localized(events: list[tuple[int, int]], a: int, b: int) -> bool:
    return any(2 * (min(b, right) - max(a, left)) >= max(b, right) - min(a, left) for left, right in events)


def _trial(x: np.ndarray, pos: int, edit: str, seed: int, before: dict, params: dict) -> dict:
    y, a, b = _variant(x, pos, edit, seed)
    changed = np.flatnonzero(x[a:b] != y[a:b])
    if not changed.size:
        return {"status": "unchanged"}
    start, end = a + int(changed[0]), a + int(changed[-1]) + 1
    if any(_near(points, start, end) for points in before.values()):
        return {"status": "overlap"}
    observed = _events(y, params)
    hits = {key: _near(points, start, end) for key, points in observed.items()}
    if edit.startswith(("noise", "soft")):
        target = "burst"
    elif edit.startswith(("gap", "floor")):
        target = "dropout"
    else:
        target = "prediction"
    localized = hits[target] if target == "prediction" else _localized(observed[target], start, end)
    return {"status": "paired", "hits": hits, "target": target, "localized": localized}


def _row(take: dict, cache: Cache, params: dict, seed: int, prior: dict | None) -> dict:
    x, rate = read_wav_mono_float(take["audio"])
    check(rate == RATE)
    if take["group"] == "decoder":
        raw = np.fromfile(take["raw"], dtype="<f4")
        limited, hz = read_wav_mono_float(take["limited"])
        check(len(raw) == len(x) and hz == RATE and np.array_equal(controls._limit(raw)[0], limited))
        x = raw.astype(float)
    sites = old._sites(x, cache.read(take, len(x) / RATE, roles=old._ROLES))
    background = _events(x, params)
    kinds = list(old._WIDTHS)
    if prior is None:
        sites = _extra_sites(x, sites)
        kinds.extend(_EXTRA)
    else:
        check(prior["sites"] == sites and prior["samples"] == len(x)
              and all(offsets == [a for a, _ in background[name]] for name, offsets in prior["background"].items()))
    trials = []
    for name, pos in sites.items():
        for kind in kinds:
            outcome = _trial(x, pos, kind, seed, background, params)
            if prior is not None and outcome["status"] == "paired":
                original = prior["trials"][len(trials)]
                check(original["edit"] == kind and original["class"] == name
                      and all(outcome["hits"][k] == v for k, v in original["hits"].items()))
            trials.append({"site": name, "edit": kind, **outcome})
    return {"group": take["group"], "language": take["language"], "samples": len(x), "sites": sites,
            "background": background, "trials": trials}


def _counts(trials: list[dict]) -> dict:
    paired = [t for t in trials if t["status"] == "paired"]
    return {"attempts": len(trials), "paired": len(paired),
            "unchanged": sum(t["status"] == "unchanged" for t in trials),
            "overlap": sum(t["status"] == "overlap" for t in trials),
            "previous": sum(any(t["hits"][k] for k in _CHECKS[:3]) for t in paired),
            "combined": sum(any(t["hits"].values()) for t in paired),
            "target": sum(t["hits"][t["target"]] for t in paired),
            "localized": sum(t["localized"] for t in paired)}


def _summary(rows: list[dict]) -> dict:
    trials = [t for row in rows for t in row["trials"]]
    return {"takes": len(rows), "samples": sum(r["samples"] for r in rows),
            "sites": {key: sum(key in r["sites"] for r in rows) for key in (*old._CLASSES, "voiced", "unvoiced")},
            "background": {key: sum(len(r["background"][key]) for r in rows) for key in _CHECKS},
            "edits": {key: _counts([t for t in trials if t["edit"] == key]) for key in sorted({t["edit"] for t in trials})}}


def analyze(layout: store.Layout, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "brief-defects.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="brief-defects" if create else "cache-only") as head:
        rules = store.read_json(screen.CONFIG)["diagnostics"]
        rule = rules["brief-defects"]
        parent = rules[rule["parent"]]
        check(store.sha256_file(Path(brief.__file__)) == rule["detectorSHA256"]
              and store.sha256_file(Path(impulses.__file__)) == parent["detectorSHA256"])
        previous = multimodal.session_dir(layout, "dec18-transients-01") / "transients.json"
        check(previous.resolve() == previous and store.sha256_file(previous) == rule["priorSHA256"])
        record = store.read_json(previous)["analysis"]
        params = detectors.load_config()["params"]
        check(record["rule"] == identity(parent) and record["params"] == identity(params))
        cache = Cache(layout)
        earlier = old._sources(layout, cache, parent)
        extra = _fresh(layout, cache, earlier, rule)
        rows = [_row(t, cache, params, i, r) for i, (t, r) in enumerate(zip(earlier, record["rows"], strict=True))]
        check(identity(cache.digests) == parent["phonesSHA256"])
        rows.extend(_row(t, cache, params, i, None) for i, t in enumerate(extra))
        groups = {g: _summary([r for r in rows if r["group"] == g]) for g in ("marked", "decoder", "repeat", "custom", "design")}
        summary = {**groups, "neverGates": True, "audibility": "NOT_ASSESSED", "naturalDefects": "NOT_ASSESSED"}
        result = {"schema": "vocello.qc.brief-defects/1", "rule": identity(rule), "phones": identity(cache.digests),
                  "rows": rows, "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
