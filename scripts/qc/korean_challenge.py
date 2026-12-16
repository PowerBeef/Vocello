"""Known extra text on unchanged Korean audio. Recognition and model scores stay read-only."""
from __future__ import annotations

from collections import Counter
from pathlib import Path

import quality_screen as screen
from qc import detectors, korean_content, korean_omissions as omissions, long_phones as lp
from qc import passage_placement, store, text_coverage as tc
from qc.speech_cache import Cache, check, identity


def compare(expected: list, at: int, extra: list, observed: list) -> tuple[str, list]:
    """An inserted sentence is absent from the request. Check all minimum-cost alignments."""
    check(0 <= at <= len(expected) and bool(extra) and len(observed) == 2 and all(observed))
    extended = expected[:at] + extra + expected[at:]
    paths = [tc.Alignment(extended, heard) for heard in observed]
    n = len(extra)
    paired = zip(*(item.options[at:at+n] for item in paths), strict=True)
    count = sum(not (a | b) & tc.MATCH for a, b in paired)
    return korean_content.sentence_review({"units": n, "unmatchedBoth": count}), [(a, at) for a in paths]


def _heard(cache: Cache, take: dict, seconds: float) -> list:
    signals = cache.read(take, seconds, roles=lp.ASR)
    check(all(tc.usable(signals.get(k), seconds) for k in lp.ASR))
    return [screen.normalized_units(signals[k]["text"], "korean") for k in lp.ASR]


def _examples(sections: list, number: int, layout: store.Layout, parent: dict) -> tuple:
    grouped = [[t for item in sections if item["project"] == i for t in item["parts"]] for i in range(number)]
    ids = detectors.load_config(layout)["models"]
    scripts, hashes, extras = omissions._scripts(layout, grouped, ids)
    check(identity(hashes) == parent["scripts"] and identity([extras[k] for k in sorted(extras)]) == parent["foils"])
    return scripts, extras


def exercise(layout: store.Layout, directory: Path, run: str, subjects: dict) -> dict:
    """Test the predefined rival nearest each position, without changing the planned text or the recording."""
    cache = Cache(layout, lp.ASR + lp.ROLES)
    takes, _ = lp._sources(layout, run, cache)
    plans = lp._plan(directory, takes, create=False)
    sections = omissions._records(plans, subjects["windows"], directory)
    scripts, extras = _examples(sections, len(plans), layout, subjects["omissions"])
    limits = subjects["relative"]["summary"]["development"]["korean"]["roles"]
    sequences, rows, readings = [], [], {}
    for segment in sections:
        index = segment["project"]
        plan = plans[index]
        if index not in readings:
            readings[index] = _heard(cache, takes[index], plan["frames"]/lp.RATE)
        window, clip = segment["isolated"]
        local = _heard(cache, clip, window.seconds)
        span = plan["spans"][segment["source"]["segment"]]
        parts = segment["parts"]
        whole = screen.normalized_units(takes[index]["text"], "korean")
        section = screen.normalized_units(span.text, "korean")
        check(whole[span.start:span.end] == section)
        rivals = [extras[index, text] for text in parts]
        sequence = []
        omissions._observe(cache, segment, [scripts[t] for t in parts], [scripts[t] for t in rivals], sequence)
        sequences.extend(sequence)
        signals = sequence[0][2]
        check(len(signals) == 4)
        for loc, boundary in (("start", 0), ("middle", len(parts)//2), ("end", len(parts))):
            if loc == "middle" and not boundary:
                continue
            rival = rivals[min(boundary, len(parts)-1)]
            additional = screen.normalized_units(rival, "korean")
            check("".join(additional) not in "".join(whole))
            offset = sum(len(screen.normalized_units(t, "korean")) for t in parts[:boundary])
            joined, first = compare(whole, span.start+offset, additional, readings[index])
            isolated, second = compare(section, offset, additional, local)
            shared = lp._intersect(first + second, len(additional))
            phone = passage_placement.agree([passage_placement.signals([scripts[rival]], heard, limits[key.rsplit("-", 1)[-1]])
                                              for key, heard in signals.items()])
            rows.append({"location": loc, "both": joined == isolated == "review", "joined": joined == "review",
                         "isolated": isolated == "review", "unmatched": shared["unmatchedAll"], "units": len(additional),
                         "phones": "unavailable" if phone is None else next(
                             state for state in ("absent", "found", "mixed") if 0 in phone[state])})
    check(identity(sequences) == subjects["subsets"]["sequences"])
    result = {}
    for group in ("all", "start", "middle", "end"):
        subset = [r for r in rows if group == "all" or r["location"] == group]
        result[group] = {"insertions": len(subset), "both": sum(r["both"] for r in subset),
                         "joined": sum(r["joined"] for r in subset), "isolated": sum(r["isolated"] for r in subset),
                         "phones": dict(Counter(r["phones"] for r in subset)),
                         "combined": sum(r["both"] and r["phones"] == "absent" for r in subset)}
    return {"outcomes": identity(rows), "inputs": identity(cache.digests), "summary": result, "neverGates": True}
