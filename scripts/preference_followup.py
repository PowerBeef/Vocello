"""Reproduce four bounded follow-ups on the fixed December preference pilot. Local diagnostics only."""
from __future__ import annotations

import argparse
from collections import Counter
import json

from qc import multimodal, preference_enrollment as enrollment, preference_evidence as evidence
from qc import preference_probes as probes, store, voice_matrix, voice_measure, voice_render, wespeaker_cache
from qc.speech_cache import Cache, check, identity, locked

# Bind the complete studies before allowing even the local verifier to see generated audio.
PINS = {
    "dec17-pref-controls-01/challenge.json": "5f21f4b2ad12c15a0ec1ad3dcba76e0042d8702edb826d67e1603dd3f8635497",
    "dec16-verifier-01/comparison.json": "b22d8685bd79d3613a3dff94011974945eaaadf90bb36b1c7c38322a909aacf3",
    "dec16-register-01/plan.json": "cc22ec74746d6297bd1d597f40c26e9994b32dcbdb9c70b0222938f291638844",
    "dec16-register-01/voices/analysis.json": "3bd1e289008df419f8767d457716b728b88f75d13d779f86020e78945ca49de3",
    "dec17-pref-01/plan.json": "3f02bf347215f06ce5de9027a68f95d418a4092eb9478aa99ba23e0da922740c",
    "dec17-pref-01/result.json": "d5750974a9c769ebc64516ddd1b3351f96ec0dc26ad329fda5bb40b9740eb07d",
    "dec17-pref-01/references/analysis.json": "2db9152729ff69fc9c3d40c101dfd8180e7d6de472ca2f3f589f752c3074353d",
    "dec17-pref-01/voices/analysis.json": "ed0867487c17719b530ee4dfbf1614af6fa4df3355584ecb63dad66dba80d502",
    "dec17-pref-01/reuse/analysis.json": "2041de818b5dabd831ea22c94a1a0795addf73c065b1372705eae36183ac8f8f",
}


def retained(cache: Cache, root, docs: dict, name: str) -> tuple:
    saved = docs[name+"/plan.json"]
    plan = saved["plan"]
    pilot = name == "dec17-pref-01"
    rows = [r for r in plan["draws"] if r.get("slot", 0) <= 2]
    stages, refs, picks = {}, {}, {}
    for stage in (("references", "voices", "reuse") if pilot else ("voices",)):
        record = docs[f"{name}/{stage}/analysis.json"]["record"]
        meta, manifest = cache.retained(record["run"], voice_matrix.LANE)
        check(record["sources"] == meta["documentsSHA256"] and record["runners"] == cache.runners
              and record["plan"] == identity(plan) and not record["runnerFailures"] and not record["errors"]
              and record["render"] == store.sha256_file(root/name/stage/"render.json"))
        outcomes, takes = voice_render.retained(root/name, stage, rows, saved["pins"],
                                                picks if stage == "reuse" else {}, refs)
        check(manifest == list(takes.values()) and set(record["measurements"]) == set(outcomes))
        stages[stage] = dict(outcomes=outcomes, takes=takes, record=record)
        if stage == "references":
            refs = takes
            picks = evidence.selections(rows, record["measurements"])
    return rows, stages


def jobs(layout: store.Layout, panels: dict, plans: dict) -> dict:
    selected = {}
    for source, stages in panels.items():
        ids = {r["id"] for r in plans[source] if
               (source == "register" and r["mode"] == "custom" and r["cell"] in ("plain", "second")) or
               (source == "pilot" and (r["stage"] == "references" or (r.get("slot") and
                (r["mode"] == "clone" or (r["mode"] == "custom" and r["cell"] == "0")))))}
        selected[source] = {stage: dict(v, takes={k: t for k, t in v["takes"].items() if k in ids})
                            for stage, v in stages.items()}
    return wespeaker_cache.inputs(layout, [], selected)


def run(layout: store.Layout, session: str, create: bool) -> dict:
    root = multimodal.multimodal_root(layout)
    folder = multimodal.session_dir(layout, session)
    path = folder/"observations.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout, operation="speaker-comparison" if create else "cache-only") as head:
        docs = {}
        for name, digest in PINS.items():
            src = root/name
            check(src.resolve() == src.absolute() and store.sha256_file(src) == digest)
            docs[name] = store.read_json(src)
        challenge = docs["dec17-pref-controls-01/challenge.json"]["record"]
        controls = probes.controls(layout, root/"dec16-fleurs-01/study.json", challenge)
        print("Public controls complete", flush=True)
        cache = Cache(layout, voice_measure.EVALUATORS)
        plans, panels = {}, {}
        plans["pilot"], panels["pilot"] = retained(cache, root, docs, "dec17-pref-01")
        voices = panels["pilot"]["voices"]
        measures = voices["record"]["measurements"]
        groups = docs["dec17-pref-01/result.json"]["waves"]["1"]["groups"]
        phonetics = probes.phonetics(layout, cache, voices["takes"], measures, groups)
        pace = probes.pace(plans["pilot"], voices["takes"], measures, voices["outcomes"])
        print("Phone and pace contrasts complete", flush=True)
        plans["register"], panels["register"] = retained(cache, root, docs, "dec16-register-01")
        inputs = jobs(layout, panels, plans)
        cuts = docs["dec16-verifier-01/comparison.json"]["analysis"]["summary"]["public"]["cutExclusive"]
        check(cuts["primary"] == evidence.CUT)
        if create:
            folder.mkdir(mode=0o700, exist_ok=False)
        print("Speaker inputs", len(inputs), flush=True)
        vectors, pins = wespeaker_cache.verify(layout, "voice-engineering-dec16-01", folder, inputs, create=create)
        check(inputs == jobs(layout, panels, plans))
        speakers = enrollment.analyze(cache, vectors, panels, plans, (cuts["primary"], cuts["secondary"]))
        record = dict(schema=1, sources=PINS, verifier=pins, signals=identity(cache.digests), controls=controls,
                      contrasts=phonetics, pace=pace, speakers=speakers, human="NOT_ASSESSED", diagnosticOnly=True)
        if create:
            store.write_json_atomic(path, {"commit": head, "record": record})
        else:
            check(identity(store.read_json(path)["record"]) == identity(record))
        return {"controls": {k: v["support"] for k, v in controls["results"].items()},
                "contrasts": len(phonetics), "pace": Counter(p["direction"] for p in pace.values()),
                "pairs": len(speakers["pairs"]), "queries": len(speakers["queries"]), "diagnosticOnly": True}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("measure", "replay"))
    parser.add_argument("--session", required=True)
    args = parser.parse_args()
    print(json.dumps(run(store.Layout(), args.session, args.action == "measure"), sort_keys=True))
