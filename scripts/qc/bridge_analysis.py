"""Join only verified bridge outputs. Report paired development observations, never a gate."""

from __future__ import annotations

from collections import Counter
import math
from pathlib import Path
from typing import Any

import quality_screen as screen
from qc import numeric_sequence, project_evidence, review_bridge, runtime, store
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
        if audio.parent.is_symlink() or audio.is_symlink():
            raise MultimodalError("linked bridge outcome")
        if "evidence" in result:
            project_evidence.verify(audio, result["outcome"], result["evidence"])
        if result["outcome"] == "refused" and result["exit"] != 0 and not audio.exists():
            continue
        if (result["outcome"] != "generated" or result["exit"] != 0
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


def refusal_counts(rows: list[dict]) -> dict:
    reasons: Counter[str] = Counter()
    stages: Counter[str] = Counter()
    for row in rows:
        if row["outcome"] == "refused":
            receipt = row.get("evidence", {})
            reason, stage = receipt.get("reason"), receipt.get("stage")
            allowed = (*project_evidence.QC_REASONS, "qc_rejected", "generation.incomplete")
            reasons[reason if reason in allowed else "unknown"] += 1
            stages[stage if stage in ("segment", "joined") else "unknown"] += 1
    return {"reasons": dict(reasons), "stages": dict(stages)}


def _digit_grouping(expected: str, heard: str | None, language: str) -> str:
    """Only for the isolated digit fixture. Never infer how words were spoken."""
    return numeric_sequence.observe(expected, heard, language)["grouping"]


def digit_counts(layout: store.Layout, entries: list[dict], first: set[str],
                 registry: dict, identities: dict) -> tuple[dict, dict]:
    counts = {model: Counter() for model in screen.ASR_MODELS}
    forms = {model: Counter() for model in screen.ASR_MODELS}
    for take in entries:
        if take["cell"] != "numeric-sequence" or take["takeID"] not in first:
            continue
        for model, tally in counts.items():
            key = store.take_variant(registry[model], take)
            cached = store.read_result(layout, model, take["audioSHA256"], key, identities[model])
            output = (cached or {}).get("outputs") or {}
            finding = numeric_sequence.observe(take["text"], output.get("text"), take["language"],
                                               truncated=output.get("truncated", False) is not False)
            tally[finding["grouping"]] += 1
            forms[model][finding["form"]] += 1
    return counts, forms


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
    def similarity_change(field: str) -> dict:
        deltas = []
        for key in eligible:
            a, b = (scores[arm][key].get(field) for arm in ("stable", "candidate"))
            if all(type(v) in (int, float) and math.isfinite(v) for v in (a, b)):
                deltas.append(b - a)
        return change(deltas)
    return {"firstDraws": len(attempts) - repeats, "sharedGenerated": len(eligible),
            "errorRate": changes, "cloneSimilarity": similarity_change("speakerSimilarity"),
            "cloneWorstWindow": similarity_change("speakerSimilarityWorstWindow"),
            "cloneLate": similarity_change("speakerSimilarityLate")}


def first_draw_cases(rows: list[dict], scores: dict, attempts: list[dict]) -> dict:
    grouped: dict[str, list[int]] = {}
    for i, item in enumerate(attempts):
        if not item["repeat"]:
            grouped.setdefault(item["case"], []).append(i)
    fields = ("generated", "refused", "warned", "bothHigh", "split", "missingRecognition")
    result = {}
    for case, indices in grouped.items():
        values = summary([rows[i] for i in indices], scores, [attempts[i] for i in indices])
        result[case] = {k: values[k] for k in fields}
    return result


def verify_replay(stored: dict, render_sha: str, identities: dict, scores: dict) -> None:
    if (stored["summary"]["renderSHA256"] != render_sha
            or stored["summary"]["evaluatorSHA256"] != identities
            or store.canonical_json(stored["scores"]) != store.canonical_json(scores)):
        raise MultimodalError("cached bridge scores differ from retained evidence")


def verified_render(layout: store.Layout, directory: Path) -> tuple[list[dict], dict, dict, dict]:
    """Bind every attempt, outcome, reference and PCM before any bridge analysis."""
    if directory.is_symlink() or not directory.resolve().is_relative_to(layout.private.resolve()):
        raise MultimodalError("bridge outside private storage")
    for path in ("render.json", "bridge.json", "stable", "candidate", "stable/outcomes.json", "candidate/outcomes.json"):
        if (directory / path).is_symlink():
            raise MultimodalError("linked bridge input")
    receipt = store.read_json(directory / "render.json")
    plan = store.read_json(directory / "bridge.json")
    contract, attempts = review_bridge.workload(layout, japanese="study" in plan["contract"])
    if (receipt["status"] != "rendered"
            or receipt["workloadSHA256"] != store.sha256_file(directory / "bridge.json")
            or plan["contract"] != contract):
        raise MultimodalError("bridge receipt mismatch")
    if store.canonical_json(attempts) != store.canonical_json(plan["attemptsPerArm"]):
        raise MultimodalError("bridge workload drift")
    voices = {}
    if any("reference" in row for row in attempts):
        clone = screen.build_plan(screen.load_screen("metal4-parity-clone"), contract["seedSets"][0])
        voices = {v["voice"]: v for v in clone["voices"]}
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
    return attempts, outcomes, takes, paired


def score(layout: store.Layout, session: str, *, cache_only: bool = False, japanese_details: bool = False) -> dict:
    directory = session_dir(layout, session)
    if japanese_details and not cache_only:
        raise MultimodalError("Japanese diagnostics require --cache-only")
    if not cache_only and (directory / "scores.json").exists():
        raise MultimodalError("preserve existing bridge scores, use --cache-only for a readout")
    try:
        with screen.screen_host("cache-only" if cache_only else "score-bridge"), runtime.run_lock(layout):
            checkpoint = screen.git_value("rev-parse", "HEAD")
            if not checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("bridge scoring needs a clean committed checkpoint")
            attempts, outcomes, takes, paired = verified_render(layout, directory)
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
            digits, forms = {}, {}
            for arm, entries in takes.items():
                arm_scores, _, runners = screen.cached_scores(entries, True)
                if runners != identities:
                    raise MultimodalError("evaluator identity changed")
                scores[arm] = arm_scores
                first = {r["takeID"] for r, item in zip(outcomes[arm], attempts, strict=True) if not item["repeat"]}
                digits[arm], forms[arm] = digit_counts(layout, entries, first, registry, identities)
            result = {"status": "diagnostic-only", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                      "renderSHA256": store.sha256_file(directory / "render.json"), "scoredAtCommit": checkpoint,
                      "evaluatorSHA256": identities, "pairedOutcomes": paired, "runnerCounts": counts,
                      "perArm": {arm: summary(rows, scores[arm], attempts) for arm, rows in outcomes.items()},
                      "refusals": {arm: refusal_counts(rows) for arm, rows in outcomes.items()},
                      "firstDrawDigitGrouping": digits,
                      "firstDrawDigitForms": forms,
                      "firstDrawCases": {arm: first_draw_cases(rows, scores[arm], attempts)
                                         for arm, rows in outcomes.items()},
                      "firstDrawComparison": paired_metrics(outcomes, scores, attempts)}
            if cache_only and (directory / "scores.json").is_file():
                verify_replay(store.read_json(directory / "scores.json"), result["renderSHA256"], identities, scores)
            if japanese_details:
                from qc import bridge_japanese

                result["japanese"] = bridge_japanese.details(layout, attempts, outcomes, takes,
                                                             registry, identities, scores)
            if screen.git_value("rev-parse", "HEAD") != checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("checkout changed during evaluation")
            if not cache_only:
                store.write_json_atomic(directory / "scores.json", {"summary": result, "scores": scores})
            return result
    except (screen.ScreenError, runtime.RunnerError, runtime.LockBusy) as error:
        raise MultimodalError("bridge host, evaluator or cache unavailable") from error
