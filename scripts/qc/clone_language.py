"""Do French and Italian readings change when only the recognizer's language is fixed?

The input is exclusively the completed synthetic Korean reference replication. Give the
same language hints to the Korean recordings as negative controls. Preserve the original
recognitions, compare the same audio bytes, and never populate or update a scoring cache.
"""
from __future__ import annotations

from collections import Counter, defaultdict
import json
import os
from pathlib import Path
import subprocess

from qc import detectors, features, language_probe, models, multimodal, phones, regional_likelihood as ctc
from qc import runtime, sound_choices, store, text_coverage, voice_measure, voice_plan
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.clone-language/1"
TARGETS = tuple(language_probe.CODES)
ROLES = language_probe.ROLES


def _panel(archive: dict) -> tuple[dict, list[dict]]:
    stage, bank = archive["reuse"], archive["references"]
    refs = {v["reference"] for v in stage["outcomes"].values() if v.get("reference")}
    contenders = {}
    items = []
    for group in (stage, bank):
        for r in group["draws"]:
            key = r["id"]
            actual = r["language"]
            is_source = group is bank
            check(actual == "korean" if is_source else actual in TARGETS)
            script = identity([actual, r["text"]])
            contenders[script] = (actual, r["text"])
            if key not in group["takes"] or (is_source and key not in refs):
                continue
            row = group["takes"][key]
            state = group["record"]["measurements"][key]
            check(row["control"] is True and row["text"] == r["text"] and row["language"] == actual)
            if is_source:
                check(r["mode"] == "design" and state["content"] == "dualExact")
            else:
                ref = bank["takes"][state["reference"]]
                check(r["mode"] == "clone" and r["refLanguage"] == "korean" and state["resolvedLanguage"] == actual
                      and ref["audioSHA256"] == row["referenceSHA256"])
            for lang in TARGETS if is_source else (actual,):
                items.append({"language": lang, "script": script, "row": row, "state": state,
                              "route": "negative" if is_source else r["route"], "pair": r["pair"]})
    check(Counter(x for x, _ in contenders.values()) == {"french": 3, "italian": 3, "korean": 2})
    check(0 < len(items) <= 168 and len(refs) * 2 == sum(t["route"] == "negative" for t in items))
    return contenders, items


def _input(item: dict) -> dict:
    return {"audio": item["row"]["audio"], "audioSHA256": item["row"]["audioSHA256"], "language": item["language"]}


def _readings(cache: Cache, items: list[dict], folder: Path, create: bool, parent: dict) -> dict:
    """No task text, enrollment material or other model outputs enter a recognizer."""
    layout = cache.layout
    path = folder / "readings.json"
    check(path.resolve() == path.absolute() and (not folder.exists() if create else path.is_file()))
    requests = [_input(r) for r in items]
    worker = Path(language_probe.__file__).resolve()
    versions = {k: cache.runners[k] for k in ROLES}
    pins = {"parent": identity(parent), "requests": identity(requests), "models": versions,
            "environment": runtime.environment_identity(layout, "mlx"), "worker": store.sha256_file(worker)}
    if create:
        selected = [cache.evaluators[k] for k in ROLES]
        check(all(m["runtime"] == "mlx" for m in selected) and not runtime.verify_runtime(layout, "mlx"))
        verified = models.verify_models(layout, selected)
        check({v["model"] for v in verified} == {m["id"] for m in selected}
              and all(v["status"] == "ok" for v in verified))
        folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        env = {**os.environ, "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_DATASETS_OFFLINE": "1",
               "TOKENIZERS_PARALLELISM": "false"}
        outputs = {}
        for role, model in zip(ROLES, selected, strict=True):
            job = {"modelDir": str(layout.model_dir(model["id"]).resolve()), "role": role, "items": requests,
                   "options": model.get("options") or {}}
            command = [str(runtime.runtime_python(layout, "mlx")), "-I", "-B", str(worker)]
            try:
                result = subprocess.run(command, input=json.dumps(job).encode(), capture_output=True,
                                        env=env, timeout=runtime.default_timeout(model, len(items)))
            except subprocess.TimeoutExpired:
                raise ValueError("language control timed out") from None
            check(result.returncode == 0)
            outputs[role] = json.loads(result.stdout)
        store.write_json_atomic(path, {"pins": pins, "outputs": outputs})
    raw = store.read_json(path)
    check(raw["pins"] == pins and set(raw["outputs"]) == set(ROLES))
    for values in raw["outputs"].values():
        for r, item in zip(requests, values, strict=True):
            check(r["audioSHA256"] == item["audio"] and r["language"] == item["language"]
                  and isinstance(item["reading"], str) and type(item["limited"]) is bool)
    return raw["outputs"]


