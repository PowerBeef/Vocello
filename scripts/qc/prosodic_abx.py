"""Compare an unknown reading with two labeled readings by another speaker.

Test clipped words with no text, model adjustment or enrollment. Keep
speaker pairs together. Separate repeated sentence cues from generalization.
"""
from __future__ import annotations

from collections import defaultdict
from itertools import permutations, product
import json
from pathlib import Path
import subprocess
import tempfile
import wave

import numpy as np

from qc import models, multimodal, prosodic_controls as study, prosodic_frames as frames, runtime, store
from qc.speech_cache import check, identity

SCHEMA = "vocello.qc.prosodic-abx/1"
METHODS = (*frames.METHODS, "carrierOnly")


def by_context(rows: list[dict]) -> list[list[dict]]:
    grouped = defaultdict(list)
    for row in rows:
        grouped[row["context"]].append(row)
    return [grouped[key] for key in sorted(grouped)]


def expand(rows: list[dict], vectors: list) -> np.ndarray:
    """Expand the upper triangle. A sentence-only control has no acoustic information."""
    n = len(rows)
    count = n*(n-1)//2
    check(2 <= n <= 40 and len(vectors) == len(frames.METHODS) and all(len(v) == count for v in vectors))
    distances = np.array(vectors, dtype=np.float64)
    check(bool(np.isfinite(distances).all() and distances.min() >= 0 and distances.max() <= 2))
    a, b = np.triu_indices(n, 1)
    data = np.zeros((n, n, len(METHODS)))
    data[a, b, :-1] = distances.T
    data[a, b, -1] = [float(rows[i]["carrier"] != rows[j]["carrier"]) for i, j in zip(a, b, strict=True)]
    data[b, a] = data[a, b]
    return data


def context(rows: list[dict], distances: np.ndarray, allowed: set[str], *, other_carriers: bool) -> dict | None:
    """Balance both X labels within each A/B pair. Preserve every usable A/B pair per ordered speaker pair."""
    groups = defaultdict(lambda: defaultdict(list))
    labels = sorted({row["label"] for row in rows})
    check(len(labels) == 2 and len({r["lexical"] for r in rows}) == len({r["context"] for r in rows}) == 1)
    for i, row in enumerate(rows):
        if row["name"] in allowed:
            groups[row["speaker"]][row["label"]].append(i)
    speakers = [who for who, sides in sorted(groups.items()) if len(sides) == 2]
    votes = []
    pairs = triples = 0
    for ref, probe in permutations(speakers, 2):
        eligible = []
        for a, b in product(*(groups[ref][k] for k in labels)):
            blocked = {rows[a]["carrier"], rows[b]["carrier"]} if other_carriers else set()
            xs = [[j for j in groups[probe][k] if rows[j]["carrier"] not in blocked] for k in labels]
            if not all(xs):
                continue
            scores = []
            for members, same, different in ((xs[0], a, b), (xs[1], b, a)):
                gap = distances[members, different] - distances[members, same]
                scores.append(.5 + .5*np.sign(gap).mean(axis=0))
                triples += len(members)
            eligible.append((scores[0] + scores[1]) / 2)
            pairs += 1
        if eligible:
            votes.append(np.mean(eligible, axis=0))
    if not votes:
        return None
    return {"lexical": rows[0]["lexical"], "compared": len(votes),
            "pairs": pairs, "triples": triples, "score": np.mean(votes, axis=0)}


def summarize(blocks: list, allowed: set[str], *, other_carriers: bool) -> dict:
    scores = defaultdict(list)
    planned = compared = pairs = triples = 0
    for rows, matrix in blocks:
        sides = defaultdict(set)
        for row in rows:
            if row["name"] in allowed:
                sides[row["speaker"]].add(row["label"])
        n = sum(len(v) == 2 for v in sides.values())
        planned += n * (n - 1)
        item = context(rows, matrix, allowed, other_carriers=other_carriers)
        if item:
            scores[item["lexical"]].append(item["score"])
            compared += item["compared"]
            pairs += item["pairs"]
            triples += item["triples"]
    check(bool(scores))
    forms = np.stack([np.mean(v, axis=0) for v in scores.values()])
    values = {k: {"accuracy": float(np.mean(a)), "higher": int((a > .5).sum()), "ties": int((a == .5).sum()),
                  "minimum": float(a.min()), "maximum": float(a.max())}
              for k, a in zip(METHODS, forms.T, strict=True)}
    return {"forms": len(forms), "contexts": sum(map(len, scores.values())), "possiblePairs": planned,
            "speakerPairs": compared, "anchors": pairs, "triples": triples, "methods": values}


