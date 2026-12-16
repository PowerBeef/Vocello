"""Measure wording, cue fidelity and voice drift on the registered Japanese Design panel."""
from __future__ import annotations

from pathlib import Path
from statistics import fmean, median

import quality_screen as screen
from qc import fidelity, japanese_reading as reading, multimodal, reading_screen, store, voice_measure, voice_render, wespeaker_cache
from qc.speech_cache import Cache, check, identity, locked

ARMS = ("original", "repeat", "alternate", "label", "label-alternate")


def requests(plan: dict, arm: str) -> list[dict]:
    check(arm in ARMS)
    rows = [r.copy() for r in plan["draws"] if r["mode"] == "design" and r["stage"] == "voices"]
    check(len(rows) == len({r["id"] for r in rows}) == len({r["text"] for r in rows}) == 12)
    rule = plan["rule"]
    for row in rows:
        check(row["cell"] == "design" and row["hint"] == row["language"] == "japanese"
              and row["seed"] == screen.take_seed(rule, rule["seedSet"], row["pair"]))
        if arm.endswith("alternate"):
            row["seed"] = screen.take_seed(rule, rule["noiseSeedSet"], row["pair"])
        if arm.startswith("label"):
            row["brief"] = row["language"].title() + ", " + row["brief"]
    return rows


def comparison(a: dict, b: dict) -> dict:
    check(a.keys() == b.keys() and bool(a))
    results = {}
    for metric, success in (("words", "dualExact"), ("kana", "bothExact")):
        results[metric] = {"gain": sum(a[k][metric] != success == b[k][metric] for k in a),
                           "loss": sum(a[k][metric] == success != b[k][metric] for k in a)}
    results["newSevere"] = sum(a[k]["words"] != "dualSevere" == b[k]["words"] for k in a)
    results["newLong"] = sum(not a[k]["long"] and b[k]["long"] for k in a)
    return results


def paired_readings(plan: dict, arms: dict) -> dict:
    """Describe shared deliveries after verifying the study. Do not change its decision."""
    rows = {name: arms[name]["rows"] for name in ARMS if name != "repeat"}
    draws = requests(plan, "original")
    usable = {}
    for name, items in rows.items():
        check(items.keys() <= {d["id"] for d in draws})
        for d in draws:
            if d["id"] in items:
                check(items[d["id"]]["script"] == store.sha256_text(d["text"]))
        usable[name] = {k for k, v in items.items() if set(v["errors"]) == set(voice_measure.ASR)}

    comparisons = {}
    for left, right in (("original", "label"), ("alternate", "label-alternate")):
        ids = sorted(usable[left] & usable[right])
        comparisons[right] = {"matched": len(ids), "means": {
            name: {role: fmean(rows[name][k]["errors"][role] for k in ids) for role in voice_measure.ASR}
            for name in (left, right) if ids}}

    common = set.intersection(*usable.values())
    repeated = []
    for position, draw in enumerate(draws, 1):
        key = draw["id"]
        if key not in common or any(v[key]["words"] == "dualExact" for v in rows.values()):
            continue
        first = rows["original"][key]
        readings = [v[key]["kana"] for v in rows.values()]
        repeated.append({"position": position, "profile": draw["profile"],
                         "recordedExact": first["controlsExact"], "recordedKana": first["controlsKana"],
                         "designKana": readings.count("bothExact"), "unavailableKana": readings.count("unavailable")})
    return {"neverGates": True, "pronunciation": "NOT_ASSESSED", "edits": comparisons,
            "measuredAllFour": len(common), "neverExact": repeated}


def drift(bank: dict, hashes: dict) -> dict:
    common = set.intersection(*(set(h) for h in hashes.values()))
    check(bool(common))

    def distance(left: str, right: str) -> float:
        similarities = [fidelity.similarity(bank[hashes[left][k]], bank[hashes[right][k]]) for k in common]
        check(all(s is not None for s in similarities))
        return round(1 - median(s for s in similarities if s is not None), 6)

    return {"matched": len(common), "betweenSeeds": distance("original", "alternate"), "label": distance("original", "label"),
            "labelAlternate": distance("alternate", "label-alternate")}


