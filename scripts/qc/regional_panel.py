"""Test both regional prompts on unseen passages selected by dictionary contrast alone.

The selection does not see any acoustic outputs, words recognized, scores or seeds.
These are development passages, outside the reserve. Never export their prompts or audio.
"""
from __future__ import annotations

from collections import Counter
from pathlib import Path

import quality_screen as screen
from qc import crossed_clone, multimodal, regional_reference as ref, review_reserve, store
from qc import text_coverage as tc, voice_matrix, voice_measure, voice_plan, voice_render
from qc.speech_cache import check, identity

VERSION = {"name": "paired-regions", "version": 1}
VOICES = ("ryan", "serena", None)
COUNT = 4


def candidates(layout: store.Layout, source: str, earlier: list[dict]) -> list[dict]:
    """Keep earlier controls, calibration draws and every reserved script out of this panel."""
    primary = voice_plan.plan(layout, source)["draws"]
    draws = primary + voice_plan.plan(layout, source, short=True)["draws"]
    draws += voice_plan.plan(layout, source, pitch_panel=True)["draws"]
    used = {k for r in draws for k in r["script"]}
    bank = store.read_json(layout.root / "config/audio-qc-script-pool.json")["entries"]
    private = review_reserve._frame(layout, review_reserve.contract(layout))[1]
    blocked = {review_reserve._compact(r["text"], r["language"]) for r in private}
    crossed = [t for lang in crossed_clone.TARGETS for t in crossed_clone._texts(lang, bank, used, blocked)]
    other = voice_plan.plan(layout, source, combined_design=True)["draws"]
    seen = used | {k for t in crossed + other for k in t["script"]}
    blocked.update(review_reserve._compact(r["text"], r["language"]) for r in earlier)
    blocked.update(review_reserve._compact(r["text"], r["language"]) for r in bank if r["id"] in seen)
    speakers = {d.get("speaker") for d in primary if d["mode"] == "custom"}
    check(set(VOICES) - {None} <= speakers)
    result = []
    for row in bank:
        language, text = row["language"], row["text"]
        if language not in ref.VOICES or row["split"] != "calibration" or any(c.isdigit() for c in text):
            continue
        if row["id"] not in seen and review_reserve._compact(text, language) not in blocked:
            result.append(voice_plan._script([row]))
    check(len(result) == len({r["text"] for r in result}) and all(
        sum(r["language"] == lang for r in result) >= COUNT for lang in ref.VOICES))
    return result


def _select(planned: list[dict], rendered: list[dict]) -> list[int]:
    """Rank by proportional distance, then number of differences and a stable text ID tie break."""
    selected = []
    for lang in ref.VOICES:
        ranked = []
        for i, (row, item) in enumerate(zip(planned, rendered, strict=True)):
            if row["language"] != lang:
                continue
            x, y = item["paths"]
            distance = tc.Alignment(x, y).distance
            if distance:
                ranked.append((-distance / max(len(x), len(y)), -distance, identity(row["script"]), i))
        check(len(ranked) >= COUNT)
        selected.extend(item[-1] for item in sorted(ranked)[:COUNT])
    return selected


def _draws(book: dict, chosen: list[dict]) -> list[dict]:
    result = []
    for i, row in enumerate(chosen):
        lang = row["language"]
        terms = book["traits"]["accent"][lang]
        check(len(terms) == 2 and len(set(terms)) == 2)
        for speaker in VOICES:
            mode = "custom" if speaker else "design"
            group = f"{lang}-region-{i}-{speaker or 'design'}"
            seed = screen.take_seed(VERSION, 1, group)
            for side, term in enumerate(terms):
                hint = book["frames"][mode].format(term)
                attr = {"speaker": speaker, "delivery": hint} if speaker else {"brief": hint}
                result.append({**row, **attr, "id": group + f"-{side}", "mode": mode, "pair": group,
                               "stage": "voices", "cell": str(side), "trait": "accent", "hint": lang, "seed": seed})
    check(len(result) == len({v["id"] for v in result}) == 72 and len({v["seed"] for v in result}) == 36)
    return result


def panel(layout: store.Layout, source: str, folder: Path, planned: list[dict], rendered: list[dict],
          head: str, step: str) -> dict:
    file = layout.private / multimodal.validate_session_name(source) / "briefs.json"
    check(file.resolve() == file.absolute() and store.sha256_file(file) == voice_plan.BRIEFS)
    selected = _select(planned, rendered)
    draws = _draws(store.read_json(file), [planned[i] for i in selected])
    plan = {"schema": "vocello.qc.paired-regions/1", "inputs": identity(planned), "dictionaries": identity(rendered),
            "version": VERSION, "draws": draws, "selected": selected, "neverGates": True, "evaluationOnly": True}
    path = folder / "plan.json"
    marker = folder / "voices" / "analysis.json"
    check(path.absolute() == path.resolve() and marker.resolve() == marker.absolute())
    if step == "prepare":
        check(not path.exists())
        pins = voice_render.build(layout, head)[1]
        store.write_json_atomic(path, {"plan": plan, "pins": pins})
        return {"requests": len(draws), "selected": len(selected)}
    saved = store.read_json(path)
    check(saved["plan"] == plan)
    pins = saved["pins"]
    if step == "score" and not (folder / "voices").exists():
        voice_render.render(layout, folder, "voices", draws, head, pins, {}, {})
    outcomes, takes = voice_render.retained(folder, "voices", draws, pins, {}, {})
    signatures = {}
    for r in draws:
        if r["id"] in takes:
            output = outcomes[r["id"]]["result"]
            check(output["finalModelLanguage"] == r["language"] and bool(output["deliveryInstructionDigest"]))
            key = r["pair"]
            prior = signatures.setdefault(key, set())
            check(output["deliveryInstructionDigest"] not in prior)
            prior.add(output["deliveryInstructionDigest"])
    write = step == "score" and not (folder / "voices" / "run.json").exists()
    record = voice_matrix._score(layout, folder, "voices", takes, outcomes, plan, {}, create=write)
    if step == "score" and not marker.exists():
        store.write_json_atomic(marker, {"record": record, "commit": head})
    else:
        check(identity(store.read_json(marker)["record"]) == identity(record))
    return {"draws": draws, "record": record, "takes": takes, "outcomes": outcomes,
            "texts": [planned[i]["text"] for i in selected]}


def details(stage: dict, examples: dict) -> dict:
    selected = [examples[t] for t in stage["texts"]]
    measurements = stage["record"]["measurements"]
    return {"selected": {k: dict(Counter(str(v["controls"]["aboveRate"]) for v in selected if v["language"] == k))
                         for k in ref.VOICES},
            "outcomes": voice_measure._count(list(measurements.values())), "run": stage["record"]["run"],
            "errors": stage["record"]["errors"], "runnerFailures": stage["record"]["runnerFailures"]}
