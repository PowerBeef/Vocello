"""Account for elapsed time in the fixed Japanese pairs. No sampling, joins or audio exports."""

from __future__ import annotations

from collections import Counter
from pathlib import Path
from statistics import median

import numpy as np

import quality_screen as screen
from qc import bridge_analysis, bridge_japanese, bridge_phonemes, multimodal, phones, runtime
from qc import speech_support, speech_trace, store, text_coverage, text_influence
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

TRACKS = ("phones", "phonesB")
ACCOUNTS = ("quiet", "activeNeither", "activeOne", "activeBoth")
WHOLE = ("japanese-repeat", "whole")
SPLIT = ("sentence-1", "sentence-2")


def _partition(pcm: np.ndarray, outputs: dict) -> tuple[np.ndarray, np.ndarray]:
    """One label per 20 ms bin. Track support at bin center avoids double counting boundaries."""
    check(pcm.ndim == 1 and pcm.size > 0 and pcm.size % 480 == 0 and bool(np.isfinite(pcm).all()))
    bins = len(pcm) // 480
    centers = (np.arange(bins) + .5) / 50
    covered = np.zeros(bins, dtype=int)
    for role in TRACKS:
        track = outputs[role]
        check(speech_support.track(track, bins / 50) is not None)
        for phone in track["phones"]:
            i, j = np.searchsorted(centers, (phone["start"], phone["end"]))
            covered[i:j] += 1
    db = 10 * np.log10(np.maximum(np.mean(np.square(pcm.reshape(-1, 480), dtype=float), axis=1), 1e-12))
    return db, covered


def _budget(db: np.ndarray, covered: np.ndarray) -> dict:
    check(db.shape == covered.shape and bool(np.all((0 <= covered) & (covered <= 2))))
    result = {}
    for level in speech_support.FLOORS:
        # "Active" means only at or above this level, including any noise or sustained tones.
        counts = np.bincount(np.where(db < level, 0, 1 + covered), minlength=len(ACCOUNTS))
        check(int(counts.sum()) == db.size)
        result[str(level)] = {key: int(n) / 50 for key, n in zip(ACCOUNTS, counts, strict=True)}
    return result


def _boundary(first: list[str], second: list[str], track: list[dict], seconds: float) -> dict:
    """Bracket every minimum-cost cut, including the unlabeled gap around the split."""
    heard = [t["phone"] for t in track]
    a = text_coverage.Alignment(first + second, heard)
    cuts = a.columns[len(first)]
    lo = min(track[j - 1]["end"] if j else 0.0 for j in cuts)
    hi = max(track[j]["start"] if j < len(track) else seconds for j in cuts)
    check(0 <= lo <= hi <= seconds + .001)
    return {"interval": [lo, min(hi, seconds)], "cuts": len(cuts),
            "error": bridge_japanese.sentence_bounds(first, second, heard)}


