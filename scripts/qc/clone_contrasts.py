"""Frozen, local Clone contrasts. Only pinned public corpus inputs are eligible."""

from __future__ import annotations

from collections import Counter
import json
import math
from pathlib import Path

import quality_screen as screen
from qc import clone_support, fidelity, multimodal, speech_support, store, text_coverage
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import ROLES, Cache, check, identity, locked

# One-based indices from the exploratory diagnosis, with one same-language
# control per implicated voice. Keep the missing second #92 in the denominator.
TARGETS = (1, 4, 25, 29, 32, 62, 75, 89, 90, 92, 95, 192)
REFERENCE_ROLES = ("asrA", "asrB", "phones", "phonesB", "pitchA", "pitchB")
TAKE_ROLES = (*ROLES, "pitchA", "pitchB")


def _source_checks(specs: list[dict]) -> None:
    check(len(specs) == 192)
    for match in ((4, 62), (75, 90, 95), (25, 92, 192)):
        check(len({(specs[i-1]["language"], specs[i-1]["text"]) for i in match}) == 1)
    for match in ((1, 4), (29, 32), (89, 90, 92)):
        check(len({specs[i-1]["voice"] for i in match}) == 1 and not specs[match[0]-1]["crossLanguage"])
    check(sum(s["text"] == specs[31]["text"] for s in specs) == 1)


def _references(layout: store.Layout, run: str, voices: list[dict]) -> tuple[dict, dict, dict]:
    cache = Cache(layout, REFERENCE_ROLES)
    source, takes = cache.retained(run, "corpus-reference")
    check(len(takes) == len(voices) == len({t["audioSHA256"] for t in takes}) == 48)
    results, waveforms = {}, {}
    for n, (v, t) in enumerate(zip(voices, takes, strict=True), 1):
        p = Path(v["audio"])
        check(v["source"] in ("mls", "libritts-r", "aishell3-subset", "zeroth-korean")
              and p.resolve().is_relative_to(screen.CORPORA.resolve()) and not p.is_symlink()
              and str(p.resolve()) == t["audio"] and store.audio_sha256(p) == v["audioSHA256"] == t["audioSHA256"]
              and t["text"] == v["transcript"] and t["language"] == v["language"]
              and t["mode"] == "corpus-reference" and not t.get("reference") and not t.get("referenceSHA256"))
        x, hz = read_wav_mono_float(p)
        ev = cache.read(t, len(x) / hz)
        waveforms[v["voice"]] = ev
        results[v["voice"]] = {"index": n, **clone_support.recognition(t, len(x) / hz, ev),
                               **clone_support.edges(x, hz, ev)}
    return {**source, "cacheSHA256": identity(cache.digests)}, results, waveforms


def _evidence(root: Path) -> tuple[dict, dict, str]:
    data = root / "data"
    logs = sorted((data / "diagnostics/engine").glob("generations*.jsonl"))
    files = list(data.rglob("*.wav"))
    check(all(p.resolve() == p.absolute() for p in (*logs, *files)))
    records = [json.loads(line) for p in logs for line in p.read_text().splitlines()]
    by_seed = {r["requestReceipt"]["seed"]: r for r in records}
    check(len({r["generationID"] for r in records}) == len(records) == len(by_seed) == 192)
    return by_seed, {store.audio_sha256(p): p for p in files}, identity([store.sha256_file(p) for p in logs])


def _bound(spec: dict, outcome: dict, t: dict, voice: dict, files: dict, trims: dict, prompt_ids: dict) -> dict:
    r = t["requestReceipt"]
    raw = spec["text"]
    normalized = clone_support.verified_text(spec, r)
    key = r["normalizedReferenceAudioDigest"]
    original = r["referenceAudioDigest"]
    check(r["generationID"] == t["generationID"] and r["retryAttempt"] == 0
          and spec["crossLanguage"] == (spec["language"] != voice["language"])
          and r["seed"] == spec["seed"] == outcome["seed"] == r["samplingPolicy"]["effectiveSeed"]
          and r["language"] == spec["language"] and r["conditioningMode"] == "clone_transcript_backed"
          and original == voice["audioSHA256"] and original in files and key in files
          and r["referenceTranscriptDigest"] == store.sha256_text(voice["transcript"])
          and r["referenceTranscriptCharacters"] == len(voice["transcript"]))
    if key not in trims:
        x, hz = read_wav_mono_float(files[key])
        check(hz == 24_000)
        left, end = clone_support.trim_edges(x)
        trims[key] = {"estimatedLeadMS": round(left / 24, 3), "estimatedTailMS": round((len(x) - end) / 24, 3),
                      "estimatedFrames": math.ceil((end - left) / 1920)}
    info = {"cross": spec["crossLanguage"], "textChanged": normalized != raw,
            "targetResolved": r["finalModelLanguage"] == spec["language"], "transcriptBacked": True}
    if outcome["outcome"] != "generated":
        # arm_view binds terminal evidence and derives a refusal from a legacy failed row.
        check(outcome["outcome"] == "refused" and outcome.get("boundGenerationLimit") is True
              and outcome.get("boundRequest") == screen.parity.request_key(t)
              and t["finishReason"] == "failed"
              and outcome["reason"] == t["notes"]["nativeRuntimeFailureCode"] == "generation.incomplete")
        return {**info, "limit": True}
    check(outcome["generationID"].lower() == t["generationID"].lower()
          and key == outcome["referenceAudioDigest"] and t["finishReason"] == "eos"
          and int(t["notes"]["metal4ReferenceFrames"]) == trims[key]["estimatedFrames"])
    fingerprint = t["notes"]["metal4ReferenceSHA256"]
    check(bool(fingerprint) and prompt_ids.setdefault(original, (key, fingerprint)) == (key, fingerprint))
    return {**info, "limit": False, "trim": trims[key]}


