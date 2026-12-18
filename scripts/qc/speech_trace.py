"""Private fixed-input replay on the optimized Mac test lane. Synthetic prompts only."""

from __future__ import annotations

from collections import Counter
import math
from pathlib import Path

import numpy as np

import quality_screen as screen
from qc import bridge_analysis, bridge_render, korean_block, long_form_spans, multimodal, project_evidence, speech_support, store
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

LABELS = ("korean-original", "korean-original", "korean-control", "korean-control", "korean-stopped")


def _korean(layout: store.Layout, control: str) -> tuple[dict, list[dict]]:
    root, plan, rows, templates, bound = korean_block.control_view(layout, control)
    takes = plan["takes"]
    def saved(i: int):
        return project_evidence.read_saved(root / "wav" / (takes[i]["takeID"] + ".wav"))
    result = []
    for label, (number, index) in zip(LABELS, ((0, 0), (4, 0), (1, 0), (5, 0), (0, 1)), strict=True):
        request = takes[number]
        item = rows[request["takeID"]]
        project = saved(number)
        audit = project.document.get("plan") or templates[request["scriptID"]]
        spans = long_form_spans.bind(audit, request["text"], "korean", request["seed"], project)
        span = spans[index]
        check(len(spans) == 2 and (index in project.paths) == (label != "korean-stopped"))
        expected = screen.pcm_digest(project.paths[index]) if index in project.paths else None
        if not expected:
            check(item["outcome"] == "refused" and item["evidence"]["stopIndex"] == index)
        result.append({"text": span.text, "speaker": request["speaker"], "language": "korean",
                       "seed": span.seed, "longForm": True, "streaming": index == 0,
                       "cell": label, "expectedPCM": expected,
                       "expectedSeconds": bound["rows"][number]["segments"][index]["seconds"]})
    return {"plan": plan["planSHA256"], "terminals": identity(bound), "outcomes": store.sha256_file(root / "takes.json")}, result


def _japanese(layout: store.Layout, original: str, followup: str) -> tuple[list[str], list[dict]]:
    bindings, result = [], []
    for session in (original, followup):
        directory = multimodal.session_dir(layout, session)
        attempts, outcomes, _, _ = bridge_analysis.verified_render(layout, directory)
        bindings.append(store.sha256_file(directory / "render.json"))
        for item, row in zip(attempts, outcomes["candidate"], strict=True):
            req = item["request"]
            if req["language"] != "japanese" or item["repeat"]:
                continue
            check(row["outcome"] == "generated" and req["mode"] == "custom" and item["route"] == "never")
            result.append({"text": req["text"], "speaker": req["speaker"], "language": "japanese",
                           "seed": req["seed"], "longForm": False, "streaming": True,
                           "cell": item["case"], "expectedPCM": row["pcmSHA256"]})
    check(Counter(t["cell"] for t in result) == {
        "japanese-repeat": 2, "whole": 8, "length-control": 4, "sentence-1": 2, "sentence-2": 2})
    return bindings, result


def _plan(layout: store.Layout, control: str, original: str, followup: str) -> dict:
    source, long = _korean(layout, control)
    versions, single = _japanese(layout, original, followup)
    return {"schemaVersion": 1, "korean": source, "bridges": versions, "takes": long + single}