def _votes(values: dict, choices: set[str]) -> str:
    """A unique, shared winner among every available script. Never drop a missing rival."""
    votes = []
    for role in sound_choices.ROLES:
        if any(values[role][key] is None for key in choices):
            return "missing"
        ranked = sorted(choices, key=values[role].__getitem__, reverse=True)
        first, second = ranked[:2]
        votes.append(first if values[role][first] - values[role][second] > 1e-7 else "tie")
    return "tie" if "tie" in votes else votes[0] if len(set(votes)) == 1 else "split"


def _sounds(cache: Cache, alternatives: dict, texts: dict, sample: dict) -> dict:
    """Rank the script within its language and within the complete eight-script set."""
    row, actual = sample["row"], sample["script"]
    audio, rate = features.read_wav(row["audio"])
    digest = row["audioSHA256"]
    check(digest == store.audio_sha256(row["audio"]))
    readings = cache.read(row, len(audio) / rate, roles=sound_choices.ROLES)
    costs, evidence = {}, {}
    for role in sound_choices.ROLES:
        post, evidence[role] = ctc.saved(cache, role, digest, readings.get(role, {}), len(audio), rate)
        costs[role] = dict.fromkeys(texts)
        if post is not None:
            data, labels, folded = ctc.inputs(post)
            for k, seq in texts.items():
                # This v1 study binds unrounded path scores in its input digest.
                costs[role][k] = ctc._mass(data, labels, folded, seq, compact=False)[0]
    candidates = {k for k, v in alternatives.items() if v[0] == row["language"]}
    within = _votes(costs, candidates)
    any_lang = _votes(costs, set(texts))
    return {"within": ("correct" if within == actual else "different") if within in texts else within,
            "global": ("correct" if any_lang == actual else alternatives[any_lang][0]) if any_lang in texts else any_lang,
            "input": identity([costs, evidence])}


def _score(target: str, lang: str, seconds: float, readings: dict) -> str:
    return voice_measure._content(text_coverage.compare(target, lang, seconds, readings))


def _result(sample: dict, outputs: dict, alternatives: dict, hearing: dict) -> dict:
    state, lang = sample["state"], sample["language"]
    job = {k: {"text": outputs[k]["reading"], "truncated": outputs[k]["limited"]} for k in ROLES}
    takes = {script: _score(x[1], lang, state["seconds"], job) for script, x in alternatives.items() if x[0] == lang}
    check(len(takes) == 3)
    exact = sum(t == "dualExact" for t in takes.values())
    if sample["route"] == "negative":
        return {"negative": True, "language": lang, "matched": exact, "response": dict(Counter(takes.values())),
                "hearing": hearing}
    score = takes[sample["script"]]
    return {"negative": False, "language": lang, "route": sample["route"], "pair": sample["pair"],
            "before": state["content"], "after": score, "votes": state["votes"],
            "decoy": exact - int(score == "dualExact"), "hearing": hearing}


