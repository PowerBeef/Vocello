"""Report-only fixed-draw diagnostics of the saved Korean and Japanese decoder trajectories."""
from __future__ import annotations

from collections import Counter
from pathlib import Path
from statistics import median

import numpy as np

import quality_screen as screen
from qc import bridge_phonemes, detectors, features, multimodal, phones, speech_support, speech_trace, store
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

WINDOWS = (25, 50, 100)
FRAME_SECONDS = 0.08
SAMPLES = 1920


def _window(trace: dict, pcm: np.ndarray, width: int, ranks: bool) -> dict | None:
    """Earliest least-diverse complete window, never the final fragment or EOS step."""
    codes = np.asarray(trace["codes"])
    n = len(codes)
    if n < width:
        return None
    check(width > 0 and codes.shape == (n, 16) and pcm.shape == (n * SAMPLES,) and np.isfinite(pcm).all())
    leading = np.lib.stride_tricks.sliding_window_view(codes[:, 0], width)
    diversity = 1 + np.count_nonzero(np.diff(np.sort(leading, axis=1)), axis=1)
    i = int(diversity.argmin())
    end = i + width
    block = codes[i:end]
    energy = np.mean(np.square(pcm[i * SAMPLES:end * SAMPLES], dtype=float))
    return {"from": i, "to": end, "minLeading": int(diversity[i]), "medianLeading": float(np.median(diversity)),
            "dominantFrames": max(Counter(block[:, 0]).values()), "distinctFrames": len(np.unique(block, axis=0)),
            "residualDistinct": [len(np.unique(v)) for v in block[:, 1:].T],
            "rawMeanEntropy": round(float(np.mean(trace["entropy"][i:end])), 5),
            "peakEOS": max(trace["eos"][i:end]),
            "bestEOSRank": min(t["rank"] for t in trace["teacherForced"][i:end]) if ranks else None,
            "decoderDBFS": round(10 * float(np.log10(max(energy, 1e-12))), 2)}


def _divergence(a: list, b: list) -> dict:
    """A frame is a leading Talker code followed by fifteen Code Predictor codes."""
    leading, full, group = None, None, None
    for i, (left, right) in enumerate(zip(a, b, strict=False)):
        if left[0] != right[0] and leading is None:
            leading = i
        if left != right and full is None:
            full = i
            group = next(j for j in range(16) if left[j] != right[j])
        if leading is not None and full is not None:
            break
    return {"leadingFrame": leading, "anyFrame": full, "group": group,
            "shorterFrames": min(len(a), len(b)), "sameLength": len(a) == len(b)}


def _elapsed(ops: list, duration: float) -> dict:
    """Decompose each reading without assigning blank frames to phones or assuming silence."""
    previous, inserted, aligned = 0.0, 0.0, 0.0
    gap, count, extra = 0.0, 0, 0
    check(duration > 0)
    for op in ops:
        if op["op"] in phones.UNHEARD:
            continue
        left, right = op["start"], op["end"]
        check(previous <= left < right <= duration + 0.001)
        gap = max(gap, left - previous)
        previous = right
        count += 1
        if op["op"] == "ins":
            inserted += right - left
            extra += 1
        else:
            aligned += right - left
    check(count > 0)
    return {"seconds": round(duration, 4), "detected": count, "insertions": extra,
            "alignedSeconds": round(aligned, 4), "insertedSeconds": round(inserted, 4),
            "unassignedSeconds": round(max(0.0, duration - aligned - inserted), 4),
            "longestUnassignedSeconds": round(max(gap, duration - previous), 4)}


def _timing(take: dict, outputs: dict, model: Path) -> dict:
    pcm, rate = read_wav_mono_float(take["audio"])
    duration = len(pcm) / rate
    canonical = outputs["g2p"]
    expected = canonical["phones"]
    optional = features.expected_optional(canonical["words"], len(expected))
    result = {}
    for role in ("phones", "phonesB"):
        check(bool(speech_support.track(outputs[role], duration)))
        seq = bridge_phonemes._recognized(outputs[role])
        alignment = phones.compare(expected, seq, model_dir=model, language="japanese", optional=optional)
        check(alignment["distance"] == "panphon")
        result[role] = _elapsed(alignment["ops"], duration)
    # Phone labels are sparse. Measure covered bins separately from low acoustic energy.
    check(rate == 24_000 and len(pcm) % 480 == 0)
    frames = pcm.reshape(-1, 480)
    covered = np.zeros(len(frames), dtype=bool)
    for role in ("phones", "phonesB"):
        for p in outputs[role]["phones"]:
            covered[int(np.floor(p["start"] * 50)):int(np.ceil(p["end"] * 50))] = True
    db = 10 * np.log10(np.maximum(np.mean(np.square(frames, dtype=float), axis=1), 1e-12))
    result["neitherTrackSeconds"] = round(float((~covered).sum()) / 50, 4)
    result["quietSeconds"] = {str(k): round(float((db < k).sum()) / 50, 4) for k in speech_support.FLOORS}
    result["duration"] = round(duration, 4)
    return result


