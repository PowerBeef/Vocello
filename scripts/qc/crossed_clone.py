"""Hold the target fixed while crossing two synthetic source languages and both Clone routes.

Follow up a development finding with fresh texts. Language and reference recording cannot be
separated. Never accept personal audio, select a seed on outcomes or change the enrollment policy.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path
from statistics import median
from typing import Any

import quality_screen as screen
from qc import clone_support
from qc import features, multimodal, review_reserve, store, voice_matrix, voice_measure, voice_plan, voice_render
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.crossed-clone/1"
VERSION = {"name": "crossed-clone", "version": 1}
SOURCES = ("korean", "english")
TARGETS = ("french", "italian", "korean", "english")


def _texts(language: str, pool: list[dict], used: set, blocked: set) -> list[dict]:
    """One deterministic passage from each length third of the unused calibration pool."""
    choices = sorted((t for t in pool if t["language"] == language and t["split"] == "calibration"
                      and t["id"] not in used and review_reserve._compact(t["text"], language) not in blocked),
                     key=lambda t: (t["length"], t["id"]))
    n = len(choices)
    check(n >= 6 and n == len({t["textSHA256"] for t in choices}))
    return [voice_plan._script([min(choices[n * j // 3:n * (j + 1) // 3], key=lambda t: identity([SCHEMA, t["id"]]))])
            for j in range(3)]


def _draws(texts: list[dict]) -> list[dict]:
    requests = []
    for i, script in enumerate(texts):
        language = script["language"]
        for profile in (0, 1):
            pair = f"{language}-{i}-{profile}"
            seed = screen.take_seed(VERSION, 1, pair)
            for source in SOURCES:
                for route in voice_plan.ROUTES:
                    cell = source + "-" + route
                    requests.append({**script, "id": pair + "-" + cell, "pair": pair, "cell": cell, "stage": "reuse",
                                     "mode": "clone", "seed": seed, "hint": language, "profile": profile, "route": route,
                                     "refLanguage": source, "cross": language != source})
    check(len(requests) == len({t["id"] for t in requests}) == 96
          and len({(r["language"], r["text"]) for r in texts}) == 12
          and len({r["seed"] for r in requests}) == 24
          and Counter(r["language"] for r in requests) == {key: 24 for key in TARGETS})
    return requests


def _panel(layout: store.Layout, source: str, short: str, head: str,
           replay: dict | None = None) -> tuple[dict, dict, dict, dict]:
    archive = {} if replay is None else replay
    base = voice_matrix._run_locked(layout, source, short, "report", "reuse", head, True, archive)
    study = archive["references"]
    choices = study["draws"]
    used = {key for options in ({}, {"short": True}, {"pitch_panel": True})
            for row in voice_plan.plan(layout, source, **options)["draws"] for key in row["script"]}
    pool = layout.root / "config/audio-qc-script-pool.json"
    check(store.sha256_file(pool) == voice_plan.POOL)
    bank = store.read_json(pool)["entries"]
    reserve = review_reserve._frame(layout, review_reserve.contract(layout))[1]
    blocked = {review_reserve._compact(r["text"], r["language"]) for r in reserve}
    texts = [row for language in TARGETS for row in _texts(language, bank, used, blocked)]
    requests = _draws(texts)
    selected = voice_plan.selections(choices + requests, study["record"]["measurements"])
    needed = set(selected.values())
    check(len(needed) == 4 and None not in needed)
    anchors = [r for r in choices if r["id"] in needed]
    check(len(anchors) == 4 and all(len({r["brief"] for r in anchors if r["profile"] == p}) == 1 for p in (0, 1)))
    saved_picks = {(r["language"], r["profile"]): r["id"] for r in anchors}
    check(len(saved_picks) == 4)
    for row in archive["reuse"]["draws"]:
        if row["refLanguage"] in SOURCES:
            previous = archive["reuse"]["outcomes"][row["id"]]["reference"]
            check(previous == saved_picks[row["refLanguage"], row["profile"]])
    refs = {key: study["takes"][key] for key in needed}
    plan = {"schema": SCHEMA, "version": VERSION, "source": identity(base), "pool": voice_plan.POOL,
            "draws": anchors + requests, "references": {k: v["audioSHA256"] for k, v in refs.items()},
            "evaluationOnly": True, "neverGates": True}
    return plan, selected, refs, archive["reuse"]


def _copies(directory: Path, refs: dict, *, create: bool) -> dict:
    check(directory.absolute() == directory.resolve())
    if create:
        directory.mkdir(mode=0o700, exist_ok=False)
    result = {}
    for key, ref in refs.items():
        original, path = Path(ref["audio"]), voice_render._wav(directory, {"id": key})
        check(ref["control"] is True and ref["mode"] == "design" and original.resolve() == original.absolute()
              and store.audio_sha256(original) == ref["audioSHA256"])
        if create:
            with path.open("xb") as output:
                output.write(original.read_bytes())
        check(not path.samefile(original) and store.audio_sha256(path) == ref["audioSHA256"])
        result[key] = {**ref, "audio": str(path)}
    check(set(directory.glob("*.wav")) == {Path(v["audio"]) for v in result.values()})
    return result


def _validate(draw: dict, ref: dict, result: dict) -> None:
    transcript = store.sha256_text(ref["text"]) if draw["route"] == voice_plan.ROUTES[1] else None
    check(result["targetTextDigest"] == store.sha256_text(clone_support.calibration_text(draw["text"]))
          and result["seed"] == str(draw["seed"]) and result["conditioningMode"] == draw["route"]
          and result["referenceAudioDigest"] == ref["audioSHA256"]
          and result["referenceTranscriptDigest"] == transcript
          and result["finalModelLanguage"] == draw["language"] and isinstance(result["modelIntegrityManifestDigest"], str)
          and len(result["modelIntegrityManifestDigest"]) == 64)


def _summarize(rows: list[dict]) -> dict:
    pairs = defaultdict(dict)
    for r in rows:
        check(r["route"] not in pairs[r["pair"]])
        pairs[r["pair"]][r["route"]] = r
    cells = []
    for route in voice_plan.ROUTES:
        arm = [pair[route] for pair in pairs.values()]
        clips = [r for r in arm if r["outcome"] == "generated"]
        cells.append({"attempts": len(arm), "delivered": len(clips),
                      "content": dict(Counter(r["content"] for r in clips)),
                      "stop": dict(Counter(r["finishReason"] for r in clips)),
                      "labels": dict(Counter(r["languageAgreement"] for r in clips)),
                      "votes": dict(Counter(r["votes"] for r in clips)),
                      "sourceLabel": sum(r["sourceLabel"] for r in clips),
                      "rank": dict(Counter((r["rank"] or {}).get("result", "unavailable") for r in clips)),
                      "overlap": dict(Counter(r["overlap"]["result"] for r in clips))})
    complete = [(g[voice_plan.ROUTES[0]], g[voice_plan.ROUTES[1]]) for g in pairs.values()
                if all(r["outcome"] == "generated" for r in g.values())]
    words = Counter((a["content"] == "dualExact", b["content"] == "dualExact") for a, b in complete)
    gaps = [b["anchor"] - a["anchor"] for a, b in complete if a["anchor"] is not None and b["anchor"] is not None]
    return {"audio": cells[0], "transcript": cells[1], "complete": len(complete),
            "lost": words[True, False], "gained": words[False, True], "neither": words[False, False],
            "exactBoth": words[True, True], "measured": len(gaps), "closer": sum(x > 0 for x in gaps),
            "medianChange": round(median(gaps), 6) if gaps else None}


def _languages(cache: Cache, request: dict, sample: dict, take: dict) -> list[str]:
    return labels_for(request, cache.read(take, sample["seconds"]))


def labels_for(request: dict, outputs: dict) -> list[str]:
    labels = []
    for role in voice_measure.ASR:
        language = features.asr_language(outputs.get(role, {}).get("language"))
        labels.append("missing" if not language else "target" if language == request["language"] else
                      "source" if language == request["refLanguage"] else "different")
    return labels


def _original(stage: dict, refs: dict, cache: Cache) -> dict:
    """Confirm what triggered the follow-up, including which family suggested the source language."""
    groups = defaultdict(Counter)
    for r in stage["draws"]:
        if r["refLanguage"] != "korean" or r["language"] not in ("french", "italian"):
            continue
        key = r["id"]
        if key not in stage["takes"]:
            groups[r["route"]]["unavailable"] += 1
            continue
        outcome = stage["outcomes"][key]
        _validate(r, refs[outcome["reference"]], outcome["result"])
        sample = stage["record"]["measurements"][key]
        groups[r["route"]]["/".join(_languages(cache, r, sample, stage["takes"][key]))] += 1
    check(all(sum(groups[k].values()) == 4 for k in voice_plan.ROUTES))
    return {k: dict(v) for k, v in groups.items()}


def _summary(draws: list[dict], record: dict, outcomes: dict, takes: dict, refs: dict, cache: Cache) -> dict:
    rows: list[dict[str, Any]] = []
    versions = set()
    for draw in draws:
        if draw["stage"] != "reuse":
            continue
        key = draw["id"]
        sample = {**draw, **record["measurements"][key]}
        if key in takes:
            result = outcomes[key]["result"]
            _validate(draw, refs[outcomes[key]["reference"]], result)
            versions.add(result["modelIntegrityManifestDigest"])
            labels = _languages(cache, draw, sample, takes[key])
            sample["sourceLabel"] = "source" in labels
            sample["votes"] = "/".join(labels)
        rows.append(sample)
    check(len(versions) == 1 and len(rows) == len(outcomes) == 96)
    return {source: {target: _summarize([r for r in rows if r["refLanguage"] == source and r["language"] == target])
                     for target in TARGETS} for source in SOURCES}


def _stage(layout: store.Layout, folder: Path, head: str, plan: dict, picks: dict, originals: dict,
           baseline: dict, action: str) -> tuple[dict, dict, dict, dict]:
    """Always verify the parent and all retained sources before handing off a comparison."""
    path = folder / "plan.json"
    report = folder / "reuse" / "analysis.json"
    creating = action != "report"
    check(action in ("collect", "score", "report") and path.absolute() == path.resolve()
          and report.resolve() == report.absolute())
    saved = store.read_json(path)
    check(saved["plan"] == plan and (not creating or not report.exists()))
    draws = plan["draws"]
    refs = _copies(folder / "references", originals, create=action == "collect")
    if action == "collect":
        voice_render.render(layout, folder, "reuse", draws, head, saved["pins"], picks, refs)
    outcomes, takes = voice_render.retained(folder, "reuse", draws, saved["pins"], picks, refs)
    scoring_done = (folder / "reuse" / "run.json").exists()
    info = voice_matrix._score(layout, folder, "reuse", takes, outcomes, plan, refs,
                               create=creating and not scoring_done)
    cache = Cache(layout, voice_measure.ASR)
    totals = _summary(draws, info, outcomes, takes, refs, cache)
    result = {"plan": identity(plan), "run": info["run"], "errors": info["errors"],
              "originalLabels": _original(baseline, refs, cache),
              "runnerFailures": info["runnerFailures"], "results": totals,
              "neverGates": True, "accent": "NOT_ASSESSED", "identity": "NOT_ASSESSED"}
    data = {"record": info, "inputs": identity(cache.digests), "summary": result}
    if creating:
        store.write_json_atomic(report, {"commit": head, "analysis": data})
    else:
        check(identity(store.read_json(report)["analysis"]) == identity(data))
    return data, refs, outcomes, takes


def analyze(layout: store.Layout, source: str, session: str, short: str, step: str, *,
            repeat_of: str | None = None, stage: str | None = None,
            language_session: str | None = None, create_language: bool = False,
            position_session: str | None = None, record_positions: bool = False) -> dict:
    # The parent must be fully replayed before any follow-up, even on the planning call.
    follow = repeat_of is not None
    check((position_session is None and not record_positions) or
          (bool(position_session) and follow and step == "report" and stage == "reuse"
           and language_session is None and position_session not in (session, short, repeat_of)))
    check((language_session is None and not create_language) or
          (bool(language_session) and follow and step == "report" and stage == "reuse"
           and language_session not in (session, short, repeat_of)))
    check((not follow and stage is None) or (follow and repeat_of not in (session, short) and
          ((step == "plan" and stage is None) or (step != "plan" and stage in ("references", "reuse")))))
    folder = multimodal.session_dir(layout, repeat_of if repeat_of is not None else session)
    path = folder / "plan.json"
    report = folder / "reuse" / "analysis.json"
    action = "report" if follow else step
    check(session != short and path.absolute() == path.resolve() and report.resolve() == report.absolute()
          and step in ("plan", "collect", "score", "report"))
    with locked(layout, operation="voice-matrix" if step != "report" or create_language else "cache-only") as head:
        plan, picks, originals, baseline = _panel(layout, source, short, head)
        if action == "plan":
            _, pins = voice_render.build(layout, head)
            check(not folder.exists())
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"pins": pins, "plan": plan})
            return {"plan": identity(plan), "requests": len(picks), "references": len(originals), "neverGates": True}
        data, refs, outcomes, takes = _stage(layout, folder, head, plan, picks, originals, baseline, action)
        if follow:
            from qc import clone_repeats
            if position_session is not None:
                from qc import clone_positions
                archive = {}
                fixed = clone_repeats._plan(plan["draws"], data, refs, outcomes)
                voice_matrix._run_locked(layout, source, session, "report", "reuse", head, True, archive,
                                         repeat_plan=fixed)
                earlier = {"record": data["record"], "draws": plan["draws"], "takes": takes}
                return clone_positions.analyze_locked(layout, position_session, earlier, archive["reuse"], head,
                                                      create=record_positions)
            return clone_repeats.run(layout, source, session, step, stage, head, plan["draws"], data, refs,
                                     outcomes, language_session=language_session, create_language=create_language)
    return data["summary"]