def _secondary(layout: store.Layout, control: str, run: str) -> dict:
    """Four saved second sections on the same script. Keep the refused parent in the record."""
    root, _, _, templates, _ = korean_block.control_view(layout, control)
    receipt, probes = Cache(layout).retained(run, "korean-secondary")
    pending = {t["takeID"]: t for t in probes}
    check(len(probes) == len(pending) == len({p["audioSHA256"] for p in probes}) == 4)
    definition = screen.load_screen("long-form-korean-reset")
    bindings, takes = [], []
    for seed_set, arm in ((40, "control"), (50, "noise")):
        base = root.parents[2] / str(seed_set)
        folder = base / "arms" / arm
        for path in (base / "plan.json", folder / "arm.json", folder / "takes.json"):
            check(path.resolve() == path.absolute())
        plan = screen.checked_plan(base / "plan.json")
        check(plan == screen.korean_plan(definition, seed_set))
        view = screen.arm_view(base, arm, plan, read_scores=False)
        terminals, proof = korean_block._bind(folder, plan, view, templates, None)
        bindings.append(identity([plan["planSHA256"], proof, terminals]))
        for ordinal in (3, 7):
            spec = plan["takes"][ordinal]
            path = folder / "wav" / (spec["takeID"] + ".wav")
            saved = project_evidence.read_saved(path)
            spans = long_form_spans.bind(saved.document.get("plan") or templates[spec["scriptID"]],
                                         spec["text"], "korean", spec["seed"], saved)
            probe = pending.pop(f"second-{seed_set}-{ordinal // 4}")
            wav = saved.paths[1]
            check(wav.resolve() == wav.absolute() and wav.is_relative_to(folder) and probe["audio"] == str(wav)
                  and store.audio_sha256(wav) == probe["audioSHA256"] and probe["mode"] == spec["mode"] == "custom"
                  and probe["finishReason"] == "eos" and probe["voice"] == spec["voice"]
                  and probe["language"] == "korean" and probe["text"] == spans[1].text
                  and probe["seed"] == spans[1].seed and not probe.get("reference"))
            parent = terminals[ordinal]
            takes.append({"text": spans[1].text, "speaker": spec["speaker"], "language": "korean",
                          "seed": spans[1].seed, "longForm": True, "streaming": False,
                          "cell": "korean-secondary", "savedProbe": probe["takeID"], "parent": parent["outcome"],
                          "expectedPCM": screen.pcm_digest(wav), "expectedSeconds": parent["segments"][1]["seconds"]})
    check(not pending and len({(t["text"], t["speaker"]) for t in takes}) == 1
          and len({t["seed"] for t in takes}) == 4)
    return {"schemaVersion": 1, "korean": identity([receipt, bindings]), "takes": takes}


def _first_requests(digest: str, facts: list[dict]) -> tuple[int, ...]:
    """Two comparison sections followed by the same script on two seeds. Use original request indices."""
    if digest == "038bef9e7d69f6fea4000bf18aa832c989363dd5b5d7092f8e3979357f350c35":
        refused, order = {0}, (3, 5, 6, 7)
    elif digest == "e1b1c8bac4e4abf64c9c53604823ecb221f01ce6b7e3c874c659fc88f8233dcb":
        refused, order = {0, 1, 5, 6}, (4, 7, 2, 3)
    else:
        raise multimodal.MultimodalError("unregistered Korean first-section draw")
    check([f["outcome"] for f in facts] == ["refused" if i in refused else "generated" for i in range(8)])
    return order


def _projects(layout: store.Layout, control: str) -> tuple[Path, dict, dict]:
    from qc import korean_projects

    folder = multimodal.session_dir(layout, control)
    bundle = store.read_json(_file(folder, "plan.json"))
    rule = store.read_json(screen.CONFIG)["diagnostics"]["korean-passages"]
    plan = korean_projects.draw_plan(layout, rule, bundle["plan"]["material"])
    check(plan == bundle["plan"])
    root = folder / korean_projects.ARM
    evidence, _ = korean_projects._evidence(root, bundle)
    check(store.read_json(_file(folder, "bindings.json")) == evidence)
    return root, plan, evidence


def _first_sections(layout: store.Layout, control: str) -> dict:
    from qc import korean_omissions

    root, plan, evidence = _projects(layout, control)
    takes = []
    for number in _first_requests(plan["planSHA256"], evidence["facts"]):
        request = plan["takes"][number]
        project = project_evidence.read_saved(root / "wav" / (request["takeID"] + ".wav"))
        spans = long_form_spans.bind(project.document["plan"], request["text"], "korean", request["seed"], project)
        check(len(spans) == 2 and len(korean_omissions._parts(spans[0].text)) == 11)
        takes.append({"text": spans[0].text, "speaker": request["speaker"], "language": "korean",
                      "seed": spans[0].seed, "longForm": True, "streaming": True, "delivery": number,
                      "cell": "korean-first", "expectedPCM": screen.pcm_digest(project.paths[0]),
                      "expectedSeconds": evidence["facts"][number]["segments"][0]["seconds"]})
    check(len({t["seed"] for t in takes}) == 4 and len({t["text"] for t in takes}) == 3
          and takes[2]["text"] == takes[3]["text"])
    return {"schemaVersion": 1, "korean": identity(evidence), "takes": takes}


