"""Matched word-level checks on the unchanged Mac CLI. This is an optional development comparison.

The public corpus supplies text, labels and timing controls. It never
supplies a Clone enrollment. All four references are earlier Design
outputs with verified receipts, content and eligibility.
"""
from __future__ import annotations

from collections import Counter, defaultdict
import json
from pathlib import Path

import numpy as np

from qc import crossed_clone, multimodal, prosodic_abx as abx, prosodic_controls as studies
from qc import prosodic_inputs as inputs, prosodic_matches as matches, review_reserve, store
from qc import voice_matrix, voice_render, word_panel_plan as panel
from qc.runners import speech_common
from qc.speech_cache import check, identity, locked

SCHEMA = "vocello.qc.word-panel/1"
STAGES = ("voices", "reuse")


def _controls(layout: store.Layout, source: str, base: str, prior: str, timing: str,
              checked: dict) -> tuple[dict, list, list, dict, dict, list]:
    folder = multimodal.session_dir(layout, base)
    directory = multimodal.session_dir(layout, prior)
    completion = multimodal.session_dir(layout, timing)
    control, files = inputs.records(layout, source, folder, "", step="report")
    raw = store.read_json(folder/"prosodic.json")["analysis"]
    labels = store.read_json(directory/"abx.json")["analysis"]
    clocks = store.read_json(completion/"word-transfer.json")["analysis"]
    distances = directory/"distances.jsonl"
    groups = abx.by_context(control["rows"])
    check(labels["source"] == identity(raw) and clocks["anchors"] == identity(labels)
          and checked == clocks["summary"] and raw["inputs"] == identity(control)
          and labels["groups"] == identity(groups) and labels["distances"] == store.sha256_file(distances))
    vectors = [json.loads(line) for line in distances.read_text().splitlines()]
    check(labels["summary"] == abx.evaluate(groups, vectors) and labels["distances"] == store.sha256_file(distances))
    return control, groups, vectors, labels, clocks, files


def _plan(layout: store.Layout, source: str, voices: str, head: str, control: dict,
          clocks: dict) -> tuple[dict, dict, dict, list]:
    archive = {}
    voice_matrix._run_locked(layout, source, voices, "report", "references", head, False, archive)
    refs = archive["references"]
    check(not refs["record"]["errors"] and not refs["record"]["runnerFailures"])
    exposed, frame = review_reserve._frame(layout, review_reserve.contract(layout))
    blocked = exposed | {review_reserve._compact(r["text"], r["language"]) for r in frame}
    lines = panel.lines(layout, source, control["rows"])
    pairs = panel.select(lines, blocked)
    draws, picks, files = panel.requests(pairs, refs)
    return {"schema": SCHEMA, "study": identity(clocks), "references": identity(refs["record"]),
            "draws": draws, "selection": picks, "reserved": identity(sorted(blocked)), "version": panel.VERSION,
            "source": control["pins"], "evaluationOnly": True, "neverGates": True}, picks, files, lines


def _stage(layout: store.Layout, folder: Path, stage: str, plan: dict, head: str, pins: dict, step: str,
           chosen: dict, originals: dict) -> tuple[dict, dict]:
    record_path = folder / stage / "analysis.json"
    check(record_path.resolve() == record_path.absolute() and
          (record_path.is_file() if step == "report" else not record_path.exists()))
    create = step == "collect"
    refs, picks = {}, {}
    if stage == "reuse":
        refs = crossed_clone._copies(folder / "references", originals, create=create)
        picks = chosen
    if create:
        voice_render.render(layout, folder, stage, plan["draws"], head, pins, picks, refs)
    outcomes, takes = voice_render.retained(folder, stage, plan["draws"], pins, picks, refs)
    check(all(outcomes[k]["result"]["finalModelLanguage"] == v["language"] for k, v in takes.items()))
    pending = not (folder/stage/"run.json").exists()
    record = voice_matrix._score(layout, folder, stage, takes, outcomes, plan, refs,
                                 create=step != "report" and pending)
    check(not record["errors"] and not record["runnerFailures"])
    if step == "report":
        check(identity(store.read_json(record_path)["analysis"]) == identity(record))
    else:
        store.write_json_atomic(record_path, {"commit": head, "analysis": record})
    return record, takes


