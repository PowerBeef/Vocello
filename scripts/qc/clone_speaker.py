"""Transcript-backed, same-speaker Clone inputs. Fixed local development material only."""
from __future__ import annotations

from collections import Counter
from pathlib import Path
import unicodedata

import quality_screen as screen
from qc import clone_contrasts, clone_identity, clone_isolation, clone_support, multimodal, review_bridge, store
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

CONTRACT = "clone-speaker-v1.json"
SELECTION = (1, 8, 23)
ALTERNATE = ("alternate40", "alternate41")


def _text(value: str) -> str:
    return " ".join(unicodedata.normalize("NFC", value).split())


def _key(lang: str, text: str) -> str:
    return identity([lang, screen.normalized_units(text, lang)])


def _choose(original: dict, candidates: list, used: set, texts: set) -> list:
    """Select once by duration, without listening to or scoring any alternatives."""
    check(original["speaker"] and original["language"] in ("english", "german"))
    eligible = []
    for row in candidates:
        if (any(row[k] != original[k] for k in ("speaker", "language", "split", "sampleRate", "gender"))
                or row["clipID"] == original["clipID"] or row["wavSHA256"] in used
                or row.get("duplicates") or row["clippedSamples"] or not (row["text"] or "").strip()
                or not 10 <= row["durationSeconds"] <= 20):
            continue
        digest = _key(row["language"], _text(row["text"]))
        if digest not in texts:
            eligible.append((abs(row["durationSeconds"] - original["durationSeconds"]), row["wavSHA256"], digest, row))
    picks = []
    for _, sha, digest, row in sorted(eligible, key=lambda x: x[:2]):
        if sha in used or digest in texts:
            continue
        used.add(sha)
        texts.add(digest)
        picks.append(row)
        if len(picks) == 2:
            return picks
    raise multimodal.MultimodalError("missing an eligible same-speaker enrollment and independent anchor")


def _voice(layout: store.Layout, folder: Path, row: dict, corpus: str, name: str) -> dict:
    path = folder / row["wavPath"]
    check(path == multimodal.validate_audio_source(layout, path, take=row)
          and path.is_relative_to(folder) and folder.resolve().is_relative_to((screen.CORPORA / corpus).resolve())
          and store.audio_sha256(path) == row["wavSHA256"])
    pcm, hz = read_wav_mono_float(path)
    check(hz == row["sampleRate"] and len(pcm) == row["samples"] and abs(len(pcm) / hz - row["durationSeconds"]) <= 0.001)
    return {"voice": name, "language": row["language"], "clipID": row["clipID"], "source": corpus,
            "audio": str(path), "audioSHA256": row["wavSHA256"], "seconds": row["durationSeconds"],
            "sampleRate": hz, "transcript": _text(row["text"])}


def _select(layout: store.Layout, plan: dict) -> tuple[dict, dict, dict]:
    control = store.read_json(layout.config / "thresholds-v2.json")["controls"]
    check(len(control["runs"]) == 1)
    cache = Cache(layout, ("asrA", "asrB"))
    _, excluded = cache.retained(control["runs"][0], "controls")
    check(len(excluded) == control["takes"] == 1600)
    used = {t["audioSHA256"] for t in excluded + plan["voices"]}
    texts = {_key(t["language"], t["text"]) for t in excluded + plan["takes"]}
    texts.update(_key(v["language"], v["transcript"]) for v in plan["voices"])
    evidence, alternates, pairs = [], {}, []
    for i in SELECTION:
        ref = plan["voices"][i - 1]
        corpus = ref["source"]
        check(corpus == ("mls" if i == 23 else "libritts-r"))
        folder, clips = screen.corpus_clips(corpus)
        original, = [c for c in clips if c["clipID"] == ref["clipID"]]
        name = ref["voice"]
        check(_voice(layout, folder, original, corpus, name) == ref)
        donor, anchor = _choose(original, clips, used, texts)
        alt = _voice(layout, folder, donor, corpus, name + "-alternate")
        hold = _voice(layout, folder, anchor, corpus, name + "-anchor")
        alternates[name] = alt
        evidence.append(identity([{k: c[k] for k in ("speaker", "clipID", "wavSHA256", "durationSeconds",
                                                       "language", "split", "text", "sampleRate")}
                                  for c in (original, donor, anchor)]))
        tag = f"source-{i}"
        pairs.append({"takeID": tag, "token": store.take_token("clone-source", tag), "audio": alt["audio"],
                      "audioSHA256": alt["audioSHA256"], "mode": "corpus-reference", "cell": "same-speaker",
                      "voice": alt["voice"], "language": alt["language"], "text": alt["transcript"],
                      "reference": hold["audio"], "referenceSHA256": hold["audioSHA256"],
                      "referenceText": hold["transcript"], "family": tag})
    proof = {"controlDigest": control["digest"],
             "exclusionSHA256": identity(sorted((t["audioSHA256"], _key(t["language"], t["text"])) for t in excluded)),
             "selectionSHA256": identity(evidence)}
    return alternates, {"schema": store.TAKES_SCHEMA, "source": "clone-source", "takes": pairs}, proof