def _ending_requests(draw: int, digest: str, facts: list[dict]) -> tuple[int, ...]:
    # Original request indices. Both affected projects lost their alternate.
    if draw == 0:
        check(digest == "65c476c444330a787bd12fd2e004bf0783a2c5403d3eb8d55e64980ed429c969")
        refused, order = {1, 2, 3, 4, 7}, (5,)
    else:
        check(draw == 1 and digest == "e1b1c8bac4e4abf64c9c53604823ecb221f01ce6b7e3c874c659fc88f8233dcb")
        refused, order = {0, 1, 5, 6}, (4, 2, 3)
    check([f["outcome"] for f in facts] == ["refused" if i in refused else "generated" for i in range(8)])
    return order


def _ending_sections(layout: store.Layout, control: str, second: str) -> dict:
    """Two alerted endings, then the only delivered pair on a separate script."""
    from qc import korean_omissions

    takes, parents = [], []
    for draw, session in enumerate((control, second)):
        root, plan, evidence = _projects(layout, session)
        parents.append(identity(evidence))
        for number in _ending_requests(draw, plan["planSHA256"], evidence["facts"]):
            request = plan["takes"][number]
            project = project_evidence.read_saved(root / "wav" / (request["takeID"] + ".wav"))
            spans = long_form_spans.bind(project.document["plan"], request["text"], "korean", request["seed"], project)
            check(len(spans) == 2 and len(korean_omissions._parts(spans[1].text)) == 9)
            takes.append({"text": spans[1].text, "speaker": request["speaker"], "language": "korean",
                          "seed": spans[1].seed, "longForm": True, "streaming": False,
                          "draw": draw, "delivery": number, "cell": "korean-ending",
                          "expectedPCM": screen.pcm_digest(project.paths[1]),
                          "expectedSeconds": evidence["facts"][number]["segments"][1]["seconds"]})
    check(len({t["text"] for t in takes}) == 3 and takes[2]["text"] == takes[3]["text"]
          and takes[2]["speaker"] == takes[3]["speaker"] and takes[2]["seed"] != takes[3]["seed"])
    return {"schemaVersion": 1, "korean": identity(parents), "takes": takes}


def _rebuild(layout: store.Layout, source: dict) -> dict:
    if "secondDraw" in source:
        check(bool(source["secondDraw"]) and source["control"] != source["secondDraw"]
              and not {"firstSections", "secondary", "original", "followup"}.intersection(source))
        return _ending_sections(layout, source["control"], source["secondDraw"])
    if "firstSections" in source:
        check(source["firstSections"] is True and not {"secondary", "original", "followup"}.intersection(source))
        return _first_sections(layout, source["control"])
    if "secondary" in source:
        check("original" not in source and "followup" not in source)
        return _secondary(layout, source["control"], source["secondary"])
    return _plan(layout, source["control"], source["original"], source["followup"])


def prepare(layout: store.Layout, session: str, control: str, original: str | None,
            followup: str | None, secondary: str | None = None, first_sections: bool = False,
            second_draw: str | None = None) -> dict:
    check(bool(control))
    if second_draw is not None:
        check(not (first_sections or original or followup or secondary) and bool(second_draw) and second_draw != control)
        inputs = {"secondDraw": second_draw}
    elif first_sections:
        check(not (original or followup or secondary))
        inputs = {"firstSections": True}
    elif secondary and not original and not followup:
        inputs = {"secondary": secondary}
    elif original and followup and not secondary:
        inputs = {"original": original, "followup": followup}
    else:
        raise multimodal.MultimodalError("supply both bridge sessions or one four-ending run")
    with locked(layout) as head:
        source = {"commit": head, "control": control, **inputs}
        plan = _rebuild(layout, source)
        models = bridge_render.check_models(layout)
        folder = multimodal.session_dir(layout, session)
        check(folder.resolve().is_relative_to(layout.private.resolve()))
        folder.mkdir(mode=0o700, exist_ok=False)
        (folder / "models").symlink_to(models.resolve(), target_is_directory=True)
        store.write_json_atomic(folder / "speech-plan.json", plan)
        store.write_json_atomic(folder / "source.json", {**source,
            "planSHA256": store.sha256_file(folder / "speech-plan.json")})
        return {"inputs": dict(Counter(t["cell"] for t in plan["takes"])), "neverGates": True, "preparedAt": head}


