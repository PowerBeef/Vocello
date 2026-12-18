"""Ordered, time-bounded Japanese reading and enrollment experiment. Synthetic evaluation only."""
from __future__ import annotations

import argparse
from collections import Counter
import json
import signal
import time

import audio_qc_script_pool as pool
import preference_pilot as pilot
from qc import japanese_fresh as study, multimodal, review_reserve as reserve, runtime, store
from qc import voice_measure, voice_render, wespeaker_cache
from qc.speech_cache import Cache, check, identity, locked

NAME = "japanese-fresh"
LIMIT = 720
SOURCE = "japanese-dec17-fresh-01"


def fresh(layout, readings: list) -> dict:
    blocked, frame = reserve._frame(layout, reserve.contract(layout))
    blocked.update(reserve._compact(t["text"], t["language"]) for t in frame)
    manifests, exposed, _ = reserve._archive(layout, None)
    blocked.update(exposed)
    blocked.update(pool.legacy_texts(store.read_json(layout.root / "config/language-bench-corpus.json")))
    plans = []
    for path in multimodal.multimodal_root(layout).glob("*/plan.json"):
        check(path.resolve() == path.absolute())
        plan = store.read_json(path).get("plan")
        if isinstance(plan, dict):
            plans.append(store.sha256_file(path))
            for r in plan.get("draws", []):
                if r.get("text") and r.get("language") == "japanese":
                    blocked.add(reserve._compact(r["text"], "japanese"))
    keys = {reserve._compact(r["text"], "japanese") for r in readings}
    check(len(keys) == 12 and not blocked.intersection(keys))
    return {"manifests": manifests, "plans": sorted(plans)}


def read_inputs(layout, rule: dict) -> dict:
    path = layout.private / SOURCE / "inputs.json"
    check(path.absolute() == path.resolve() and store.sha256_file(path) == rule["inputsSHA256"])
    data = store.read_json(path)
    prior = multimodal.session_dir(layout, "dec17-pref-japanese-01") / "japanese.json"
    check(prior.absolute() == prior.resolve() and store.sha256_file(prior) == data["prior"]
          and runtime.environment_identity(layout, "onnx") == data["reader"])
    check(len({tuple(r["phones"]) for r in data["readings"]}) == 12)
    return data


def evaluate(layout, session: str, create: bool, head: str, start: float, *, audit: bool = False) -> dict:
    check(not (create and audit))
    rule = store.read_json(layout.root/"config/quality-screens.json")["diagnostics"][NAME]
    check(rule["name"] == NAME and rule["version"] == 1 and rule["seconds"] == LIMIT)
    data = read_inputs(layout, rule)
    folders = {k: multimodal.session_dir(layout, session+"-"+k) for k in ("challenge", "gallery")}
    check(all(d.resolve() == d.absolute() and (not d.exists() if create else d.is_dir()) for d in folders.values()))
    frozen = folders["challenge"]/"study.json"
    check(frozen.absolute() == frozen.resolve())
    if create:
        source = fresh(layout, data["readings"])
        pins = voice_render.build(layout, head)[1]
        check(sum(len(study.requests(data, rule, k)) for k in folders) == 74)
        for name, folder in folders.items():
            plan = dict(draws=study.requests(data, rule, name), evaluationOnly=True, neverGates=True,
                        source=source, rule=rule, phase=name)
            folder.mkdir(mode=0o700, exist_ok=False)
            store.write_json_atomic(folder/"plan.json", dict(plan=plan, pins=pins))
    results, panels, count = {}, {}, 0

    def progress():
        nonlocal count
        count += 1
        if count == 11:
            elapsed = time.monotonic() - start
            print("First ten requests in", round(elapsed, 1), "seconds", flush=True)
            check(elapsed * 74 / 10 < LIMIT)

    for name, folder in folders.items():
        check(not (folder/"plan.json").is_symlink())
        saved = store.read_json(folder/"plan.json")
        plan = saved["plan"]
        draws = plan["draws"]
        check(plan["rule"] == rule and plan["phase"] == name and draws == study.requests(data, rule, name))
        if name == "gallery":
            check(saved["pins"] == results["challenge"]["build"])
        records, takes, analysis = pilot.stage(layout, folder, "voices", draws, saved["pins"], plan,
                                                {}, {}, create, progress)
        repeated = study.repeats(draws, records)
        check(sum(repeated.values()) == (4 if name == "challenge" else 2))
        cache = Cache(layout, voice_measure.EVALUATORS)
        item = dict(build=saved["pins"], plan=identity(saved), run=analysis["run"], analysis=identity(analysis),
                    repeats=repeated, outcomes=dict(Counter(r["outcome"] for r in records.values())))
        scores = analysis["measurements"]
        if audit:
            panels[name] = draws, takes, scores, records
        if name == "challenge":
            observations = study.challenge(cache, data, draws, takes, scores, records)
            item.update(rows=observations, summary=dict(Counter(r["outcome"] for r in observations.values())))
        else:
            stages = {"study": {"voices": {"outcomes": records, "takes": takes}}}
            jobs = wespeaker_cache.inputs(layout, [], stages)
            vectors, proof = wespeaker_cache.verify(layout, "voice-engineering-dec16-01", folder, jobs, create=create)
            check(jobs == wespeaker_cache.inputs(layout, [], stages))
            observations = study.gallery(cache, vectors, draws, takes, scores, records)
            item.update(rows=observations, verifier=proof,
                        summary={k: sum(r[k] for r in observations.values()) for k in ("stable", "eligible", "strict")})
        item["cache"] = identity(cache.digests)
        results[name] = item
        print(name, item["summary"], flush=True)
    record = dict(schema=1, phases=results, diagnosticOnly=True, perceivedQuality="NOT_ASSESSED")
    if create:
        store.write_json_atomic(frozen, dict(seconds=round(time.monotonic()-start, 2), record=record))
    else:
        check(identity(record) == identity(store.read_json(frozen)["record"]))
    if audit:
        return study.audit(Cache(layout, voice_measure.EVALUATORS), data, panels)
    return {k: dict(run=v["run"], repeats=v["repeats"], summary=v["summary"]) for k, v in results.items()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("collect", "replay", "audit"))
    parser.add_argument("--session", required=True)
    args = parser.parse_args()
    layout = store.Layout()
    create = args.action == "collect"

    def expire(*_):
        raise TimeoutError("Japanese diagnostic budget reached")

    with locked(layout, operation="voice-matrix" if create else "cache-only") as head:
        start = time.monotonic()
        if create:
            signal.signal(signal.SIGALRM, expire)
            signal.alarm(LIMIT)
        try:
            report = evaluate(layout, args.session, create, head, start, audit=args.action == "audit")
            print(json.dumps(report, sort_keys=True))
        finally:
            signal.alarm(0)


if __name__ == "__main__":
    main()