def _timed(db: np.ndarray, covered: np.ndarray, bounds: dict, influence: np.ndarray | None) -> dict:
    """Keep the entire disagreement interval separate. Do not pick one preferred recognizer."""
    a = min(v["interval"][0] for v in bounds.values())
    b = max(v["interval"][1] for v in bounds.values())
    check(0 <= a <= b <= len(db) / 50)
    start, end = np.searchsorted((np.arange(len(db)) + .5) / 50, (a, b))
    result = {}
    for name, left, right in (("before", 0, start), ("uncertain", start, end), ("after", end, len(db))):
        row = {"seconds": (int(right) - int(left)) / 50, "budget": _budget(db[left:right], covered[left:right])}
        if influence is not None:
            check(influence.shape == (2, len(db) // 4) and len(db) % 4 == 0)
            # Use complete 80 ms frames, excluding any frame crossing a bin partition.
            values = influence[:, (left + 3) // 4:right // 4]
            row.update(fullFrames=values.shape[1], meanTV=values.mean(axis=1).tolist() if values.size else None)
        result[name] = row
    return result


def _reference(evidence: dict) -> list[str]:
    return phones.normalize(evidence["g2p"]["phones"], language="japanese")


def _one(take: dict, evidence: dict, score: dict, metrics: dict, roles: Cache,
         pieces: list[list[str]], influence: np.ndarray | None, readings: list, destinations: list) -> tuple[dict, list]:
    pcm, rate = read_wav_mono_float(take["audio"])
    check(rate == 24_000 and take["language"] == "japanese" and take["mode"] == "custom")
    seconds = len(pcm) / rate
    db, coverage = _partition(pcm, evidence)
    cache = roles.read(take, seconds)
    speaker = cache["speaker"]
    spread = screen.window_spread(speaker)
    check(spread is not None and score["speakerWindowSpread"] == spread)
    expected = _reference(evidence)
    observed = {k: phones.recognized_phones(evidence[k]["phones"], language="japanese") for k in TRACKS}
    changes = {k: screen.edit_distance(expected, [p["phone"] for p in seq]) for k, seq in observed.items()}
    data = {"seconds": seconds, "budget": _budget(db, coverage), "spread": spread,
            "asr": {}, "phoneme": metrics, "phones": len(expected), "phoneEdits": changes}
    if take["cell"] in WHOLE:
        check(expected == pieces[0] + pieces[1])
        bounds = {k: _boundary(pieces[0], pieces[1], seq, seconds) for k, seq in observed.items()}
        data.update(bounds=bounds, regions=_timed(db, coverage, bounds, influence))
    for role, model in zip(("asrA", "asrB"), screen.ASR_MODELS, strict=True):
        output = cache[role]
        usage = bridge_japanese._language(output)
        check(screen.error_rate(take["text"], output["text"], "japanese") == score["errorRate"][model])
        ok = (text_coverage.usable(output, seconds) and usage in ("japaneseThroughout", "wholeFileOnly")
              and bool(screen.normalized_units(output["text"], "japanese")))
        entry = {"language": usage, "usable": ok, "cer": score["errorRate"][model] if ok else None}
        data["asr"][role] = entry
        if ok:
            readings.append([take["text"], output["text"]])
            destinations.append(entry)
    return data, speaker["whole"]


def _cosine(a: list, b: list) -> float:
    check(len(a) == len(b) > 0 and bool(np.isfinite(a).all() and np.isfinite(b).all()) and any(a) and any(b))
    return screen.cosine(a, b)


def _split(whole: dict, parts: list, vectors: list) -> dict:
    """Summarize separate renders. A failure on either part cannot disappear in an average."""
    check([r["case"] for r in parts] == list(SPLIT) and len(vectors) == 2)
    count = sum(p["phones"] for p in parts)
    check(count == whole["phones"] and count > 0)
    return {"unjoinedSeconds": sum(p["seconds"] for p in parts), "betweenSimilarity": _cosine(*vectors),
            "phoneEdits": {k: sum(p["phoneEdits"][k] for p in parts) for k in TRACKS},
            "worstKana": {k: max(p["asr"][k]["kana"] for p in parts)
                          if all(p["asr"][k].get("kana") is not None for p in parts) else None
                          for k in ("asrA", "asrB")}}


def _bridge(layout: store.Layout, folder: Path) -> tuple[dict, dict]:
    captured = {}
    proof = bridge_phonemes._replay(layout, folder, captured)
    _, _, all_takes, _ = bridge_analysis.verified_render(layout, folder)
    _, ids = screen.scoring_identities(True)
    scores = {}
    for arm in bridge_phonemes.ARMS:
        scores[arm], _, latest = screen.cached_scores(all_takes[arm], True)
        check(ids == latest)
    saved = store.read_json(speech_trace._file(folder, "scores.json"))
    bridge_analysis.verify_replay(saved, proof["summary"]["renderSHA256"], ids, scores)
    result = {}
    for arm, key in captured:
        if arm != "candidate":
            continue
        candidate = captured[arm, key][0]
        baseline = captured["stable", key][0]
        check(all(candidate[k] == baseline[k] for k in ("seed", "voice", "text", "language", "cell")))
        sha = screen.pcm_digest(Path(candidate["audio"]))
        check(sha not in result)
        result[sha] = {side: (*captured[side, key], scores[side][key], proof["pairs"][key][side])
                       for side in bridge_phonemes.ARMS}
    check(len(captured) == len(result) * 2)
    return result, {"phones": identity(proof), "scores": identity(saved)}


def _check_speaker(plan: list[dict], recordings: set[str]) -> None:
    # Built-in CLI requests pass --speaker. The benchmark's voice label can
    # differ between scripts even when the actual speaker stays fixed.
    rows = [r for r in plan if r["language"] == "japanese"]
    check(len(recordings) == len(rows) and {r["expectedPCM"] for r in rows} == recordings
          and all(isinstance(r["speaker"], str) and r["speaker"].strip() for r in rows)
          and len({r["speaker"] for r in rows}) == 1)


def _compare(pairs: dict, plan: list[dict], vectors: dict) -> list:
    matched = []
    for arm in bridge_phonemes.ARMS:
        fresh = [v[arm] for v in pairs.values() if v["case"] == "whole"]
        check(len(fresh) == 8)
        for idx, row in pairs.items():
            data = row[arm]
            other = [v for v in fresh if v is not data]
            data["medianToFresh"] = median(_cosine(vectors[idx, arm], vectors[r["index"], arm]) for r in other)
            if row["case"] != "japanese-repeat":
                continue
            same = [j for j, v in pairs.items() if v["case"] in SPLIT and plan[j]["seed"] == plan[idx]["seed"]]
            check(len(same) == 2 and all(plan[j]["speaker"] == plan[idx]["speaker"] for j in same))
            def units(i: int) -> list[str]:
                return screen.normalized_units(plan[i]["text"], "japanese")
            check(units(idx) == units(same[0]) + units(same[1]))
            summary = _split(data, [pairs[j][arm] for j in same], [vectors[j, arm] for j in same])
            matched.append({"arm": arm, "discovery": idx, "parts": same, **summary})
    check(len(matched) == 4)
    return matched


def _differences(rows: list[dict]) -> dict:
    def diff(r: dict, key: str) -> float:
        return r["candidate"]["budget"]["-55"][key] - r["stable"]["budget"]["-55"][key]
    return {"pairs": len(rows), "seconds": round(median(r["candidate"]["seconds"] - r["stable"]["seconds"]
                                                       for r in rows), 4),
            "medianDeltaAtMinus55": {k: round(median(diff(r, k) for r in rows), 4) for k in ACCOUNTS}}


def analyze(layout: store.Layout, session: str, *, record: bool = False) -> dict:
    with locked(layout) as head:
        folder = multimodal.session_dir(layout, session)
        src, probe, vectors_tv = text_influence.replay(layout, folder, "japanese")
        parent = multimodal.session_dir(layout, src["trace"])
        source, plan = speech_trace._load(layout, parent)
        captures, receipts = {}, []
        for key in ("original", "followup"):
            evidence, proof = _bridge(layout, multimodal.session_dir(layout, source[key]))
            check(not captures.keys() & evidence.keys())
            captures.update(evidence)
            receipts.append(proof)
        pieces = []
        for name in SPLIT:
            refs = [_reference(v[1]) for pair in captures.values() for v in pair.values() if v[0]["cell"] == name]
            check(len(refs) == 4 and all(r == refs[0] for r in refs))
            pieces.append(refs[0])
        _check_speaker(plan, set(captures))
        cache = Cache(layout, ("asrA", "asrB", "speaker"))
        pairs, vectors, requests, outputs = {}, {}, [], []
        for i, observation in enumerate(probe["rows"]):
            idx = observation["sourceIndex"]
            spec = plan[idx]
            pair = captures.pop(spec["expectedPCM"])
            check(all(pair["candidate"][0][k] == spec[k] for k in ("cell", "seed", "text", "language")))
            tv = vectors_tv[i]
            check(idx not in pairs and spec["cell"] == observation["case"])
            row = {"index": idx, "case": spec["cell"]}
            for arm in bridge_phonemes.ARMS:
                take, evidence, score, metrics = pair[arm]
                data, vectors[idx, arm] = _one(take, evidence, score, metrics, cache, pieces,
                                               tv if arm == "candidate" else None, requests, outputs)
                row[arm] = {"index": idx, "case": spec["cell"], **data}
            pairs[idx] = row
        check(not captures and Counter(v["case"] for v in pairs.values()) ==
              dict(zip((*WHOLE, "length-control", *SPLIT), (2, 8, 4, 2, 2), strict=True)))
        readings = bridge_japanese._readings(layout, requests)
        for target, answer in zip(outputs, readings["rates"], strict=True):
            target.update(answer)
        split = _compare(pairs, plan, vectors)
        grouped = {k: _differences([r for r in pairs.values() if r["case"] == k])
                   for k in (*WHOLE, "length-control", *SPLIT)}
        result = {"schema": "vocello.qc.japanese-timing/1", "neverGates": True,
                  "independentEvaluation": "NOT_ASSESSED", "probeSHA256": identity(probe),
                  "bridges": receipts, "reader": readings["reader"], "runtime": runtime.environment_identity(layout, "onnx"),
                  "asrWithReadings": len(requests), "asrPlanned": len(pairs) * 4, "cacheSHA256": identity(cache.digests),
                  "pairs": list(pairs.values()), "groups": grouped, "separateReadings": split}
        path = folder / "timing.json"
        check(not path.is_symlink())
        if record:
            check(not path.exists())
            store.write_json_atomic(path, {"commit": head, "report": result})
        check(identity(store.read_json(speech_trace._file(folder, path.name))["report"]) == identity(result))
        return {**{k: v for k, v in result.items() if k in ("neverGates", "independentEvaluation",
                 "asrWithReadings", "asrPlanned", "groups")}, "separateReadings": len(split), "digest": identity(result)}
