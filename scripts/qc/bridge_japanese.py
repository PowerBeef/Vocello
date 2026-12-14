"""Report-only Japanese bridge diagnostics. Never write or return transcripts or audio."""

from __future__ import annotations

from collections import Counter
import json
import math
import os
from statistics import mean, median
import subprocess
import sys
from typing import Any

import quality_screen as screen
from qc import runtime, store
from qc.review_contract import MultimodalError


def _read_batch(pairs: list[list[str]]) -> dict:
    """Run in the pinned ONNX environment. Compare both scripts with the same reader."""
    from qc.runners import espeak_g2p

    reader = espeak_g2p.JapaneseReader()
    engine = espeak_g2p.default_engine()
    rates = []
    for expected, heard in pairs:
        ref = espeak_g2p.g2p_espeak(expected, "japanese", reader=reader, engine=engine)
        hyp = espeak_g2p.g2p_espeak(heard, "japanese", reader=reader, engine=engine)
        rates.append({"kana": screen.error_rate(reader.read(expected), reader.read(heard), "japanese"),
                      "ipa": screen.edit_distance(ref, hyp) / len(ref) if ref else None})
    return {"reader": reader.name, "rates": rates}


def _readings(layout: store.Layout, pairs: list[list[str]]) -> dict:
    if runtime.verify_runtime(layout, "onnx"):
        raise MultimodalError("verify the installed ONNX environment for Japanese readings")
    # Send transcripts over a local pipe. Only reading edit rates return.
    env = dict(os.environ, PYTHONPATH=str(layout.scripts.resolve()), PYTHONNOUSERSITE="1")
    env.pop("VIRTUAL_ENV", None)
    try:
        job = subprocess.run([str(runtime.runtime_python(layout, "onnx")), "-m", "qc.bridge_japanese"],
                             input=json.dumps(pairs), capture_output=True, text=True, timeout=60,
                             cwd=layout.root, env=env, check=True)
        return json.loads(job.stdout)
    except (subprocess.SubprocessError, ValueError, OSError) as error:
        raise MultimodalError("Japanese readings unavailable") from error


def _language(output: dict) -> str:
    windows = output.get("languageWindows")
    language = output.get("language")
    if not language:
        return "missing"
    if language != "japanese" or any(w.get("language") not in ("japanese", None) for w in windows or []):
        return "otherOrMixed"
    if not windows or any(not w.get("language") for w in windows):
        return "wholeFileOnly"
    return "japaneseThroughout"


def _stats(values: list[Any]) -> dict:
    found = [v for v in values if type(v) in (int, float) and math.isfinite(v) and v >= 0]
    return {"n": len(found), "missing": len(values) - len(found),
            "mean": mean(found) if found else None, "median": median(found) if found else None}


def _group(rows: list[dict]) -> dict:
    generated = [r for r in rows if r["status"] != "refused"]
    models = {}
    for model in screen.ASR_MODELS:
        observations = [r[model] for r in generated]
        models[model] = {k: _stats([v.get(k) for v in observations]) for k in ("boundedCER", "kana", "ipa")}
        models[model]["language"] = Counter(v["language"] for v in observations)
    return {"firstDraws": len(rows), "outcomes": Counter(r["status"] for r in rows),
            "durationSeconds": _stats([r["duration"] for r in generated]),
            "frameActivityAtMinus50dBFS": {key: _stats([r["activity"][key] for r in generated]) for key in
                                          ("aboveFloorSeconds", "longestInteriorSeconds",
                                           "interiorAtLeast350ms", "interiorAtLeast600ms")},
            "fastQC": Counter(r["qc"] for r in generated),
            "writtenOutput": Counter(r["written"] for r in generated),
            "instability": Counter(r["instability"] for r in generated),
            "bothHighByFastQC": Counter(r["qc"] for r in generated if r["status"] == "bothHigh"),
            "models": models}


def details(layout: store.Layout, attempts: list[dict], outcomes: dict, takes: dict,
            registry: dict, identities: dict, scores: dict) -> dict:
    from qc.bridge_analysis import _rates
    from qc.multimodal_audio import frame_activity, read_wav_mono_float

    pairs: list[list[str]] = []
    destinations: list[dict] = []
    groups: dict[str, dict] = {}
    index = {arm: {t["takeID"]: t for t in entries} for arm, entries in takes.items()}
    for item, left, right in zip(attempts, outcomes["stable"], outcomes["candidate"], strict=True):
        if item["repeat"] or item["request"]["language"] != "japanese":
            continue
        group = groups.setdefault(item["case"], {"stable": [], "candidate": []})
        for arm, result in (("stable", left), ("candidate", right)):
            row: dict[str, Any] = {"status": result["outcome"]}
            group[arm].append(row)
            if result["outcome"] == "refused":
                continue
            take = index[arm][result["takeID"]]
            qc = result.get("fastQC") or {}
            samples, rate = read_wav_mono_float(take["audio"])
            row["duration"] = samples.size / rate
            row["activity"] = frame_activity(samples, rate)
            # The shipping verdict is the worse of the two sub-verdicts.
            # A clean file can still contain a slow or unstable generation.
            for key, field in (("qc", "verdict"), ("instability", "instabilityVerdict"),
                               ("written", "writtenOutputVerdict")):
                value = qc.get(field)
                row[key] = value if value in ("pass", "warn", "fail") else "unavailable"
            valid = _rates(scores[arm][take["takeID"]])
            for index_in_pair, model in enumerate(screen.ASR_MODELS):
                key = store.take_variant(registry[model], take)
                cached = store.read_result(layout, model, take["audioSHA256"], key, identities[model])
                output = (cached or {}).get("outputs") or {}
                text = output.get("text")
                row[model] = {"language": _language(output),
                              "boundedCER": valid[index_in_pair] if valid else None}
                if (row[model]["language"] in ("japaneseThroughout", "wholeFileOnly")
                        and isinstance(text, str) and text.strip() and not output.get("truncated")):
                    pairs.append([take["text"], text])
                    destinations.append(row[model])
            row["status"] = ("missing" if valid is None else "bothHigh" if min(valid) >= screen.GROSS_ERROR_RATE
                             else "split" if max(valid) >= screen.GROSS_ERROR_RATE else "bothLower")
    if not groups:
        raise MultimodalError("no Japanese first draws")
    readings = _readings(layout, pairs)
    for row, reading in zip(destinations, readings["rates"], strict=True):
        row.update(reading)
    cases = {}
    for name, group in groups.items():
        cases[name] = {arm: _group(rows) for arm, rows in group.items()}
        cases[name]["stableToCandidate"] = Counter(
            f"{a['status']}/{b['status']}" for a, b in zip(group["stable"], group["candidate"], strict=True))
    return {"reader": readings["reader"], "runtimeSHA256": runtime.environment_identity(layout, "onnx"),
            "scope": "development-only", "cases": cases}


if __name__ == "__main__":
    print(json.dumps(_read_batch(json.load(sys.stdin)), allow_nan=False))
