"""Vote on a fixed word contrast without the probe's own time marks.

Known speakers supply two labeled examples each. A prediction is a
diagnostic preference between these alternatives. There is no evidence
here for the pronunciation of an unrelated word, accent or speaker.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from itertools import product
import json
from pathlib import Path
import subprocess
import tempfile

import numpy as np

from qc import multimodal, prosodic_abx as abx, prosodic_frames as frames, prosodic_queries as runner
from qc import prosodic_timing as timing, runtime, store
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.prosodic-transfer/1"


def vote(bank: list[dict], probe: dict, values: list[float]) -> dict:
    """Only the caller sees the query label. Use one vote per other speaker."""
    labels = sorted({r["label"] for r in bank})
    check(len(labels) == 2 and len(bank) == len(values) and all(0 <= v <= 2 for v in values)
          and all(r["context"] == probe["context"] and r["language"] == probe["language"] for r in bank))
    people = defaultdict(lambda: defaultdict(list))
    for anchor, score in zip(bank, values, strict=True):
        if (anchor["speaker"] != probe.get("speaker") and
                (probe["language"] != "english" or anchor["carrier"] != probe["carrier"])):
            people[anchor["speaker"]][anchor["label"]].append(score)
    votes = Counter()
    for sides in people.values():
        if len(sides) != 2:
            continue
        direction = sum((u < v) - (u > v) for u, v in product(*(sides[k] for k in labels)))
        votes[labels[int(direction < 0)] if direction else None] += 1
    a, b = [votes[k] for k in labels]
    n = sum(votes.values())
    winner = labels[int(b > a)] if n >= 2 and a != b else None
    return {"eligible": n, "votes": [a, b], "predicted": winner,
            "strong": winner is not None and 3*max(a, b) >= 2*n}


def status(probe: dict, prediction: dict | None) -> str:
    if prediction is None:
        return "unavailable"
    if prediction["eligible"] < 2:
        return "insufficient"
    if prediction["predicted"] is None:
        return "tie"
    return "expected" if prediction["predicted"] == probe["label"] else "alternative"


def counts(items: list[dict], method: str) -> dict:
    states = Counter()
    strong = Counter()
    for row in items:
        proposal = row.get(method)
        result = status(row, proposal)
        states[result] += 1
        if proposal and proposal["strong"]:
            strong[result] += 1
    return {"planned": len(items), **{k: states[k] for k in
            ("expected", "alternative", "tie", "insufficient", "unavailable")},
            "strongExpected": strong["expected"], "strongAlternative": strong["alternative"]}


def _inputs(known: list[list], probes: list[dict], clocks: dict, samples: dict, picks: dict) -> tuple[list, list]:
    tasks, audio = [], []
    for group in known:
        context = group[0]["context"]
        selected = [p for p in probes if p["context"] == context]
        if not selected:
            continue
        method = picks[group[0]["language"]]
        check(method in frames.METHODS and method.startswith("layer"))
        queries, clips = [], []
        for row in selected:
            key = row["name"]
            if key not in clocks:
                continue
            position = clocks[key]["aligned"]
            a, b = (round(position[k] * timing.RATE) for k in ("start", "end"))
            check(0 <= a <= b <= len(samples[key]))
            if runner.MIN <= b-a <= runner.MAX:
                queries.append(key)
                clips.append(samples[key][a:b].astype("<i2", copy=False).tobytes())
        tasks.append({"context": context, "queries": queries, "method": method})
        audio.append(clips)
    check(set(t["context"] for t in tasks) == {p["context"] for p in probes})
    return tasks, audio


def _run(layout: store.Layout, tasks: list[dict], known: dict, source: Path, audio: list,
         model: Path, output: Path) -> None:
    sizes = []
    check(not runtime.verify_runtime(layout, "torch"))
    with tempfile.TemporaryFile(dir=output.parent) as clips:
        for item, batch in zip(tasks, audio, strict=True):
            parts = [abx.extract(source, a) for a in known[item["context"]]]
            sizes.append([int(item["method"][5:]), [len(p)//2 for p in parts], [len(p)//2 for p in batch]])
        clips.write((json.dumps(sizes)+"\n").encode())
        for item, batch in zip(tasks, audio, strict=True):
            for a in known[item["context"]]:
                clips.write(abx.extract(source, a))
            for probe in batch:
                clips.write(probe)
        cmd = [str(runtime.runtime_python(layout, "torch")), "-I", "-B", runner.__file__, str(model)]
        clips.seek(0)
        try:
            with output.open("xb") as dest:
                result = subprocess.run(cmd, stdin=clips, stdout=dest, timeout=1800)
                check(result.returncode == 0)
        except subprocess.TimeoutExpired as error:
            raise ValueError("location comparison timeout") from error


def _score(group: list, rows: list, original: list, task: dict, data: list, *, natural: bool) -> list:
    layer = frames.METHODS.index(task["method"])
    check(len(data) == 2 and len(data[0]) == len(original[layer]) and len(data[1]) == len(task["queries"]))
    check(bool(np.allclose(data[0], original[layer], rtol=0., atol=2.e-6)))
    matrix = abx.expand(group, original)
    names = [r["name"] for r in group]
    observed = dict(zip(task["queries"], data[1], strict=True))
    records = []
    for r in rows:
        key = r["name"]
        record = {"name": key, "label": r["label"], "context": r["context"],
                  "estimated": vote(group, r, observed[key]) if key in observed else None}
        if natural:
            record["marked"] = vote(group, r, matrix[names.index(key), :, layer].tolist())
        records.append(record)
    return records


def compare(layout: store.Layout, source: Path, dest: Path, group_list: list, vectors: list,
            abx_report: dict, samples: dict, rows: list, clocks: dict, *, measure: bool, natural: bool) -> tuple:
    picks = {k: v["chosenNewCarriers" if k == "english" else "chosen"]["method"]
             for k, v in abx_report["languages"].items()}
    tasks, audio = _inputs(group_list, rows, clocks, samples, picks)
    groups = {g[0]["context"]: g for g in group_list}
    matrices = {k: v for k, v in zip(groups, vectors, strict=True)}
    path = dest / "probe-distances.jsonl"
    model, pins = abx._model(layout)
    script = store.sha256_file(Path(runner.__file__))
    check(path.resolve() == path.absolute())
    if measure:
        _run(layout, tasks, groups, source, audio, model, path)
        check(abx._model(layout)[1] == pins and script == store.sha256_file(Path(runner.__file__)))
    digest = store.sha256_file(path)
    check(0 < path.stat().st_size < 8_000_000)
    reports = [json.loads(line) for line in path.read_text().splitlines()]
    scores = {}
    for task, data in zip(tasks, reports, strict=True):
        key = task["context"]
        selected = [p for p in rows if p["context"] == key]
        for r in _score(groups[key], selected, matrices[key], task, data, natural=natural):
            scores[r["name"]] = r
    check(len(scores) == len(rows) and digest == store.sha256_file(path))
    evidence = {"evaluator": pins, "script": script, "assignment": identity(tasks), "distances": digest,
                "layers": picks, "timestamps": clocks, "scores": scores}
    return scores, evidence

def raw_audio(source: Path, row: dict) -> np.ndarray:
    path = source / (row["name"] + ".wav")
    check(path.resolve() == path.absolute() and store.audio_sha256(path) == row["audioSHA256"])
    data = path.read_bytes()
    check(len(data) == 44 + 2*row["samples"] and data[36:40] == b"data")
    return np.frombuffer(data, dtype="<i2", offset=44)


def measure_times(groups: list, source: Path, probes: list[dict] | None = None,
                  extra: dict | None = None) -> tuple[dict, dict]:
    samples, clocks = {}, {}
    for group in groups:
        queries = group if probes is None else [r for r in probes if r["context"] == group[0]["context"]]
        if not queries:
            continue
        arrays = {r["name"]: raw_audio(source, r) for r in group}
        if extra is not None:
            check(not arrays.keys() & extra.keys())
            arrays.update({r["name"]: extra[r["name"]] for r in queries if r["name"] in extra})
        raw = {k: v.astype(np.float32) / 32768 for k, v in arrays.items()}
        samples.update({q["name"]: arrays[q["name"]] for q in queries if q["name"] in arrays})
        clocks.update(timing.transfer(group, queries, raw))
    return samples, clocks


def _cohort(table: dict, subjects: list) -> dict:
    values = [table[v["name"]] for v in subjects]
    assigned = {"expected", "alternative"}
    pairs = [(status(r, r["marked"]), status(r, r["estimated"])) for r in values]
    same = [(x, y) for x, y in pairs if x in assigned and y in assigned]
    return {"marked": counts(values, "marked"), "estimated": counts(values, "estimated"),
            "shared": len(same), "lost": same.count(("expected", "alternative")),
            "gained": same.count(("alternative", "expected"))}


def analyze_locked(layout: store.Layout, source: Path, session: str, head: str, parent: dict,
                   groups: list, vectors: list, *, measure: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "word-transfer.json"
    check(path.resolve() == path.absolute() and (not folder.exists() if measure else path.is_file()))
    if measure:
        folder.mkdir(parents=True, exist_ok=False, mode=0o700)
    rows = [row for group in groups for row in group]
    samples, clocks = measure_times(groups, source)
    table, evidence = compare(layout, source, folder, groups, vectors, parent["summary"], samples, rows, clocks,
                              measure=measure, natural=True)
    languages = {}
    for k in abx.study.inputs.TABLES:
        cohort = [r for r in rows if r["language"] == k]
        _, held = abx.study.partition(cohort)
        languages[k] = {"timing": timing.compare(clocks, cohort), "all": _cohort(table, cohort),
                        "check": _cohort(table, held), "labels": {str(label): _cohort(
                            table, [r for r in held if r["label"] == label]) for label in sorted({r["label"] for r in held})}}
    summary = {"neverGates": True, "languages": languages, "generatedAccuracy": "NOT_ASSESSED"}
    record = {"schema": SCHEMA, "anchors": identity(parent), "measurements": evidence, "summary": summary}
    if measure:
        store.write_json_atomic(path, {"commit": head, "analysis": record})
    else:
        check(identity(record) == identity(store.read_json(path)["analysis"]))
    return summary
