"""Compare local Japanese pitch falls with unambiguous word-internal dictionary positions.

No accent-phrase boundaries or human pronunciation labels are available. Keep this independent
of release scoring. No ASR boundaries, forced readings, new audio or external services.
"""
from __future__ import annotations

from collections import Counter, defaultdict
import json
from pathlib import Path
import subprocess

import numpy as np

from qc import delivery, detectors, features, fleurs, japanese_moras, multimodal, phones, runtime, store
from qc import text_coverage as tc, voice_matrix
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.japanese-nuclei/1"
PHONES = ("phones", "phonesB")
TRACKS = (*PHONES, "pitchA", "pitchB")
# Fixed coarse projection for this test alone. Length has no new independently timed nucleus.
BROAD = {c: k for k, letters in (("a", "aɐɑæ"), ("i", "iɪ"), ("u", "uɯʊɨ"), ("e", "eɛ"), ("o", "oɔ"))
         for c in letters}


def _dictionary(layout: store.Layout, rows: list[dict], ids: dict) -> tuple[dict, dict]:
    check(not runtime.verify_runtime(layout, "onnx"))
    script = Path(japanese_moras.__file__).resolve()
    texts = sorted({r["text"] for r in rows})
    command = [str(runtime.runtime_python(layout, "onnx")), "-I", "-B", str(script)]
    output = subprocess.run(command, input=json.dumps(texts).encode(), capture_output=True, timeout=120)
    check(output.returncode == 0)
    response = json.loads(output.stdout)
    parsed = {}
    for text, info in zip(texts, response["rows"], strict=True):
        cached = features.g2p_cached(text, "japanese", layout, ids)
        check(bool(cached) and cached["reader"] == response["reader"]
              and store.sha256_text(cached["reading"]) == info["readingHash"])
        parsed[text] = info
    return parsed, {"dictionary": response["reader"], "parser": store.sha256_file(script),
                    "environment": runtime.environment_identity(layout, "onnx"), "rows": identity(parsed)}


def _centers(sequence: list[str], observations: list[dict], seconds: float) -> dict[int, float]:
    """Keep a nucleus only when every optimal alignment points at one matching phone."""
    vowels, times = [], []
    for item in phones.recognized_phones(observations, language="japanese"):
        vowel = BROAD.get(item["phone"][:1])
        if vowel:
            a, b = item["start"], item["end"]
            if (not tc.valid_time(a) or not tc.valid_time(b) or not a < b <= seconds + .025
                    or times and a < times[-1]):
                return {}
            vowels.append(vowel)
            times.append((a + b) / 2)
    try:
        path = tc.Alignment(sequence, vowels)
    except ValueError:
        return {}
    out = {}
    for i, option in enumerate(path.options):
        if option != tc.MATCH:
            continue
        cols = [j - 1 for j in path.columns[i + 1] if path.edges[i + 1][j] & tc.MATCH]
        if len(cols) == 1:
            out[i] = times[cols[0]]
    return out


def _level(values: np.ndarray, center: float) -> float | None:
    """The center and two frames on each side. Require at least three supported samples."""
    i = round(center / delivery.STEP)
    if i < 2 or i + 2 >= len(values):
        return None
    part = values[i - 2:i + 3]
    usable = part[np.isfinite(part)]
    return float(np.median(usable)) if len(usable) >= 3 else None


def _measure(row: dict, x: dict, y: dict, values: np.ndarray) -> dict:
    i = row["index"]
    result = {**row, "delta": None, "early": None, "late": None}
    if any(k not in view for k in (i, i + 1) for view in (x, y)):
        return {**result, "status": "alignment"}
    if any(abs(x[k] - y[k]) > .0600001 for k in (i, i + 1)):
        return {**result, "status": "disagreement"}
    if any(not .06 - 1e-7 <= v[i + 1] - v[i] <= .35 + 1e-7 for v in (x, y)):
        return {**result, "status": "spacing"}
    a, b = ((x[k] + y[k]) / 2 for k in (i, i + 1))
    for key, shift in (("delta", 0.), ("early", -.12), ("late", .12)):
        first, second = _level(values, a + shift), _level(values, b + shift)
        if first is not None and second is not None:
            result[key] = round(first - second, 5)
    return {**result, "status": "observed" if result["delta"] is not None else "pitch"}


def _record(cache: Cache, row: dict, parsed: dict) -> dict:
    audio, rate = features.read_wav(row["audio"])
    check(store.audio_sha256(row["audio"]) == row["audioSHA256"])
    seconds = len(audio) / rate
    outputs = cache.read(row, seconds, roles=TRACKS)
    complete = set(outputs) == set(TRACKS) and all(not outputs[k].get("truncated") for k in TRACKS)
    x, y = [_centers(parsed["sequence"], outputs.get(k, {}).get("phones") or [], seconds) for k in PHONES]
    values = np.array([])
    if complete:
        pitch, _ = delivery.supported_pitch(audio, rate, outputs)
        values = pitch.semitones.copy()
        values[delivery.subharmonics(audio, rate, pitch)] = np.nan
    return {"token": identity(row["token"]), "complete": complete, "unread": parsed["unread"],
            "nouns": parsed["nouns"], "moras": parsed["moras"], "seconds": round(seconds, 6),
            "positions": [_measure(t, x, y, values) for t in parsed["positions"]]}


