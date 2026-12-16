"""Verify Mac Clone layouts and the separate reference-padding probe."""
from __future__ import annotations

import hashlib
from statistics import median

import quality_screen as screen
from qc import voice_measure, voice_plan
from qc.speech_cache import check

ALTERNATE = {"QWENVOICE_ICL_LAYOUT": "interleaved"}
DEFERRED = {"QWENVOICE_ICL_LAYOUT": "deferred"}
PADDING = {"QWENVOICE_REFERENCE_PADDING": "half-second"}
TRACE = {screen.parity.SWITCH: "1"}


def trace(notes: dict, digest: str, switches: dict, *, clone: bool = True) -> dict:
    """Bind both values and the structural consequence of selecting the alternate prompt."""
    data = b"".join(str(len(s.encode())).encode() + b":" + s.encode()
                    for k in sorted(switches) for s in (k, switches[k]))
    check(hashlib.sha256(data).hexdigest() == digest and notes["metal4Parity"] == "v1")
    result = {name: notes["metal4" + name + "SHA256"] for name in ("Prompt", "Codes", "Decoder")}
    if clone:
        result["Reference"] = notes["metal4ReferenceSHA256"]
    else:
        check("metal4ReferenceSHA256" not in notes and notes["metal4ReferenceFrames"] == "0")
    check(all(screen.parity.sha(v) for v in result.values()))
    return {**result, **{k: int(notes["metal4" + k]) for k in ("PrefillRows", "ReferenceFrames", "TargetTokens")}}


def control_matches(original: dict, control: dict) -> bool:
    return bool(original) and original.keys() == control.keys() and all(
        "trace" in c and {k: v for k, v in c.items() if k != "trace"} == original[key]
        for key, c in control.items())


def compare_trace(draw: dict, control: dict, candidate: dict, *, padding: bool = False) -> str | None:
    if "refused" in candidate:
        return "refused"
    a, b = control["trace"], candidate["trace"]
    if control["input"] != candidate["input"] or control["finish"] != candidate["finish"]:
        return "inputOrFinish"
    if draw["route"] == voice_plan.ROUTES[0]:
        return None if control == candidate else "changedAudioOnly"
    if padding:
        added = b["ReferenceFrames"] - a["ReferenceFrames"]
        # 12,000 samples at the 1,920-sample codec stride, rounded at the two file ends.
        if (a["ReferenceFrames"] <= 0 or added not in (6, 7) or b["PrefillRows"] - a["PrefillRows"] != added
                or a["TargetTokens"] != b["TargetTokens"] or a["Reference"] == b["Reference"]
                or a["Prompt"] == b["Prompt"]):
            return "wrongPadding"
        return None
    if any(a[k] != b[k] for k in ("Reference", "ReferenceFrames", "TargetTokens")):
        return "changedReferenceOrTokens"
    # Explicit French has three role rows, four language rows, speaker, pad and codec BOS.
    if not (a["Prompt"] != b["Prompt"] and a["PrefillRows"] > b["PrefillRows"] == b["ReferenceFrames"] + 10
            and b["ReferenceFrames"] > 0):
        return "wrongLayout"
    return None


def evaluate(rule: dict, draws: list[dict], arms: dict, floor: dict, *, padding: bool = False) -> dict:
    base, control, candidate = (arms[k] for k in ("base", "control", "candidate"))
    a, b = base["scores"], candidate["scores"]
    check(floor["investigate"] and control_matches(base["bindings"], control["bindings"])
          and control["pins"] == candidate["pins"] and a["runners"] == b["runners"])
    targets = [r for r in draws if r["stage"] == "reuse"]
    faults = [compare_trace(r, control["bindings"][r["id"]], candidate["bindings"][r["id"]], padding=padding)
              for r in targets]
    stops = {v for v in faults if v}
    if b["errors"] or b["runnerFailures"]:
        stops.add("runnerFailure")
    effects = {}
    for source in rule["sourceLanguages"]:
        ids = [r["id"] for r in targets if r["route"] == voice_plan.ROUTES[1] and r["refLanguage"] == source]
        pairs = [(a["measurements"][key], b["measurements"][key]) for key in ids]
        check(len(pairs) == 16)
        if any(v.get("coverage", {}).get("joint") is None or v.get("anchor") is None for p in pairs for v in p):
            stops.add(source + "-incomplete")
            continue
        before, after = (arm["summary"][source]["transcript"] for arm in (base, candidate))
        recovered = after["exact"] - before["exact"]
        worsened = sum(x["content"] != "dualSevere" and y["content"] == "dualSevere" for x, y in pairs)
        gains = {role: before["edit"][role] - after["edit"][role] for role in voice_measure.ASR}
        similarity = median(y["anchor"] - x["anchor"] for x, y in pairs)
        ratios = [y["seconds"] / x["seconds"] for x, y in pairs]
        effects[source] = {"netExact": recovered, "newSevere": worsened, "editReduction": gains,
                           "medianSimilarityChange": similarity, "medianDurationRatio": median(ratios),
                           "shortestRatio": min(ratios), "longestRatio": max(ratios),
                           "changedPCM": sum(x["pcm"] != y["pcm"] for x, y in pairs)}
        if worsened:
            stops.add(source + "-newSevere")
        if similarity < -rule["maxMedianSimilarityLoss"]:
            stops.add(source + "-voice")
        if recovered < (rule["minNetLoss"] if source == "korean" else 0):
            stops.add(source + "-wording")
        if source == "korean":
            for k, gain in gains.items():
                if gain <= floor["drift"][k]:
                    stops.add(source + "-" + k)
    return {"investigateFurther": not stops, "stop": sorted(stops), "effects": effects,
            "verifiedStructures": faults.count(None), "neverGates": True}


def include_witness(result: dict, witness: dict, rule: dict) -> dict:
    stops = set(result["stop"])
    for language in rule["sourceLanguages"]:
        pairs = witness["arms"]["candidate"][language]["layout"]
        changes = pairs["medianChange"]
        if pairs["speakerMeasured"] != 16 or len(changes) != 2 or min(changes) < -rule["maxMedianSimilarityLoss"]:
            stops.add(language + "-speakerCheck")
    return dict(result, stop=sorted(stops), investigateFurther=not stops)
