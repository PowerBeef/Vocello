"""Join only verified bridge outputs. Report paired development observations, never a gate."""

from __future__ import annotations

from collections import Counter
import math
from pathlib import Path
from typing import Any

import quality_screen as screen
from qc import review_bridge, runtime, store
from qc.multimodal import session_dir
from qc.review_contract import MultimodalError


def _inputs(directory: Path, arm: str, attempts: list[dict], rows: list[dict],
            voices: dict[str, dict]) -> list[dict]:
    """Do not silently reorder, drop, re-seed or substitute a take."""
    takes = []
    for i, (item, result) in enumerate(zip(attempts, rows, strict=True), 1):
        take = item["request"]
        key = f"{item['case']}-{item['seedSet']}-{item['repeat']}"
        if result["takeID"] != key or result["seed"] != take["seed"]:
            raise MultimodalError("bridge attempt drift")
        audio = directory / arm / f"{i:02d}.wav"
        if result["outcome"] == "refused" and result["exit"] != 0 and not audio.exists():
            continue
        if (result["outcome"] != "generated" or result["exit"] != 0 or audio.is_symlink()
                or store.audio_sha256(audio) != result["audioSHA256"] or screen.pcm_digest(audio) != result["pcmSHA256"]):
            raise MultimodalError("incomplete or changed bridge outcome")
        entry = {"token": store.take_token(arm, key), "takeID": key, "audio": str(audio),
                 "audioSHA256": result["audioSHA256"], "language": take["language"], "text": take["text"],
                 "mode": take.get("mode", "clone"), "voice": take["voice"], "seed": take["seed"],
                 "cell": item["case"], "finishReason": result["finishReason"], "family": take["scriptID"]}
        if "reference" in item:
            voice = voices[take["voice"]]
            sha = store.audio_sha256(voice["audio"])
            if sha != item["reference"]["audioSHA256"] or voice["transcript"] != item["reference"]["transcript"]:
                raise MultimodalError("reference mismatch")
            entry.update(reference=voice["audio"], referenceSHA256=sha, referenceText=voice["transcript"])
        takes.append(entry)
    return takes


def _rates(score: dict) -> tuple[float, float] | None:
    rates = (score.get("errorRate") or {})
    a: Any = rates.get(screen.ASR_MODELS[0])
    b: Any = rates.get(screen.ASR_MODELS[1])
    if any(type(v) not in (int, float) or not math.isfinite(v) or v < 0 for v in (a, b)):
        return None
    return min(1.0, a), min(1.0, b)


def summary(rows: list[dict], scores: dict[str, dict], attempts: list[dict]) -> dict:
    counts: Counter[str] = Counter()
    first = {}
    for item, row in zip(attempts, rows, strict=True):
        counts[row["outcome"]] += 1
        if not item["repeat"]:
            first[item["case"], item["seedSet"]] = row
        else:
            original = first[item["case"], item["seedSet"]]
            counts["repeatPairs"] += 1
            counts["sameOutcome"] += int(row["outcome"] == original["outcome"])
            if row["outcome"] == original["outcome"] == "generated":
                counts["sharedRepeatOutputs"] += 1
                counts["exactRepeatPCM"] += int(row["pcmSHA256"] == original["pcmSHA256"])
        if row["outcome"] != "generated":
            continue
        qc = row.get("fastQC") or {}
        segments = row.get("segments") or {}
        counts["fastQCUnavailable"] += int(not qc and not segments.get("count"))
        counts["warned"] += int(bool(qc.get("flags") or "warn" in (qc.get("verdict"), qc.get("writtenOutputVerdict"))
                                     or segments.get("warned")))
        rates = _rates(scores.get(row["takeID"], {}))
        if scores.get(row["takeID"], {}).get("tooShortToScore"):
            counts["tooShortToScore"] += 1
        if rates is None:
            counts["missingRecognition"] += 1
        elif min(rates) >= screen.GROSS_ERROR_RATE:
            counts["bothHigh"] += 1
        elif max(rates) >= screen.GROSS_ERROR_RATE:
            counts["split"] += 1
        else:
            counts["bothLower"] += 1
    return {k: counts[k] for k in ("generated", "refused", "repeatPairs", "sameOutcome", "sharedRepeatOutputs",
                                     "exactRepeatPCM", "warned", "fastQCUnavailable", "missingRecognition",
                                     "tooShortToScore", "bothHigh", "split", "bothLower")}


