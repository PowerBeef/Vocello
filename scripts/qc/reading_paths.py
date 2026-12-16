"""Compare complete passage orders on saved phone probabilities. No timing or ASR alignments.

Use one reading, the same reading twice and known competing passages. Differences in dictionary
paths, length and speaking rate affect these comparisons. Do not infer a defect or copied words.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path

from qc import features, multimodal, phones, regional_likelihood as ctc, repeat_controls as rc
from qc import repeated_reading as rr, sound_choices as sounds, store
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.reading-paths/2"
BINARY = ("once", "twice")
ORDER = (*BINARY, "other", "followed", "preceded")


def _paths(a: list[str], b: list[str] | None) -> dict[str, str]:
    """All orderings start from complete G2P readings. Empty or identical alternatives abstain."""
    text = "".join(a) if len(a) >= rr.MIN_UNITS else ""
    paths = {"once": text, "twice": text * 2}
    if b is not None:
        other = "".join(b) if len(b) >= rr.MIN_UNITS else ""
        if not other or not text or len({text, text * 2, other, text + other, other + text}) != len(ORDER):
            other = ""
        paths.update(other=other, followed=text + other if other else "", preceded=other + text if other else "")
    return paths


def _decision(masses: dict, keys: tuple[str, ...]) -> str:
    """Only a strict, shared preference on complete pairs is an observation."""
    votes = []
    for role in sounds.ROLES:
        view = masses[role]
        if any(view[k] is None for k in keys):
            return "missing"
        best, second = sorted(keys, key=view.__getitem__, reverse=True)[:2]
        votes.append(best if view[best] - view[second] > 1e-7 else "tie")
    return "tie" if "tie" in votes else votes[0] if len(set(votes)) == 1 else "split"


def _text(cache: Cache, ids: dict, row: dict) -> list[str]:
    lang = row["language"]
    target = features.g2p_cached(row["text"], lang, cache.layout, ids)
    return phones.normalize(target["phones"], keep_rhotics=True, language=lang) if target else []


def _item(cache: Cache, row: dict, paths: dict, earlier: str, *, compact: bool) -> dict:
    audio, rate = features.read_wav(row["audio"])
    digest = row["audioSHA256"]
    check(store.audio_sha256(row["audio"]) == digest)
    saved = cache.read(row, len(audio) / rate, roles=sounds.ROLES)
    scores, inputs = {}, {}
    for role in sounds.ROLES:
        packet, inputs[role] = ctc.saved(cache, role, digest, saved.get(role, {}), len(audio), rate)
        costs: dict[str, float | None] = dict.fromkeys(paths)
        if packet is not None:
            matrix, labels, folded = ctc.inputs(packet)
            for name, sequence in paths.items():
                if sequence:
                    costs[name] = ctc._mass(matrix, labels, folded, sequence, compact=compact)[0]
        scores[role] = costs
    return {"input": digest, "language": row["language"], "decoded": earlier,
            "binary": _decision(scores, BINARY), "order": _decision(scores, ORDER) if "other" in paths else None,
            "binding": identity([paths, scores, inputs])}


def _classify(rows: list[dict]) -> dict:
    paired = [r for r in rows if r.get("decoded") in ("both", "one", "neither") and r["binary"] != "missing"]
    return {"planned": len(rows), "binary": dict(Counter(t.get("binary", "excluded") for t in rows)),
            "orders": dict(Counter(t["order"] for t in rows if t.get("order") is not None)),
            "shared": len(paired), "decoded": sum(t["decoded"] == "both" for t in paired),
            "posterior": sum(t["binary"] == "twice" for t in paired),
            "joint": sum(t["decoded"] == "both" and t["binary"] == "twice" for t in paired)}


def _voices(cache: Cache, ids: dict, archive: dict, earlier: list, *, compact: bool) -> list[dict]:
    prior = {r["id"]: r for r in earlier}
    rows = []
    for stage in archive.values():
        for draw in stage["draws"]:
            key = draw["id"]
            item = {"id": key, "language": draw["language"], "mode": draw["mode"]}
            take = stage["takes"].get(key)
            if take:
                check(take["language"] == prior[key]["language"])
                rival = None
                if draw["mode"] == "clone":
                    ref = archive["references"]["takes"][stage["outcomes"][key]["reference"]]
                    check(ref["audioSHA256"] == take["referenceSHA256"])
                    rival = _text(cache, ids, ref)
                paths = _paths(_text(cache, ids, take), rival)
                item.update(_item(cache, take, paths, prior[key]["single"]["result"], compact=compact))
            else:
                item["excluded"] = prior[key]["excluded"]
            rows.append(item)
    check(len(rows) == len(prior))
    return rows


def _trials(cache: Cache, ids: dict, stage: dict, selected: list[dict], directory: Path,
            earlier: list[dict], singles: list[dict], *, compact: bool) -> dict:
    """Every arm sees the same hypotheses. Never use the intervention boundary or label to score."""
    trials = rc._stimuli(stage, directory, create=False, selected=selected)
    requests = {r["id"]: r for r in singles}
    paths = {i: _paths(_text(cache, ids, r["neutral"]), _text(cache, ids, r["second"]))
             for i, r in enumerate(selected)}
    groups: dict[str, list] = {k: [] for k in ("single", "copy", "retake", "foil")}
    for i, selection in enumerate(selected):
        key = selection["neutral"]["id"]
        trial = stage["takes"].get(key)
        prior = requests[key]
        if trial is None:
            groups["single"].append({"excluded": prior["excluded"]})
        else:
            groups["single"].append(_item(cache, trial, paths[i], prior["single"]["result"], compact=compact))
    for entry, previous in zip(trials, earlier, strict=True):
        check(all(entry[k] == previous[k] for k in ("group", "language", "arm")))
        bucket = groups[entry["arm"]]
        take = entry.get("item")
        if take is None:
            check(entry["excluded"] == previous["excluded"])
            bucket.append({"excluded": entry["excluded"]})
            continue
        check(take["audioSHA256"] == previous["sha"])
        bucket.append(_item(cache, take, paths[entry["group"]], previous["single"]["result"], compact=compact))
    check(all(len(v) == 20 for v in groups.values()))
    return groups


def analyze_locked(cache: Cache, ids: dict, parent: dict, folder: Path, held: list, comparisons: list, first: dict,
                   second: dict, original: list, fresh: list, session: str, head: str, *, record: bool) -> dict:
    target = multimodal.session_dir(cache.layout, session)
    path = target / "reading-paths.json"
    check(path.absolute() == path.resolve() and (not target.exists() if record else path.is_file()))
    schema, compact = ctc.revision(SCHEMA, path, create=record)
    trials, results = {}, {}
    for key, samples, stages, source, panel in (
            ("primary", original, first, "original", "voices"),
            ("additional", fresh, second, "additional", "pitch")):
        trials[key] = _trials(cache, ids, stages["voices"], samples, folder / key, parent[source], parent[panel],
                              compact=compact)
        results[key] = {arm: _classify(rows) for arm, rows in trials[key].items()}
    controls = []
    for row, prior in zip(held, comparisons, strict=True):
        check(row["audioSHA256"] == prior["input"])
        controls.append(_item(cache, row, _paths(_text(cache, ids, row), None), prior["single"]["result"],
                              compact=compact))
    voices = _voices(cache, ids, first, parent["voices"], compact=compact)
    pitch = _voices(cache, ids, second, parent["pitch"], compact=compact)
    check(len(controls) == 1141 and len(voices) == 620 and len(pitch) == 380 and
          identity(cache.digests) == parent["cache"])
    summary = {"trials": results, "controls": _classify(controls), "voices": _classify(voices), "pitch": _classify(pitch),
               "languages": {lang: _classify([r for r in controls if r["language"] == lang]) for lang in store.LANGUAGES},
               "binding": "observed-cache-bytes-not-runner-attested", "neverGates": True, "audibleLoop": "NOT_ASSESSED"}
    analysis = {"schema": schema, "prior": identity(parent), "controls": identity(controls), "trials": trials,
                "voices": voices, "pitch": pitch, "summary": summary}
    if record:
        target.mkdir(mode=0o700, parents=True, exist_ok=False)
        store.write_json_atomic(path, {"analysis": analysis, "commit": head})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(analysis))
    return summary
