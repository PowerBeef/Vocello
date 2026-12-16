"""Measure wording, cue fidelity and voice drift on the registered Japanese Design panel."""
from __future__ import annotations

from pathlib import Path
from statistics import median

import quality_screen as screen
from qc import fidelity, japanese_reading as reading, multimodal, reading_screen, store, voice_render, wespeaker_cache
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


def drift(bank: dict, hashes: dict) -> dict:
    def distance(left: str, right: str) -> float:
        similarities = [fidelity.similarity(bank[key], bank[hashes[right][k]]) for k, key in hashes[left].items()]
        check(all(s is not None for s in similarities))
        return round(1 - median(s for s in similarities if s is not None), 6)

    return {"betweenSeeds": distance("original", "alternate"), "label": distance("original", "label"),
            "labelAlternate": distance("alternate", "label-alternate")}


def assess(arms: dict, distances: dict, limit: float) -> dict:
    summaries = {k: v["summary"]["design"] for k, v in arms.items() if k != "repeat"}
    complete = all(v["measured"] == 12 and not v["kana"].get("unavailable") for v in summaries.values())
    report = {"arms": summaries, "speakerDistance": distances, "neverGates": True,
              "runs": {k: v["runs"]["voices"]["run"] for k, v in arms.items() if k != "repeat"},
              "accent": "NOT_ASSESSED", "preference": "NOT_ASSESSED"}
    if not complete or len(distances) != 2:
        return dict(report, stop=["incomplete"])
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
    if any(len(h) != 12 for h in hashes.values()) or any(v is None for v in primary.values()):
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
                check(len(base) == len(noise) == 12 and all("pcm" in r for r in [*base.values(), *noise.values()]))
                check({r["seed"] for r in requests(plan, "original")}.isdisjoint(
                    {r["seed"] for r in requests(plan, "alternate")}))
            arms[arm] = reading._collect(layout, folder, head, bundle, arm, {}, natural, create=create,
                                         design_draws=requests(plan, arm))
        for before, after in (("original", "label"), ("alternate", "label-alternate")):
            for k, record in arms[after]["bindings"].items():
                if "refused" in record:
                    continue
                old = arms[before]["bindings"][k]["trace"]
                check(record["trace"]["Prompt"] != old["Prompt"] and record["trace"]["TargetTokens"] == old["TargetTokens"])
        distances, proof = speakers(layout, source, folder, plan, arms, pins, create=create)
        report = assess(arms, distances, rule["maxAdditionalDistance"])
        reading._seal(folder / "results.json", {"arms": identity(arms), "speaker": proof, "report": report}, create=create)
        return report
