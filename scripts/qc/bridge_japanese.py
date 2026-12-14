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


def _prefix_costs(expected: list[str], heard: list[str]) -> list[int]:
    """Minimum unit edit cost against every prefix, including the empty prefix."""
    costs = list(range(len(heard) + 1))
    for i, symbol in enumerate(expected, 1):
        row = [i]
        for j, other in enumerate(heard):
            row.append(min(costs[j + 1] + 1, row[-1] + 1, costs[j] + (symbol != other)))
        costs = row
    return costs


def sentence_bounds(first: list[str], second: list[str], heard: list[str]) -> dict:
    """All optimal cuts between expected sentences. Neither endpoint alone selects an alignment."""
    if not first or not second or not heard or (len(first) + len(second)) * len(heard) > 1_000_000:
        raise MultimodalError("unavailable or oversized Japanese sentence comparison")
    left = _prefix_costs(first, heard)
    right = _prefix_costs(second[::-1], heard[::-1])[::-1]
    costs = [a + b for a, b in zip(left, right, strict=True)]
    optimum = min(costs)
    cuts = [i for i, cost in enumerate(costs) if cost == optimum]
    return {name: {"lower": min(values[i] for i in cuts) / size, "upper": max(values[i] for i in cuts) / size}
            for name, values, size in (("first", left, len(first)), ("second", right, len(second)))}


def _paired_directions(measured: dict, keys: set[str]) -> dict:
    """Count only directions shared by all four readers under every optimal cut."""
    roles = (*screen.ASR_MODELS, "phones", "phonesB")
    matched = keys.intersection(*(set(measured[arm][role]) for arm in ("stable", "candidate") for role in roles))
    result: dict[str, Any] = {"planned": len(keys), "matched": len(matched), "missing": len(keys - matched)}
    for sentence in ("first", "second"):
        counts = {"allHigher": 0, "allLower": 0, "mixedOrOverlapping": 0}
        for key in matched:
            deltas = []
            for role in roles:
                left = measured["stable"][role][key][sentence]
                right = measured["candidate"][role][key][sentence]
                deltas.append((right["lower"] - left["upper"], right["upper"] - left["lower"]))
            if all(low > 0 for low, _ in deltas):
                counts["allHigher"] += 1
            elif all(high < 0 for _, high in deltas):
                counts["allLower"] += 1
            else:
                counts["mixedOrOverlapping"] += 1
        result[sentence] = counts
    return result


def sentence_comparison(layout: store.Layout, original: tuple, followup: tuple) -> dict:
    """Join retained first draws only. Use separate renders solely to verify the reference partition."""
    from qc import phones

    def reference(entry: tuple) -> tuple[list[str], list[str]]:
        take, evidence = entry
        return (screen.normalized_units(take["text"], "japanese"),
                phones.normalize(evidence["g2p"]["phones"], language="japanese"))

    pieces = []
    for name in ("sentence-1", "sentence-2"):
        observations = [reference(row) for row in followup[2].values() if row[0]["cell"] == name]
        if not observations or any(v != observations[0] for v in observations):
            raise MultimodalError("inconsistent Japanese sentence references")
        pieces.append(observations[0])
    chars, sounds = zip(*pieces, strict=True)
    registry, identities = screen.scoring_identities(True)
    result: dict[str, Any] = {"unitCosts": True, "scope": "development-only", "neverGates": True,
                              "characters": list(map(len, chars)), "broadPhones": list(map(len, sounds))}
    for name, (directory, analysis, captured) in (("japanese-repeat", original), ("whole", followup)):
        frozen = store.read_json(directory / "scores.json")
        summary = analysis["summary"]
        if (frozen["summary"]["evaluatorSHA256"] != identities
                or frozen["summary"]["renderSHA256"] != summary["renderSHA256"]):
            raise MultimodalError("sentence evaluator or recording mismatch")
        group: dict[str, Any] = {"renderSHA256": summary["renderSHA256"], "arms": {}}
        roles = (*screen.ASR_MODELS, "phones", "phonesB")
        keys = {k for k, p in analysis["pairs"].items() if p["case"] == name}
        planned = len(keys)
        if not planned:
            raise MultimodalError("wrong Japanese session order")
        measured: dict[str, dict[str, dict]] = {arm: {k: {} for k in roles} for arm in ("stable", "candidate")}
        for arm in ("stable", "candidate"):
            for key, pair in analysis["pairs"].items():
                if pair["case"] != name or not pair[arm]:
                    continue
                take, evidence = captured[arm, key]
                if reference((take, evidence)) != (chars[0] + chars[1], sounds[0] + sounds[1]):
                    raise MultimodalError("sentence references do not compose the whole request")
                for role in ("phones", "phonesB"):
                    heard = phones.recognized_phones(evidence[role]["phones"], language="japanese")
                    measured[arm][role][key] = sentence_bounds(sounds[0], sounds[1], [r["phone"] for r in heard])
                for model in screen.ASR_MODELS:
                    variant = store.take_variant(registry[model], take)
                    cached = store.read_result(layout, model, take["audioSHA256"], variant, identities[model])
                    output = (cached or {}).get("outputs") or {}
                    text = output.get("text")
                    if (not isinstance(text, str) or not text.strip() or output.get("truncated")
                            or _language(output) in ("missing", "otherOrMixed")):
                        continue
                    if screen.error_rate(take["text"], text, "japanese") != frozen["scores"][arm][key]["errorRate"][model]:
                        raise MultimodalError("sentence recognition differs from retained evidence")
                    heard_units = screen.normalized_units(text, "japanese")
                    if heard_units:
                        measured[arm][model][key] = sentence_bounds(chars[0], chars[1], heard_units)
        for arm, outputs in measured.items():
            group["arms"][arm] = {}
            for role, data in outputs.items():
                paired = sorted(measured["stable"][role].keys() & measured["candidate"][role].keys())
                group["arms"][arm][role] = _bounds_summary([data[k] for k in paired], planned, len(data))
        group["pairedErrorDirection"] = _paired_directions(measured, keys)
        result[name] = group
    return result


def _bounds_summary(rows: list[dict], planned: int, available: int) -> dict:
    out: dict[str, Any] = {"planned": planned, "available": available, "matchedPairs": len(rows)}
    for name in ("first", "second"):
        if rows:
            lower, upper = ([r[name][key] for r in rows] for key in ("lower", "upper"))
            out[name] = {"meanLower": mean(lower), "meanUpper": mean(upper),
                         "minLower": min(lower), "maxUpper": max(upper),
                         "ambiguous": sum(a != b for a, b in zip(lower, upper))}
    return out


if __name__ == "__main__":
    print(json.dumps(_read_batch(json.load(sys.stdin)), allow_nan=False))