def paired_metrics(outcomes: dict[str, list[dict]], scores: dict[str, dict], attempts: list[dict]) -> dict:
    """Count per-attempt outcomes, then compare first draws only on shared outputs."""
    eligible = []
    repeats = 0
    for item, left, right in zip(attempts, outcomes["stable"], outcomes["candidate"], strict=True):
        if item["repeat"]:
            repeats += 1
            continue
        if left["outcome"] == right["outcome"] == "generated":
            eligible.append(left["takeID"])
    pairs = [(_rates(scores["stable"][k]), _rates(scores["candidate"][k])) for k in eligible]
    complete = [(a, b) for a, b in pairs if a is not None and b is not None]
    def change(deltas: list[float]) -> dict[str, Any]:
        return {"n": len(deltas), "meanDelta": sum(deltas) / len(deltas) if deltas else None,
                "increased": sum(v > 0 for v in deltas), "decreased": sum(v < 0 for v in deltas)}
    changes = {model: change([b[i] - a[i] for a, b in complete]) for i, model in enumerate(screen.ASR_MODELS)}
    changes["betterFamily"] = change([min(b) - min(a) for a, b in complete])
    def similarity(k: str, arm: str) -> float | None:
        value = scores[arm][k].get("speakerSimilarity")
        return float(value) if type(value) in (int, float) and math.isfinite(value) else None
    speakers = [(similarity(k, "stable"), similarity(k, "candidate")) for k in eligible]
    return {"firstDraws": len(attempts) - repeats, "sharedGenerated": len(eligible),
            "errorRate": changes, "cloneSimilarity": change([b - a for a, b in speakers if a is not None and b is not None])}


def score(layout: store.Layout, session: str, *, cache_only: bool = False) -> dict:
    directory = session_dir(layout, session)
    if not cache_only and (directory / "scores.json").exists():
        raise MultimodalError("preserve existing bridge scores, use --cache-only for a readout")
    try:
        with screen.screen_host("cache-only" if cache_only else "score-bridge"), runtime.run_lock(layout):
            checkpoint = screen.git_value("rev-parse", "HEAD")
            if not checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("bridge scoring needs a clean committed checkpoint")
            receipt = store.read_json(directory / "render.json")
            contract = store.read_json(layout.config / "review-bridge-v1.json")
            plan = store.read_json(directory / "bridge.json")
            if (receipt["status"] != "rendered" or receipt["workloadSHA256"] != store.sha256_file(directory / "bridge.json")
                    or plan["contract"] != contract):
                raise MultimodalError("bridge receipt mismatch")
            inputs = [row for seed in contract["seedSets"] for row in review_bridge.requests(seed)]
            attempts = [dict(row, repeat=i) for row in inputs
                        for i in range(2 if row["seedSet"] == contract["repeatSeedSet"] else 1)]
            if review_bridge.fingerprint(layout, inputs) != contract["binding"] or attempts != plan["attemptsPerArm"]:
                raise MultimodalError("bridge workload drift")
            voices = {v["voice"]: v for v in screen.build_plan(screen.load_screen("metal4-parity-clone"),
                                                              contract["seedSets"][0])["voices"]}
            outcomes, takes = {}, {}
            for arm in ("stable", "candidate"):
                path = directory / arm / "outcomes.json"
                if store.sha256_file(path) != receipt["outcomeSHA256"][arm]:
                    raise MultimodalError("bridge outcomes changed")
                outcomes[arm] = store.read_json(path)
                takes[arm] = _inputs(directory, arm, attempts, outcomes[arm], voices)
            paired = review_bridge.paired_outcomes({r["takeID"] for r in outcomes["stable"]},
                                                   outcomes["stable"], outcomes["candidate"])
            if paired != receipt["pairedOutcomes"]:
                raise MultimodalError("bridge pairing mismatch")
            registry, identities = screen.scoring_identities(True)
            counts = {}
            all_takes = takes["stable"] + takes["candidate"]
            if not cache_only:
                for model_id in identities:
                    model = registry[model_id]
                    unique = {(t["audioSHA256"], store.take_variant(model, t)): t for t in all_takes}
                    report = runtime.run_runner(model, list(unique.values()), layout=layout, echo=lambda _: None)
                    counts[model_id] = {"cached": report.cached, "ran": report.ran, "failed": len(report.failed)}
            scores = {}
            for arm, entries in takes.items():
                arm_scores, _, runners = screen.cached_scores(entries, True)
                if runners != identities:
                    raise MultimodalError("evaluator identity changed")
                scores[arm] = arm_scores
            if screen.git_value("rev-parse", "HEAD") != checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("checkout changed during evaluation")
            result = {"status": "diagnostic-only", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                      "renderSHA256": store.sha256_file(directory / "render.json"), "scoredAtCommit": checkpoint,
                      "evaluatorSHA256": identities, "pairedOutcomes": paired, "runnerCounts": counts,
                      "perArm": {arm: summary(rows, scores[arm], attempts) for arm, rows in outcomes.items()},
                      "firstDrawComparison": paired_metrics(outcomes, scores, attempts)}
            if not cache_only:
                store.write_json_atomic(directory / "scores.json", {"summary": result, "scores": scores})
            return result
    except (screen.ScreenError, runtime.RunnerError, runtime.LockBusy) as error:
        raise MultimodalError("bridge host, evaluator or cache unavailable") from error