def _audio(takes: dict) -> tuple[dict, int]:
    clips, clipped = {}, 0
    for key, take in takes.items():
        check(take["control"] is True and take["mode"] in ("custom", "design", "clone")
              and key == take["takeID"] and take["language"] in panel.BUILTIN)
        x, _ = speech_common.load_take_audio(take, rate=inputs.RATE, verify=True)
        q = np.rint(32768 * x.astype(np.float64))
        clipped += int(((q < -32768) | (q > 32767)).sum())
        clips[key] = np.clip(q, -32768, 32767).astype("<i2")
    return clips, clipped


def _contrast(rows: list[dict]) -> str:
    check(len(rows) == 2 and rows[0]["label"] != rows[1]["label"] and rows[0]["context"] == rows[1]["context"])
    predicted = [matches.status(r, r["estimated"]) for r in rows]
    if not set(predicted).issubset({"expected", "alternative"}):
        return "noDecision"
    if len(set(predicted)) == 2:
        return "same"
    return "intended" if predicted[0] == "expected" else "reversed"


def _directions(items: list) -> dict:
    groups = defaultdict(list)
    for item in items:
        groups[item["pair"]].append(item)
    counts = Counter()
    for rows in groups.values():
        check(len(rows) == 2 and rows[0]["label"] != rows[1]["label"] and rows[0]["context"] == rows[1]["context"])
        if not all(r["content"] == "dualExact" for r in rows):
            counts["wordUncertain"] += 1
            continue
        counts[_contrast(rows)] += 1
    return {"pairs": len(groups), **dict(counts)}


def _summarize(rows: list) -> dict:
    exact = [r for r in rows if r["content"] == "dualExact"]
    delivered = [r for r in rows if r["outcome"] == "generated"]
    return {"attempts": len(rows), "delivered": len(delivered), "pcm": len({r["pcm"] for r in delivered}),
            "words": dict(Counter(r["content"] for r in rows)), "outcomes": dict(Counter(r["outcome"] for r in rows)),
            "all": matches.counts(rows, "estimated"), "exact": matches.counts(exact, "estimated"),
            "directions": _directions(rows)}


def natural_check(lines: list, selected: list, detail: dict) -> dict:
    """Compare each selected sentence to its own recorded readings and the per-sentence consensus."""
    rows = []
    by_pair = defaultdict(lambda: defaultdict(list))
    for draw in selected:
        matches_in_source = [r for r in lines if r["text"] == draw["text"] and r["context"] == draw["context"]]
        check(len(matches_in_source) == draw["observations"]
              and sum(r["label"] == draw["label"] for r in matches_in_source) == draw["support"])
        for r in matches_in_source:
            sample = detail[r["name"]]
            check(sample["label"] == r["label"] and sample["context"] == draw["context"])
            entry = {**sample, "consensus": draw["label"]}
            by_pair[draw["pair"]][r["speaker"]].append(entry)
            rows.append(entry)
    directions = Counter()
    for people in by_pair.values():
        for pair in people.values():
            check(len(pair) in (1, 2))
            if len(pair) < 2:
                directions["unpaired"] += 1
            elif any(r["label"] != r["consensus"] for r in pair):
                directions["offTarget"] += 1
            else:
                directions[_contrast(pair)] += 1
    check(sum(directions.values()) * 2 - directions["unpaired"] == len(rows))
    return {"actual": matches.counts(rows, "estimated"), "consensus": matches.counts(
        [dict(r, label=r["consensus"]) for r in rows], "estimated"), "agree": sum(r["label"] == r["consensus"] for r in rows),
        "directions": dict(directions)}


