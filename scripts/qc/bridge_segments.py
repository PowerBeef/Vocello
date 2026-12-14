"""Offline coverage of the frozen Korean bridge, including saved parts of refused projects."""

from __future__ import annotations

from collections import Counter
from pathlib import Path

import quality_screen as screen
from qc import bridge_analysis, long_form_spans, project_evidence, speech_support, store
from qc.multimodal import session_dir
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked


def _rebind(layout: store.Layout, directory: Path, probes: list[dict]):
    attempts, outcomes, takes, _ = bridge_analysis.verified_render(layout, directory)
    scores_path = directory / "scores.json"
    check(not scores_path.is_symlink())
    scores = {arm: screen.cached_scores(entries, True)[0] for arm, entries in takes.items()}
    bridge_analysis.verify_replay(store.read_json(scores_path), store.sha256_file(directory / "render.json"),
                                  screen.scoring_identities(True)[1], scores)
    by_audio = {t["audio"]: t for t in probes}
    check(bool(probes) and len(by_audio) == len(probes))
    projects, segments, assembled, repeats, bindings = [], [], [], [], []
    for arm, entries in takes.items():
        completed = {t["takeID"]: t for t in entries if t["cell"] == "korean-long"}
        check(bool(completed))
        # This bridge repeats the very same script under another base seed.
        template = next(iter(completed.values()))
        sibling = project_evidence.read_saved(Path(template["audio"]))
        plan = sibling.document["plan"]
        first = {}
        for ordinal, (item, row) in enumerate(zip(attempts, outcomes[arm], strict=True), 1):
            if item["case"] != "korean-long":
                continue
            request = item["request"]
            check(request["language"] == "korean" and request["text"] == template["text"])
            path = directory / arm / f"{ordinal:02d}.wav"
            saved = project_evidence.read_saved(path)
            kind = saved.snapshot["source"]
            spans = long_form_spans.bind(saved.document.get("plan", plan), request["text"], "korean",
                                         request["seed"], saved)
            complete = row["outcome"] == "generated"
            check(complete == (kind == "assembly"))
            saved_pcm = [(s["index"], s["pcmSHA256"]) for s in saved.snapshot["saved"]]
            signature = (row["outcome"], row.get("pcmSHA256"), saved_pcm)
            label = {"arm": arm, "seedSet": item["seedSet"]}
            bindings.append([arm, ordinal, saved.snapshot])
            if item["repeat"]:
                repeats.append({**label, "sameOutcomeAndPCM": first[item["seedSet"]] == signature})
                continue
            first[item["seedSet"]] = signature
            projects.append({**label, "outcome": row["outcome"], "source": kind,
                             "saved": len(saved.paths), "plannedFromSibling": len(spans) if not complete else None})
            if complete:
                check(len(spans) == row["segments"]["count"])
                pauses = long_form_spans.verify_assembly(saved, path)
                assembled.append((label, completed[row["takeID"]], spans, pauses))
            for index, audio in sorted(saved.paths.items()):
                span = spans[index]
                take = by_audio.pop(str(audio))
                check(take["audioSHA256"] == store.audio_sha256(audio) and take["text"] == span.text
                      and take["mode"] == request["mode"] and take["language"] == "korean"
                      and take["voice"] == request["voice"] and take["seed"] == span.seed
                      and "reference" not in take and "referenceSHA256" not in take)
                if kind == "recovery":
                    record = next(v for v in saved.snapshot["saved"] if v["index"] == index)
                    check(record["finishReason"] == take.get("finishReason"))
                if kind == "unindexed":
                    check(take.get("finishReason") is None)
                if complete:
                    reasons = row["segments"]["finishReasons"]
                    if len(reasons) == 1:
                        check(take.get("finishReason") in reasons)
                segments.append(({**label, "outcome": row["outcome"], "index": index,
                                  "binding": "inferred" if kind == "unindexed" else kind}, take))
    check(not by_audio)
    return projects, segments, assembled, repeats, identity(bindings)


def _analyze(layout: store.Layout, directory: Path, run: str) -> dict:
    cache = Cache(layout)
    source, probes = cache.retained(run, "korean-segments")
    projects, parts, whole, repeats, manifest_sha = _rebind(layout, directory, probes)
    segments, assemblies = [], []
    for label, take in parts:
        samples, rate = read_wav_mono_float(take["audio"])
        outputs = cache.read(take, len(samples) / rate)
        result = speech_support.assess(take["text"], "korean", samples, rate, outputs)
        segments.append({**label, "stage": "savedSegment", **result})
    for label, take, spans, pauses in whole:
        samples, rate = read_wav_mono_float(take["audio"])
        outputs = cache.read(take, len(samples) / rate)
        regions = {f"segment{i}": (v.start, v.end) for i, v in enumerate(spans)}
        result = speech_support.assess(take["text"], "korean", samples, rate, outputs, pauses=pauses, spans=regions)
        assemblies.append({**label, "stage": "joined", "assemblyVerified": True, **result})
    return {"schema": "vocello.qc.korean-coverage/1", "scope": "development-only", "neverGates": True,
            "independentEvaluation": "NOT_ASSESSED", "source": source, "models": cache.runners,
            "renderSHA256": store.sha256_file(directory / "render.json"), "segmentsSHA256": manifest_sha,
            "cacheSHA256": identity(cache.digests), "exploratoryRule": speech_support.SCREEN,
            "projects": projects, "repeats": repeats, "segments": segments, "assembled": assemblies,
            "segmentCounts": dict(Counter(v["terminalReview"] for v in segments))}


def analyze(layout: store.Layout, session: str, run: str, *, record: bool = False) -> dict:
    directory = session_dir(layout, session)
    target = directory / "segments.json"
    with locked(layout) as head:
        check(not target.is_symlink() and not (record and target.exists()))
        analysis = _analyze(layout, directory, run)
        if target.exists():
            check(identity(store.read_json(target)["analysis"]) == identity(analysis))
        if record:
            check(head == screen.git_value("rev-parse", "HEAD") and not screen.git_value("status", "--porcelain"))
            store.write_json_atomic(target, {"analysis": analysis, "commit": head})
    return analysis