def _cells(pilot: list, alternates: dict) -> list:
    cells = list(pilot[:3])
    check([name for name, _, _ in cells] == ["base", "repeat", "noise"])
    for (original, mode, entries), name in zip((cells[0], cells[2]), ALTERNATE, strict=True):
        check(original in clone_identity.ORIGINAL and mode == clone_isolation.TEXT)
        rows = []
        for entry in entries:
            request = entry["request"]
            donor = alternates[request["voice"]]
            check(request["referenceLanguage"] == donor["language"] and
                  entry["reference"]["audioSHA256"] != donor["audioSHA256"])
            rows.append(dict(entry, request=dict(request, voice=donor["voice"]),
                             reference={k: donor[k] for k in ("audioSHA256", "transcript", "clipID", "source")}))
        cells.append((name, mode, rows))
    check(len(alternates) == 3 and all(len(rows) == 7 for _, _, rows in cells))
    return cells


def _input_holds(row: dict) -> list[str]:
    holds = []
    if row["usable"] != 2 or any(x > 0.25 for x in row["rates"]) or any(row["truncated"]):
        holds.append("text")
    if True not in row["identifiedTarget"] or False in row["identifiedTarget"]:
        holds.append("language")
    tracks = [row.get("phones", {}).get(k) for k in ("phones", "phonesB")]
    pitch = [row.get("voicedAfterSeconds", {}).get(k) for k in ("pitchA", "pitchB")]
    if (row["edges"] != "whole" or any(not t or t["confidentAfter"] is None for t in tracks)
            or None in pitch):
        holds.append("coverage")
    elif all(t["confidentAfter"] >= 2 for t in tracks) and all(p >= 0.2 for p in pitch):
        holds.append("late")
    return holds


def _eligible(row: dict) -> list[str]:
    holds = _input_holds(row)
    if row["margin"] <= 0:
        holds.append("anchor")
    return holds


def _sources(layout: store.Layout, run: str, manifest: dict) -> tuple[dict, dict, dict]:
    cache = Cache(layout, clone_contrasts.TAKE_ROLES)
    source, takes = cache.retained(run, "clone-source")
    check(takes == manifest["takes"] and len(takes) == 3)
    rows, outputs, anchors = {}, {}, {}
    for t in takes:
        x, rate = read_wav_mono_float(t["audio"])
        ev = cache.read(t, len(x) / rate)
        name = t["voice"]
        check(set(ev) == set(clone_contrasts.TAKE_ROLES) and name not in outputs)
        outputs[name] = ev
        anchors[name] = ev["speaker"]["reference"]
        rows[name] = {**clone_support.recognition(t, len(x) / rate, ev), **clone_support.edges(x, rate, ev)}
    check(len({identity(v) for v in anchors.values()}) == 3)
    for name, row in rows.items():
        similarities = {k: clone_identity._similarity(outputs[name]["speaker"]["whole"], a)
                        for k, a in anchors.items()}
        own = similarities.pop(name)
        row["margin"] = own - max(similarities.values())
        row["heldFor"] = _eligible(row)
    return {**source, "cacheSHA256": identity(cache.digests)}, rows, outputs


