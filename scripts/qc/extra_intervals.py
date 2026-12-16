"""Can a single interval account for excess phone edits without assuming a full repeat?

Remove one contiguous stretch of recognized phones at no edit cost. Find every minimizing
cut, even at either end. The signal is the smaller relative improvement across two models.
A time interval must be supported by both models under every minimizing cut. An improvement
does not identify what was said or authorize removing any audio.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path

import numpy as np

from qc import features, korean_content, models, multimodal, phones, recurrence, repeat_controls as rc
from qc import repeated_reading as rr, sound_choices as sounds, speech_controls, store, text_coverage as tc
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.extra-intervals/1"


def cuts(expected: list[str], heard: list[str]) -> dict | None:
    """Minimize prefix(i, left) + suffix(i, right) for every i and left <= right."""
    n, m = len(expected), len(heard)
    if (n < rr.MIN_UNITS or not m or max(n, m) > tc.MAX_UNITS or
            2 * (n + 1) * (m + 1) > tc.MAX_CELLS):
        return None
    ids = {v: i for i, v in enumerate(sorted(set(expected + heard)))}
    a, b = [np.asarray([ids[t] for t in seq], dtype=np.int32) for seq in (expected, heard)]
    left = sounds._prefix(a, b)
    right = sounds._prefix(a[::-1], b[::-1])[::-1, ::-1]
    full = int(left[-1, -1])
    check(full == right[0, 0])
    # For each right boundary, keep the best compatible earlier or equal left.
    by_end = np.minimum.accumulate(left, axis=1) + right
    best = int(by_end.min())
    stops = np.flatnonzero(np.any(by_end == best, axis=0))
    by_start = left + np.minimum.accumulate(right[:, ::-1], axis=1)[:, ::-1]
    starts = np.flatnonzero(np.any(by_start == best, axis=0))
    positions = np.flatnonzero(np.any(by_start == best, axis=1))
    check(best <= full and int(by_start.min()) == best)
    return {"script": n, "heard": m, "one": full, "best": best, "gain": full - best,
            "start": [int(starts[0]), int(starts[-1])], "end": [int(stops[0]), int(stops[-1])],
            "position": [int(positions[0]), int(positions[-1])]}


def _track(expected: list[str], packet: dict, seconds: float, language: str) -> dict | None:
    if packet.get("truncated"):
        return None
    track = phones.recognized_phones(packet.get("phones") or [], language=language)
    centers = []
    for t in track:
        a, b = t["start"], t["end"]
        if not (tc.valid_time(a) and tc.valid_time(b) and a < b <= seconds + .025 and
                (not centers or a >= centers[-1])):
            return None
        centers.append((a + b) / 2)
    result = cuts(expected, [t["phone"] for t in track])
    if result is not None:
        # The union of optimal intervals could span the entire recording even
        # when the added passage is short. Keep only the guaranteed interior.
        i, j = result["start"][1], result["end"][0]
        result["interior"] = [centers[i], centers[j - 1]] if j - i >= 2 else None
    return result


def _overlap(tracks: list[dict]) -> list[float] | None:
    bounds = [t["interior"] for t in tracks if t["interior"]]
    if len(bounds) != 2:
        return None
    a = max(x[0] for x in bounds)
    b = min(x[1] for x in bounds)
    return [round(a, 6), round(b, 6)] if a < b else None


def _measure(cache: Cache, sample: dict, expected: list[str]) -> dict:
    audio, rate = features.read_wav(sample["audio"])
    seconds = len(audio) / rate
    check(store.audio_sha256(sample["audio"]) == sample["audioSHA256"])
    output = cache.read(sample, seconds, roles=sounds.ROLES)
    scores = {k: _track(expected, output.get(k, {}), seconds, sample["language"]) for k in sounds.ROLES}
    complete = [t for t in scores.values() if t is not None]
    item = {"audio": sample["audioSHA256"], "language": sample["language"], "script": identity(expected),
            "seconds": round(seconds, 6), "tracks": scores}
    if len(complete) != 2:
        return dict(item, excluded="unavailable")
    interior = _overlap(complete)
    active = None
    if interior:
        # Level is descriptive only. All complete 20 ms bins within the common interval.
        width = rate // 50
        frame = audio[round(interior[0] * rate):round(interior[1] * rate)]
        power = np.mean(np.square(frame[:len(frame) // width * width].reshape(-1, width), dtype=float), axis=1)
        active = round(float(np.count_nonzero(power >= 1.e-5) / 50), 2)
    return dict(item, score=round(min(t["gain"] for t in complete) / len(expected), 8),
                remainderFits=all(2 * t["best"] <= len(expected) for t in complete),
                interval=interior, active=active)


def _iou(estimated: list | None, actual: list) -> float:
    if not estimated:
        return 0.
    intersection = max(0., min(estimated[1], actual[1]) - max(estimated[0], actual[0]))
    return intersection / (max(estimated[1], actual[1]) - min(estimated[0], actual[0]))


def _count(rows: list[dict], cut: float) -> dict:
    usable = [r for r in rows if "score" in r]
    marked = [r for r in usable if r["score"] > cut]
    timed = [r for r in marked if r["interval"]]
    return {"attempts": len(rows), "usable": len(usable), "marked": len(marked),
            "remainderFits": sum(r["remainderFits"] for r in marked),
            "localized": len(timed), "known": sum("actual" in r for r in usable),
            "overlap": sum(_iou(r["interval"], r["actual"]) >= .5 for r in timed if "actual" in r),
            "omitted": dict(Counter(r["excluded"] for r in rows if "excluded" in r))}


def _matrix(cache: Cache, ids: dict, archive: dict) -> dict:
    rows = {}
    for stage in archive.values():
        for draw in stage["draws"]:
            key = draw["id"]
            sample = stage["takes"].get(key)
            check(key not in rows)
            rows[key] = (_measure(cache, sample, rr._target(cache.layout, ids, sample)) if sample
                         else {"excluded": stage["outcomes"][key]["outcome"]})
    return rows


def _inside(stage: dict, selected: list, folder: Path, *, create: bool) -> list[dict]:
    """Insert the middle half of a fresh same-script or other-script reading. Keep every exclusion."""
    rows = []
    for j, request in enumerate(selected):
        primary = request["neutral"]
        for label, key in (("fragment", "instructed"), ("different", "second")):
            item = {"arm": label, "group": j, "language": primary["language"]}
            rows.append(item)
            a, b = primary["id"], request[key]["id"]
            if any(k not in stage["takes"] for k in (a, b)):
                item["excluded"] = "notDelivered"
                continue
            if stage["outcomes"][a]["pcm"] == stage["outcomes"][b]["pcm"]:
                item["excluded"] = "samePCM"
                continue
            main, rate = features.read_wav(stage["takes"][a]["audio"])
            other, rate_b = features.read_wav(stage["takes"][b]["audio"])
            check(rate == rate_b == rc.RATE)
            fragment = other[len(other) // 4:3 * len(other) // 4]
            gap = np.zeros(round(.085 * rate))
            if len(main) + 2 * len(gap) + len(fragment) > recurrence.MAX_SECONDS * rate:
                item["excluded"] = "length"
                continue
            cut = len(main) // 2
            signal = np.concatenate((main[:cut], gap, .63 * fragment, gap, main[cut:]))
            take = speech_controls._variant(folder, f"{label}-{j:02d}", signal, create=create)
            take.update(language=item["language"], text=primary["text"], control=True,
                        reference=None, referenceSHA256=None)
            start = cut + len(gap)
            item.update(sample=take, actual=[start / rate, (start + len(fragment)) / rate])
    check(len(rows) == 40 and {Path(r["sample"]["audio"]) for r in rows if "sample" in r}
          == set(folder.glob("*.wav")))
    return rows


def _trials(cache: Cache, ids: dict, stage: dict, selected: list, previous: Path, folder: Path,
            *, fill: bool) -> tuple[dict, dict]:
    if fill:
        folder.mkdir(mode=0o700)
    check(folder.is_dir() and folder.resolve() == folder.absolute())
    earlier = rc._stimuli(stage, previous, create=False, selected=selected)
    additions = _inside(stage, selected, folder, create=fill)
    counts = (korean_content._evaluate(cache.layout, cache, sounds.ROLES,
                                      [r["sample"] for r in additions if "sample" in r]) if fill else {})
    groups = {k: [] for k in ("single", "copy", "retake", "foil", "fullCopy", "fullRetake",
                               "fullFoil", "fragment", "different")}
    scripts = [rr._target(cache.layout, ids, c["neutral"]) for c in selected]
    for j, pair in enumerate(selected):
        sample = stage["takes"].get(pair["neutral"]["id"])
        groups["single"].append(_measure(cache, sample, scripts[j]) if sample else {"excluded": "notDelivered"})
    for row in earlier:
        key, j = row["arm"], row["group"]
        full = "full" + key.title()
        if "excluded" in row:
            for k in (key, full):
                groups[k].append({"excluded": row["excluded"]})
            continue
        rival = rr._target(cache.layout, ids, selected[j]["second"]) if key == "foil" else scripts[j]
        check(bool(scripts[j]) and bool(rival))
        partial = _measure(cache, row["item"], scripts[j])
        # Only the different ending has a unique correct side. A copy can be heard on either side.
        if key == "foil":
            partial["actual"] = [row["cut"] + .085, partial["seconds"]]
        groups[key].append(partial)
        groups[full].append(_measure(cache, row["item"], scripts[j] + rival))
    for r in additions:
        if "excluded" in r:
            value = {"excluded": r["excluded"]}
        else:
            value = _measure(cache, r["sample"], scripts[r["group"]])
            value["actual"] = r["actual"]
        groups[r["arm"]].append(value)
    check(all(len(rows) == 20 for rows in groups.values()))
    return groups, counts


def analyze_locked(cache: Cache, ids: dict, parent: dict, folder: Path, controls: dict, first: dict, second: dict,
                   original: list, additional: list, session: str, head: str, *, fill: bool) -> dict:
    directory = multimodal.session_dir(cache.layout, session)
    path = directory / "intervals.json"
    check(path.absolute() == path.resolve() and (not directory.exists() if fill else path.is_file()))
    if fill:
        pins = models.verify_models(cache.layout, [cache.evaluators[k] for k in sounds.ROLES])
        check({v["model"] for v in pins} == {ids[k] for k in sounds.ROLES} and all(v["status"] == "ok" for v in pins))
        directory.mkdir(mode=0o700, parents=True, exist_ok=False)
    public = {k: [_measure(cache, r, rr._target(cache.layout, ids, r)) for r in v] for k, v in controls.items()}
    values = sorted([r["score"] for r in public["development"] if "score" in r], reverse=True)
    check(len(values) >= 100 and len(public["held"]) == 1141)
    cut = values[len(values) // 100]
    trials, counts = {}, {}
    for tag, archive, selected in (("primary", first, original), ("additional", second, additional)):
        trials[tag], counts[tag] = _trials(cache, ids, archive["voices"], selected,
                                         folder / tag, directory / tag, fill=fill)
    panels = {"voices": _matrix(cache, ids, first), "pitch": _matrix(cache, ids, second)}
    check(len(panels["voices"]) == 620 and len(panels["pitch"]) == 380)
    summary = {"cut": cut, "controls": {k: _count(v, cut) for k, v in public.items()},
               "languages": {k: _count([r for r in public["held"] if r["language"] == k], cut)
                             for k in store.LANGUAGES},
               "trials": {tag: {k: _count(v, cut) for k, v in groups.items()} for tag, groups in trials.items()},
               "panels": {k: _count(list(v.values()), cut) for k, v in panels.items()},
               "extraSpeech": "NOT_ASSESSED", "neverGates": True}
    analysis = {"schema": SCHEMA, "parent": identity(parent), "inputs": identity(cache.digests),
                "public": identity(public), "trials": trials, "panels": panels, "summary": summary}
    if fill:
        store.write_json_atomic(path, {"commit": head, "analysis": analysis, "work": counts})
    else:
        check(identity(analysis) == identity(store.read_json(path)["analysis"]))
    return summary
