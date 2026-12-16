"""Independent, offline French checks with no change to scoring or release decisions."""
from __future__ import annotations

from collections import Counter
from statistics import median

from qc import clone_language, clone_positions, detectors, features, fidelity, multimodal, store
from qc import voice_measure, voice_plan, voice_render, wespeaker_cache
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.french-verification/1"


def inputs(layout: store.Layout, session: str, arms: dict, trial: str | None = None) -> tuple[dict, list[dict]]:
    """Use only the synthetic arm and reference data just validated by the parent replay."""
    jobs, items = {}, []
    for arm, entry in arms.items():
        check(arm in ("base", "noise", "candidate"))
        origin = trial if arm == "candidate" and trial else session
        folder = multimodal.session_dir(layout, origin) / (origin + "-" + arm)
        for name, stage, mode in (("refs", "references", "design"), ("takes", "reuse", "clone")):
            for key, take in sorted(entry[name].items()):
                path = voice_render._wav(folder / stage, {"id": key})
                check(take["control"] is True and take["takeID"] == key and take["mode"] == mode
                      and take["audio"] == str(path) and store.audio_sha256(path) == take["audioSHA256"])
                jobs[take["audioSHA256"]] = take["audio"]
                if mode == "clone":
                    ref = entry["refs"][entry["scores"][key]["reference"]]
                    check(take["language"] == "french" and take["referenceSHA256"] == ref["audioSHA256"]
                          and take["reference"] == ref["audio"])
                    items.append({"arm": arm, "row": take, "language": "french"})
    negatives = [t for t in arms["base"]["refs"].values() if t["language"] == "korean"]
    check(0 < len(items) <= 128 and len(negatives) == 2 and len({v["audioSHA256"] for v in negatives}) == 2)
    items.extend({"arm": "negative", "row": t, "language": "french"} for t in negatives)
    return dict(sorted(jobs.items())), items


def _observe(entry: dict, take: dict, hinted: dict, cache: Cache, ids: dict, vectors: dict) -> dict:
    key = take["takeID"]
    draw, score = entry["draws"][key], entry["scores"][key]
    signals = clone_positions._signals(cache, take, score, draw, ids)
    target = entry["refs"][score["reference"]]["audioSHA256"]
    bank = {r["profile"]: vectors[entry["refs"][r["id"]]["audioSHA256"]] for r in entry["anchors"]
            if r["language"] == draw["refLanguage"]}
    vec = vectors[take["audioSHA256"]]
    second = voice_measure._rank(vec, draw["profile"], bank, 2)
    return {"source": draw["refLanguage"], "profile": draw["profile"], "route": draw["route"],
            "pair": draw["pair"], "script": signals["script"], "before": score["content"],
            "after": clone_language._score(take["text"], "french", score["seconds"], hinted),
            "words": signals["words"], "sounds": [label for label, kind in zip(
                signals["sounds"], signals["classes"], strict=True) if kind != "skip"],
            "anchor": score["anchor"], "second": fidelity.similarity(vec, vectors[target]),
            "rankA": (score["rank"] or {}).get("result"), "rankB": (second or {}).get("result")}


def pairs(items: list[tuple[dict, dict]]) -> dict:
    check(all(a["script"] == b["script"] and a["profile"] == b["profile"] and a["source"] == b["source"]
              for a, b in items))
    changes = {}
    for kind in ("sounds", "words"):
        counts = Counter(clone_positions.transition(x, y) for a, b in items
                         for x, y in zip(a[kind], b[kind], strict=True))
        changes[kind] = dict(counts)
    diffs = [(b["anchor"] - a["anchor"], b["second"] - a["second"]) for a, b in items
             if all(v[k] is not None for k in ("anchor", "second") for v in (a, b))]
    return {**changes, "paired": len(items), "speakerMeasured": len(diffs),
            "bothCloser": sum(a > 0 and b > 0 for a, b in diffs), "bothFarther": sum(a < 0 and b < 0 for a, b in diffs),
            "medianChange": [round(median(column), 6) for column in zip(*diffs, strict=True)]}


def _summary(evidence: dict) -> dict:
    results = {}
    for arm, data in evidence.items():
        groups = {}
        for source in ("korean", "french"):
            subset = {k: v for k, v in data.items() if v["source"] == source}
            cells = [{r["pair"]: r for r in subset.values() if r["route"] == route} for route in voice_plan.ROUTES]
            audio, text = cells
            result = {"routes": pairs([(audio[k], text[k]) for k in sorted(audio.keys() & text.keys())])}
            for name, cell in zip(("audio", "transcript"), cells, strict=True):
                result[name] = {"planned": 16, "delivered": len(cell),
                                "rankBoth": sum(r["rankA"] == r["rankB"] == "correct" for r in cell.values()),
                                "before": dict(Counter(r["before"] for r in cell.values())),
                                "hinted": dict(Counter(r["after"] for r in cell.values())),
                                "stillSevere": sum(r["before"] == r["after"] == "dualSevere" for r in cell.values())}
            if arm == "candidate":
                baseline = evidence["base"]
                result["layout"] = pairs([(baseline[k], v) for k, v in subset.items()
                                          if k in baseline and v["route"] == voice_plan.ROUTES[1]])
            groups[source] = result
        results[arm] = groups
    return results


def analyze(layout: store.Layout, source: str, parent: str, name: str, arms: dict, head: str, *,
            create: bool, trial: str | None = None) -> dict:
    folder = multimodal.session_dir(layout, name)
    path = folder / "verification.json"
    check(parent != name and path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    jobs, items = inputs(layout, parent, arms, trial)
    binding = {k: v["parent"] for k, v in arms.items()}
    cache = Cache(layout, clone_positions.ROLES)
    ids = detectors.load_config(layout)["models"]
    if create:
        folder.mkdir(parents=True, mode=0o700, exist_ok=False)
    vectors, pins = wespeaker_cache.verify(layout, source, folder, jobs, create=create)
    raw = clone_language._readings(cache, items, folder / "language", create, binding)
    check(inputs(layout, parent, arms, trial) == (jobs, items))
    targets = {d["text"] for d in arms["base"]["draws"].values()}
    check(len(targets) == 8)
    evidence = {arm: {} for arm in arms}
    negatives = []
    for i, item in enumerate(items):
        arm, row = item["arm"], item["row"]
        job = {k: {"text": raw[k][i]["reading"], "truncated": raw[k][i]["limited"]} for k in voice_measure.ASR}
        if arm == "negative":
            signal, rate = features.read_wav(row["audio"])
            negatives.extend(clone_language._score(t, "french", len(signal) / rate, job) for t in sorted(targets))
        else:
            evidence[arm][row["takeID"]] = _observe(arms[arm], row, job, cache, ids, vectors)
    summary = {"arms": _summary(evidence), "wrongLanguageControls": dict(Counter(negatives)),
               "negativeRecordings": 2, "wordsHeard": "NOT_ASSESSED", "identity": "NOT_ASSESSED", "neverGates": True}
    record = {"schema": SCHEMA, "verification": pins, "parent": binding, "runners": cache.runners,
              "readings": store.sha256_file(folder / "language/readings.json"), "inputs": identity(cache.digests),
              "observations": identity(evidence), "summary": summary}
    if create:
        store.write_json_atomic(path, {"analysis": record, "commit": head})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(record))
    return summary
