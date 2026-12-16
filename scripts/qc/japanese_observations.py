"""Separate Japanese character, dictionary reading and timing evidence. No listener verdict."""
from __future__ import annotations

from collections import Counter, defaultdict
import math
from statistics import fmean, median

import quality_screen as screen
from qc import bridge_japanese, features, store, text_coverage, voice_measure, word_panel_kana, word_panel_readings
from qc.runners.espeak_g2p import JAPANESE_READER
from qc.speech_cache import Cache, check

LEVELS = ("-60", "-50", "-40")
ASR = voice_measure.ASR


def observe(cache: Cache, take: dict, jobs: list) -> dict:
    check(take["control"] is True and take["language"] == "japanese"
          and store.audio_sha256(take["audio"]) == take["audioSHA256"])
    pcm, rate = features.read_wav(take["audio"])
    check(rate == (16000 if take["mode"] == "human" else 24000))
    seconds = len(pcm) / rate
    outputs = cache.read(take, seconds, roles=ASR)
    evidence = text_coverage.compare(take["text"], "japanese", seconds, outputs)
    content = voice_measure._content(evidence)
    edits = {}
    pair = []
    if evidence["joint"] is not None:
        edits = {k: min(1., evidence["recognizers"][k]["edits"] / evidence["units"]) for k in ASR}
        if all(screen.normalized_units(outputs[k]["text"], "japanese") for k in ASR):
            pair = word_panel_kana.transcripts(outputs, {"signature": True})
    row = {"seconds": seconds, "words": content, "errors": edits, "hint": voice_measure._language(outputs, "japanese"),
           "levels": {k: word_panel_readings.level(pcm, rate, int(k)) for k in LEVELS},
           "offset": len(jobs) if pair else None, "script": store.sha256_text(take["text"])}
    jobs.extend([[take["text"], text] for text in pair])
    return row


def annotate(layout: store.Layout, rows: dict, jobs: list) -> None:
    if jobs:
        data = bridge_japanese._readings(layout, jobs)
        check(data["reader"] == JAPANESE_READER and len(data["rates"]) == len(jobs))
        rates = [r["kana"] for r in data["rates"]]
        check(all(r is None or (type(r) in (int, float) and r >= 0 and math.isfinite(r)) for r in rates))
    else:
        rates = []
    for row in rows.values():
        index = row.pop("offset")
        row["kana"] = word_panel_kana._score([] if index is None else rates[index:index+2])


def excessive(value: float, other: float, rule: dict) -> bool:
    return value > max(other*rule["lengthRatio"], other+rule["lengthExtra"])


def timing(rule: dict, row: dict, controls: list) -> dict:
    """A pause on the shorter natural example cannot make a generated take look long."""
    check(len(controls) == rule["recordings"] == 2 and all(r["script"] == row["script"] for r in controls))
    maximum = max(r["seconds"] for r in controls)
    check(maximum > 0)
    active = {k: excessive(row["levels"][k]["active"], max(r["levels"][k]["active"] for r in controls), rule)
              for k in LEVELS}
    return {"long": excessive(row["seconds"], maximum, rule), "ratio": row["seconds"]/maximum,
            "longActive": active, "controlsExact": sum(r["words"] == "dualExact" for r in controls),
            "controlsKana": sum(r["kana"] == "bothExact" for r in controls),
            "controlsSevere": sum(r["words"] == "dualSevere" for r in controls)}


