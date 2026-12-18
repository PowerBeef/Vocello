"""Paired validation of advisory pulse priorities and short-gap localization."""
from __future__ import annotations

from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import brief_controls as study, features, multimodal, pulse_review, review_reserve, store
from qc.impulses import RATE
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

_EDITS = {"burst": ("noise12", "noise48", "noise120", "soft18", "soft60", "soft96"),
          "gap": ("gap24", "gap48", "gap120", "floor36", "floor96")}
_SITES = ("sibilant", "quietStop", "voiced", "unvoiced")


def _sources(layout: store.Layout, cache: Cache, rules: dict, rule: dict) -> list[dict]:
    parent = rules[rule["parent"]]
    previous = multimodal.session_dir(layout, "dec18-brief-01") / "brief-defects.json"
    check(previous.resolve() == previous and store.sha256_file(previous) == rule["priorSHA256"]
          and store.read_json(previous)["analysis"]["rule"] == identity(parent)
          and store.sha256_file(Path(study.brief.__file__)) == parent["detectorSHA256"]
          and store.sha256_file(Path(pulse_review.__file__)) == rule["detectorSHA256"])
    earlier = study.old._sources(layout, cache, rules[parent["parent"]])
    earlier.extend(study._fresh(layout, cache, earlier, parent))
    for session in ("dec18-zh-panel-01", "dec18-zh-slew-01", "trace-dec14-01"):
        earlier.extend(store.read_json(multimodal.session_dir(layout, session) / "speech-plan.json")["takes"])
    session = "dec17-pref-01"
    folder = multimodal.session_dir(layout, session) / "voices"
    candidates = study._matrix(layout, cache, session)
    result = []
    for language in store.LANGUAGES:
        seen = [review_reserve._compact(t["text"], language) for t in earlier if t["language"] == language]
        for mode in ("custom", "design"):
            start = len(result)
            pool = sorted((t for t in candidates if t["mode"] == mode and t["language"] == language
                           and t["takeID"].endswith("-1")), key=lambda t: t["takeID"])
            for t in pool:
                key = review_reserve._compact(t["text"], language)
                if not key or any(review_reserve._overlap(key, other) for other in seen):
                    continue
                check(Path(t["audio"]).resolve() == folder / (t["takeID"] + ".wav")
                      and t["control"] is True and t["finishReason"] == "eos")
                result.append(t)
                seen.append(key)
            check(len(result) == start + 2)
    hashes = [store.audio_sha256(t["audio"]) for t in result]
    check(len(set(hashes)) == len(result) == 40 and hashes == [t["audioSHA256"] for t in result]
          and identity(hashes) == rule["audioSHA256"] and not set(hashes).intersection(t.get("audioSHA256") for t in earlier))
    return result


def _quiet_stop(x: np.ndarray, outputs: dict) -> int | None:
    """Quietest complete 5 ms within a stop shared by both validated tracks."""
    tracks = [[p for p in outputs[k]["phones"] if study.old._class(p["phone"]) == "stop"]
              for k in study.old._ROLES]
    best = None
    for left in tracks[0]:
        for right in tracks[1]:
            a = max(240, int(np.ceil(RATE * max(left["start"], right["start"]))))
            b = min(len(x) - 240, int(RATE * min(left["end"], right["end"])))
            if b - a < 120:
                continue
            energy = np.convolve(x[a:b] ** 2, np.ones(120), mode="valid")
            offset = int(np.argmin(energy))
            candidate = float(energy[offset]), a + offset + 60
            if best is None or candidate < best:
                best = candidate
    return None if best is None else best[1]


def _trial(x: np.ndarray, pos: int, kind: str, edit: str, seed: int, background: list) -> dict:
    y, a, b = study._variant(x, pos, edit, seed)
    changed = np.flatnonzero(x[a:b] != y[a:b])
    if not changed.size:
        return {"status": "unchanged"}
    start, end = a + int(changed[0]), a + int(changed[-1]) + 1
    if study._near(background, start, end):
        return {"status": "overlap"}
    if kind == "burst":
        events = pulse_review.burst_review(y, RATE)
        old = [(i, j) for i, j, _ in events]
        revised = [(i, j) for i, j, label in events if label == "broadband"]
    else:
        old = study.brief.micro_dropouts(y, RATE)
        revised = pulse_review.dropouts(y, RATE)
    return {"status": "paired", "previous": study._localized(old, start, end),
            "revised": study._localized(revised, start, end)}