def _summary(rows: list[dict]) -> dict:
    def count(values: list[dict]) -> dict:
        return {"n": len(values), "before": dict(Counter(r["before"] for r in values)),
                "after": dict(Counter(r["after"] for r in values)),
                "rescued": sum(r["before"] != "dualExact" and r["after"] == "dualExact" for r in values),
                "lost": sum(r["before"] == "dualExact" and r["after"] != "dualExact" for r in values),
                "largeStillLarge": sum(r["before"] == r["after"] == "dualSevere" for r in values),
                "decoy": sum(r["decoy"] for r in values),
                "within": dict(Counter(r["hearing"]["within"] for r in values)),
                "global": dict(Counter(r["hearing"]["global"] for r in values))}

    def group(values: list[dict]) -> dict:
        return {"all": count(values),
                "expectedBoth": count([r for r in values if r["votes"] == "target/target"]),
                "sourceEither": count([r for r in values if "source" in r["votes"].split("/")]),
                "large": count([r for r in values if r["before"] == "dualSevere"])}

    controls = [v for v in rows if v["negative"]]
    generated = [v for v in rows if not v["negative"]]
    by_lang = {}
    for lang in TARGETS:
        subset = [r for r in generated if r["language"] == lang]
        pairs: dict[str, dict] = defaultdict(dict)
        for r in subset:
            slot = pairs[r["pair"]]
            check(r["route"] not in slot)
            slot[r["route"]] = r["after"]
        complete = [value for value in pairs.values() if set(value) == set(voice_plan.ROUTES)]
        a, b = voice_plan.ROUTES
        by_lang[lang] = {"audio": group([r for r in subset if r["route"] == a]),
                         "transcript": group([r for r in subset if r["route"] == b]),
                         "paired": len(complete), "unpaired": len(pairs) - len(complete),
                         "lost": sum(r[a] == "dualExact" and r[b] != "dualExact" for r in complete),
                         "gained": sum(r[b] == "dualExact" and r[a] != "dualExact" for r in complete)}
    return {"study": by_lang, "negatives": len(controls), "negativeMatches": sum(r["matched"] for r in controls),
            "negativeReadings": dict(sum((Counter(r["response"]) for r in controls), Counter())),
            "negativeRanks": dict(Counter(r["hearing"]["global"] for r in controls)),
            "wordsHeard": "NOT_ASSESSED", "neverGates": True}


def analyze_locked(layout: store.Layout, session: str, archive: dict, parent: dict, head: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "language.json"
    check(path.resolve() == path.absolute() and (not folder.exists() if create else path.is_file()))
    alternatives, items = _panel(archive)
    cache = Cache(layout, (*ROLES, *sound_choices.ROLES))
    check(len(items) == parent["outcomes"]["outcomes"].get("generated", 0)
          + 2 * parent["eligible"])
    for stage in archive.values():
        prior = stage["record"]
        check(not prior["runnerFailures"] and not prior["errors"]
              and all(prior["runners"][k] == info for k, info in cache.runners.items()))
    ids = detectors.load_config(layout)["models"]
    texts = {}
    for key, (lang, text) in alternatives.items():
        word = features.g2p_cached(text, lang, layout, ids)
        texts[key] = "".join(phones.normalize((word or {}).get("phones") or [], keep_rhotics=True, language=lang))
    readings = _readings(cache, items, folder, create, parent)
    results, measured = [], {}
    for i, sample in enumerate(items):
        stamp = identity([sample["row"]["audioSHA256"], sample["script"]])
        if stamp not in measured:
            measured[stamp] = _sounds(cache, alternatives, texts, sample)
        results.append(_result(sample, {k: readings[k][i] for k in ROLES}, alternatives, measured[stamp]))
    summary = {**_summary(results), "targets": parent["outcomes"]["outcomes"]}
    analysis = {"schema": SCHEMA, "parent": identity(parent), "inputs": identity(cache.digests),
                "runners": cache.runners, "inventory": identity(texts), "evidence": identity(results),
                "readings": store.sha256_file(folder / "readings.json"), "summary": summary}
    if create:
        store.write_json_atomic(path, {"commit": head, "analysis": analysis})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(analysis))
    return summary