def summary(rows: list, planned: int) -> dict:
    resolved = [r for r in rows if r["errors"]]
    totals = {"attempts": planned, "available": len(rows), "measured": len(resolved),
              "words": dict(Counter(r["words"] for r in rows)), "kana": dict(Counter(r["kana"] for r in rows)),
              "language": dict(Counter(r["hint"] for r in rows)),
              "edit": {k: fmean(r["errors"][k] for r in resolved) for k in ASR} if resolved else {},
              "seconds": median(r["seconds"] for r in rows) if rows else None,
              "longest": max((r["seconds"] for r in rows), default=None)}
    if not rows or "long" not in rows[0]:
        return totals
    totals["long"] = sum(r["long"] for r in rows)
    totals["overruns"] = [{"seconds": r["seconds"], "active": r["levels"]["-50"]["active"],
                           "quiet": r["levels"]["-50"]["quiet"], "longestGap": r["levels"]["-50"]["longest"],
                           "words": r["words"], "kana": r["kana"]} for r in rows if r["long"]]
    if "ratio" in rows[0]:
        totals.update(medianRatio=median(r["ratio"] for r in rows), maxRatio=max(r["ratio"] for r in rows),
                      activeOverruns={k: sum(r["longActive"][k] for r in rows) for k in LEVELS},
                      bothExactControls=sum(r["controlsExact"] == 2 for r in resolved),
                      bothKanaControls=sum(r["controlsKana"] == 2 and r["kana"] != "unavailable" for r in rows),
                      severeOnNeither=sum(r["words"] == "dualSevere" and not r["controlsSevere"] for r in rows),
                      lostOnBothExact=sum(r["controlsExact"] == 2 and r["words"] != "dualExact" for r in resolved),
                      lostOnBothKana=sum(r["controlsKana"] == 2 and r["kana"] not in ("bothExact", "unavailable")
                                         for r in rows))
    return totals


def group(plan: dict, rows: dict, draws: list, recorded: dict) -> dict:
    pairs, groups, planned = defaultdict(list), defaultdict(list), Counter()
    for one in recorded.values():
        pairs[one["script"]].append(one)
    for draw in draws:
        if draw["stage"] == "references":
            continue
        key = draw["id"]
        label = "marked" if key in plan["knownPCM"] else draw["cell"]
        planned[label] += 1
        if key in rows:
            row = rows[key]
            if label == "marked":
                row["long"] = row["seconds"] > plan["rule"]["markedSeconds"]
            else:
                row.update(timing(plan["rule"], row, pairs[row["script"]]))
            groups[label].append(row)
    return {k: summary(groups[k], planned[k]) for k in sorted(planned)}


def scripts(plan: dict, natural: dict, generated: dict) -> dict:
    """The four synthetic routes share a script. Count texts separately from recordings."""
    metrics = Counter()
    for target in plan["material"]["rows"]:
        script = target["textSHA256"]
        public = [r for r in natural.values() if r["script"] == script]
        synthetic = [r for key, r in generated.items() if key not in plan["knownPCM"] and r["script"] == script]
        check(len(public) == 2 and len(synthetic) <= 4)
        metrics["planned"] += 1
        if len(synthetic) != 4 or any(not r["errors"] for r in public + synthetic):
            metrics["incomplete"] += 1
            continue
        metrics["complete"] += 1
        metrics["bothRecordedExact"] += all(v["words"] == "dualExact" for v in public)
        metrics["allGeneratedExact"] += all(v["words"] == "dualExact" for v in synthetic)
        metrics["noGeneratedExact"] += not any(v["words"] == "dualExact" for v in synthetic)
        metrics["generatedSevereOnly"] += (any(v["words"] == "dualSevere" for v in synthetic)
                                           and not any(v["words"] == "dualSevere" for v in public))
        metrics["anyLong"] += any(v["long"] for v in synthetic)
        if any(v["kana"] == "unavailable" for v in public + synthetic):
            metrics["kanaIncomplete"] += 1
            continue
        metrics["kanaComplete"] += 1
        metrics["bothRecordedKana"] += all(v["kana"] == "bothExact" for v in public)
        metrics["allGeneratedKana"] += all(v["kana"] == "bothExact" for v in synthetic)
        metrics["noGeneratedKana"] += not any(v["kana"] == "bothExact" for v in synthetic)
    return dict(metrics)