def _pairs(layout: store.Layout, source: dict) -> tuple[dict, list]:
    model = layout.model_dir(detectors.load_config(layout)["models"]["g2p"])
    evidence, pairs = [], {}
    for name in ("original", "followup"):
        root = multimodal.session_dir(layout, source[name])
        rows = {}
        proof = bridge_phonemes._replay(layout, root, rows)
        evidence.append(identity(proof))
        for arm, key in rows:
            if arm != "candidate":
                continue
            take, observed = rows[arm, key]
            other, control = rows["stable", key]
            digest = screen.pcm_digest(Path(take["audio"]))
            check(all(take[k] == other[k] for k in ("text", "seed", "cell", "language", "voice"))
                  and digest not in pairs)
            pairs[digest] = {"seed": take["seed"], "text": take["text"], "cell": take["cell"],
                             "stable": _timing(other, control, model), "candidate": _timing(take, observed, model)}
    return pairs, evidence


def _restore(layout: store.Layout, name: str) -> tuple[Path, dict, list, dict, dict]:
    folder = multimodal.session_dir(layout, name)
    source, plan = speech_trace._load(layout, folder)
    capture, manifest = speech_trace._capture(folder, source, plan)
    check(capture["verifiedSaved"] and all(r["stats"]["sameDecoderFloats"] for r in capture["rows"])
          and identity(store.read_json(speech_trace._file(folder, "native-index.json"))) == identity(capture)
          and identity(store.read_json(speech_trace._file(folder, "takes.json"))) == identity(manifest))
    return folder, source, plan, capture, manifest


def _observed(folder: Path, row: dict) -> tuple[dict, dict]:
    index = row["index"]
    native = folder / "native"
    trace = speech_trace._file(native, f"trace-{index}.json")
    check(row["traceSHA256"] == store.sha256_file(trace))
    data = store.read_json(trace)
    stats = row["stats"]
    meta, pcm = speech_trace._stage(native, f"decoder-{index}.wav", stats["frames"] * SAMPLES)
    check(meta == row["stages"]["decoder"])
    return data, {"index": index, "case": row["case"], "saved": row["markedReproduced"],
                  "frames": stats["frames"], "firstPadStep": stats["firstPadStep"], "finalEOS": stats["finalEOS"],
                  "windows": {str(w): _window(data, pcm, w, stats["rankAvailable"]) for w in WINDOWS}}


def _ending(item: dict, assessment: dict, parent: str | None) -> dict:
    acoustic = assessment["acoustics"]
    tracks = acoustic["tracks"]
    joint = assessment["content"]["joint"]
    check(joint and all(tracks.get(k) for k in ("phones", "phonesB"))
          and abs(acoustic["durationSeconds"] - FRAME_SECONDS * item["frames"]) < 0.001)
    return {**item, "parent": parent, "last": joint["lastSentence"], "lastThree": joint.get("lastThree"),
            "terminalReview": assessment["terminalReview"],
            "tailSeconds": {k: v["tailSeconds"] for k, v in tracks.items()}, "relativeLow": acoustic["relativeLowEnergy"]}


def _endings(layout: store.Layout, name: str, control: str) -> tuple[list, dict]:
    directory, source, plan, capture, _ = _restore(layout, name)
    check(source["control"] == control and "secondary" in source)
    cache = Cache(layout)
    receipt, probes = cache.retained(source["secondary"], "korean-secondary")
    by_id = {p["takeID"]: p for p in probes}
    result = []
    for spec, row in zip(plan, capture["rows"], strict=True):
        _, item = _observed(directory, row)
        take = by_id.pop(spec["savedProbe"])
        pcm, rate = read_wav_mono_float(take["audio"])
        outputs = cache.read(take, len(pcm) / rate)
        assessment = speech_support.assess(take["text"], "korean", pcm, rate, outputs)
        result.append(_ending(item, assessment, spec["parent"]))
    check(not by_id)
    return result, {"analysis": identity(capture), "source": receipt, "cache": identity(cache.digests)}


