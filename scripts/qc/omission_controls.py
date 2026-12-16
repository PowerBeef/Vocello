"""Check sentence flags against known losses in four-passage sequences.

Use individual public recordings and their frozen *measurements*. Assemble
the expected and recognized token sequences, without re-encoding their
audio. Never expose source words or infer a natural listening threshold.
"""
from __future__ import annotations

from collections import Counter
from itertools import accumulate

import quality_screen as screen
from qc import korean_content as ko, korean_omissions as single, korean_subsets as joint
from qc import phones, store, text_coverage as tc
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.omission-controls/1"
ASR = ("asrA", "asrB")
FULL = (0, 1, 2, 3)
ARMS = {"intact": FULL, "middle": (0, 2, 3), "last": (0, 1, 2), "double": (0, 3),
        "replacement": (0, 4, 2, 3), "extra": (0, 4, 1, 2, 3), "reordered": (0, 2, 1, 3)}
SOURCES = ("words", "single", *(str(n) for n in joint.PRICES))


def packet(row: dict, record: dict | None, result: dict, seconds: float) -> dict:
    language = row["language"]
    expected = phones.normalize((record or {}).get("phones") or [], language=language)
    heard = {}
    for key in ko.ROLES:
        values = result.get(key, {})
        heard[key] = [] if values.get("truncated") else [
            v["phone"] for v in phones.recognized_phones(values.get("phones") or [], language=language)]
    for key in ASR:
        reading = result.get(key, {})
        heard[key] = screen.normalized_units(reading["text"], language) if tc.usable(reading, seconds) else []
    return {"language": language, "id": row["audioSHA256"], "words": screen.normalized_units(row["text"], language),
            "phones": expected, "heard": heard}


def groups(rows: list[dict]) -> tuple[list[list[dict]], dict]:
    """Choose by stable hash and script only, never a successful recognition or a length fit."""
    ordered = sorted(rows, key=lambda r: identity([SCHEMA, r["id"]]))
    check(len({v["id"] for v in rows}) == len(rows))
    seen = set()
    selected = []
    exclusions = Counter()
    for row in ordered:
        k = tuple(row["words"])
        if not k:
            exclusions["empty"] += 1
        elif k in seen:
            exclusions["repeat"] += 1
        else:
            seen.add(k)
            selected.append(row)
    exclusions["remainder"] = len(selected) % 5
    return [selected[i:i+5] for i in range(0, len(selected) - 4, 5)], dict(exclusions)


def _observed(items: list[dict], key: str) -> list[str]:
    parts = [v["heard"][key] for v in items]
    return [w for part in parts for w in part] if all(parts) else []


def _word_flags(intended: list[list[str]], actual: list[list[str]]) -> list[int] | None:
    target = [w for part in intended for w in part]
    try:
        left, right = [tc.Alignment(target, tokens) for tokens in actual]
    except ValueError:
        return None
    loss = [not (a | b) & tc.MATCH for a, b in zip(left.options, right.options, strict=True)]
    start = 0
    flags = []
    for i, end in enumerate(accumulate(map(len, intended))):
        span = {"units": end - start, "unmatchedBoth": sum(loss[start:end])}
        if ko.sentence_review(span) == "review":
            flags.append(i)
        start = end
    return flags


def trial(group: list[dict], actual: list[dict]) -> dict:
    check(len(group) in (4, 5) and len({v["language"] for v in group + actual}) == 1)
    targets = [group[i]["phones"] for i in FULL]
    # No rival score enters the decision. Four-passage studies use the
    # following script as a placeholder, including wraparound.
    rivals = [group[4]["phones"]] * len(FULL) if len(group) == 5 else targets[1:] + targets[:1]
    words = _word_flags([group[i]["words"] for i in FULL], [_observed(actual, k) for k in ASR])
    decisions: dict[str, list[int] | None] = {"words": words}
    per_track = []
    for role in ko.ROLES:
        tokens = _observed(actual, role)
        one = single.contrasts(targets, rivals, tokens)
        multi = joint.costs(targets, rivals, tokens)
        if one is None or multi is None:
            return {k: words if k == "words" else None for k in SOURCES}
        per_track.append({"single": [v["full"] - v["drop"] for v in one],
                          **{str(c): [v["target"][j] for v in multi] for j, c in enumerate(joint.PRICES)}})
    # Require strict agreement. A split or tied score issues no omission flag.
    for name in SOURCES[1:]:
        decisions[name] = [i for i in FULL if all(t[name][i] > 0 for t in per_track)]
    return decisions


def evaluate(group: list[dict]) -> dict:
    return {name: trial(group, [group[i] for i in order]) for name, order in ARMS.items()}


def _count(arm: str, trials: list[dict], method: str) -> dict:
    lost = set(FULL).difference(ARMS[arm])
    available = [v[arm][method] for v in trials if v[arm][method] is not None]
    signals = [set(t) for t in available]
    return {"planned": len(trials), "assessed": len(signals), "any": sum(bool(s) for s in signals),
            "exact": sum(s == lost for s in signals), "allMissingFound": sum(lost <= s for s in signals) if lost else None,
            "flagsOnRetained": sum(bool(s - lost) for s in signals),
            "retained": len(signals) * (len(FULL) - len(lost)), "missing": len(signals) * len(lost),
            "retainedFlagCount": sum(len(s - lost) for s in signals),
            "missingFlagCount": sum(len(s & lost) for s in signals)}


def _summary(trials: list[dict], arms: tuple[str, ...] = tuple(ARMS)) -> dict:
    # Keep each method's coverage. Also compare on the exact same groups.
    result = {}
    for arm in arms:
        shared = [t for t in trials if all(t[arm][key] is not None for key in SOURCES)]
        result[arm] = {"planned": len(trials), "shared": len(shared),
                       "assessed": {k: sum(t[arm][k] is not None for t in trials) for k in SOURCES},
                       "methods": {k: _count(arm, shared, k) for k in SOURCES}}
    return result


def analyze(parent: dict, packets: list[dict], bindings: dict) -> dict:
    check(len(packets) == parent["summary"]["count"])
    rows, languages, excluded = [], {}, {}
    for lang in store.LANGUAGES:
        batch, excluded[lang] = groups([p for p in packets if p["language"] == lang])
        check(bool(batch))
        trials = [evaluate(group) for group in batch]
        languages[lang] = _summary(trials)
        rows.extend({"inputs": identity([v["id"] for v in g]), "language": lang, "arms": t}
                    for g, t in zip(batch, trials, strict=True))
    check(len(rows) * 5 + sum(sum(v.values()) for v in excluded.values()) == len(packets))
    summary = {"groups": len(rows), "passages": len(packets), "excluded": excluded, "languages": languages,
               "all": _summary([r["arms"] for r in rows]), "neverGates": True, "continuousSpeech": "NOT_ASSESSED"}
    return {"schema": SCHEMA, "controls": identity(parent), "inputs": identity(packets), "cache": identity(bindings),
            "scenarios": ARMS, "prices": joint.PRICES, "rows": rows, "summary": summary}