def _prepare(layout: store.Layout, directory: str) -> tuple:
    study, pilot, plans, arms, controls = clone_isolation.design(layout, directory)
    alt, manifest, proof = _select(layout, plans[40])
    cells = _cells(controls, alt)
    rule = store.read_json(layout.config / CONTRACT)
    check(rule["schema"] == "vocello.qc.clone-speaker/1" and rule["neverGates"] is True
          and rule["pilot"] == clone_isolation.CONTRACT and
          rule["binding"] == {**proof, "requestsSHA256": review_bridge.fingerprint(layout, cells)["requestsSHA256"],
                              "pilotSHA256": identity(pilot)})
    return rule, study, pilot, plans, arms, alt, manifest, cells


def _filtered(cells: list, rows: dict) -> list:
    allowed = {name for name, row in rows.items() if not row["heldFor"]}
    result = list(cells[:3])
    if allowed:
        for name, mode, entries in cells[3:]:
            subset = [e for e in entries if e["request"]["voice"] in allowed]
            check({e["request"]["voice"] for e in subset} == allowed)
            result.append((name, mode, subset))
    return result


def _changes(pairs: list) -> dict:
    if not pairs:
        return {"plannedPairs": 0}
    shared = [(a, b) for a, b in pairs if a["outcome"] == b["outcome"] == "generated"]
    reliable = [(a, b) for a, b in shared if a["usable"] == b["usable"] == 2]
    def change(field: str) -> dict:
        return clone_identity._change([b[field] - a[field] for a, b in shared
                                       if a[field] is not None and b[field] is not None])
    return {**clone_isolation._paired(pairs), "sharedUncapped": len(reliable),
            "edits": [clone_identity._change([b["rates"][i] - a["rates"][i] for a, b in reliable]) for i in (0, 1)],
            "seconds": change("duration"), "own": change("wholeSimilarity"), "anchor": change("anchorSimilarity"),
            "worstSupported": change("worst"), "newAnchorLoss": sum(a["anchorFirst"] and not b["anchorFirst"]
                                                                    for a, b in shared)}


def _report(layout: store.Layout, run: str, references: str, alt: dict, evidence: dict, pilot: dict,
            voices: list, obs: list, manifest: dict, digest: str) -> dict:
    source, _, refs = clone_contrasts._references(layout, references, voices)
    languages = {v["voice"]: v["language"] for v in [*voices, *alt.values()]}
    meta, rows = clone_isolation._measure(layout, run, manifest, {**refs, **evidence}, languages, obs)
    by_id = {r["id"]: r for r in rows}
    check(len(by_id) == len(rows))
    original = {k: v["voice"] for k, v in alt.items()}
    anchors = {k: v["speaker"]["reference"] for k, v in evidence.items()}
    samples = {k: v["speaker"]["whole"] for k, v in evidence.items()}
    cache = Cache(layout, ("asrA", "asrB", "speaker"))
    for take in manifest["takes"]:
        item = by_id[take["takeID"]]
        ev = cache.read(take, item["duration"], roles=("speaker",))["speaker"]
        voice = take["voice"]
        donor = original.get(voice, voice)
        check(donor in anchors)
        if voice == donor:
            check(ev["reference"] == samples[donor])
        score = {k: clone_identity._similarity(ev["whole"], x) for k, x in anchors.items()}
        own = score.pop(donor)
        worst = ((item.get("speaker") or {}).get("worstSupported") or {}).get("similarity")
        item.update(anchorSimilarity=own, anchorFirst=own > max(score.values()), worst=worst)
    comparisons = {}
    for group in ("targets", "control"):
        pairs = []
        for n in pilot[group]:
            for a, b in zip(clone_identity.ORIGINAL, ALTERNATE, strict=True):
                if f"{b}-{n}" in by_id:
                    pairs.append((by_id[f"{a}-{n}"], by_id[f"{b}-{n}"]))
        comparisons[group] = {**_changes(pairs), "registered": 2 * len(pilot[group])}
    check(sum(g["plannedPairs"] for g in comparisons.values()) + 14 == len(rows))
    return {**meta, "observationsSHA256": digest, "referenceSource": source, "anchorCacheSHA256": identity(cache.digests),
            "rows": rows, "comparisons": comparisons, "independentEvaluation": "NOT_ASSESSED", "adoption": "not-applicable"}