def _stats(trace: dict, index: int, take: dict) -> dict:
    """Withhold ranks if the teacher-forced replay disagrees with the observed distributions."""
    codes, eos, entropy = trace["codes"], trace["eos"], trace["entropy"]
    replay = trace["teacherForced"]
    steps = len(codes)
    check(trace["index"] == index and trace["finish"] == "end_of_sequence" and 0 < steps <= 2048
          and len(replay) == len(entropy) == len(eos) == steps + 1
          and all(len(v) == 16 and all(type(k) is int and 0 <= k < 2048 for k in v) for v in codes)
          and trace["samples"] == 1920 * steps and sum(trace["decodedCounts"]) == trace["samples"]
          and bool(trace["frameEnds"]) and trace["frameEnds"][-1] == steps
          and len(trace["frameEnds"]) == len(trace["decodedCounts"])
          and all(type(trace[k]) is int and trace[k] > 0 for k in ("promptRows", "targetTokens", "chatTokens"))
          and all(math.isfinite(trace[k]) and trace[k] >= 0 for k in ("prefillMS", "decodeMS", "mimiMS"))
          and type(trace["rawReplayEqual"]) is bool
          and math.isfinite(trace["maxAbsReplayDelta"]) and trace["maxAbsReplayDelta"] >= 0
          and (not trace["rawReplayEqual"] or trace["maxAbsReplayDelta"] == 0))
    prev = 0
    for n, size in zip(trace["frameEnds"], trace["decodedCounts"], strict=True):
        check(type(n) is int and prev < n and size == 1920 * (n - prev))
        prev = n
    check(bool(trace["stepZeroLogits"]) and all(math.isfinite(v) for v in trace["stepZeroLogits"])
          and all(0 <= v <= 1 for v in eos) and all(math.isfinite(v) and v >= 0 for v in entropy)
          and all(type(s["rank"]) is int and 1 <= s["rank"] <= 2049 and 0 <= s["probability"] <= 1
                  and math.isfinite(s["entropy"]) and s["entropy"] >= 0 for s in replay))
    delta_p = max(abs(v - s["probability"]) for v, s in zip(eos, replay, strict=True))
    delta_h = max(abs(v - s["entropy"]) for v, s in zip(entropy, replay, strict=True))
    credible = delta_p < 0.0001 and delta_h < 0.0001
    pad = trace.get("firstPadStep")
    check((type(pad) is int and pad > 0) if take["longForm"] else pad is None)
    blocks = []
    # Four-second blocks of the actual 12.5 Hz output, indexed before the EOS decision.
    for start in range(0, steps, 50):
        end = min(start + 50, steps)
        block = codes[start:end]
        blocks.append({"from": start, "to": end, "leadingCodes": len({v[0] for v in block}),
                       "groups": len({tuple(v) for v in block}),
                       "meanEntropy": round(sum(entropy[start:end]) / len(block), 5),
                       "peakEOS": max(eos[start:end]),
                       "bestRawEOSRank": min(v["rank"] for v in replay[start:end]) if credible else None})
    return {"frames": steps, "targetTokens": trace["targetTokens"], "prefillRows": trace["promptRows"],
            "chatTokens": trace["chatTokens"], "firstPadStep": pad,
            "firstPadSeconds": None if pad is None else round(pad * 0.08, 3),
            "maxEOSReplayError": delta_p, "maxEntropyReplayError": delta_h,
            "rankAvailable": credible, "finalEOS": eos[-1],
            "durationsMS": {k: trace[k] for k in ("prefillMS", "decodeMS", "mimiMS")},
            "finalRawEOSRank": replay[-1]["rank"] if credible else None, "blocks": blocks,
            "sameDecoderFloats": trace["rawReplayEqual"], "maxAbsDecoderDelta": trace["maxAbsReplayDelta"]}