def _row(t: dict, cache: Cache, seed: int) -> dict:
    x, rate = read_wav_mono_float(t["audio"])
    check(rate == RATE)
    outputs = cache.read(t, len(x) / RATE, roles=study.old._ROLES)
    sites = study.old._sites(x, outputs)
    sites.pop("stop", None)
    stop = _quiet_stop(x, outputs)
    if stop is not None:
        sites["quietStop"] = stop
    sites = study._extra_sites(x, sites)
    profile = features.frame_profile(x, RATE)
    voiced, _ = features._speech_frames(profile)
    centers = profile["time"] + profile["window"] / 2
    bursts = [{"a": a, "b": b, "label": label, "voiced": bool(voiced[np.argmin(abs(centers - (a + b) / (2 * RATE)))])}
              for a, b, label in pulse_review.burst_review(x, RATE)]
    old = study.brief.micro_dropouts(x, RATE)
    new = pulse_review.dropouts(x, RATE)
    background = {"burst": [(e["a"], e["b"]) for e in bursts], "gap": old + new}
    trials = [{"site": site, "kind": kind, "edit": edit, **_trial(x, pos, kind, edit, seed, background[kind])}
              for site, pos in sites.items() for kind, edits in _EDITS.items() for edit in edits]
    return {"mode": t["mode"], "language": t["language"], "samples": len(x), "sites": sites,
            "bursts": bursts, "previous": old, "revised": new, "trials": trials}


def _counts(trials: list[dict]) -> dict:
    paired = [t for t in trials if t["status"] == "paired"]
    return {"attempts": len(trials), "paired": len(paired),
            "overlap": sum(t["status"] == "overlap" for t in trials),
            "unchanged": sum(t["status"] == "unchanged" for t in trials),
            "previous": sum(t["previous"] for t in paired), "revised": sum(t["revised"] for t in paired),
            "lost": sum(t["previous"] and not t["revised"] for t in paired),
            "gained": sum(t["revised"] and not t["previous"] for t in paired)}


def _summary(rows: list[dict]) -> dict:
    events = [e for r in rows for e in r["bursts"]]
    result = {"takes": len(rows), "samples": sum(r["samples"] for r in rows),
              "sites": {key: sum(key in r["sites"] for r in rows) for key in _SITES},
              "alerts": {label: sum(e["label"] == label for e in events)
                         for label in ("recurrent", "limitedSpectrum", "broadband", "unresolved")},
              "voiced": sum(e["voiced"] for e in events),
              "voicedBroadband": sum(e["voiced"] and e["label"] == "broadband" for e in events),
              "previousGaps": sum(len(r["previous"]) for r in rows), "revisedGaps": sum(len(r["revised"]) for r in rows)}
    for kind, edits in _EDITS.items():
        trials = [t for r in rows for t in r["trials"] if t["kind"] == kind]
        result[kind] = {"total": _counts(trials),
                        "sites": {s: _counts([t for t in trials if t["site"] == s]) for s in _SITES},
                        "edits": {e: _counts([t for t in trials if t["edit"] == e]) for e in edits}}
    return result


def analyze(layout: store.Layout, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "pulse-closures.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="pulse-closures" if create else "cache-only") as head:
        rules = store.read_json(screen.CONFIG)["diagnostics"]
        rule = rules["pulse-closures"]
        cache = Cache(layout)
        takes = _sources(layout, cache, rules, rule)
        rows = [_row(t, cache, 1000 + i) for i, t in enumerate(takes)]
        check(identity(cache.digests) == rule["phonesSHA256"])
        groups = {m: _summary([r for r in rows if r["mode"] == m]) for m in ("custom", "design")}
        summary = {**groups, "all": _summary(rows), "neverGates": True,
                   "audibility": "NOT_ASSESSED", "naturalDefects": "NOT_ASSESSED"}
        result = {"schema": "vocello.qc.pulse-closures/1", "rule": identity(rule), "phones": identity(cache.digests),
                  "rows": rows, "summary": summary}
        if create:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": result})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(result))
        return summary