def _tally(rows: list[dict]) -> dict:
    valid = [r for r in rows if not r["limit"]]
    eligible = [r for r in valid if r["usable"] == 2]
    grams = Counter()
    for row in eligible:
        grams.update(row["trigrams"])
    return {"planned": len(rows), "delivered": len(valid), "limits": len(rows) - len(valid),
            "differentResolvedLanguage": sum(r.get("targetResolved") is False for r in rows),
            "textChanged": sum(r.get("textChanged") is True for r in rows),
            "screenBothHigh": sum(r["screenHigh"] for r in valid),
            "screenSplit": sum(r["screenSplit"] for r in valid),
            "bothUsable": len(eligible), "excludedOrTruncated": len(valid) - len(eligible),
            "bothHigh": sum(min(r["rates"]) >= screen.GROSS_ERROR_RATE for r in eligible),
            "bothOther": sum(r["bothOther"] for r in eligible),
            "sameOther": sum(r["sameOther"] for r in eligible),
            "bothSource": sum(r["bothSource"] for r in eligible),
            "trigrams": dict(grams)}


def _collect(layout: store.Layout, name: str, references: str) -> tuple[dict, dict, dict]:
    root = screen.managed_output_path("QVOICE_ARTIFACTS_MACOS") / "quality-screen" / multimodal.validate_session_name(name)
    check(root.resolve() == root.absolute())
    study = screen.load_screen("metal4-parity-clone")
    plans = [screen.checked_plan(root / f"seed{n}/plan.json") for n in (40, 41)]
    for plan in plans:
        screen.require_parity_plan(study, plan)
    check(screen.same_takes_other_seeds(*plans))
    _source_checks(plans[0]["takes"])
    sources, enrollment, reference_outputs = _references(layout, references, plans[0]["voices"])
    voices = {v["voice"]: v for v in plans[0]["voices"]}
    asr = Cache(layout, ("asrA", "asrB"))
    receipts, rows, selected = [], [], []
    prompt_ids, pcm = {}, set()
    for plan, arm in zip(plans, ("base", "noise"), strict=True):
        seed = plan["seedSet"]
        base = root / f"seed{seed}"
        folder = base / "arms" / arm
        for file in (base / "plan.json", *(folder / f"{k}.json" for k in ("arm", "takes", "scores"))):
            check(file.resolve() == file.absolute())
        view = screen.arm_view(base, arm, plan)
        meta = view["arm"]
        check(meta["optimization"] == "-O" and not meta["dirtyPaths"] and meta["parity"])
        for r in view["rows"].values():
            if r["outcome"] == "generated":
                path = folder / r["wav"]
                check(path.resolve() == path.absolute() and path.resolve().is_relative_to(folder))
        inputs = screen.scoring_inputs(folder, arm, plan, view["rows"])
        scores, _, runners = screen.cached_scores(inputs, True)
        check(scores == view["scores"] and runners == view["runners"])
        lookup = {v["takeID"]: v for v in inputs}
        logs, files, digest = _evidence(folder)
        trims = {}
        receipts.append({"plan": plan["planSHA256"], "telemetry": digest, "commit": meta["commit"],
                         "binary": meta["executableSHA256"], "scores": store.sha256_file(folder / "scores.json")})
        for i, spec in enumerate(plan["takes"], 1):
            key, voice = spec["takeID"], voices[spec["voice"]]
            outcome = view["rows"][key]
            terminal = logs.pop(spec["seed"])
            obs = _bound(spec, outcome, terminal, voice, files, trims, prompt_ids)
            row = {**obs, "ordinal": i, "seedSet": seed, "reference": enrollment[spec["voice"]]["index"],
                   "french": spec["language"] == "french"}
            if not obs["limit"]:
                take = lookup.pop(key)
                pcm.add(outcome["pcmSHA256"])
                outputs = asr.read(take, outcome["durationSeconds"])
                info = clone_support.recognition(take, outcome["durationSeconds"], outputs, source=voice["language"])
                rates = [scores[key]["errorRate"][k] for k in screen.ASR_MODELS]
                row.update(info, screenHigh=min(rates) >= screen.GROSS_ERROR_RATE,
                           screenSplit=min(rates) < screen.GROSS_ERROR_RATE <= max(rates))
                if i in TARGETS:
                    selected.append(dict(take, takeID=f"case-{seed}-{i}", cell="clone-contrast"))
            rows.append(row)
        check(not logs and not lookup)
    check(len(pcm) == 383 and len(prompt_ids) == 48 and len(selected) == len({t["token"] for t in selected}) == 23
          and [(r["seedSet"], r["ordinal"]) for r in rows if r["limit"]] == [(41, 92)]
          and len({(r["commit"], r["binary"]) for r in receipts}) == 1)
    groups = {name: _tally([r for r in rows if r["cross"] == cross and (not fr or r["french"])])
              for name, cross, fr in (("cross", True, False), ("same", False, False),
                                      ("frenchCross", True, True), ("frenchSame", False, True))}
    evidence = {"schema": "vocello.qc.clone-contrasts/1", "neverGates": True,
                "selection": "development-only", "independentEvaluation": "NOT_ASSESSED",
                "receipts": receipts, "source": sources, "references": list(enrollment.values()),
                "cacheSHA256": identity(asr.digests), "cohorts": groups, "attempts": rows,
                "unmatchedScripts": [32], "accent": "NOT_ASSESSED"}
    manifest = {"schema": store.TAKES_SCHEMA, "source": "clone-contrasts", "takes": selected}
    return evidence, manifest, reference_outputs


