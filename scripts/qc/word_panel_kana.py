"""Separate written Japanese agreement from agreement after dictionary conversion.

Use only during replay of a verified word study. Compare both transcripts from
one take and never infer that the accent was correct from a kana match. No
text leaves the local reader or appears in the result.
"""
from __future__ import annotations

from collections import Counter, defaultdict
import math

from qc import bridge_japanese, prosodic_matches, store, voice_measure
from qc.runners.espeak_g2p import JAPANESE_READER
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.word-panel-kana/1"


def transcripts(output: dict, row: dict) -> list[str]:
    if not row["signature"] or any(bridge_japanese._language(output[k])
                                   not in ("wholeFileOnly", "japaneseThroughout") for k in voice_measure.ASR):
        return []
    return [output[k]["text"] for k in voice_measure.ASR]


def _score(values: list) -> str:
    check(len(values) in (0, 2))
    if not values or None in values:
        return "unavailable"
    if max(values) == 0:
        return "bothExact"
    if min(values) == 0:
        return "oneExact"
    return "bothLarge" if min(values) >= .5 else "bothEdited"


def _summary(rows: list) -> dict:
    # Take-level counts include incomplete pairs. Pairs require the same speaker or generation path.
    groups = defaultdict(list)
    for r in rows:
        groups[r["pair"], r.get("speaker", r["cell"])].append(r)
    paired = Counter()
    for group in groups.values():
        if len(group) == 1:
            paired["unpaired"] += 1
            continue
        check(len(group) == 2 and group[0]["label"] != group[1]["label"])
        if any(r.get("recordedLabel", r["label"]) != r["label"] for r in group):
            paired["changedLabel"] += 1
            continue
        paired["complete"] += 1
        for method, field, required in (("written", "content", "dualExact"), ("kana", "kana", "bothExact")):
            if all(r[field] == required for r in group):
                paired[method] += 1
                paired[method+"AndBothVotes"] += int(all(r["vote"] == "expected" for r in group))
    return {"audio": len(rows), "pairs": dict(paired),
            "written": dict(Counter(r["content"] for r in rows)), "kana": dict(Counter(r["kana"] for r in rows)),
            "severeWritten": dict(Counter(r["kana"] for r in rows if r["content"] == "dualSevere")),
            "alsoExact": sum(r["content"] == "dualExact" and r["kana"] == "bothExact" for r in rows)}


def compare(layout: store.Layout, record: dict, texts: dict, controls: dict, generated: dict) -> dict:
    """Compare the paired source scripts too. The reader can collapse their written distinction."""
    rows, scripts = [], defaultdict(dict)
    jobs: list[list[str]] = []
    for part, predictions in (("natural", controls), ("generated", generated)):
        for key, entry in record[part].items():
            if entry["language"] != "japanese":
                continue
            text, pair = texts[key]
            check(text and len(pair) in (0, 2))
            label = entry["label"]
            check(scripts[entry["pair"]].setdefault(label, text) == text)
            known = predictions[key]
            check(known["label"] == entry.get("recordedLabel", label))
            rows.append({**entry, "vote": prosodic_matches.status(known, known["estimated"]),
                         "offset": len(jobs) if pair else None})
            jobs.extend([[text, reading] for reading in pair])
    check(len(texts) == len(rows) and bool(scripts) and all(len(v) == 2 for v in scripts.values()))
    start = len(jobs)
    jobs.extend([list(v.values()) for v in scripts.values()])
    batch = bridge_japanese._readings(layout, jobs)
    rates = batch["rates"]
    check(batch["reader"] == JAPANESE_READER and len(rates) == len(jobs))
    check(all(v is None or (type(v) in (float, int) and v >= 0 and math.isfinite(v))
              for v in (r["kana"] for r in rates)))
    for row in rows:
        i = row["offset"]
        row["kana"] = _score([] if i is None else [r["kana"] for r in rates[i:i+2]])
    collisions = [r["kana"] for r in rates[start:]]
    return {"schema": SCHEMA, "source": identity(record), "reader": batch["reader"],
            "forms": len(scripts), "sameKana": collisions.count(0),
            "formUnavailable": collisions.count(None),
            "natural": _summary([r for r in rows if r["cell"] == "natural"]),
            "generated": _summary([r for r in rows if r["cell"] != "natural"]),
            "paths": {k: _summary([r for r in rows if r["cell"] == k])
                      for k in sorted({r["cell"] for r in rows} - {"natural"})},
            "neverGates": True, "pronunciation": "NOT_ASSESSED"}
