"""Fixed Japanese contrasts and independent speaker checks, never used for scoring or training."""
from __future__ import annotations

from collections import Counter

import quality_screen as screen
from qc import bridge_japanese, detectors, preference_enrollment as enrollment, preference_evidence as evidence
from qc import preference_japanese as ja, preference_plan, pronunciation, store, text_coverage, voice_measure
from qc.runners.espeak_g2p import JAPANESE_READER
from qc.speech_cache import Cache, check

CELLS = ("plain", "second", "probe-a", "probe-b")
CUTS = (evidence.CUT, .4971523)


def requests(inputs: dict, rule: dict, stage: str) -> list[dict]:
    roles = inputs["roles"]
    readings = inputs["readings"]
    check(len(roles) == len(set(roles)) == 4 and set(roles) <= set(preference_plan.SPEAKERS)
          and len(readings) == 12 and stage in ("challenge", "gallery"))
    rows = []

    def add(index, speaker, cell, slot, repeat):
        key = f"ja-{index}-{speaker}-{slot}"
        text = readings[index]["text"]
        rows.append(dict(id=key, stage="voices", mode="custom", language="japanese", hint="japanese",
                         speaker=speaker, cell=cell, index=index, slot=slot, text=text,
                         seed=screen.take_seed(rule, slot, key), script=[store.sha256_text(text)]))
        if repeat:
            rows.append(dict(rows[-1], id=key+"-repeat", repeatOf=key))

    if stage == "challenge":
        for i in range(4):
            for speaker in roles:
                for seed in (1, 2):
                    add(i*2, speaker, "omission" if i < 2 else "substitution", seed,
                        seed == 1 and speaker == roles[i//2])
    else:
        for i, cell in enumerate(CELLS):
            for speaker in preference_plan.SPEAKERS:
                add(i+8, speaker, cell, 1, i < 2 and speaker == roles[i])
    primary = [r for r in rows if "repeatOf" not in r]
    check(len({r["id"] for r in rows}) == len(rows) and len({r["seed"] for r in primary}) == len(primary))
    return primary + [r for r in rows if "repeatOf" in r]


def repeats(draws: list, outcomes: dict) -> dict:
    count: Counter = Counter()
    for row in draws:
        if "repeatOf" not in row:
            continue
        a, b = outcomes[row["repeatOf"]], outcomes[row["id"]]
        check(a["outcome"] == b["outcome"])
        if a["outcome"] == "generated":
            check(a["pcm"] == b["pcm"] and a["result"]["generationID"] != b["result"]["generationID"])
        else:
            check(a["outcome"] == "refused" and a["evidence"]["reason"] == b["evidence"]["reason"])
        count[a["outcome"]] += 1
    return dict(count)


def classify(heard: list[str], fit: str) -> str:
    check(len(heard) == 2)
    if "unavailable" in heard or fit == "unavailable":
        return "unavailable"
    if heard == ["alternative"] * 2 and fit == "alternative":
        return "recurrence"
    if heard == ["script"] * 2 and fit == "script":
        return "supported"
    return "unresolved"


def challenge(cache: Cache, inputs: dict, draws: list, takes: dict, scores: dict, outcomes: dict) -> dict:
    layout = cache.layout
    ids = detectors.load_config(layout)["models"]
    jobs, observations = [], {}
    for row in draws:
        if "repeatOf" in row:
            continue
        key, index = row["id"], row["index"]
        base = {"scenario": index//2, "voice": inputs["roles"].index(row["speaker"]), "seed": row["slot"]}
        if key not in takes:
            observations[key] = dict(base, outcome="refused")
            continue
        take, score = takes[key], scores[key]
        main, rival = inputs["readings"][index:index+2]
        check(take["text"] == main["text"] and ja.reading(layout, ids, take["text"]) == main["phones"])
        out = cache.read(take, score["seconds"])
        base.update(fast=outcomes[key]["result"]["audioQC"]["verdict"], exact=score["content"] == "dualExact")
        if (score["finishReason"] != "eos" or score["resolvedLanguage"] != "japanese"
                or any(k not in out or not text_coverage.usable(out[k], score["seconds"])
                       or not ja.units(out[k]["text"]) or bridge_japanese._language(out[k])
                       not in ("wholeFileOnly", "japaneseThroughout") for k in voice_measure.ASR)
                or any(k not in out for k in pronunciation.ROLES)):
            observations[key] = dict(base, outcome="unavailable")
            continue
        models = {k: ja.score(layout, ids, take, out[k], k, [main["phones"], rival["phones"]])
                  for k in pronunciation.ROLES}
        check(models["phones"]["paths"][0]["per"] == score["phoneErrorRate"])
        observations[key] = dict(base, models=models, fit=ja.direction(models, 1), offset=len(jobs))
        jobs.extend([[ref["text"], out[k]["text"]] for k in voice_measure.ASR for ref in (main, rival)])
    batch = bridge_japanese._readings(layout, jobs)
    check(batch["reader"] == JAPANESE_READER and len(batch["rates"]) == len(jobs))
    for sample in observations.values():
        if "offset" not in sample:
            continue
        heard = []
        start = sample.pop("offset")
        for i in (start, start+2):
            rates = batch["rates"][i:i+2]
            matches = [label for label, rate in zip(("script", "alternative"), rates, strict=True)
                       if rate["kana"] == rate["ipa"] == 0]
            if any(r["kana"] is None or r["ipa"] is None for r in rates):
                heard.append("unavailable")
            else:
                heard.append(matches[0] if len(matches) == 1 else "other")
        sample.update(heard=heard, outcome=classify(heard, sample["fit"]))
    check(len(observations) == 32)
    return observations


def gallery(cache: Cache, vectors: dict, draws: list, takes: dict, scores: dict, outcomes: dict) -> dict:
    banks: dict[str, dict] = {k: {} for k in CELLS}
    clean, pcm = {}, set()
    for row in draws:
        if "repeatOf" in row or row["id"] not in takes:
            continue
        key, cell, speaker = row["id"], row["cell"], row["speaker"]
        take, s = takes[key], scores[key]
        check(s["pcm"] not in pcm and speaker not in banks[cell])
        pcm.add(s["pcm"])
        banks[cell][speaker] = (evidence.vector(cache, take), vectors[take["audioSHA256"]])
        clean[cell, speaker] = (s["content"] == "dualExact" and s["finishReason"] == "eos" and
                                1 <= s["seconds"] <= 30 and s["resolvedLanguage"] == "japanese" and
                                outcomes[key]["result"]["audioQC"]["verdict"] == "pass" and not s["missing"])
    result = {}
    for speaker in preference_plan.SPEAKERS:
        trials = {}
        for cell in CELLS:
            bank = banks["plain" if cell == "second" else "second"]
            if speaker in banks[cell] and len(bank) == 9:
                trials[cell] = enrollment.trial(banks[cell][speaker], bank, speaker, 9, CUTS)
        stable = len(trials) == 4 and all(t["both"] and not t["rival"] for t in trials.values())
        ok = [clean.get((cell, speaker), False) for cell in CELLS]
        result[speaker] = dict(trials=trials, stable=stable, clean=ok,
                               eligible=stable and all(ok[:2]), strict=stable and all(ok))
    return result