def _japanese_groups(items: list[tuple[str, dict]]) -> dict:
    groups = {}
    for key in ("japanese-repeat", "whole", "length-control", "sentence-1", "sentence-2", "allWhole"):
        selected = [t for case, t in items if case == key or key == "allWhole" and case in ("japanese-repeat", "whole")]
        check(bool(selected))
        distinct = {v: len({identity(t[v]) for t in selected}) for v in (
            "tokenDigest", "prefillDigest", "trailingDigest", "stepZeroLogits", "codes")}
        frames = [len(t["codes"]) for t in selected]
        unique = [len({tuple(t["codes"][i]) for t in selected}) for i in range(min(frames))]
        groups[key] = {"n": len(frames), "distinct": distinct, "frames": frames,
                       "firstDifferentGroup": next((i for i, v in enumerate(unique) if v > 1), None),
                       "distinctFirstTalkerCodes": len({t["codes"][0][0] for t in selected})}
    return groups


def _file(root: Path, name: str) -> Path:
    path = root / name
    check(not path.is_symlink() and path.is_file() and path.resolve().parent == root.resolve())
    return path


def _load(layout: store.Layout, folder: Path) -> tuple[dict, list[dict]]:
    check(not folder.is_symlink() and folder.resolve().is_relative_to(layout.private.resolve()))
    source = store.read_json(_file(folder, "source.json"))
    planned = _file(folder, "speech-plan.json")
    plan = _rebuild(layout, source)
    native = folder / "native"
    check(not native.is_symlink() and native.is_dir() and store.read_json(planned) == plan
          and store.sha256_file(planned) == source["planSHA256"]
          and _file(native, "complete.sha256").read_bytes() == bytes.fromhex(source["planSHA256"]))
    return source, plan["takes"]


def _stage(folder: Path, name: str, samples: int) -> tuple[dict, np.ndarray]:
    path = _file(folder, name)
    pcm, rate = read_wav_mono_float(path)
    check(rate == 24_000 and len(pcm) == samples)
    return {"sha256": store.audio_sha256(path), "pcmSHA256": screen.pcm_digest(path)}, pcm


def _manifest(folder: Path, planned: list[dict], rows: list[dict]) -> dict:
    # Compare only the Korean inputs. Score each distinct waveform once per input.
    # The marked file for the stopped project is a simulation, never a published take.
    source = "speech-trace-" + folder.name
    takes = []
    for row, spec in zip(rows, planned, strict=True):
        if not spec["longForm"]:
            continue
        seen: set[str] = set()
        for stage, meta in row["stages"].items():
            if meta["pcmSHA256"] in seen:
                continue
            seen.add(meta["pcmSHA256"])
            tag = f"{stage}-{row['index']}"
            takes.append({"takeID": tag, "token": store.take_token(source, tag),
                          "audio": str(folder / "native" / (tag + ".wav")), "audioSHA256": meta["sha256"],
                          "mode": "custom", "language": "korean", "voice": spec["speaker"],
                          "seed": spec["seed"], "text": spec["text"], "cell": stage, "family": spec["cell"],
                          "finishReason": "eos"})
    return {"schema": store.TAKES_SCHEMA, "source": source, "takes": takes}


