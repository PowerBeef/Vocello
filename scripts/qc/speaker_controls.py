"""Script-disjoint speaker checks with the requested identity present and deliberately absent."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path
from statistics import median
import unicodedata

import numpy as np

from qc import calibrate, controls, features, korean_content, models, multimodal, review_coverage, store
from qc.speech_cache import Cache, check, identity, locked

RIVALS = 8
VIEWS = ("whole", "middle4s")
TARGET = .05
SCHEMA = "vocello.qc.speaker-controls/1"


def _key(text: str) -> str:
    form = unicodedata.normalize("NFKC", text).casefold()
    words = "".join(v for v in form if v.isalnum() or unicodedata.category(v).startswith("M"))
    check(bool(words))
    return identity(words)


def _groups(rows: list[dict]) -> tuple[dict, dict]:
    """Give each text and recording one owner before using any embedding or score."""
    speakers, retained = set(), defaultdict(list)
    scripts, families = set(), defaultdict(set)
    for item in rows:
        families[item["family"]].add(item["language"])
    ambiguous = {person for person, labels in families.items() if len(labels) > 1}
    check(bool(rows) and len({r["audioSHA256"] for r in rows}) == len(rows))
    for r in sorted(rows, key=lambda t: identity([SCHEMA, t["audioSHA256"]])):
        speaker, language = r["family"], r["language"]
        check(r["mode"] == "human" and r["control"] is True and speaker.startswith("human:")
              and r["reference"] is None and r["referenceSHA256"] is None and speaker == r["voice"]
              and language in store.LANGUAGES)
        if speaker in ambiguous:
            continue
        key = language, calibrate.half_for_family(speaker), identity(speaker)
        speakers.add(key)
        script = _key(r["text"])
        if script in scripts:
            continue
        scripts.add(script)
        retained[key].append(r)
    groups = defaultdict(dict)
    for language, half, person in sorted(speakers):
        group = retained[(language, half, person)]
        if len(group) >= 2:
            groups[(language, half)][person] = group[:2]
    eligible = sum(map(len, groups.values()))
    removed = sum(r["family"] in ambiguous for r in rows)
    return groups, {"clips": len(rows), "families": len(families), "multipleLanguages": len(ambiguous),
                    "ambiguousClipsExcluded": removed, "repeatedScriptExcluded": len(rows) - len(scripts) - removed,
                    "familiesWithPairs": eligible, "familiesWithoutPairs": len(speakers) - eligible}


def _vector(data: list | None) -> np.ndarray | None:
    if not isinstance(data, list) or not data:
        return None
    vector = np.asarray(data, dtype=np.float64)
    length = float(np.linalg.norm(vector))
    if vector.ndim != 1 or not np.isfinite(length) or length <= 0:
        return None
    return vector / length


def _views(out: dict, duration: float) -> dict:
    """Four seconds for both clips, never a padded short recording or a cherry-picked peak."""
    result: dict[str, np.ndarray | None] = {view: None for view in VIEWS}
    result["whole"] = _vector(out.get("whole"))
    if duration < 4.:
        return result
    windows = out.get("windows") or []
    if not windows or any(not 0 <= w["start"] < w["end"] <= duration + .001 for w in windows):
        return result
    candidates = [w for w in windows if abs(w["end"] - w["start"] - 4.) <= .001]
    if candidates:
        closest = min(candidates, key=lambda w: (abs(w["end"] + w["start"] - duration), w["start"]))
        result["middle4s"] = _vector(closest.get("embedding"))
    return result


def _verify(layout: store.Layout, row: dict) -> Path:
    wav = Path(row["audio"])
    corpus = layout.root / "build/cache/audio-qc-corpora"
    check(wav.resolve() == wav.absolute() and wav.resolve().is_relative_to(corpus) and wav.suffix == ".wav"
          and store.audio_sha256(wav) == row["audioSHA256"])
    return wav


def _read(cache: Cache, row: dict) -> dict:
    wav = _verify(cache.layout, row)
    pcm, rate = features.read_wav(wav)
    seconds = len(pcm) / rate
    output = cache.read(row, seconds, roles=("speaker",)).get("speaker", {})
    return _views(output, seconds)


def _trial(target: str, bank: dict, test: np.ndarray | None) -> dict | None:
    """Choose the same eight rival IDs before checking for missing inputs. No replacements."""
    rivals = sorted((k for k in bank if k != target), key=lambda k: identity([SCHEMA, target, k]))[:RIVALS]
    keys = [target, *rivals]
    if test is None or len(rivals) != RIVALS or any(bank.get(k) is None for k in keys):
        return None
    check(all(bank[k].shape == test.shape for k in keys))
    scores = [round(float(np.dot(test, bank[k])), 7) for k in keys]
    best = max(scores[1:])
    return {"match": scores[0], "strongestRival": best, "oneRival": scores[1],
            "rank": "first" if scores[0] > best else "tie" if scores[0] == best else "other"}


def _cut(rows: list[dict | None]) -> float | None:
    """Strictly exceed the calibration order statistic. Scores tying the boundary are rejected."""
    scores = sorted((r["strongestRival"] for r in rows if r is not None), reverse=True)
    if len(scores) < 100:
        return None
    return scores[int(len(scores) * TARGET)]


def _report(rows: list[dict | None], cut: float | None) -> dict:
    valid = [r for r in rows if r is not None]
    risks = None
    if cut is not None:
        risks = {"missedTarget": sum(r["match"] <= cut for r in valid),
                 "wrongOrRejected": sum(r["match"] <= cut or r["rank"] != "first" for r in valid),
                 "acceptedOneRival": sum(r["oneRival"] > cut for r in valid),
                 "acceptedAbsent": sum(r["strongestRival"] > cut for r in valid)}
    return {"pairs": len(rows), "unavailable": len(rows) - len(valid), "assessed": len(valid),
            "rank": dict(Counter(r["rank"] for r in valid)), "atCut": risks,
            "medianSimilarity": median(r["match"] for r in valid) if valid else None,
            "medianNearestWrong": median(r["strongestRival"] for r in valid) if valid else None}


def _summarize(trials: list[dict], prior: dict) -> dict:
    result = {}
    for view in VIEWS:
        dev = [r[view] for r in trials if r["split"] == calibrate.CALIBRATION]
        held = [r for r in trials if r["split"] == calibrate.CHECK]
        languages = sorted({r["language"] for r in trials})
        threshold = _cut(dev)
        cells = {k: _report([r[view] for r in held if r["language"] == k], threshold) for k in languages}
        result[view] = {"cutExclusive": threshold, "calibration": _report(dev, threshold), "languages": cells,
                        "check": _report([r[view] for r in held], threshold)}
    return {"source": prior, "views": result, "rivals": RIVALS, "developmentTarget": TARGET,
            "neverGates": True, "perceivedIdentity": "NOT_ASSESSED"}


def _fill(layout: store.Layout, cache: Cache, items: list[dict]) -> dict:
    for row in items:
        _verify(layout, row)
    model = cache.evaluators["speaker"]
    verified = models.verify_models(layout, [model])
    # The registry reports one row per pinned file, including the evaluator code.
    check(bool(verified) and all(v["model"] == model["id"] and v["status"] == "ok" for v in verified))
    return korean_content._evaluate(layout, cache, ("speaker",), items)


def _snapshot(layout: store.Layout, run: str, *, fill: bool, collect: bool) -> tuple[dict, dict, list[dict], dict]:
    """Reconstruct the same public trials before any secondary comparison."""
    review_coverage._private_run(layout, run)
    # The original controls lane can predate the speaker model. Preserve its
    # identity separately from the new enrollment and query measurements.
    pins, items = Cache(layout, ("asrA", "asrB")).retained(run, controls.CONTROLS_LANE)
    cache = Cache(layout, ("asrA", "asrB", "speaker"))
    groups, prior = _groups(items)
    selected = [row for pairs in groups.values() for pair in pairs.values() for row in pair]
    counts = _fill(layout, cache, selected) if fill else {}
    trials = []
    recordings = {}
    for (language, half), pairs in groups.items():
        bank = {k: _read(cache, pair[0]) for k, pair in pairs.items()}
        for person, pair in pairs.items():
            test = _read(cache, pair[1])
            if collect:
                recordings.setdefault((language, half), {})[person] = (bank[person], test)
            result = {key: _trial(person, {s: vectors[key] for s, vectors in bank.items()}, test[key])
                      for key in VIEWS}
            trials.append({"language": language, "split": half, "person": person,
                           "takes": [r["audioSHA256"] for r in pair], **result})
    check(bool(trials) and len({v["person"] for v in trials}) == len(trials))
    summary = _summarize(trials, prior)
    check(summary["views"]["whole"]["calibration"]["assessed"] > 0)
    data = {"schema": SCHEMA, "source": pins, "run": run, "inputs": identity(cache.digests),
            "model": cache.runners["speaker"], "trials": trials, "summary": summary}
    return data, recordings, selected, counts


def analyze(layout: store.Layout, run: str, session: str, *, create: bool, fill: bool = False,
            gallery_from: str | None = None, normalize_from: str | None = None) -> dict:
    check(gallery_from is None or normalize_from is None)
    parent = gallery_from if normalize_from is None else normalize_from
    check(parent is None or (not fill and bool(parent) and parent != session))
    folder = multimodal.session_dir(layout, session)
    filename = "speaker-gallery.json" if gallery_from else "speaker-controls.json"
    path = folder / ("speaker-normalization.json" if normalize_from else filename)
    check(create or not fill)
    check(path.resolve() == path.absolute() and (not create or not folder.exists()))
    with locked(layout, operation="speaker-controls" if fill else "cache-only") as head:
        data, recordings, _, counts = _snapshot(layout, run, fill=fill, collect=bool(parent))
        summary = data["summary"]
        if parent:
            from qc import speaker_gallery, speaker_normalization
            prior_path = multimodal.session_dir(layout, parent) / "speaker-controls.json"
            check(prior_path.absolute() == prior_path.resolve()
                  and identity(data) == identity(store.read_json(prior_path)["analysis"]))
            follow = speaker_normalization if normalize_from else speaker_gallery
            data = follow.evidence(recordings, data)
            summary = data["summary"]
        if create:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": data, "runnerCounts": counts})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(data))
    return summary
