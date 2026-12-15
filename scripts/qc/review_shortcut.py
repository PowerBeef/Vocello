"""Replay a proposed review shortcut against saved errors. Never selects or exempts a take."""

from __future__ import annotations

from collections import Counter
from pathlib import Path

import quality_screen as screen
from qc import multimodal, store
from qc.speech_cache import Cache, check, identity, locked


def _group(text: str, language: str) -> str:
    return identity((language, screen.normalized_units(text, language)))


def summarize(rows: list[dict], excluded: set[str] | None = None) -> dict:
    """Count every selected miss by recording and script. Never pool challenge arms."""
    allowed = [r for r in rows if not excluded or r["group"] not in excluded]
    generated = [r for r in allowed if r["outcome"] == "generated"]
    high = [r for r in generated if r["high"]]
    missed = [r for r in high if not r["review"]]
    return {"planned": len(rows), "outcomes": dict(Counter(r["outcome"] for r in rows)),
            "excludedOverlap": len(rows) - len(allowed),
            "remainingOutcomes": dict(Counter(r["outcome"] for r in allowed)),
            "files": len(generated), "texts": len({r["group"] for r in generated}),
            "bothHigh": len(high), "oneHigh": sum(r["oneHigh"] for r in generated),
            "warned": sum(r["warn"] for r in generated), "highWarned": sum(r["warn"] for r in high),
            "missingLanguage": sum(r["missing"] for r in generated),
            "truncated": sum(r["truncated"] for r in generated),
            "selected": sum(r["review"] for r in generated), "caught": len(high) - len(missed),
            "missed": len(missed), "textsWithMiss": len({r["group"] for r in missed}),
            "missesWithoutTruncation": sum(not r["truncated"] for r in missed),
            "missesWithUsableLanguage": sum(not r["truncated"] and not r["missing"] for r in missed)}


def _observation(item: dict, row: dict, outputs: dict, score: dict) -> dict:
    # Preserve the historical full screen rates even if a recognizer hit its cap.
    rates = [score["errorRate"][name] for name in screen.ASR_MODELS]
    langs = [outputs.get(role, {}).get("language") for role in ("asrA", "asrB")]
    missing = not all(isinstance(label, str) and label.strip() and label != "unknown" for label in langs)
    other = not missing and all(label != item["language"] for label in langs)
    fast, segments = row.get("fastQC") or {}, row.get("segments") or {}
    slow = any("speaking_rate_slow" in (flags or []) for flags in (fast.get("flags"), segments.get("warnings")))
    return {"missing": missing, "truncated": any(o.get("truncated") is True for o in outputs.values()),
            "warn": fast.get("verdict") == "warn" or bool(segments.get("warned")),
            "high": min(rates) >= screen.GROSS_ERROR_RATE, "review": slow or other,
            "oneHigh": min(rates) < screen.GROSS_ERROR_RATE <= max(rates)}


def _arm(cache: Cache, directory: Path, definition: str, seed: int, arm: str) -> tuple[list[dict], dict]:
    base = directory / (f"seeds{seed}" if seed in (1, 2) else f"seed{seed}")
    root = base / "arms" / arm
    for p in (base / "plan.json", *(root / f"{k}.json" for k in ("scores", "arm", "takes"))):
        check(p.resolve() == p.absolute())
    plan = screen.checked_plan(base / "plan.json")
    check(plan == screen.build_plan(screen.load_screen(definition), seed))
    view = screen.arm_view(base, arm, plan)
    meta = view["arm"]
    check(meta["optimization"] == "-O" and not meta["dirtyPaths"])
    for row in view["rows"].values():
        if row["outcome"] == "generated":
            path = root / row["wav"]
            check(path.resolve() == path.absolute() and path.resolve().is_relative_to(root))
    inputs = screen.scoring_inputs(root, arm, plan, view["rows"])
    scores, _, runners = screen.cached_scores(inputs, plan.get("kind") != "custom")
    check(view["scores"] == scores and runners == view["runners"])
    supplied = {t["takeID"]: t for t in inputs}
    data = []
    for spec in plan["takes"]:
        key = spec["takeID"]
        record = view["rows"][key]
        result = {"outcome": record["outcome"], "group": _group(spec["text"], spec["language"])}
        if result["outcome"] == "generated":
            take = supplied.pop(key)
            outputs = cache.read(take, record["durationSeconds"])
            check(set(outputs) == {"asrA", "asrB"})
            result.update(_observation(take, record, outputs, scores[key]), pcm=record["pcmSHA256"])
        data.append(result)
    check(not supplied)
    return data, {"plan": plan["planSHA256"], "scores": store.sha256_file(root / "scores.json"),
                  "commit": meta["commit"], "binary": meta["executableSHA256"]}


def analyze(layout: store.Layout, single: str, clone: str, stress: str) -> dict:
    with locked(layout):
        cache = Cache(layout, ("asrA", "asrB"))
        root = screen.managed_output_path("QVOICE_ARTIFACTS_MACOS") / "quality-screen"
        receipts = []
        def read(group: str, definition: str, seed: int, arm: str) -> list[dict]:
            rows, meta = _arm(cache, root / multimodal.validate_session_name(group), definition, seed, arm)
            receipts.append(meta)
            return rows
        pool = [row for kind, folder in (("single", single), ("clone", clone))
                for seed, arm in ((40, "base"), (41, "noise"))
                for row in read(folder, f"metal4-parity-{kind}", seed, arm)]
        known = {r["group"] for r in pool}
        pcm = {r["pcm"] for r in pool if "pcm" in r}
        check(len(pcm) == sum(r["outcome"] == "generated" for r in pool))
        result = {"original": summarize(pool)}
        for seed, arm in ((1, "base"), (2, "noise"), (1, "candidate")):
            rows = read(stress, "hash-merges-replicated", seed, arm)
            check(pcm.isdisjoint(r["pcm"] for r in rows if "pcm" in r))
            result["stress-" + arm] = summarize(rows, known)
        return {"schema": "vocello.qc.review-shortcut/1", "neverGates": True, "independentEvaluation": "NOT_ASSESSED",
                "historicalRatesIncludeTruncation": True, "grossErrorRate": screen.GROSS_ERROR_RATE,
                "counts": result, "inputsSHA256": identity(receipts), "cacheSHA256": identity(cache.digests)}
