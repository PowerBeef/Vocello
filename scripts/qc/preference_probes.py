"""Read-only local wording and delivery probes. These observations never vote in QC."""
from __future__ import annotations

from collections import Counter, defaultdict

import quality_screen as screen
from qc import detectors, features, phones, preference_controls, store, text_coverage, wording_controls as wording
from qc.speech_cache import Cache, check, identity

PHONE_ROLES = ("phones", "phonesB")


def span_vote(text: list, heard: tuple, start: int, end: int) -> tuple:
    """Abstain on ambiguous boundaries, including insertions touching either cut."""
    def test(words):
        if not words:
            return None
        lo, hi = text_coverage.Alignment(text, words).bounds(start, end)["edits"]
        return None if lo == 0 < hi else hi == 0
    return tuple(test(words) for words in heard)


def windows(text: list, heard: tuple, novel: str):
    """Fixed blocks from the left. Re-align each counterfactual in the full context."""
    check(novel not in text and len(heard) == 2)
    for start in range(0, len(text) - 4, 5):
        mid = start + 2
        original = span_vote(text, heard, start, start + 5)
        variants = {}
        for label, insert, replaced in (("substitution", [novel], 1), ("omit", [], 1), ("add", [novel], 0)):
            edited = text[:mid] + insert + text[mid + replaced:]
            variants[label] = span_vote(edited, heard, start, start + 5 + len(edited) - len(text))
        yield {**{label: preference_controls.votes(original, v) for label, v in variants.items()},
               "same": preference_controls.votes(original, original),
               "neither": preference_controls.votes(variants["omit"], variants["substitution"])}


def controls(layout: store.Layout, study, challenge: dict) -> dict:
    cache = Cache(layout, wording.ROLES)
    cases, _, _, pins = wording._source(layout, study, cache, detectors.load_config(layout))
    check(pins == challenge["pins"])
    results = {}
    for lang, total in (("italian", 108), ("portuguese", 87)):
        counts: dict[str, Counter] = defaultdict(Counter)
        support: Counter = Counter()
        families = set()
        for row, tests, _ in cases:
            if row["language"] != lang:
                continue
            audio, rate = features.read_wav(row["audio"])
            seconds = len(audio) / rate
            out = cache.read(row, seconds)
            units = screen.normalized_units(row["text"], lang)
            other = screen.normalized_units(tests["different"]["text"], lang)
            novel = next(w for w in other if w not in units)
            heard = tuple(screen.normalized_units(out[k]["text"], lang)
                          if k in out and text_coverage.usable(out[k], seconds) else None for k in wording.ROLES)
            support["recordings"] += 1
            support["units"] += len(units)
            support["tailUnits"] += len(units) % 5
            support["entire"] += all(t == units for t in heard)
            usable = False
            for votes in windows(units, heard, novel):
                support["blocks"] += 1
                for label, outcome in votes.items():
                    counts[label][outcome] += 1
                if all(votes[k] == "original" for k in ("substitution", "omit", "add")):
                    support["allThree"] += 1
                    families.add(row["family"])
                    usable = True
            support["supportedRecordings"] += usable
        check(support["recordings"] == total and support["entire"] == challenge["results"][lang]["substitution"].get("original", 0))
        results[lang] = dict(support=support, supportedFamilies=len(families), votes=dict(counts))
    return {"results": results, "inputs": identity(cache.digests)}


def errors(comparison: dict) -> set[int]:
    """Bad expected positions only. Optional phones and near matches are not errors."""
    near = phones.PANPHON_NEAR if comparison["distance"] == "panphon" else phones.COARSE_NEAR
    return {op["expectedIndex"] for op in comparison["ops"]
            if op["op"] == "del" or (op["op"] == "sub" and op["cost"] > near)}


