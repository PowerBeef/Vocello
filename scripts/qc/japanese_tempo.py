"""Offline sensitivity check for differing recording levels on the matched Japanese study."""
from __future__ import annotations

from collections import defaultdict
from pathlib import Path
from statistics import fmean, median

from qc import detectors, features, fleurs, japanese_timing, speech_support, store, voice_matrix, word_panel_readings
from qc.speech_cache import Cache, check, identity

TRACKS = ("phones", "phonesB")


def signal(pcm, rate: int, tracks: dict) -> dict | None:
    """Use the existing phone-supported reference level. A missing track leaves the comparison open."""
    support = speech_support.acoustic(pcm, rate, tracks)
    db = support["phoneMedianDBFS"]
    if db is None or db <= -120:
        return None
    start = min(tracks[k]["phones"][0]["start"] for k in TRACKS)
    stop = max(tracks[k]["phones"][-1]["end"] for k in TRACKS)
    active = word_panel_readings.level(pcm, rate, db - speech_support.SCREEN["relativeFloorDB"])["active"]
    if not active:
        return None
    return {"seconds": len(pcm)/rate, "relativeActive": active, "span": stop-start,
            "supportDB": db, "outside": max(0., len(pcm)/rate - (stop-start))}


def paired(readings: list, bank: dict) -> dict:
    """One vote per script. Use the same two controls for every quantity, including elapsed time."""
    check(len(set(k for k, _ in readings)) == len(readings))
    group = []
    for script, value in readings:
        controls = bank[script]
        check(len(controls) == 2)
        if value and all(controls):
            group.append((value, controls))
    report: dict = {"delivered": len(readings), "compared": len(group)}
    if group:
        for key in ("seconds", "span", "relativeActive"):
            ratios = [v[key]/fmean(r[key] for r in controls) for v, controls in group]
            report[key] = {"medianRatio": median(ratios), "minRatio": min(ratios), "maxRatio": max(ratios),
                           "shorterThanBoth": sum(v[key] < min(r[key] for r in controls) for v, controls in group),
                           "longerThanBoth": sum(v[key] > max(r[key] for r in controls) for v, controls in group)}
        for key in ("supportDB", "outside"):
            report[key] = {"recorded": median(fmean(r[key] for r in controls) for _, controls in group),
                           "synthesized": median(v[key] for v, _ in group)}
    return report


def overrun(cache: Cache, take: dict, folder: Path, pcm, rate: int, row: dict, ids: dict) -> dict:
    """Review elapsed-time outliers only. Verified original outcomes still own the QC decisions."""
    check(rate == 24000 and take["mode"] == "custom")
    path = folder / "voices" / (take["takeID"] + ".json")
    check(path.absolute() == path.resolve()
          and store.sha256_file(path) == store.read_json(path.parent / "render.json")["records"][take["takeID"]])
    original = store.read_json(path)
    check(original["evidence"]["finalSHA256"] == take["audioSHA256"]
          and original["result"]["finishReason"] == take["finishReason"])
    qc = original["result"]["audioQC"]
    raw = cache.read(take, row["seconds"])
    follow = word_panel_readings._follow(cache, take, raw, pcm, rate, ids)
    check(follow["levels"] == row["levels"])
    interval = follow["interval"]
    complete = all(speech_support.track(raw.get(k, {}), row["seconds"]) for k in TRACKS)
    budget = japanese_timing._budget(*japanese_timing._partition(pcm, raw)) if complete else None
    copies = follow["twoCopies"] if complete else None
    return {"seconds": row["seconds"], "end": take["finishReason"], "levels": budget,
            "repeat": follow["repeat"], "copies": copies["result"] if copies else "unavailable",
            "interval": {k: interval.get(k) for k in ("score", "interval", "active", "remainderFits")}
            if complete and "score" in interval else None,
            "qc": {k: qc[k] for k in ("verdict", "writtenOutputVerdict")}}


def inspect(layout: store.Layout, root: Path, plan: dict, natural: dict, arms: dict) -> dict:
    cache = Cache(layout, ("asrA", "asrB", *TRACKS))
    ids = detectors.load_config(layout)["models"]
    bank, paths = defaultdict(list), defaultdict(list)
    draws = {r["id"]: r for r in plan["draws"] if r["stage"] != "references"}
    digests, long = [], {}
    for arm, data in {"natural": natural, **arms}.items():
        if arm == "repeat":
            continue
        recorded = arm == "natural"
        lane = fleurs.LANE if recorded else voice_matrix.LANE
        expected = data["rows"].keys()
        seen, details = set(), []
        for item in ([natural] if recorded else data["runs"].values()):
            verified, takes = cache.retained(item["run"], lane)
            digests.append(identity(verified))
            for take in takes:
                key = take["takeID"]
                check(key not in seen and key in expected and take["language"] == "japanese" and take["control"] is True
                      and store.audio_sha256(take["audio"]) == take["audioSHA256"])
                seen.add(key)
                row = data["rows"][key]
                check(store.sha256_text(take["text"]) == row["script"])
                if recorded:
                    check(take["mode"] == "human")
                else:
                    check(draws[key]["text"] == take["text"] and draws[key]["mode"] == take["mode"])
                flagged = not recorded and row["long"] and take["mode"] == "custom"
                matched = recorded or (arm == "base" and key not in plan["knownPCM"])
                if not flagged and not matched:
                    continue
                pcm, rate = features.read_wav(take["audio"])
                check(len(pcm)/rate == row["seconds"])
                if flagged:
                    directory = root / (root.name + "-" + arm)
                    details.append(overrun(cache, take, directory, pcm, rate, row, ids))
                if matched:
                    value = signal(pcm, rate, cache.read(take, row["seconds"], roles=TRACKS))
                    if recorded:
                        bank[row["script"]].append(value)
                    else:
                        paths[draws[key]["cell"]].append((row["script"], value))
        check(seen == expected)
        if not recorded:
            long[arm] = sorted(details, key=lambda item: item["seconds"])
    return {"source": identity([digests, cache.runners, cache.digests, long]),
            "relativeDB": speech_support.SCREEN["relativeFloorDB"], "longBuiltin": long,
            "groups": {k: paired(v, bank) for k, v in paths.items()}, "neverGates": True, "naturalness": "NOT_ASSESSED"}