def analyze(layout: store.Layout, args) -> dict:
    step = args.step
    choices = getattr(args, "choices", False)
    mode = getattr(args, "compare_mode", None)
    check(not (choices and mode) and (not (choices or mode) or step == "report"))
    check((step == "plan") == (args.session is None)
          and (step in ("plan", "sources")) == (args.sources is None)
          and (step == "report") == bool(args.run) == bool(args.references))
    render = step == "render"
    with locked(layout, operation="clone-isolation" if render else "cache-only") as head:
        rule, study, pilot, plans, arms, alt, manifest, cells = _prepare(layout, args.screen)
        summary = {"step": step, "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                   "speakers": len(alt), "pilotPairs": len(plans[40]["takes"]), "maximumAttempts": 35}
        if step == "plan":
            return summary
        root = multimodal.session_dir(layout, args.session)
        inputs = multimodal.session_dir(layout, args.session + "-inputs")
        source = inputs / "takes.json"
        binding = inputs / "protocol.json"
        check(root.resolve() == root.absolute() and inputs.resolve() == inputs.absolute()
              and not source.is_symlink() and not binding.is_symlink())
        registration = {"selectionSHA256": identity(rule), "manifestSHA256": identity(manifest)}
        if step == "sources":
            check(not root.exists())
            inputs.mkdir(parents=True, mode=0o700, exist_ok=False)
            store.write_json_atomic(source, manifest)
            store.write_json_atomic(binding, registration)
        check(store.read_json(source) == manifest and store.read_json(binding) == registration)
        if step == "sources":
            return summary
        receipt, rows, outputs = _sources(layout, args.sources, manifest)
        cells = _filtered(cells, rows)
        allowed = {name: v for name, v in rows.items() if not v["heldFor"]}
        summary.update(eligible=len(allowed), sourceChecks=[{"holds": v["heldFor"], "rates": v["rates"],
                       "edges": v["edges"]} for v in rows.values()], additional=sum(len(r) for _, _, r in cells[3:]))
        if step == "preflight":
            return summary
        check(bool(allowed))
        context = {**registration, "sourceEvidence": identity([receipt, rows])}
        voices = {v["voice"]: v for v in alt.values() if v["voice"] in allowed}
        observations, takes, digest = clone_isolation._observe(layout, root, study, context, cells, plans, arms, head,
                                                               render=render, same_speaker=voices)
        main = [r for r in observations if r["arm"] != "repeat"]
        enrolled = {r["enrollmentSHA256"] for r in observations}
        delivered = {r["enrollmentSHA256"] for r in observations if r["outcome"] == "generated"}
        conditioning = clone_identity._conditioning(root, cells, expected_references=len(enrolled),
                                                   expected_prompts=len(delivered))
        summary.update(outcomes=dict(Counter(r["outcome"] for r in main)), observationsSHA256=digest,
                       conditioning=conditioning)
        if step == "report":
            report = _report(layout, args.run, args.references, alt, outputs, pilot, plans[40]["voices"],
                             observations, takes, digest)
            report["conditioning"] = conditioning
            path = root / "report.json"
            if mode:
                check(not path.is_symlink() and path.is_file())
            if not path.exists():
                store.write_json_atomic(path, {"commit": head, "report": report})
            check(identity(store.read_json(path)["report"]) == identity(report))
            summary["comparisons"] = report["comparisons"]
            if mode:
                from qc import clone_modes
                summary["modes"] = clone_modes.replay(
                    layout, head, args.screen, args.references, (mode[0], mode[1]),
                    plans[40], pilot, alt, outputs, report, takes)
            if choices:
                from qc import clone_choices
                summary["selection"] = clone_choices.compare(
                    layout, args.screen, args.references, plans[40], pilot, alt, rows, outputs, report, takes)
        return summary