def _report(layout: store.Layout, run: str, manifest: dict, refs: dict, *,
            reference_languages: dict | None = None) -> dict:
    cache = Cache(layout, TAKE_ROLES)
    lane = "clone-isolation" if reference_languages is not None else "clone-contrasts"
    if reference_languages is not None and manifest.get("source") == "clone-speaker":
        lane = "clone-speaker"
    source, takes = cache.retained(run, lane)
    check(takes == manifest["takes"])
    results = []
    for t in takes:
        x, hz = read_wav_mono_float(t["audio"])
        audio = cache.read(t, len(x) / hz)
        reference = refs[t["voice"]]
        aq = speech_support.acoustic(x, hz, audio)
        result = text_coverage.compare(t["text"], t["language"], len(x) / hz, audio)
        pitch = fidelity.pitch_section((audio.get("pitchA"), audio.get("pitchB")),
                                       (reference.get("pitchA"), reference.get("pitchB")))
        recognition = (clone_support.recognition(t, len(x) / hz, audio, source=reference_languages[t["voice"]])
                       if reference_languages is not None else {})
        results.append({**recognition, "id": t["takeID"], "content": result, "speaker": aq["speaker"],
                        "seconds": aq["durationSeconds"], "pitch": pitch,
                        "wholeSimilarity": fidelity.similarity(audio["speaker"].get("whole"),
                                                               audio["speaker"].get("reference")),
                        "onset": {k: audio[k]["phones"][0]["start"] if aq["tracks"][k] else None
                                  for k in ("phones", "phonesB")}, "tracks": aq["tracks"]})
    return {"manifestSHA256": identity(manifest), "cacheSHA256": identity(cache.digests),
            "neverGates": True, "source": source, "results": results}


def analyze(layout: store.Layout, session: str, screen_name: str, references: str, run: str | None) -> dict:
    root = multimodal.session_dir(layout, session)
    check(not root.is_symlink() and root.resolve().is_relative_to(layout.private.resolve()))
    with locked(layout) as head:
        study, manifest, refs = _collect(layout, screen_name, references)
        binding = {"evidence": study, "manifestSHA256": identity(manifest)}
        if not run:
            root.mkdir(mode=0o700, exist_ok=False)
            store.write_json_atomic(root / "study.json", {"commit": head, **binding})
            store.write_json_atomic(root / "takes.json", manifest)
        else:
            check(all(not (root / p).is_symlink() for p in ("study.json", "takes.json", "report.json")))
            saved = store.read_json(root / "study.json")
            check(all(identity(saved[k]) == identity(v) for k, v in binding.items())
                  and store.load_takes(root / "takes.json") == manifest)
            report = _report(layout, run, manifest, refs)
            path = root / "report.json"
            if path.exists():
                check(identity(store.read_json(path)["report"]) == identity(report))
            else:
                store.write_json_atomic(path, {"commit": head, "report": report})
    return {"neverGates": True, "step": "report" if run else "prepare", "cohorts": study["cohorts"],
            "selected": len(manifest["takes"]), "referenceEdges": dict(Counter(
                r["edges"] for r in study["references"])), "independentEvaluation": "NOT_ASSESSED"}