def _contrast(group: list[dict]) -> dict:
    def delta(row: dict, role: str, key: str) -> float:
        return row["timing"]["candidate"][role][key] - row["timing"]["stable"][role][key]
    result: dict = {"pairs": len(group)}
    for arm in ("stable", "candidate"):
        result[arm] = [r["timing"][arm]["duration"] for r in group]
    result["neitherTrackSeconds"] = round(median(
        r["timing"]["candidate"]["neitherTrackSeconds"] - r["timing"]["stable"]["neitherTrackSeconds"]
        for r in group), 4)
    result["quietSeconds"] = {str(k): round(median(delta(r, "quietSeconds", str(k)) for r in group), 4)
                              for k in speech_support.FLOORS}
    for role in ("phones", "phonesB"):
        result[role] = {k: round(median(delta(r, role, k) for r in group), 4)
                        for k in ("seconds", "alignedSeconds", "insertedSeconds", "unassignedSeconds",
                                  "longestUnassignedSeconds", "detected", "insertions")}
    return result


def _compare_whole(whole: dict) -> dict:
    check(len(whole) == 10)
    for field in ("tokenDigest", "prefillDigest", "trailingDigest", "stepZeroLogits"):
        check(len({identity(t[field]) for t in whole.values()}) == 1)
    pairs = []
    for i, a in whole.items():
        for j, b in whole.items():
            if i < j:
                pairs.append({"a": i, "b": j, **_divergence(a["codes"], b["codes"])})
    return {"firstLeadingCodes": len({t["codes"][0][0] for t in whole.values()}),
            "firstFullFrames": len({tuple(t["codes"][0]) for t in whole.values()}), "pairs": pairs}


def analyze(layout: store.Layout, session: str, run: str, endings: str, *, record: bool = False) -> dict:
    with locked(layout) as head:
        root, source, plan, capture, manifest = _restore(layout, session)
        check("secondary" not in source)
        saved = speech_trace._report(layout, manifest, capture, run)
        check(identity(store.read_json(speech_trace._file(root, "support.json"))["report"]) == identity(saved))
        support = {v["takeID"]: v for v in saved["assessments"]}
        secondary, proof = _endings(layout, endings, source["control"])
        pairs, audio = _pairs(layout, source)
        primary, japanese, whole = [], [], {}
        for spec, row in zip(plan, capture["rows"], strict=True):
            trace, item = _observed(root, row)
            i = item["index"]
            if spec["longForm"]:
                # Use the marked probe, or the decoder probe if the PCM is identical.
                samples = row["stages"]["marked"]["pcmSHA256"]
                tag = next(k for k, v in row["stages"].items() if v["pcmSHA256"] == samples)
                primary.append(_ending(item, support[f"{tag}-{i}"], None))
                continue
            pair = pairs.pop(spec["expectedPCM"])
            check(all(spec[k] == pair[k] for k in ("seed", "text", "cell"))
                  and abs(pair["candidate"]["duration"] - FRAME_SECONDS * item["frames"]) < 0.001)
            item["timing"] = {arm: pair[arm] for arm in bridge_phonemes.ARMS}
            japanese.append(item)
            if spec["cell"] in ("japanese-repeat", "whole"):
                whole[i] = trace
        check(not pairs and len(primary) == 5 and len(japanese) == 18)
        detail = _compare_whole(whole)
        timing = {case: _contrast([r for r in japanese if r["case"] == case])
                  for case in ("japanese-repeat", "whole", "length-control", "sentence-1", "sentence-2")}
        result = {"schema": "vocello.qc.speech-dynamics/1", "scope": "development-only", "neverGates": True,
                  "independentEvaluation": "NOT_ASSESSED", "primarySHA256": identity(saved),
                  "secondary": proof, "phonemes": audio, "korean": primary, "koreanSecondary": secondary,
                  "japanese": japanese, "whole": detail, "timingMedianPairedDeltas": timing}
        path = multimodal.session_dir(layout, endings) / "dynamics.json"
        check(not path.is_symlink() and not (record and path.exists()))
        if path.is_file():
            check(identity(store.read_json(path)["report"]) == identity(result))
        if record:
            store.write_json_atomic(path, {"commit": head, "report": result})
        return {"neverGates": True, "independentEvaluation": "NOT_ASSESSED", "digest": identity(result),
                "korean": [{"case": t["case"], "index": t["index"], "saved": t["saved"],
                            "review": t["terminalReview"], "last": t["last"], "tails": t["tailSeconds"],
                            "leading": [t["windows"][str(n)]["minLeading"] for n in WINDOWS]}
                           for t in primary + secondary], "timingMedianPairedDeltas": timing,
                "whole": {k: v for k, v in detail.items() if k != "pairs"}}
