"""Can a brief change of speaker hide in a good whole-take score?

Local diagnostic on anonymous public read-speech controls. No generation, identity assignment,
threshold fitting or weight changes. Only aggregates leave this check.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path
from statistics import median

import numpy as np

from qc import calibrate, controls, features, korean_content, models, multimodal, review_coverage, speaker_controls, store
from qc import speaker_intervals
from qc.multimodal_audio import write_wav_pcm16
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.speaker-changes/1"
DURATIONS = (1, 2, 4)
PER_LANGUAGE = 8
SECONDS = 10
VIEWS = ("whole", "middle", "worst")


def _cohort(layout: store.Layout, pairs: dict) -> list[str]:
    """Choose on duration and disjoint family alone, before inspecting similarity or the middle segment."""
    result = []
    for key in sorted(pairs, key=lambda k: identity([SCHEMA, k])):
        enrollment, query = pairs[key]
        x, rate_a = features.read_wav(speaker_controls._verify(layout, enrollment))
        y, rate_b = features.read_wav(speaker_controls._verify(layout, query))
        if len(x) >= rate_a * 4 and len(y) >= rate_b * SECONDS:
            result.append(key)
    return result


def _center(x: np.ndarray, width: int) -> np.ndarray:
    begin = (len(x) - width) // 2
    check(0 < width <= len(x) and x.ndim == 1 and bool(np.isfinite(x).all()))
    return x[begin:begin + width].astype(np.float64)


def _patch(base: np.ndarray, source: np.ndarray, rate: int, seconds: int) -> np.ndarray | None:
    """Swap halves in both arms. This gives even the same-speaker arm three edited boundaries."""
    check(rate in (16000, 24000) and seconds in DURATIONS and len(base) == len(source) == SECONDS * rate)
    count = seconds * rate
    first = (len(base) - count) // 2
    clip = _center(source, count)
    original = _center(base, count)

    def level(data: np.ndarray) -> float | None:
        # Keep a silent or largely unvoiced intervention in the denominator as missing.
        blocks = np.mean(data.reshape(-1, rate // 50) ** 2, axis=1)
        return float(np.sqrt(np.mean(blocks))) if np.mean(blocks >= 1.e-5) >= .3 else None

    a, b = level(original), level(clip)
    if a is None or b is None:
        return None
    # Apply one gain to the insert, never to the surrounding utterance.
    changed = np.roll(clip, count // 2) * min(a / b, .99 / float(np.max(np.abs(clip))))
    edge = rate // 100
    ramp = .5 - .5 * np.cos(np.linspace(0, np.pi, edge))
    changed[:edge] = original[:edge] * (1 - ramp) + changed[:edge] * ramp
    changed[-edge:] = original[-edge:] * ramp + changed[-edge:] * (1 - ramp)
    changed[count // 2 - edge:count // 2] *= ramp[::-1]
    changed[count // 2:count // 2 + edge] *= ramp
    y = base.astype(np.float64).copy()
    y[first:first + count] = changed
    return y


def _variant(folder: Path, name: str, y: np.ndarray, rate: int, *, create: bool) -> dict:
    path = folder / (name + ".wav")
    check(path.resolve() == path.absolute() and not path.is_symlink() and (not create or not path.exists()))
    if create:
        write_wav_pcm16(path, y, rate)
    data, stored_rate = features.read_wav(path)
    check(rate == stored_rate and np.array_equal(data, np.rint(y * 32767) / 32768))
    return {"takeID": name, "token": store.take_token(folder.name, name),
            "audio": str(path), "audioSHA256": store.audio_sha256(path)}


def _variants(layout: store.Layout, folder: Path, pairs: dict, selected: list[str], start: int,
              *, create: bool, short_windows: bool = False) -> list[dict]:
    check(len(set(selected)) == len(selected) == PER_LANGUAGE)
    trials = []
    for i, person in enumerate(selected):
        opponent = selected[(i + 1) % len(selected)]
        a, b = pairs[person], pairs[opponent]
        base, rate = features.read_wav(speaker_controls._verify(layout, a[1]))
        source, other = features.read_wav(speaker_controls._verify(layout, b[1]))
        check(rate == other and len({t["audioSHA256"] for t in (*a, *b)}) == 4)
        x, y = (_center(v, SECONDS * rate) for v in (base, source))
        prefix = f"check-{i + start}-"
        variants = {}
        if not short_windows:
            variants["clean"] = _variant(folder, prefix + "clean", x, rate, create=create)
        for seconds in ((1,) if short_windows else DURATIONS):
            for label, segment in (("same", x), ("different", y)):
                tag = label + str(seconds)
                pcm = _patch(x, segment, rate, seconds)
                if pcm is not None:
                    variants[tag] = _variant(folder, prefix + tag, pcm, rate, create=create)
                    if short_windows:
                        for center, crop in speaker_intervals.crops(pcm, rate).items():
                            key = f"{tag}-{center}"
                            variants[key] = _variant(folder, prefix + key, crop, rate, create=create)
        trials.append({"person": person, "other": opponent, "enrollments": [a[0], b[0]],
                       "queries": [a[1]["audioSHA256"], b[1]["audioSHA256"]], "variants": variants})
    return trials


def _estimate(values: dict, enrollments: list[dict], thresholds: dict) -> dict:
    """Compare rejection and two-way assignment separately. Keep the entire four-second search intact."""
    windows = values.get("windows") or []
    rows = [speaker_controls._vector(v.get("embedding")) for v in windows]
    complete = (len(rows) == SECONDS - 3 and all(x is not None for x in rows)
                and all(w.get("start") == i and w.get("end") == i + 4 for i, w in enumerate(windows)))
    vectors = {"whole": [speaker_controls._vector(values.get("whole"))]}
    if complete:
        vectors.update(middle=[rows[3]], worst=rows)
    result = {}
    for name, probes in vectors.items():
        key = "whole" if name == "whole" else "middle4s"
        a, b = (v[key] for v in enrollments)
        if a is None or b is None or any(x is None for x in probes):
            continue
        valid = [x for x in probes if x is not None]
        check(all(x.shape == a.shape == b.shape for x in valid))
        scores = [round(float(np.dot(a, x)), 7) for x in valid]
        other = [round(float(np.dot(b, x)), 7) for x in valid]
        # A reference-only detector cannot use the other speaker to pick its worst window.
        low = min(scores)
        first = scores.index(low)
        cut = thresholds[key]
        result[name] = {"same": low, "other": other[first], "reject": low <= cut if cut is not None else None,
                        "rival": other[first] > low, "tie": other[first] == low,
                        "position": first if name == "worst" and scores.count(low) == 1 else None}
    return result


def _measure(cache: Cache, trial: dict, cuts: dict) -> dict:
    enrolled = [speaker_controls._read(cache, t) for t in trial["enrollments"]]
    result = {}
    for name, item in trial["variants"].items():
        check(store.audio_sha256(item["audio"]) == item["audioSHA256"])
        values = cache.read(item, SECONDS, roles=("speaker",)).get("speaker", {})
        result[name] = _estimate(values, enrolled, cuts)
    return {"language": trial["language"], "sources": trial["queries"],
            "enrollments": [e["audioSHA256"] for e in trial["enrollments"]],
            "files": {n: v["audioSHA256"] for n, v in trial["variants"].items()}, "results": result}


def _summary(trials: list[dict], seconds: int, view: str) -> dict:
    table = []
    for trial in trials:
        a, b, c = (trial["results"].get(key, {}).get(view) for key in ("clean", f"same{seconds}", f"different{seconds}"))
        if all(v is not None for v in (a, b, c)):
            table.append((a, b, c))
    drops = [b["same"] - c["same"] for _, b, c in table]
    counts = {}
    for i, label in enumerate(("clean", "same", "different")):
        cell = [t[i] for t in table]
        counts[label] = {"reject": sum(c["reject"] for c in cell) if cell and all(
            c["reject"] is not None for c in cell) else None, "preferOther": sum(c["rival"] for c in cell),
            "ties": sum(c["tie"] for c in cell)}
        if view == "worst":
            counts[label].update(centered=sum(c["position"] == 3 for c in cell),
                                 ambiguous=sum(c["position"] is None for c in cell))
    return {"planned": len(trials), "paired": len(table), "unavailable": len(trials) - len(table),
            "lowerWhenSwapped": sum(x > 0 for x in drops), "tied": drops.count(0),
            "medianDrop": round(median(drops), 7) if drops else None, **counts}


def analyze(layout: store.Layout, run: str, baseline: str, session: str, *, fill: bool,
            short_windows: bool = False) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / ("speaker-intervals.json" if short_windows else "speaker-changes.json")
    check(session != baseline and path.resolve() == path.absolute() and (not fill or not folder.exists()))
    calibration = speaker_controls.analyze(layout, run, baseline, create=False)
    cuts = {key: v["cutExclusive"] for key, v in calibration["views"].items()}
    with locked(layout, operation="speaker-changes" if fill else "cache-only") as head:
        review_coverage._private_run(layout, run)
        cache = Cache(layout, ("asrA", "asrB", "speaker"))
        inputs, retained = Cache(layout, ("asrA", "asrB")).retained(run, controls.CONTROLS_LANE)
        groups, prior = speaker_controls._groups(retained)
        check(prior == calibration["source"])
        if fill:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        lengths = {}
        trials = []
        for (language, half), pairs in sorted(groups.items()):
            if half != calibrate.CHECK:
                continue
            eligible = _cohort(layout, pairs)
            if short_windows:
                # Reserve the entire first group, even families without usable interventions.
                eligible = eligible[PER_LANGUAGE:]
            lengths[language] = len(eligible)
            if len(eligible) < PER_LANGUAGE:
                continue
            for item in _variants(layout, folder, pairs, eligible[:PER_LANGUAGE], len(trials),
                                  create=fill, short_windows=short_windows):
                trials.append({**item, "language": language})
        check(bool(trials) and len({t["person"] for t in trials}) == len(trials))
        items = [v for trial in trials for v in trial["variants"].values()]
        counts = {}
        if fill:
            model = cache.evaluators["speaker"]
            verified = models.verify_models(layout, [model])
            check(bool(verified) and all(v["model"] == model["id"] and v["status"] == "ok" for v in verified))
            counts = korean_content._evaluate(layout, cache, ("speaker",), items)
        if short_windows:
            results = [speaker_intervals.measure(cache, trial) for trial in trials]
            summary = speaker_intervals.summary(results, lengths, len(items))
            check(summary["paired"] > 0)
        else:
            results = [_measure(cache, trial, cuts) for trial in trials]
            scores = {str(n): {view: _summary(results, n, view) for view in VIEWS} for n in DURATIONS}
            summary = {"eligible": lengths, "planned": len(trials), "takes": len(items), "cuts": cuts,
                       "byLanguage": dict(Counter(t["language"] for t in results)), "durations": scores,
                       "neverGates": True, "generatedVoice": "NOT_ASSESSED"}
            check(any(cell["paired"] for row in scores.values() for cell in row.values()))
        schema = speaker_intervals.SCHEMA if short_windows else SCHEMA
        data = {"schema": schema, "source": inputs, "run": run, "controls": identity(calibration),
                "model": cache.runners["speaker"], "inputs": identity(cache.digests), "trials": results, "summary": summary}
        if fill:
            store.write_json_atomic(path, {"commit": head, "analysis": data, "runnerCounts": counts})
        else:
            check(identity(data) == identity(store.read_json(path)["analysis"]))
    return summary
