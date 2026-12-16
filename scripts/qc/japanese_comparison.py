"""Pre-registered diagnostic decision for the Built-in Japanese subset only."""
from __future__ import annotations

from qc import japanese_observations as observed
from qc.speech_cache import check

GROUPS = ("custom", "marked")


def structure(x: dict, y: dict, *, trial: bool = False) -> bool:
    if "trace" not in x or "trace" not in y or (x["input"], x["finish"]) != (y["input"], y["finish"]):
        return False
    a, b = x["trace"], y["trace"]
    if not a["TargetTokens"] == b["TargetTokens"] > 0 or not a["ReferenceFrames"] == b["ReferenceFrames"] == 0:
        return False
    if trial:
        # The full prefill uses all target rows, EOS and BOS. Trailing text uses one row.
        return a["Prompt"] != b["Prompt"] and a["PrefillRows"] - b["PrefillRows"] == a["TargetTokens"] + 1
    return a["Prompt"] == b["Prompt"] and a["PrefillRows"] == b["PrefillRows"]


def controls(plan: dict, base: dict, repeat: dict, noise: dict) -> dict:
    fixed = {k: base["bindings"][k] for k in repeat["bindings"]}
    known = plan["knownPCM"]
    stable = sum(fixed[k].get("pcm") == pcm for k, pcm in known.items())
    check(fixed.keys() == noise["bindings"].keys() and stable <= len(known))
    failures = []
    if stable != len(known):
        failures.append("priorChanged")
    if fixed != repeat["bindings"]:
        failures.append("repeatChanged")
    if any(not structure(fixed[k], noise["bindings"][k]) for k in fixed):
        failures.append("unmatched")
    if any(len(fixed) != sum(run["summary"][k]["measured"] for k in GROUPS) for run in (base, noise)):
        failures.append("incomplete")
    if sum(r["long"] or r["words"] == "dualSevere" for k, r in base["rows"].items() if k in fixed) < 2:
        failures.append("insufficientCases")
    drift = {}
    for name in GROUPS:
        a, b = (v["summary"][name] for v in (base, noise))
        drift[name] = {"long": abs(a.get("long", 0) - b.get("long", 0)),
                       "severe": abs(a["words"].get("dualSevere", 0) - b["words"].get("dualSevere", 0)),
                       "edit": {k: abs(a["edit"][k] - b["edit"][k]) for k in observed.ASR if k in a["edit"] and k in b["edit"]}}
    return {"repeat": fixed == repeat["bindings"], "knownIdentical": stable, "drift": drift,
            "investigate": not failures, "stop": failures}


def compare(base: dict, trial: dict, floor: dict) -> dict:
    check(floor["investigate"])
    stops, groups = [], {}
    for name in GROUPS:
        ids = [k for k, val in base["rows"].items() if k in trial["bindings"] and ("ratio" in val) == (name == "custom")]
        before, after = base["summary"][name], trial["summary"][name]
        check(len(ids) == before["attempts"] == after["attempts"] > 0)
        matched = sum(structure(base["bindings"][k], trial["bindings"][k], trial=True) for k in ids)
        if matched != len(ids) or after["measured"] != len(ids):
            stops.append(name + "-missingOrMismatched")
            groups[name] = {"matched": matched, "planned": len(ids)}
            continue
        pairs = [(base["rows"][k], trial["rows"][k]) for k in ids]
        changes = {"newLong": sum(not x["long"] and y["long"] for x, y in pairs),
                   "newSevere": sum(x["words"] != "dualSevere" and y["words"] == "dualSevere" for x, y in pairs),
                   "lostExact": sum(x["words"] == "dualExact" and y["words"] != "dualExact" for x, y in pairs),
                   "lostKana": sum(x["kana"] == "bothExact" and y["kana"] != "bothExact" for x, y in pairs)}
        for key, count in changes.items():
            if count:
                stops.append(name + "-" + key)
        gain = before["long"] - after["long"]
        if before["long"] and gain <= floor["drift"][name]["long"]:
            stops.append(name + "-drift")
        errors = {k: after["edit"][k] - before["edit"][k] for k in observed.ASR}
        if max(errors.values()) > 0:
            stops.append(name + "-edits")
        groups[name] = {"matched": matched, "planned": len(ids), "fewerLong": gain, "editChange": errors, **changes}
    if not any(r.get("fewerLong", 0) > 0 for r in groups.values()):
        stops.append("noLengthGain")
    return {"effects": groups, "investigateFurther": not stops, "stop": stops, "neverGates": True}