def evaluate(groups: list, vectors: list) -> dict:
    blocks = [(rows, expand(rows, block)) for rows, block in zip(groups, vectors, strict=True)]
    result = {}
    for language in study.inputs.TABLES:
        selected = [(rows, v) for rows, v in blocks if rows[0]["language"] == language]
        rows = [r for g, _ in selected for r in g]
        fit, test = study.partition(rows)
        summary = {}
        for label, samples in (("all", rows), ("development", fit), ("check", test)):
            allowed = {r["name"] for r in samples}
            summary[label] = summarize(selected, allowed, other_carriers=False)
            if language == "english":
                summary[label + "NewCarriers"] = summarize(selected, allowed, other_carriers=True)
        for suffix in (("", "NewCarriers") if language == "english" else ("",)):
            cal = summary["development" + suffix]["methods"]
            winner = max(frames.METHODS, key=lambda k: cal[k]["accuracy"])
            summary["chosen" + suffix] = {"method": winner, "development": cal[winner]["accuracy"],
                                          "test": summary["check" + suffix]["methods"][winner]["accuracy"]}
        result[language] = summary
    return {"languages": result, "neverGates": True, "generatedAccuracy": "NOT_ASSESSED"}

def _model(layout: store.Layout) -> tuple[Path, dict]:
    model = models.find_model(models.load_registry(layout), frames.MODEL)
    path = layout.model_dir(frames.MODEL)
    check(model["source"]["revision"] == frames.REVISION and path.resolve() == path.absolute()
          and model["runtime"] == "torch" and {f.name for f in path.iterdir()} == set(model["source"]["files"])
          and all(v.is_file() and not v.is_symlink() for v in path.iterdir()))
    verified = models.verify_models(layout, [model])
    check(bool(verified) and all(v["status"] == "ok" for v in verified))
    return path, {"model": frames.MODEL, "pins": models.pins_digest(model),
                  "revision": frames.REVISION, "runner": store.sha256_file(Path(frames.__file__)),
                  "runtime": runtime.environment_identity(layout, "torch")}


def extract(folder: Path, row: dict) -> bytes:
    path = folder / (row["name"] + ".wav")
    check(path.resolve() == path.absolute() and store.audio_sha256(path) == row["audioSHA256"])
    rate = study.inputs.RATE
    a, b = round(row["start"] * rate), round(row["end"] * rate)
    with wave.open(str(path), "rb") as f:
        check(f.getsampwidth() == 2 and f.getnchannels() == 1 and f.getframerate() == rate and
              0 <= a < b <= f.getnframes() and 2400 <= b-a <= 12000)
        f.setpos(a)
        raw = f.readframes(b-a)
    check(len(raw) == 2*(b-a))
    return raw


def _run(layout: store.Layout, groups: list, folder: Path, model: Path, output: Path) -> None:
    check(not runtime.verify_runtime(layout, "torch"))
    command = [str(runtime.runtime_python(layout, "torch")), "-I", "-B", frames.__file__, str(model)]
    sizes = [[round(r["end"]*study.inputs.RATE)-round(r["start"]*study.inputs.RATE) for r in g] for g in groups]
    with tempfile.TemporaryFile(dir=output.parent) as clips:
        clips.write((json.dumps(sizes) + "\n").encode())
        for group in groups:
            for row in group:
                clips.write(extract(folder, row))
        clips.seek(0)
        try:
            with output.open("xb") as target:
                result = subprocess.run(command, stdin=clips, stdout=target, timeout=1800)
                check(result.returncode == 0)
        except subprocess.TimeoutExpired as error:
            raise ValueError("word measurement timeout") from error


def analyze_locked(layout: store.Layout, folder: Path, session: str, head: str, parent: dict, rows: list,
                   *, measure: bool, word_session: str | None = None, measure_words: bool = False) -> dict:
    path = multimodal.session_dir(layout, session) / "abx.json"
    raw = path.with_name("distances.jsonl")
    check(path.absolute() == path.resolve() and raw.absolute() == raw.resolve() and
          (not path.parent.exists() if measure else path.is_file()))
    groups = by_context(rows)
    check(len(groups) == 61 and len(rows) == 1507)
    model, pins = _model(layout)
    if measure:
        path.parent.mkdir(parents=True, exist_ok=False, mode=0o700)
        _run(layout, groups, folder, model, raw)
        check(_model(layout)[1] == pins)
    check(0 < raw.stat().st_size < 8_000_000)
    digest = store.sha256_file(raw)
    vectors = [json.loads(line) for line in raw.read_text().splitlines()]
    summary = evaluate(groups, vectors)
    evidence = {"schema": SCHEMA, "source": identity(parent), "groups": identity(groups), "distances": digest,
                "runner": pins, "methods": list(METHODS), "summary": summary}
    check(store.sha256_file(raw) == digest)
    if measure:
        store.write_json_atomic(path, {"commit": head, "analysis": evidence})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(evidence))
        if word_session is not None:
            from qc import prosodic_matches
            return prosodic_matches.analyze_locked(layout, folder, word_session, head, evidence, groups, vectors,
                                                     measure=measure_words)
    return summary
