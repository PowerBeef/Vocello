"""Native-rate consonants paired with in-memory short waveform interventions."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import brief_controls as study, matched_defects as extra, multimodal, pulse_controls as prior
from qc import pulse_review, review_reserve, store
from qc.impulses import RATE
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

# Each entry gives the width in samples and the noise RMS or gap floor bound.
_BURSTS = {"short9": (9, .18), "short12": (12, .25), "short15": (15, .12),
           "short18": (18, .10), "short21": (21, .07)}
_GAPS = {"zero24": (24, 0.), "zero48": (48, 0.), "zero120": (120, 0.),
         "low36": (36, .0001), "low72": (72, .0001), "floor36": (36, .0004), "floor96": (96, .0004)}
_EDITS = {"burst": _BURSTS, "gap": _GAPS}
_SITES = ("sibilant", "quietStop")


def _sources(layout: store.Layout, cache: Cache, rules: dict, rule: dict) -> list[dict]:
    parent = rules[rule["parent"]]
    previous = multimodal.session_dir(layout, "dec18-pulses-01") / "pulse-closures.json"
    check(previous.resolve() == previous and store.sha256_file(previous) == rule["priorSHA256"]
          and store.read_json(previous)["analysis"]["rule"] == identity(parent)
          and store.sha256_file(Path(extra.__file__)) == rule["detectorSHA256"]
          and store.sha256_file(Path(extra.impulses.__file__)) == rule["predictorSHA256"])
    earlier = prior._sources(layout, cache, rules, parent)
    brief = rules[parent["parent"]]
    first = study.old._sources(layout, cache, rules[brief["parent"]])
    earlier.extend(first + study._fresh(layout, cache, first, brief))
    for session in ("dec18-zh-panel-01", "dec18-zh-slew-01", "trace-dec14-01"):
        earlier.extend(store.read_json(multimodal.session_dir(layout, session) / "speech-plan.json")["takes"])

    result = []
    for session, mode, limit in (("dec16-accents-01", "custom", 4), ("dec16-voices-02", "design", 3)):
        folder = multimodal.session_dir(layout, session) / "voices"
        pool = study._matrix(layout, cache, session)
        for lang in store.LANGUAGES:
            seen = [review_reserve._compact(t["text"], lang) for t in earlier + result if t["language"] == lang]
            start = len(result)
            for t in sorted((t for t in pool if t["mode"] == mode and t["language"] == lang), key=lambda t: t["takeID"]):
                key = review_reserve._compact(t["text"], lang)
                if not key or any(review_reserve._overlap(key, other) for other in seen):
                    continue
                check(Path(t["audio"]).resolve() == folder / (t["takeID"] + ".wav")
                      and t["control"] is True and t["finishReason"] == "eos")
                result.append(t)
                seen.append(key)
                if len(result) == start + limit:
                    break
    hashes = [store.audio_sha256(t["audio"]) for t in result]
    check(len(set(hashes)) == len(result) == 42 and hashes == [t["audioSHA256"] for t in result]
          and identity(hashes) == rule["audioSHA256"] and not set(hashes).intersection(t.get("audioSHA256") for t in earlier))
    return result


def _variant(x: np.ndarray, pos: int, edit: str, seed: int) -> tuple[np.ndarray, int, int]:
    width, level = (_BURSTS if edit in _BURSTS else _GAPS)[edit]
    a = pos - width // 2
    b = a + width
    check(0 <= a < b <= len(x))
    rng = np.random.default_rng([seed, pos, width, int(level * 100000)])
    if edit in _BURSTS:
        z = rng.normal(size=width)
        z *= level / np.sqrt(np.mean(z ** 2))
    else:
        z = rng.uniform(-level, level, width)
    y = x.copy()
    y[a:b] = np.clip(np.rint(z * 32768), -32768, 32767) / 32768
    return y, a, b


def _events(x: np.ndarray, kind: str) -> dict:
    if kind == "burst":
        events = pulse_review.burst_review(x, RATE)
        return {"original": [(a, b) for a, b, _ in events],
                "priority": [(a, b) for a, b, label in events if label == "broadband"],
                "extra": extra.short_noise(x, RATE)}
    return {"original": study.brief.micro_dropouts(x, RATE), "priority": pulse_review.dropouts(x, RATE),
            "extra": extra.quiet_gaps(x, RATE)}


def _trial(x: np.ndarray, pos: int, kind: str, edit: str, seed: int, original: dict) -> dict:
    y, a, b = _variant(x, pos, edit, seed)
    changed = np.flatnonzero(x[a:b] != y[a:b])
    if not changed.size:
        return {"status": "unchanged"}
    if kind == "gap" and np.sum(y[a:b] ** 2) >= np.sum(x[a:b] ** 2):
        return {"status": "noAttenuation"}
    start, end = a + int(changed[0]), a + int(changed[-1]) + 1
    if any(study._near(points, start, end) for points in original.values()):
        return {"status": "overlap"}
    quiet = min(np.mean(x[a - 48:a] ** 2), np.mean(x[b:b + 48] ** 2)) < .0012 ** 2
    hits = {k: study._localized(points, start, end) for k, points in _events(y, kind).items()}
    return {"status": "paired", "quiet": bool(quiet), **hits}


def _row(t: dict, cache: Cache, seed: int) -> dict:
    x, rate = read_wav_mono_float(t["audio"])
    check(rate == RATE)
    outputs = cache.read(t, len(x) / RATE, roles=study.old._ROLES)
    sites = study.old._sites(x, outputs)
    sites.pop("stop", None)
    stop = prior._quiet_stop(x, outputs)
    if stop is not None:
        sites["quietStop"] = stop
    before = {kind: _events(x, kind) for kind in _EDITS}
    trials = [{"site": site, "kind": kind, "edit": edit, **_trial(x, pos, kind, edit, seed, before[kind])}
              for site, pos in sites.items() for kind, edits in _EDITS.items() for edit in edits]
    return {"mode": t["mode"], "language": t["language"], "samples": len(x), "sites": sites,
            "background": before, "trials": trials}


def _counts(trials: list[dict]) -> dict:
    paired = [t for t in trials if t["status"] == "paired"]
    return {"attempts": len(trials), "paired": len(paired),
            **{key: sum(t["status"] == key for t in trials) for key in ("overlap", "unchanged", "noAttenuation")},
            "previous": sum(t["original"] or t["priority"] for t in paired),
            "priority": sum(t["priority"] for t in paired),
            "extra": sum(t["extra"] for t in paired),
            "promoted": sum(t["extra"] and t["original"] and not t["priority"] for t in paired),
            "combined": sum(t["original"] or t["priority"] or t["extra"] for t in paired)}


def _summary(rows: list[dict]) -> dict:
    result = {"takes": len(rows), "samples": sum(r["samples"] for r in rows),
              "sites": {s: sum(s in r["sites"] for r in rows) for s in _SITES}}
    for kind, edits in _EDITS.items():
        trials = [t for r in rows for t in r["trials"] if t["kind"] == kind]
        background = [r["background"][kind] for r in rows]
        result[kind] = {"total": _counts(trials),
                        "background": {k: sum(len(b[k]) for b in background) for k in ("original", "priority", "extra")},
                        "sites": {s: _counts([t for t in trials if t["site"] == s]) for s in _SITES},
                        "quietPairs": _counts([t for t in trials if t.get("quiet")]),
                        "edits": {e: _counts([t for t in trials if t["edit"] == e]) for e in edits}}
    return result


def analyze(layout: store.Layout, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "matched-brief.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="matched-brief" if create else "cache-only") as head:
        rules = store.read_json(screen.CONFIG)["diagnostics"]
        rule = rules["matched-brief"]
        cache = Cache(layout)
        takes = _sources(layout, cache, rules, rule)
        rows = [_row(t, cache, 2000 + i) for i, t in enumerate(takes)]
        check(identity(cache.digests) == rule["phonesSHA256"])
        groups = {m: _summary([r for r in rows if r["mode"] == m]) for m in ("custom", "design")}
        summary = {**groups, "all": _summary(rows), "neverGates": True,
                   "audibility": "NOT_ASSESSED", "naturalDefects": "NOT_ASSESSED"}
        result = {"schema": "vocello.qc.matched-brief/1", "rule": identity(rule), "phones": identity(cache.digests),
                  "rows": rows, "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