def _compare(positions: list[dict], field: str = "delta", *, matched: bool = False) -> dict:
    """Pooled concordance. Optionally compare only the same boundary number and vowel pair."""
    groups: dict[tuple, tuple[list, list]] = defaultdict(lambda: ([], []))
    for p in positions:
        if p[field] is not None:
            key = (p["nuclei"], p["boundary"]) if matched else ()
            groups[key][int(p["fall"])].append(p[field])
    positives, negatives, wins, count = [], [], 0, 0
    for no, yes in groups.values():
        if matched and not (no and yes):
            continue
        positives.extend(yes)
        negatives.extend(no)
        order = np.asarray(sorted(no))
        wins += int(np.sum(np.searchsorted(order, yes, side="left")) + np.sum(np.searchsorted(order, yes, side="right")))
        count += len(no) * len(yes)
    return {"fall": len(positives), "else": len(negatives), "falling": sum(v > 0 for v in positives),
            "otherFalling": sum(v > 0 for v in negatives), "pairs": count,
            "median": round(float(np.median(positives)), 4) if positives else None,
            "otherMedian": round(float(np.median(negatives)), 4) if negatives else None,
            "auc": round(.5 * wins / count, 6) if count else None}


def _summary(rows: list[dict], seen: set[str]) -> dict:
    positions = [p for r in rows for p in r["positions"]]
    nearby = [p for p in positions if all(p[k] is not None for k in ("delta", "early", "late"))]
    return {"clips": len(rows), "covered": sum(any(v["delta"] is not None for v in r["positions"]) for r in rows),
            "complete": sum(r["complete"] for r in rows), "nouns": sum(r["nouns"] for r in rows),
            "unknownWords": sum(r["unread"] for r in rows), "positions": len(positions),
            "available": dict(Counter(p["status"] for p in positions)), "all": _compare(positions),
            "matched": _compare(positions, matched=True),
            "unseen": _compare([p for p in positions if p["reading"] not in seen]),
            "fullyRead": _compare([p for r in rows if not r["unread"] for p in r["positions"]]),
            "shift": {k: _compare(nearby, k) for k in ("early", "delta", "late")}}


def analyze(layout: store.Layout, source: str, session: str, signals: str, voices: str, *, create: bool) -> dict:
    root = multimodal.session_dir(layout, signals)
    target = multimodal.session_dir(layout, session)
    path, study = target / "nuclei.json", root / "study.json"
    inputs = layout.private / multimodal.validate_session_name(source) / "fleurs" / "data"
    check(session not in (signals, voices) and path.resolve() == path.absolute() and
          (not target.exists() if create else path.is_file()) and study.absolute() == study.resolve()
          and inputs.resolve() == inputs.absolute() and not (root / "takes.json").is_symlink())
    with locked(layout) as head:
        public = fleurs._manifest(layout, inputs, root, create=False)
        check(store.load_takes(root / "takes.json") == public)
        saved = store.read_json(study)["analysis"]
        check(identity(fleurs._analyze(layout, public, saved["run"])) == identity(saved))
        archive = {}
        panel = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, archive)
        cache = Cache(layout, ("asrA", "asrB", *TRACKS))
        flags = store.read_json(layout.runs / saved["run"] / "flags.json")
        for k in TRACKS:
            state = flags["modelIdentities"][k]
            check(state["available"] and all(state[q] == v for q, v in cache.runners[k].items()))
        samples = {s: [r for r in public["takes"] if r["language"] == "japanese" and r["split"] == s]
                   for s in fleurs.SPLITS}
        check(all(len(v) == fleurs.PER_SPLIT for v in samples.values()))
        rendered = [(stage["outcomes"][key]["pcm"], t) for stage in archive.values()
                    for key, t in stage["takes"].items() if t["language"] == "japanese"]
        unique = {}
        for pcm, t in rendered:
            unique.setdefault((t["text"], pcm), t)
        samples["generated"] = list(unique.values())
        ids = detectors.load_config(layout)["models"]
        parsed, pins = _dictionary(layout, [t for v in samples.values() for t in v], ids)
        groups = {k: [_record(cache, r, parsed[r["text"]]) for r in items] for k, items in samples.items()}
        known = {p["reading"] for row in groups["train"] for p in row["positions"]}
        results = {k: _summary(v, known) for k, v in groups.items()}
        summary = {"groups": results, "generatedDeliveries": len(rendered), "neverGates": True,
                   "lexicalAccuracy": "NOT_ASSESSED", "label": "dictionary-only"}
        data = {"schema": SCHEMA, "inputs": [identity(saved), identity(panel), pins], "runners": cache.runners,
                "cache": identity(cache.digests), "groups": identity(groups), "summary": summary}
        if create:
            target.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": data})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(data))
    return summary
