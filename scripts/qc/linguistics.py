"""Research controls for surface tone, pronunciation, regional contrast and intended delivery.

No population inference, inferred origins, training on recordings or acceptance thresholds.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from math import comb
from pathlib import Path
from statistics import median

import numpy as np

from qc import corpora, delivery, features, korean_content, models, multimodal, phones, speech_support, store
from qc.speech_cache import Cache, check, identity, locked

CHINESE = "aishell3-subset"
ITALIAN = "emozionalmente"
MANIFEST = {CHINESE: "365fe2540c58d0f97f5e9e7af72c44c00acff6dc2e6f5b2d66cdd11fd502d2c3",
            ITALIAN: "9dfe51ca3c3e57e2ca4a35ccf973712e026fd68b91e4a88caf91da9080bd353a"}
READINGS = "26187c611df08e7274afb1b0019c0688f1b15a80c17b9e85bf83d8dc3b1f937e"
PITCH = ("pitchA", "pitchB")
PHONES = ("phones", "phonesB")
TONES = ("1", "2", "3", "4")
ACTED = ("happy", "neutral", "sad")
MISSING = delivery.UNAVAILABLE
PER_PERSON = 10


def _clips(layout: store.Layout, name: str) -> tuple[Path, list[dict]]:
    registry = corpora.load_registry()
    base = layout.root / "build/cache/audio-qc-corpora"
    root = corpora.source_directory(registry, name, base) / "extracted"
    path = root / corpora.MANIFEST_NAME
    check(path.absolute() == path.resolve())
    d = store.read_json(path)
    check(not corpora.manifest_issues(d, corpora.extraction_identity(registry, name))
          and d["manifestDigest"] == MANIFEST[name])
    return root, d["clips"]


def _take(root: Path, clip: dict) -> dict:
    wav = root / clip["wavPath"]
    check(wav.resolve() == wav.absolute() and wav.resolve().is_relative_to(root.resolve())
          and store.audio_sha256(wav) == clip["wavSHA256"])
    key = identity(["linguistics", clip["clipID"], clip["wavSHA256"]])
    return {"audio": str(wav), "token": store.take_token("linguistics", key), "takeID": key,
            "audioSHA256": clip["wavSHA256"], "language": clip["language"], "control": True}


def _readings(root: Path) -> dict:
    words = root.parent / "test/content.txt"
    check(words.absolute() == words.resolve() and store.sha256_file(words) == READINGS)
    readings = {}
    for line in words.read_text(encoding="utf-8").splitlines():
        key, *units = line.split()
        name = Path(key).stem
        check(name not in readings)
        readings[name] = units
    return readings


def _syllables(readings: dict, clip: dict) -> list[str]:
    parts = readings[clip["sourceID"]]
    syllables = [v.lower() for v in parts[1::2]]
    check("".join(parts[::2]) == clip["text"] and len(syllables) * 2 == len(parts)
          and len(syllables) >= 2 and all(v[-1] in "12345" for v in syllables))
    return syllables


def _chinese(layout: store.Layout) -> list[dict]:
    root, clips = _clips(layout, CHINESE)
    readings = _readings(root)
    strata, groups = defaultdict(set), defaultdict(list)
    for r in clips:
        strata[r["accent"], r["gender"]].add(r["speaker"])
        groups[r["speaker"]].append(r)
    check(len(groups) == sum(map(len, strata.values())) == 76)
    result, texts = [], set()
    for (region, gender), people in sorted(strata.items()):
        for i, person in enumerate(sorted(people, key=lambda p: identity(["region", p]))):
            n_pairs = len(strata["south", gender])
            pair = f"{gender}-{i}" if i < n_pairs else None
            split = "development" if i % 2 == 0 else "test"
            selected = 0
            for clip in sorted(groups[person], key=lambda c: identity(["tone", c["clipID"]])):
                if clip["text"] in texts:
                    continue
                texts.add(clip["text"])
                syllables = _syllables(readings, clip)
                result.append({"speaker": identity(person), "half": split, "region": region, "pair": pair,
                               "take": _take(root, clip), "syllables": syllables})
                selected += 1
                if selected == PER_PERSON:
                    break
            check(selected == PER_PERSON)
    return result


def _italian(layout: store.Layout) -> list[dict]:
    root, clips = _clips(layout, ITALIAN)
    groups = defaultdict(dict)
    for c in sorted(clips, key=lambda c: identity(["delivery", c["clipID"]])):
        groups[c["speaker"], c["text"]].setdefault(c["emotionCanonical"], c)
    used, triples = set(), []
    for (speaker, script), samples in sorted(groups.items(), key=lambda f: identity(f[0])):
        if not speaker or speaker in used or not set(ACTED).issubset(samples):
            continue
        used.add(speaker)
        triples.append({"speaker": identity(speaker), "script": identity(script),
                        "takes": {key: _take(root, samples[key]) for key in ACTED}})
    check(len(triples) == 51)
    return triples



def _onsets(syllables: list[str], heard: dict) -> dict:
    """Compare ordered, count-matched sibilant runs. No assignment through insertions or deletions."""
    expected = [int(v.startswith(("zh", "ch", "sh"))) for v in syllables if v.startswith(("z", "c", "s"))]
    # Raw recognizer alphabets. Preserve the espeak dot while contrasting alveolar and retroflex frication.
    alphabets = {"phones": ({"s", "sʰ"}, {"ʂ", "ʂʰ"}), "phonesB": ({"s", "ts", "tsh"}, {"s.", "ts.", "ts.h"})}
    sequences = {}
    for role, (plain, curled) in alphabets.items():
        units = [v["phone"] for v in heard[role]["phones"]]
        seen = [int(p in curled) for p in units if p in plain | curled]
        sequences[role] = seen if len(seen) == len(expected) else [None] * len(expected)
    sequences["both"] = [a if a == b else None for a, b in zip(*sequences.values(), strict=True)]
    return {"targets": expected, **sequences}


def _tone_window(heard: dict, track: np.ndarray, position: int) -> list[float] | None:
    """Use agreeing boundary nuclei only. Timing is estimated, never a manual syllable annotation."""
    check(position in (0, -1))
    centers = []
    for role in PHONES:
        rows = [r for r in heard[role]["phones"] if any(c in phones.VOWELS for c in r["phone"])]
        if len(rows) < 2:
            return None
        vowel = rows[position]
        centers.append((vowel["start"] + vowel["end"]) * .5)
    if abs(centers[0] - centers[1]) > .06:
        return None
    center = round(median(centers) / delivery.STEP)
    if center < 7 or center + 8 > len(track):
        return None
    chunks = np.split(track[center - 7:center + 8], 3)
    if any(np.isfinite(v).sum() < 3 for v in chunks) or np.isfinite(track).sum() < 30:
        return None
    base = float(np.nanmedian(track))
    return [round(float(np.nanmedian(c)) - base, 4) for c in chunks]


def _tone_report(rows: list[dict]) -> dict:
    """Nearest pitch-contour template by boundary. Split on speaker before fitting, abstain on ties."""
    fit = [v for v in rows if v["half"] == "development"]
    test = [v for v in rows if v["half"] == "test"]
    check({v["speaker"] for v in fit}.isdisjoint(v["speaker"] for v in test))
    templates: dict[str, np.ndarray] = {}
    counts = Counter()
    for label in TONES:
        observations = [v["values"] for v in fit if v["tone"] == label and v["values"] is not None]
        counts[label] = len(observations)
        if len(observations) >= 8:
            templates[label] = np.median(observations, axis=0)
    confusion: dict[str, Counter] = {k: Counter() for k in TONES}
    for item in test:
        target = item["tone"]
        if target not in TONES:
            continue
        predicted = MISSING
        if len(templates) == len(TONES) and item["values"] is not None:
            scores = sorted((float(np.linalg.norm(item["values"] - center)), key)
                            for key, center in templates.items())
            if scores[1][0] - scores[0][0] > 1e-6:
                predicted = scores[0][1]
        confusion[target][predicted] += 1
    return {"fitUsable": dict(counts), "testSpeakers": len({v["speaker"] for v in test}),
            "testNeutralToneExcluded": sum(v["tone"] == "5" for v in test),
            "testMatrix": {k: dict(v) for k, v in confusion.items()}}


def _sign(pairs: list[tuple]) -> dict:
    diffs = [x - y for x, y in pairs if x is not None and y is not None]
    positive, negative = sum(d > 0 for d in diffs), sum(d < 0 for d in diffs)
    n = positive + negative
    two_sided = min(1., 2 * sum(comb(n, i) for i in range(min(positive, negative) + 1)) / 2 ** n)
    return {"planned": len(pairs), "missing": len(pairs) - len(diffs), "higher": positive, "lower": negative,
            "tie": len(diffs) - n, "medianDelta": round(median(diffs), 4) if diffs else None,
            "unadjustedSignP": round(two_sided, 7) if n else None}


def _regional(rows: list[dict], role: str) -> dict:
    """Speaker labels are broad geographic strata. Never identify an accent from one consonant."""
    totals, matched = defaultdict(Counter), defaultdict(lambda: defaultdict(Counter))
    for r in rows:
        if r["pair"] is not None:
            matched[r["pair"]].setdefault(r["region"], Counter())
        raw = r["onsets"]
        for target, heard in zip(raw["targets"], raw[role], strict=True):
            key = MISSING if heard is None else "retroflex" if heard else "alveolar"
            totals["retroflex" if target else "alveolar"][key] += 1
            if target == 1 and r["pair"] is not None:
                matched[r["pair"]][r["region"]][key] += 1

    def rate(items: Counter) -> float | None:
        n = items["retroflex"] + items["alveolar"]
        return items["retroflex"] / n if n >= 3 else None

    pairs = [(rate(matched[k]["north"]), rate(matched[k]["south"])) for k in sorted(matched)]
    return {"onsets": {k: dict(v) for k, v in totals.items()}, "northMinusSouthRetroflexRetention": _sign(pairs)}



def _measure(chinese: list, italian: list, cache: Cache) -> tuple[list, list]:
    def read(take: dict, roles: tuple[str, ...]) -> tuple:
        pcm, rate = features.read_wav(take["audio"])
        seconds = len(pcm) / rate
        values = cache.read(take, seconds, roles=roles)
        check(set(roles) == set(values))
        track = delivery.supported_pitch(pcm, rate, values)[0]
        filtered = np.where(delivery.subharmonics(pcm, rate, track), np.nan, track.semitones)
        return values, seconds, filtered

    speech, trios = [], []
    for item in chinese:
        heard, seconds, track = read(item["take"], PITCH + PHONES)
        check(all(speech_support.track(heard[k], seconds) for k in PHONES))
        tokens = item["syllables"]
        row = {k: v for k, v in item.items() if k not in ("syllables", "take")}
        row["onsets"] = _onsets(tokens, heard)
        for key, pos in (("initial", 0), ("final", -1)):
            row[key] = {"tone": tokens[pos][-1], "values": _tone_window(heard, track, pos)}
        speech.append(row)
    for triple in italian:
        values = {}
        for mood, take in triple["takes"].items():
            _, seconds, track = read(take, PITCH)
            x = track[np.isfinite(track)]
            usable = len(x) >= max(50, len(track) * .15)
            values[mood] = {"seconds": round(seconds, 5), "pitch": round(float(np.median(x)), 5) if usable else None,
                            "spread": round(float(np.ptp(np.percentile(x, [10, 90]))), 5) if usable else None}
        trios.append(values)
    return speech, trios


def _summary(speech: list, trios: list, scripts: int) -> dict:
    boundaries = {}
    for key in ("initial", "final"):
        inputs = [{"half": r["half"], "speaker": r["speaker"], **r[key]} for r in speech]
        boundaries[key] = _tone_report(inputs)
    contrasts = {role: _regional(speech, role) for role in (*PHONES, "both")}
    emotions = {a + "-" + b: {feature: _sign([(v[a][feature], v[b][feature]) for v in trios])
                             for feature in ("pitch", "spread", "seconds")}
                for a, b in (("happy", "sad"), ("happy", "neutral"), ("neutral", "sad"))}
    return {"mandarin": {"clips": len(speech), "tones": boundaries, "pronunciation": contrasts},
            "italian": {"speakerTriples": len(trios), "texts": scripts, "intendedContrasts": emotions},
            "automaticAccentClassification": MISSING, "perceivedEmotion": MISSING, "neverGates": True}


def analyze(layout: store.Layout, session: str, *, fill: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "linguistics.json"
    check(path.absolute() == path.resolve())
    with locked(layout, operation="linguistics" if fill else "cache-only") as head:
        cache = Cache(layout, ("asrA", "asrB") + PITCH + PHONES)
        chinese, italian = _chinese(layout), _italian(layout)
        mandarin = [item["take"] for item in chinese]
        all_takes = mandarin + [take for triple in italian for take in triple["takes"].values()]
        check(len({t["audioSHA256"] for t in all_takes}) == len(all_takes))
        if fill:
            folder.mkdir(parents=True, mode=0o700, exist_ok=False)
            verified = models.verify_models(layout, [cache.evaluators[k] for k in PITCH + PHONES])
            check(bool(verified) and all(r["status"] == "ok" for r in verified))
            counts = korean_content._evaluate(layout, cache, PITCH, all_takes)
            counts.update(korean_content._evaluate(layout, cache, PHONES, mandarin))
        speech, trios = _measure(chinese, italian, cache)
        summary = _summary(speech, trios, len({v["script"] for v in italian}))
        record = {"schema": "vocello.qc.linguistics/1", "inputs": identity([chinese, italian]),
                  "output": identity(cache.digests), "models": {k: cache.runners[k] for k in PITCH + PHONES},
                  "chinese": speech, "italian": trios, "summary": summary}
        if fill:
            store.write_json_atomic(path, {"commit": head, "counts": counts, "analysis": record})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(record))
    return summary
