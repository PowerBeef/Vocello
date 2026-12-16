"""Short development rotation. Keep known failures and ordinary contrasts in view together.

The selection is intentionally outcome-informed. It can reproduce a problem quickly but
cannot estimate its prevalence, prove improvement or stand in for a registered screen.
"""
from __future__ import annotations

from collections import Counter

from qc import voice_measure, voice_plan as full
from qc.speech_cache import check

# These are pairs in the immutable calibration draw, never private text or a held-out reading.
BUILT_IN = {"italian-ono_anna", "japanese-ryan", "french-ryan", "german-aiden", "german-ono_anna"}
OTHER = {"german-ono_anna-repeat", "french-serena-second", "chinese-ryan-second",
         "japanese-ref1-1-reference"}
PITCH = ("japanese-pitch-eric", "english-pitch-uncle_fu", "korean-pitch-aiden", "italian-pitch-vivian")
KOREAN = ("korean-s0-2-ref", "korean-s1-5-ref")
CROSS = ("french", "italian")


def select(primary: list[dict], short: list[dict], pitch: list[dict], speakers: list[str], rotation: int) -> list[dict]:
    """Retain literal rows from the earlier studies, including text IDs, seeds and expected conditioning."""
    check(type(rotation) is int and 1 <= rotation <= 9 and len(set(speakers)) == len(speakers) == 9)
    built_in = set(BUILT_IN)
    design = {"italian-design-pace"}
    for i, lang in enumerate(full.LANGUAGES):
        built_in.add(lang + "-" + speakers[(i + rotation - 1) % len(speakers)])
        design.add(lang + "-design-" + full.TRAITS[(i + rotation - 1) % len(full.TRAITS)])
    anchors = {reference(lang, 1) for lang in full.LANGUAGES} | set(KOREAN)
    out = []
    for r in primary:
        if (r["id"] in OTHER | anchors
                or (r["pair"] in built_in and r["cell"] in ("neutral", "instructed", "auto"))
                or (r["pair"] in design and r["cell"] in ("0", "1"))
                or (r["stage"] == "reuse" and r["profile"] == 1 and not r["cross"])):
            out.append(r)
    for r in short:
        if (r["id"] in KOREAN or
                (r["stage"] == "reuse" and r["refLanguage"] == "korean" and r["language"] in CROSS)):
            out.append(r)
    out += [r for r in pitch if r["pair"] in PITCH and r["cell"] in ("low", "high")]
    ids = {r["id"] for r in out}
    check(OTHER | anchors <= ids and len(ids) == len(out)
          and Counter(r["stage"] for r in out) == {
              "references": 12, "reuse": 28, "voices": 3 * len(built_in) + 2 * len(design) + 3 + 2 * len(PITCH)}
          and len({(r["language"], r["mode"]) for r in out if r["stage"] != "references"}) == 30)
    return out


def reference(language: str, profile: int) -> str:
    if language == "korean":
        return KOREAN[profile]
    check(profile == 1 and language in full.LANGUAGES)
    return language + ("-ref1-1-reference" if language == "portuguese" else "-ref1-2-reference")


def selections(draws: list[dict], scores: dict) -> dict:
    """Keep the fixed reference or leave both routes missing. Never fall back to another recording."""
    refs = {r["id"]: r for r in draws if r["stage"] == "references"}
    check(set(refs) == set(scores) and len(refs) == 12)
    picks = {}
    for row in draws:
        if row["stage"] != "reuse":
            continue
        key = reference(row["refLanguage"], row["profile"])
        check(key in refs and refs[key]["language"] == row["refLanguage"]
              and refs[key]["profile"] == row["profile"] and set(refs[key]["script"]).isdisjoint(row["script"]))
        sample = scores[key]
        eligible = (sample["outcome"] == "generated" and sample["finishReason"] == "eos"
                    and 1 <= sample["seconds"] <= 30 and sample["content"] == "dualExact")
        picks[row["id"]] = key if eligible else None
    check(len(picks) == 28)
    return picks


def summary(draws: list[dict], scores: dict, rotation: int) -> dict:
    """Surface all large text signals and missing attempts separately from effect directions."""
    rows = [r for r in draws if r["id"] in scores]
    check(len(rows) == len(scores))
    contrasts = {}
    for pair in PITCH:
        keys = [pair + "-" + edge for edge in ("low", "high")]
        if all(k not in scores for k in keys):
            continue
        check(all(k in scores for k in keys))
        a, b = (scores[k] for k in keys)
        contrasts[pair] = None
        if all(v.get("content") == "dualExact" and "registerST" in v for v in (a, b)):
            contrasts[pair] = round(b["registerST"] - a["registerST"], 5)
    return {"part": rotation, "totalPlanned": len(draws), "observed": voice_measure._count(list(scores.values())),
            "large": [r["id"] for r in rows if scores[r["id"]].get("content") == "dualSevere"],
            "undelivered": {r["id"]: scores[r["id"]]["outcome"] for r in rows
                            if scores[r["id"]]["outcome"] != "generated"},
            "highMinusLowST": contrasts, "outcomeInformed": True, "releaseEvidence": False}