def contrast(pair: list[dict]) -> dict:
    """Compare winner and alternative on the same normalized phone axis, leaving insertions separate."""
    check(len(pair) == 2 and all(set(item) == set(PHONE_ROLES) for item in pair))
    axis = pair[0]["phones"]["expected"]
    check(bool(axis) and all(v["expected"] == axis and v["distance"] == "panphon"
                             for item in pair for v in item.values()))
    common = [set.intersection(*(errors(v) for v in item.values())) for item in pair]
    fields = ("expectedCount", "substitutions", "deletions", "insertions", "per", "skips")
    report = {role: [{k: item[role]["features"][k] for k in fields} for item in pair] for role in PHONE_ROLES}
    return dict(models=report, sharedResidual=len(common[0] & common[1]),
                new=sorted(common[0] - common[1]), resolved=sorted(common[1] - common[0]))


def phonetics(layout: store.Layout, cache: Cache, takes: dict, scores: dict, groups: dict) -> dict:
    ids = detectors.load_config(layout)["models"]
    results = {}
    for group, decision in groups.items():
        if decision["outcome"] != "prefer":
            continue
        slot = decision["candidate"]
        keys = [f"{group}-{i}" for i in (slot, 3-slot)]
        check(takes[keys[0]]["text"] == takes[keys[1]]["text"] and slot in (1, 2))
        pair = []
        for key in keys:
            take = takes[key]
            found = cache.read(take, scores[key]["seconds"], roles=PHONE_ROLES)
            expected, words = features.expected_phones(take, {}, layout, ids)
            check(bool(expected) and set(found) == set(PHONE_ROLES))
            if not expected:
                raise ValueError("missing expected phones")
            optional = features.expected_optional(words, len(expected))
            item = {k: phones.compare(expected, found[k]["phones"], language=take["language"], optional=optional,
                                      model_dir=layout.model_dir(ids["g2p"])) for k in PHONE_ROLES}
            check(item["phones"]["features"]["per"] == scores[key]["phoneErrorRate"])
            pair.append(item)
        results[group] = contrast(pair)
    check(len(results) == 4)
    return results


def pace_class(slow: dict, fast: dict) -> str:
    """Separate speech-frame support from longer wall time alone. No warning is forgiven."""
    if not all(item["exact"] and item["active"] and item["rates"] for item in (slow, fast)):
        return "unavailable"
    if slow["seconds"] < 1.1 * fast["seconds"]:
        return "noDurationContrast"
    if slow["active"] < 1.1 * fast["active"]:
        return "durationOnly"
    if not all(a < b for a, b in zip(slow["rates"], fast["rates"], strict=True)):
        return "densityConflict"
    return "supported"


def pace(rows: list[dict], takes: dict, scores: dict, outcomes: dict) -> dict:
    pairs: dict[tuple, dict] = defaultdict(dict)
    for row in rows:
        if row["mode"] != "design" or row.get("family") != 1 or not row["slot"]:
            continue
        key = row["id"]
        item = scores[key]
        side = row["cell"]
        pair = pairs[row["pair"], row["slot"]]
        check(side not in pair)
        if key not in takes:
            pair[side] = {"exact": False, "missing": True}
            continue
        samples, rate = features.read_wav(takes[key]["audio"])
        profile = features.frame_profile(samples, rate)
        mask = features._speech_mask(profile)
        active = round(float(mask["speech"].sum()*profile["hop"]), 4) if mask else None
        qc = outcomes[key]["result"]["audioQC"]
        rates = [item["packing"][role]["elapsedRate"] for role in PHONE_ROLES
                 if item["packing"].get(role, {}).get("available")]
        check(row["text"] == takes[key]["text"])
        pair[side] = dict(exact=item["content"] == "dualExact", active=active, seconds=item["seconds"],
                          rates=rates if len(rates) == 2 and min(rates) > 0 else None,
                          flagged="speaking_rate_slow" in qc["flags"],
                          other=any(f != "speaking_rate_slow" for f in qc["flags"]))
    check(len(pairs) == 20 and all(set(pair) == {"0", "1"} for pair in pairs.values()))
    return {f"{name}-{slot}": dict(pair=pair, direction=pace_class(pair["0"], pair["1"]))
            for (name, slot), pair in pairs.items()}
