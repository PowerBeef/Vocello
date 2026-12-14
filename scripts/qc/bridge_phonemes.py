"""Acoustic phone evidence on retained Japanese and French first draws. Never a gate."""
from __future__ import annotations

from collections import Counter
import math
from pathlib import Path
from statistics import mean
from typing import Any

import quality_screen as screen
from qc import bridge_analysis, detectors, features, models, phones, runtime, store
from qc.multimodal import session_dir
from qc.review_contract import MultimodalError

ARMS = ("stable", "candidate")
ROLES = ("g2p", "phones", "phonesB")
METRICS = ("per", "deletionRate", "substitutionRate", "insertionRate", "maxDeletionRun", "maxInsertionBurst")


def _recognized(output: dict) -> list[dict]:
    rows = output["phones"]
    if not isinstance(rows, list):
        raise MultimodalError("invalid phone sequence")
    previous = 0.0
    for row in rows:
        if (not isinstance(row.get("phone"), str) or not row["phone"]
                or any(type(row[k]) not in (float, int) or not math.isfinite(row[k]) for k in ("start", "end"))
                or not previous <= row["start"] < row["end"]):
            raise MultimodalError("invalid phone timing")
        previous = row["start"]
    return rows


def measure(language: str, outputs: dict[str, dict], model_dir: Path) -> dict | None:
    """Align two audio decoders directly to the script. Never compare ASR transcripts here."""
    if not all(outputs.get(role) for role in ROLES):
        return None
    g2p = outputs["g2p"]
    expected, words = g2p["phones"], g2p["words"]
    if not isinstance(expected, list) or expected != [p for word in words for p in word["phones"]]:
        raise MultimodalError("inconsistent expected phone sequence")
    optional = features.expected_optional(words, len(expected))
    observations = {}
    metrics = {}
    for role in ROLES[1:]:
        recognized = _recognized(outputs[role])
        if not expected or not recognized:
            return None
        aligned = phones.compare(expected, recognized, model_dir=model_dir, language=language, optional=optional)
        if aligned["distance"] != "panphon":
            raise MultimodalError("phonetic distance table unavailable")
        f = aligned["features"]
        if not f["expectedCount"] or not f["recognizedCount"]:
            return None
        observations[role] = aligned
        metrics[role] = {k: f[k] for k in METRICS}
    agreed = phones.agreement(observations["phones"], observations["phonesB"], model_dir=model_dir,
                              tolerance=features.INSERTION_AGREEMENT_SECONDS)
    # Anchor insertions by progress through the script, never by proportional wall time.
    size = len(observations["phones"]["expected"])
    cursor = 0
    thirds = [0, 0, 0]
    for i, op in enumerate(observations["phones"]["ops"]):
        if i in agreed["agreed"]:
            thirds[min(2, 3 * cursor // size)] += 1
        if op["op"] != "ins":
            cursor += 1
    result = agreed["features"]
    metrics["agreement"] = dict(insertionRate=result["insertionRate"], repeatRuns=result["repeatCount"],
                                insertedFirst=thirds[0], insertedMiddle=thirds[1], insertedLast=thirds[2])
    return metrics


def _aggregate(pairs: list[dict]) -> dict[str, Any]:
    matched = [p for p in pairs if all(p.get(arm) for arm in ARMS)]
    report: dict[str, Any] = {"plannedPairs": len(pairs), "matchedPairs": len(matched),
                              "outcomes": Counter(p["outcomes"] for p in pairs)}
    for arm in ARMS:
        report[arm] = {"available": sum(p[arm] is not None for p in pairs)}
        if matched:
            report[arm]["matchedMeans"] = {
                role: {k: mean(p[arm][role][k] for p in matched) for k in values}
                for role, values in matched[0][arm].items()}
    directions = Counter()
    for pair in matched:
        changes = [pair["candidate"][role]["per"] - pair["stable"][role]["per"] for role in ROLES[1:]]
        directions["bothHigher" if min(changes) > 0 else "bothLower" if max(changes) < 0 else "mixedOrTied"] += 1
    report["phoneErrorDirection"] = directions
    return report


def _selected(attempts: list[dict], outcomes: dict) -> dict[str, dict]:
    selected = {}
    for item, a, b in zip(attempts, outcomes["stable"], outcomes["candidate"], strict=True):
        if item["repeat"] or item["request"]["language"] not in ("japanese", "french"):
            continue
        name = item["case"]
        if name.startswith(("french-cross-", "french-same-")):
            name = name.rsplit("-", 1)[0]
        selected[a["takeID"]] = {"case": name, "outcomes": a["outcome"] + "/" + b["outcome"],
                                 "stable": None, "candidate": None}
    if not selected:
        raise MultimodalError("no planned Japanese or French first draws")
    return selected


def _read(layout: store.Layout, directory: Path, *, fill: bool, japanese: dict | None = None) -> tuple[dict, dict]:
    attempts, outcomes, takes, _ = bridge_analysis.verified_render(layout, directory)
    selected = _selected(attempts, outcomes)
    entries = [(arm, t) for arm in ARMS for t in takes[arm] if t["takeID"] in selected]
    ids = detectors.load_config(layout)["models"]
    registry = {m["id"]: m for m in models.load_registry(layout)}
    evaluators = {role: registry[ids[role]] for role in ROLES}
    required = list(evaluators.values()) if fill else [evaluators["g2p"]]
    if any(r["status"] != "ok" for r in models.verify_models(layout, required)):
        raise MultimodalError("installed phoneme model files do not match pins")
    identities = {role: {"id": model["id"], "runnerSHA256": runtime.runner_identity(layout, model)}
                  for role, model in evaluators.items()}
    counts = {}
    if fill:
        for role, model in evaluators.items():
            unique = {(t["audioSHA256"], store.take_variant(model, t)): t for _, t in entries}
            report = runtime.run_runner(model, list(unique.values()), layout=layout, echo=lambda _: None)
            if report.runner_sha != identities[role]["runnerSHA256"] or report.timed_out or report.exit_code not in (None, 0, 1):
                raise MultimodalError("phoneme evaluator failed or changed")
            counts[role] = {"cached": report.cached, "ran": report.ran, "failed": len(report.failed),
                            "skipped": report.skipped, "seconds": report.seconds}
    bindings = {}
    unavailable = Counter()
    for arm, take in entries:
        evidence = {}
        for role, model in evaluators.items():
            result = store.read_result(layout, model["id"], take["audioSHA256"], store.take_variant(model, take),
                                       identities[role]["runnerSHA256"])
            bindings[take["token"] + "/" + role] = store.sha256_text(store.canonical_json(result))
            if not result or "error" in result or not result["outputs"].get("phones"):
                unavailable[role] += 1
            else:
                evidence[role] = result["outputs"]
        selected[take["takeID"]][arm] = measure(take["language"], evidence, layout.model_dir(ids["g2p"]))
        if japanese is not None and take["language"] == "japanese":
            japanese[arm, take["takeID"]] = (take, evidence)
    cases = {p["case"] for p in selected.values()}
    summary = {"schema": "vocello.qc.bridge-phonemes/1", "scope": "development-only", "neverGates": True,
               "independentEvaluation": "NOT_ASSESSED", "renderSHA256": store.sha256_file(directory / "render.json"),
               "models": identities, "unavailableInputs": dict(unavailable),
               "evidenceSHA256": store.sha256_text(store.canonical_json(bindings)),
               "cases": {name: _aggregate([p for p in selected.values() if p["case"] == name]) for name in sorted(cases)}}
    return {"summary": summary, "pairs": selected}, counts


def _replay(layout: store.Layout, directory: Path, japanese: dict | None) -> dict:
    path = directory / "phonemes.json"
    if path.is_symlink() or (japanese is not None and not path.is_file()):
        raise MultimodalError("missing or linked phoneme receipt")
    analysis, _ = _read(layout, directory, fill=False, japanese=japanese)
    if path.exists() and store.canonical_json(store.read_json(path)["analysis"]) != store.canonical_json(analysis):
        raise MultimodalError("cached phoneme evidence changed")
    return analysis


def analyze(layout: store.Layout, session: str, *, fill: bool = False, sentences_from: str | None = None) -> dict[str, Any]:
    """Cache-only by default. A separate, one-time receipt preserves every exposed pair."""
    directory = session_dir(layout, session)
    target = directory / "phonemes.json"
    if sentences_from is not None and (fill or sentences_from == session):
        raise MultimodalError("sentence analysis requires the original and follow-up caches")
    try:
        with screen.screen_host("bridge-phonemes" if fill else "cache-only"), runtime.run_lock(layout):
            checkpoint = screen.git_value("rev-parse", "HEAD")
            if not checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("phoneme comparison needs a clean committed checkpoint")
            if target.is_symlink() or (fill and target.exists()):
                raise MultimodalError("preserve the existing phoneme receipt")
            extra, counts = {}, {}
            if fill:
                analysis, counts = _read(layout, directory, fill=True)
            elif sentences_from is not None:
                from qc import bridge_japanese

                original, followup = {}, {}
                second = session_dir(layout, sentences_from)
                analysis = _replay(layout, directory, original)
                later = _replay(layout, second, followup)
                extra = {"sentenceComparison": bridge_japanese.sentence_comparison(
                    layout, (directory, analysis, original), (second, later, followup))}
            else:
                analysis = _replay(layout, directory, None)
            if screen.git_value("rev-parse", "HEAD") != checkpoint or screen.git_value("status", "--porcelain"):
                raise MultimodalError("checkout changed during phoneme comparison")
            if fill:
                store.write_json_atomic(target, {"hostCommit": checkpoint, "runnerCounts": counts, "analysis": analysis})
            return {**analysis["summary"], **extra, "runnerCounts": counts, "retainedReceipt": target.exists()}
    except (screen.ScreenError, runtime.RunnerError, runtime.LockBusy) as error:
        raise MultimodalError("phoneme host, evaluator or cache unavailable") from error