def _capture(folder: Path, source: dict, planned: list[dict]) -> tuple[dict, dict]:
    native = folder / "native"
    rows, japanese = [], []
    for i, take in enumerate(planned):
        path = _file(native, f"trace-{i}.json")
        trace = store.read_json(path)
        stats = _stats(trace, i, take)
        if take["longForm"]:
            check(abs(take["expectedSeconds"] - trace["samples"] / 24_000) < 0.0001)
        else:
            japanese.append((take["cell"], trace))
        stages = {}
        raw = None
        for stage in ("decoder", "replay", "marked"):
            meta, samples = _stage(native, f"{stage}-{i}.wav", trace["samples"])
            if raw is None:
                raw = samples
            else:
                changed = samples - raw
                meta["changedSamples"] = int(np.count_nonzero(changed))
                meta["maxAbsDelta"] = float(np.max(np.abs(changed)))
                meta["rmsDelta"] = float(np.sqrt(np.mean(changed ** 2)))
            stages[stage] = meta
        check(not stats["sameDecoderFloats"] or not stages["replay"]["changedSamples"])
        expected = take["expectedPCM"]
        reproduced = expected == stages["marked"]["pcmSHA256"] if expected else None
        rows.append({"index": i, "case": take["cell"], "markedReproduced": reproduced,
                     "traceSHA256": store.sha256_file(path), "stages": stages, "stats": stats})
    matched = sum(r["markedReproduced"] is True for r in rows)
    missing = sum(r["markedReproduced"] is None for r in rows)
    four = four_sections(source)
    if four:
        cell = "korean-first" if "firstSections" in source else "korean-secondary"
        if "secondDraw" in source:
            cell = "korean-ending"
        check(len(rows) == 4 and all(t["cell"] == cell and t["expectedPCM"] for t in planned))
    verified = matched + missing == len(rows) and missing == (0 if four else 1)
    manifest = _manifest(folder, planned, rows) if verified else {}
    capture = {"schema": "vocello.qc.speech-trace/1", "scope": "development-only", "neverGates": True,
               "independentEvaluation": "NOT_ASSESSED", "commit": source["commit"],
               "planSHA256": source["planSHA256"], "sourcesSHA256": identity(source),
               "verifiedSaved": verified, "reproduced": matched, "withoutOriginal": missing,
               "rows": rows, "japanese": _japanese_groups(japanese) if verified and not four else None,
               "manifestSHA256": identity(manifest)}
    return capture, manifest


def _report(layout: store.Layout, manifest: dict, capture: dict, run: str) -> dict:
    cache = Cache(layout)
    source, probes = cache.retained(run, "speech-trace")
    check(probes == manifest["takes"] and bool(probes) and capture["verifiedSaved"])
    results = []
    for probe in probes:
        pcm, rate = read_wav_mono_float(probe["audio"])
        outputs = cache.read(probe, len(pcm) / rate)
        results.append({"takeID": probe["takeID"], "case": probe["family"],
                        **speech_support.assess(probe["text"], "korean", pcm, rate, outputs)})
    return {"schema": "vocello.qc.speech-trace-support/1", "neverGates": True,
            "independentEvaluation": "NOT_ASSESSED", "simulatedStopIsDelivery": False,
            "captureSHA256": identity(capture), "source": source, "models": cache.runners,
            "cacheSHA256": identity(cache.digests), "assessments": results,
            "counts": dict(Counter(row["terminalReview"] for row in results))}


def four_sections(source: dict) -> bool:
    return bool({"firstSections", "secondary", "secondDraw"}.intersection(source))


def run_step(layout: store.Layout, args) -> dict:
    prep = (args.control, args.original, args.followup, args.secondary, args.first_sections, args.second_draw)
    if args.step == "prepare":
        check(not args.run)
        return prepare(layout, args.session, *prep)
    check(not any(prep) and (args.step == "report") == bool(args.run))
    folder = multimodal.session_dir(layout, args.session)
    with locked(layout) as head:
        source, planned = _load(layout, folder)
        index, manifest = _capture(folder, source, planned)
        if args.step == "index":
            target, takes = folder / "native-index.json", folder / "takes.json"
            check(head == source["commit"] and all(not v.exists() and not v.is_symlink() for v in (target, takes)))
            store.write_json_atomic(target, index)
            if not manifest:
                raise multimodal.MultimodalError("native replay mismatch, preserved index and withheld probes")
            store.write_json_atomic(takes, manifest)
            return {"neverGates": True, "verifiedSaved": index["verifiedSaved"], "reproduced": index["reproduced"],
                    "withoutOriginal": index["withoutOriginal"], "distinctKoreanWAVs": len(manifest.get("takes", []))}
        check(identity(store.read_json(_file(folder, "native-index.json"))) == identity(index)
              and identity(store.read_json(_file(folder, "takes.json"))) == identity(manifest))
        report = _report(layout, manifest, index, args.run)
        path = folder / "support.json"
        check(not path.is_symlink())
        if path.exists():
            check(identity(store.read_json(path)["report"]) == identity(report))
        else:
            store.write_json_atomic(path, {"commit": head, "report": report})
        return {"neverGates": True, "verifiedSaved": True, "reproduced": index["reproduced"],
                "withoutOriginal": index["withoutOriginal"], "counts": report["counts"],
                "rankAvailable": sum(row["stats"]["rankAvailable"] for row in index["rows"])}