def analyze(layout: store.Layout, source: str, session: str, voices: str, base: str, prior: str, timing: str,
            step: str, stage: str | None, *, text_session: str | None = None, recognize: bool = False,
            compare_kana: bool = False) -> dict:
    check(not compare_kana or (bool(text_session) and not recognize))
    check((text_session is None and not recognize) or (step == "report" and bool(text_session)
          and text_session not in (source, session, voices, base, prior, timing)))
    check(len({source, session, voices, base, prior, timing}) == 6 and
          ((step in ("plan", "measure", "report") and stage is None)
           or (step in ("collect", "score") and stage in STAGES)))
    folder = multimodal.session_dir(layout, session)
    path = folder / "plan.json"
    result = folder / "words.json"
    check(path.absolute() == path.resolve() and result.absolute() == result.resolve())
    checked = studies.analyze(layout, source, base, "report", abx_session=prior, word_session=timing)
    operation = "voice-matrix" if step != "report" else ("prosodic-controls" if recognize else "cache-only")
    with locked(layout, operation=operation) as head:
        control, groups, vectors, anchor, clocks, files = _controls(layout, source, base, prior, timing, checked)
        plan, picks, refs, lines = _plan(layout, source, voices, head, control, clocks)
        if step == "plan":
            pins = voice_render.build(layout, head)[1]
            check(not folder.exists())
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"pins": pins, "plan": plan})
            return {"plan": identity(plan), "syntheticReferences": len(refs), "attempts": len(picks)*2,
                    "neverGates": True}
        frozen = store.read_json(path)
        check(frozen["plan"] == plan and (result.is_file() if step == "report" else not result.exists()))
        records, takes, stats = {}, {}, {}
        for part in STAGES:
            record, audio = _stage(layout, folder, part, plan, head, frozen["pins"],
                                   step if stage == part else "report", picks, refs)
            records[part] = identity(record)
            takes.update(audio)
            stats.update(record["measurements"])
            if part == stage:
                return {"stages": list(records), "attempts": len(stats), "available": len(takes), "neverGates": True}
        tested = [r for r in plan["draws"] if r["stage"] in STAGES]
        check({r["name"] for r in tested} == set(stats) and len(stats) == 128)
        clips, clipped = _audio(takes)
        public = multimodal.session_dir(layout, base)
        pcm, positions = matches.measure_times(groups, public, tested, clips)
        decisions, evidence = matches.compare(layout, public, folder, groups, vectors, anchor["summary"], pcm,
                                               tested, positions, measure=step == "measure", natural=False)
        items = []
        for row in tested:
            sample = stats[row["name"]]
            items.append({**decisions[row["name"]], "pair": row["pair"], "cell": row["cell"], "language": row["language"],
                          "content": sample.get("content", sample["outcome"]), "outcome": sample["outcome"],
                          "pcm": sample.get("pcm")})
        languages = {}
        for lang in panel.BUILTIN:
            one = [r for r in items if r["language"] == lang]
            neutral = [r for r in tested if r["language"] == lang and r["mode"] == "custom"]
            languages[lang] = {"routes": {tag: _summarize([r for r in one if r["cell"] == tag]) for tag in panel.ROUTES},
                               "natural": natural_check(lines, neutral, clocks["measurements"]["scores"])}
        summary = {"attempts": len(items), "delivered": len(takes), "clippedSamples": clipped,
                   "distinct": len({r["pcm"] for r in items if r["pcm"]}), "languages": languages,
                   "neverGates": True, "realizedPronunciation": "NOT_ASSESSED"}
        measurement = {"schema": SCHEMA, "frozen": identity(frozen), "records": records,
                       "evidence": evidence, "items": items, "summary": summary}
        if step == "measure":
            store.write_json_atomic(result, {"commit": head, "analysis": measurement})
        else:
            check(identity(store.read_json(result)["analysis"]) == identity(measurement))
            if text_session is not None:
                from qc import word_panel_readings
                return word_panel_readings.analyze_locked(layout, text_session, head, measurement, lines, files,
                                                          tested, takes, measure=recognize,
                                                          kana_controls=clocks["measurements"]["scores"]
                                                          if compare_kana else None)
        return summary
