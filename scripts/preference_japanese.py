"""Inspect the Japanese enrollment gap. This diagnostic reads only the pinned register panel."""
from __future__ import annotations

import argparse
from collections import Counter
import json

import preference_followup as follow
from qc import bridge_japanese, detectors, multimodal, preference_japanese as ja, pronunciation
from qc import runtime, store, text_coverage, voice_measure
from qc.runners.espeak_g2p import JAPANESE_READER
from qc.speech_cache import Cache, check, identity, locked

SOURCE = "dec16-register-01"
PINS = {k: v for k, v in follow.PINS.items() if k.startswith(SOURCE + "/")}
PRIOR = "dec17-pref-follow-01/observations.json"
PRIOR_HASH = "37723f9bcbf788d4a0a54543c28348b00d53e111b99acade954d84ea4b5b07bb"


def alternate(script: str, pairs: list) -> tuple[str | None, dict]:
    """No voice can supply its own alternate. Report disagreement, never infer a new accepted script."""
    proposed = [ja.shared_change(script, pairs[:i]+pairs[i+1:]) for i in range(len(pairs))]
    variants = {v[:2] for v in proposed if v is not None}
    if None in proposed or len(variants) != 1:
        return None, {"status": "unresolved"}
    index, change = next(iter(variants))
    counts = [v[2] for v in proposed if v is not None]
    return ja.substitute(script, index, change), {
        "status": "candidate", "index": index, "minimumOtherVoices": min(counts),
        "forced": sum(ja.forced(script, text).get(index) == change for pair in pairs for text in pair)}


def panel(cache: Cache, rows: list, part: dict, cell: str, prior: dict) -> dict:
    layout = cache.layout
    ids = detectors.load_config(layout)["models"]
    samples = []
    for row in rows:
        if row["mode"] != "custom" or row["language"] != "japanese" or row["cell"] != cell:
            continue
        key = row["id"]
        take = part["takes"][key]
        measure = part["record"]["measurements"][key]
        check(measure["finishReason"] == "eos" and measure["resolvedLanguage"] == "japanese"
              and part["outcomes"][key]["result"]["audioQC"]["verdict"] == "pass")
        out = cache.read(take, measure["seconds"])
        check(all(role in out and text_coverage.usable(out[role], measure["seconds"])
                  and bridge_japanese._language(out[role]) in ("wholeFileOnly", "japaneseThroughout")
                  and bool(ja.units(out[role]["text"])) for role in voice_measure.ASR))
        samples.append((row["speaker"], take, measure, out))
    check(len({s[0] for s in samples}) == len(samples) == 9 and len({s[1]["text"] for s in samples}) == 1)
    script = samples[0][1]["text"]
    pairs = [tuple(out[k]["text"] for k in voice_measure.ASR) for _, _, _, out in samples]
    variant, substitution = alternate(script, pairs)
    jobs = [[script, text] for pair in pairs for text in pair]
    if variant is not None:
        jobs.append([script, variant])
    readings = bridge_japanese._readings(layout, jobs)
    check(readings["reader"] == JAPANESE_READER and len(readings["rates"]) == len(jobs))
    rates = readings["rates"]
    if variant is not None:
        substitution["isolated"] = rates[-1]
    original = ja.reading(layout, ids, script)
    candidates = [original]
    takes = []
    for i, (speaker, take, measure, out) in enumerate(samples):
        texts = []
        for j, text in enumerate(pairs[i]):
            phone = ja.reading(layout, ids, text)
            if phone not in candidates:
                candidates.append(phone)
            edits = text_coverage.Alignment(ja.units(script), ja.units(text)).distance
            check(edits == measure["coverage"]["recognizers"][voice_measure.ASR[j]]["edits"])
            texts.append(dict(written=edits, path=candidates.index(phone), **rates[2*i+j],
                              variantEdits=text_coverage.Alignment(ja.units(variant), ja.units(text)).distance
                              if variant is not None else None))
        takes.append(dict(readings=texts, stable=prior["register-japanese-"+speaker]["stable"]))
    for detail, (_, take, measure, out) in zip(takes, samples, strict=True):
        scores = {role: ja.score(layout, ids, take, out[role], role, candidates) for role in pronunciation.ROLES}
        check(scores["phones"]["paths"][0]["per"] == measure["phoneErrorRate"])
        detail["scores"] = scores
        detail["directions"] = [ja.direction(scores, k) for k in range(len(candidates))]
    return dict(takes=takes, substitution=substitution, hypotheses=identity(candidates),
                brackets=[ja.span(original, rival) for rival in candidates], referencePhones=len(original))


def summarize(result: dict) -> dict:
    counts: Counter = Counter()
    for take in result["takes"]:
        a, b = take["readings"]
        counts["voices"] += 1
        counts["written"] += int(a["written"] == b["written"] == 0)
        same = all(r["kana"] == 0 and r["ipa"] == 0 and r["path"] == 0 for r in (a, b))
        counts["dictionary"] += int(same)
        counts["stableWithDictionary"] += int(same and take["stable"])
        if a["path"] == b["path"] != 0:
            counts["sharedAlternative"] += 1
            counts["supported"] += int(take["directions"][a["path"]] == "alternative")
        for reading in (a, b):
            counts[take["directions"][reading["path"]]] += 1
    return dict(counts)


def run(layout: store.Layout, session: str, create: bool) -> dict:
    root = multimodal.multimodal_root(layout)
    folder = multimodal.session_dir(layout, session)
    path = folder/"japanese.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout) as head:
        cache = Cache(layout, voice_measure.EVALUATORS)
        docs = {}
        pins = {**PINS, PRIOR: PRIOR_HASH}
        for name, digest in pins.items():
            src = root/name
            check(src.resolve() == src.absolute() and store.sha256_file(src) == digest)
            docs[name] = store.read_json(src)
        rows, stages = follow.retained(cache, root, docs, SOURCE)
        prior = docs[PRIOR]["record"]["speakers"]["pairs"]
        cells = {k: panel(cache, rows, stages["voices"], k, prior) for k in ("plain", "second")}
        result = dict(schema=1, inputs=pins, signals=identity(cache.digests), reader=JAPANESE_READER,
                      runtime=runtime.environment_identity(layout, "onnx"), cells=cells,
                      diagnosticOnly=True, perceivedPronunciation="NOT_ASSESSED")
        if create:
            folder.mkdir(mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "record": result})
        else:
            check(identity(store.read_json(path)["record"]) == identity(result))
        return {k: summarize(v) for k, v in cells.items()}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("record", "replay"))
    parser.add_argument("--session", required=True)
    args = parser.parse_args()
    print(json.dumps(run(store.Layout(), args.session, args.action == "record"), sort_keys=True))