def assess(arms: dict, distances: dict, limit: float) -> dict:
    summaries = {k: v["summary"]["design"] for k, v in arms.items() if k != "repeat"}
    complete = all(v["measured"] == 12 and not v["kana"].get("unavailable") for v in summaries.values())
    report = {"arms": summaries, "speakerDistance": distances, "neverGates": True,
              "runs": {k: v["runs"]["voices"]["run"] for k, v in arms.items() if k != "repeat"},
              "accent": "NOT_ASSESSED", "preference": "NOT_ASSESSED"}
    if not complete or len(distances) != 2 or any(d["matched"] != 12 for d in distances.values()):
        matched = {}
        for name, alt in (("original", "label"), ("alternate", "label-alternate")):
            a, b = arms[name]["rows"], arms[alt]["rows"]
            ids = a.keys() & b.keys()
            matched[alt] = {"matched": len(ids), "lostDeliveries": len(a.keys()-b.keys()),
                            "additionalDeliveries": len(b.keys()-a.keys()),
                            "changes": comparison({k: a[k] for k in ids}, {k: b[k] for k in ids}) if ids else {}}
        return dict(report, stop=["incomplete"], paired=matched)
    changes, stop = {}, set()
    for name, alt in (("original", "label"), ("alternate", "label-alternate")):
        old, new = summaries[name], summaries[alt]
        diff = comparison(arms[name]["rows"], arms[alt]["rows"])
        changes[alt] = diff
        for metric in ("words", "kana"):
            before, other = (summaries[k][metric].get("dualExact" if metric == "words" else "bothExact", 0)
                             for k in ("original", "alternate"))
            if diff[metric]["gain"] - diff[metric]["loss"] <= abs(before - other):
                stop.add(metric)
        if any(new["edit"][k] >= old["edit"][k] for k in ("asrA", "asrB")):
            stop.add("edit")
        if diff["newSevere"] or diff["newLong"] or new["language"].get("expected", 0) < 12:
            stop.add("safety")
    if any(max(v["label"], v["labelAlternate"]) > v["betweenSeeds"] + limit for v in distances.values()):
        stop.add("voice")
    return dict(report, paired=changes, stop=sorted(stop))


def speakers(layout: store.Layout, source: str, folder: Path, plan: dict, arms: dict, pins: dict,
             *, create: bool) -> tuple[dict, dict]:
    cache = Cache(layout)
    jobs, primary, hashes = {}, {}, {}
    for arm, record in arms.items():
        if arm == "repeat":
            continue
        directory = folder / (folder.name + "-" + arm)
        _, takes = voice_render.retained(directory, "voices", requests(plan, arm), pins["build"], {}, {})
        check(takes.keys() == record["rows"].keys())
        hashes[arm] = {}
        for k, take in takes.items():
            sha = take["audioSHA256"]
            jobs[sha] = take["audio"]
            hashes[arm][k] = sha
            outputs = cache.read(take, record["rows"][k]["seconds"], roles=("speaker",))
            primary[sha] = outputs.get("speaker", {}).get("whole")
    if not set.intersection(*(set(h) for h in hashes.values())) or any(v is None for v in primary.values()):
        return {}, {}
    second, proof = wespeaker_cache.verify(layout, source, folder, dict(sorted(jobs.items())), create=create)
    return ({"primary": drift(primary, hashes), "second": drift(second, hashes)},
            {"inputs": identity(cache.digests), "independent": proof})


def analyze(layout: store.Layout, source: str, parent: str, session: str, *, create: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    origin = multimodal.session_dir(layout, parent)
    with locked(layout, operation="voice-matrix" if create else "cache-only") as head:
        rule = store.read_json(screen.CONFIG)["diagnostics"]["japanese-design"]
        plan = store.read_json(origin / "plan.json")["plan"]
        check(identity(plan) == rule["planSHA256"] and rule["recorded"] and rule["requiresSelfTest"] is True)
        natural = reading._natural(layout, source, origin, plan, create=False)
        path = folder / "plan.json"
        if create:
            pins = reading_screen._pins(layout, head, plan["rule"])
            folder.mkdir(mode=0o700, exist_ok=False)
        else:
            pins = store.read_json(path)["pins"]
        bundle = {"plan": plan, "pins": pins, "diagnostic": rule, "parent": parent}
        reading._seal(path, bundle, create=create)
        arms = {}
        for arm in ARMS:
            if arm == "alternate":
                controls = arms["original"]["bindings"]
                before = store.read_json(origin / (parent + "-base") / "analysis.json")
                check(before["plan"] == identity(store.read_json(origin / "plan.json")))
                check(controls == arms["repeat"]["bindings"] == {k: before["bindings"][k] for k in controls})
            if arm == "label":
                base, noise = (arms[k]["bindings"] for k in ("original", "alternate"))
                check(len(base) == 12 and base.keys() == noise.keys() and all("pcm" in r for r in base.values()))
                check({r["seed"] for r in requests(plan, "original")}.isdisjoint(
                    {r["seed"] for r in requests(plan, "alternate")}))
            arms[arm] = reading._collect(layout, folder, head, bundle, arm, {}, natural, create=create,
                                         design_draws=requests(plan, arm))
        for before, after in (("original", "label"), ("alternate", "label-alternate")):
            for k, record in arms[after]["bindings"].items():
                if "refused" in record:
                    continue
                # A refused control has no prompt trace. The first seed has identical conditioning.
                baseline = arms[before]["bindings"][k]
                old = arms["original"]["bindings"][k]["trace"]
                if "refused" not in baseline:
                    check(old["Prompt"] == baseline["trace"]["Prompt"])
                check(record["trace"]["Prompt"] != old["Prompt"] and record["trace"]["TargetTokens"] == old["TargetTokens"])
        distances, proof = speakers(layout, source, folder, plan, arms, pins, create=create)
        report = assess(arms, distances, rule["maxAdditionalDistance"])
        reading._seal(folder / "results.json", {"arms": identity(arms), "speaker": proof, "report": report}, create=create)
        return {**report, "pairedReadings": paired_readings(plan, arms)}
