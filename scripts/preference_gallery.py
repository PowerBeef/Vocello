"""Test the frozen synthetic gallery on two further texts per identity using saved vectors only."""
from __future__ import annotations

import argparse
from collections import Counter, defaultdict
import json

import preference_followup as follow
from qc import multimodal, preference_enrollment, preference_evidence, store, voice_measure, wespeaker_cache
from qc.speech_cache import Cache, check, identity, locked

PRIOR = "dec17-pref-follow-01/observations.json"
VERIFIER = "dec16-verifier-01/comparison.json"
REGISTER = "dec16-register-01"
PROBE = "dec16-voices-02"
PINS = {**{name: value for name, value in follow.PINS.items()
           if name.startswith(REGISTER + "/") or name == VERIFIER},
        PRIOR: "37723f9bcbf788d4a0a54543c28348b00d53e111b99acade954d84ea4b5b07bb",
        PROBE+"/plan.json": "3e70d2614de4a2884fe85124dfa672c6d8ee354c4ae0d25ddfe2a772ea205216",
        PROBE+"/voices/analysis.json": "f62ab556f0f3e43c670415cb03682184b596a3461a7408ffd5d31376d3787a82"}


def archived_vectors(root, verifier: dict) -> dict:
    """Rebuild the exact ordered index. No public audio is opened and no vectors are refit."""
    path = root/"dec16-speakers-03/speaker-controls.json"
    check(path.absolute() == path.resolve())
    controls = store.read_json(path)["analysis"]
    check(identity(controls) == verifier["speakers"])
    hashes = {k for item in controls["trials"] for k in item["takes"]}
    for name in (REGISTER, PROBE, "dec16-short-01", "dec16-crossed-01", "dec16-references-01", "dec16-combined-01"):
        for stage in ("voices", "references", "reuse"):
            manifest = root/name/stage/"takes.json"
            if manifest.exists():
                check(manifest.absolute() == manifest.resolve())
                hashes.update(t["audioSHA256"] for t in store.load_takes(manifest)["takes"])
    pins = verifier["alternative"]
    vectors = root/"dec16-verifier-01/embeddings.f32"
    check(vectors.absolute() == vectors.resolve() and store.sha256_file(vectors) == pins["vectors"]
          and pins["count"] == len(hashes) and identity(sorted(hashes)) == pins["inputs"])
    return wespeaker_cache.read_vectors(vectors, dict.fromkeys(sorted(hashes), ""))


def classify(eligible: bool, probes: dict, prior: list) -> str:
    """Never promote an enrollment by ignoring an unobserved query or a rival acceptance."""
    check(set(probes) == {"neutral", "second"} and len(prior) in (0, 2))
    if not eligible:
        return "excluded"
    tests = [*probes.values(), *prior]
    if any("missing" in test for test in tests):
        return "incomplete"
    if any(not test["both"] for test in tests):
        return "unconfirmed"
    if any(test["rival"] for test in tests):
        return "rival"
    return "supported"


def evaluate(cache: Cache, root, docs: dict) -> dict:
    verifier = docs[VERIFIER]["analysis"]
    prior = docs[PRIOR]["record"]
    cut = verifier["summary"]["public"]["cutExclusive"]
    check(all(prior["verifier"][k] == verifier["alternative"][k]
              for k in ("model", "revision", "modelSHA256", "executed", "environments", "dimension")))
    vectors = archived_vectors(root, verifier)
    rows, stages = follow.retained(cache, root, docs, REGISTER)
    part = stages["voices"]
    check(identity(part["record"]) == verifier["sources"]["pitch"]["voices"])
    banks: dict[str, dict] = defaultdict(dict)
    seen = set()
    for row in rows:
        if row["mode"] != "custom" or row["cell"] not in ("plain", "second"):
            continue
        take = part["takes"][row["id"]]
        seen.add(take["text"])
        if row["cell"] == "second":
            banks[row["language"]][row["speaker"]] = (preference_evidence.vector(cache, take),
                                                       vectors[take["audioSHA256"]])
    check(len(banks) == 10 and all(len(bank) == 9 for bank in banks.values()))
    rows, stages = follow.retained(cache, root, docs, PROBE)
    part = stages["voices"]
    check(identity(part["record"]) == verifier["sources"]["main"]["voices"])
    observations: dict[str, dict] = defaultdict(dict)
    distinct: dict[str, set] = defaultdict(set)
    for row in rows:
        if row["stage"] != "voices" or row["mode"] != "custom" or row["cell"] not in ("neutral", "second"):
            continue
        lang, label, side = row["language"], row["speaker"], row["cell"]
        key = f"register-{lang}-{label}"
        check(side not in observations[key] and row["text"] not in seen and row["text"] not in distinct[key])
        distinct[key].add(row["text"])
        if row["id"] not in part["takes"]:
            check(part["outcomes"][row["id"]]["outcome"] == "refused")
            observations[key][side] = {"missing": "refused"}
            continue
        take = part["takes"][row["id"]]
        query = (preference_evidence.vector(cache, take), vectors[take["audioSHA256"]])
        observations[key][side] = preference_enrollment.trial(query, banks[lang], label, 9,
                                                              (cut["primary"], cut["secondary"]))
    speakers = prior["speakers"]
    check(len(observations) == 90 and set(observations) == {k for k in speakers["pairs"] if k.startswith("register-")})
    decisions = {}
    for key, tests in observations.items():
        extra = [q for q in speakers["queries"].values() if q.get("pair") == key]
        decisions[key] = classify(speakers["pairs"][key]["eligible"], tests, extra)
    return dict(probes=observations, decisions=decisions, sources=PINS, signals=identity(cache.digests), schema=1,
                diagnosticOnly=True, perceivedIdentity="NOT_ASSESSED")


def run(layout: store.Layout, session: str, create: bool) -> dict:
    root = multimodal.multimodal_root(layout)
    folder = multimodal.session_dir(layout, session)
    path = folder/"gallery.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if create else path.is_file()))
    with locked(layout) as head:
        docs = {}
        for name, digest in PINS.items():
            src = root/name
            check(src.resolve() == src.absolute() and store.sha256_file(src) == digest)
            docs[name] = store.read_json(src)
        record = evaluate(Cache(layout, voice_measure.EVALUATORS), root, docs)
        if create:
            folder.mkdir(mode=0o700, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "record": record})
        else:
            check(identity(store.read_json(path)["record"]) == identity(record))
        return dict(counts=Counter(record["decisions"].values()), diagnosticOnly=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("record", "replay"))
    parser.add_argument("--session", required=True)
    args = parser.parse_args()
    print(json.dumps(run(store.Layout(), args.session, args.action == "record"), sort_keys=True))
