"""One-time offline repeat controls. Never use a spectral match alone as a defect label."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path

import numpy as np

from qc import features, fit, fleurs, hint_controls, korean_content, lanes, models, multimodal
from qc import recurrence, speech_controls, store, voice_matrix, voice_plan
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.loops/1"
RATE = speech_controls.RATE
ASR = ("asrA", "asrB")


def _one(samples: np.ndarray, rate: int, row: dict, cache: Cache, *, cut: float | None = None) -> dict:
    seconds = len(samples) / rate
    voice = cache.read(row, seconds)
    evidence = recurrence.lexical(row, seconds, voice)
    match = recurrence.acoustic(samples, rate, cut=cut)
    result = {"audio": row["audioSHA256"], "language": row["language"], "acoustic": match, "lexical": evidence}
    if cut is not None:
        expected = dict(row, text=row["both"])
        result["intentional"] = recurrence.lexical(expected, seconds, voice)
    return result


def _cut(records: list[dict]) -> float | None:
    observed = sorted([r["acoustic"]["score"] for r in records if r.get("acoustic") is not None], reverse=True)
    return observed[len(observed) // 100] if len(observed) >= 100 else None


def _counts(rows: list[dict], cut: float | None) -> dict:
    def classify(row: dict) -> str:
        if not row.get("acoustic") or cut is None:
            return "unavailable"
        return "above" if row["acoustic"]["score"] > cut else "belowOrEqual"

    def words(row: dict, name: str = "lexical") -> str:
        if not row.get(name):
            return "unavailable"
        return "repeated" if row[name]["extra"] else "quiet"

    return {"attempts": len(rows), "acoustic": dict(Counter(map(classify, rows))),
            "lexical": dict(Counter(map(words, rows))),
            "fullTarget": dict(Counter(words(row, "intentional") for row in rows if "intentional" in row)),
            "both": sum(classify(r) == "above" and words(r) == "repeated" for r in rows),
            "omitted": dict(Counter(r["excluded"] for r in rows if "excluded" in r))}


def public_rows(layout: store.Layout, cache: Cache, study: Path) -> tuple[dict, dict]:
    """Bind the same approved public recordings and splits for all waveform tests."""
    baseline = fit.latest_thresholds(layout)
    if baseline is None:
        raise ValueError("missing thresholds")
    check(study.absolute() == study.resolve())
    groups, _ = hint_controls._holdout(layout, baseline, store.read_json(study)["analysis"])
    controls = {"development": [], "held": []}
    pins = {"thresholds": store.sha256_file(baseline), "study": store.sha256_file(study), "runs": {}}
    for run, selected in groups.items():
        root = layout.runs / run
        flags, _, _, current, _ = lanes._load_run(layout, run)
        check(current and all(flags["modelIdentities"][r]["runnerSHA256"] == cache.runners[r]["runnerSHA256"] for r in ASR))
        pins["runs"][run] = {k: store.sha256_file(root / k) for k in ("takes.json", "flags.json", "features.json")}
        corpus = study.parent if run.startswith(fleurs.LANE + "-") else layout.root / "build/cache/audio-qc-corpora"
        for row in store.load_takes(root / "takes.json")["takes"]:
            path = Path(row["audio"])
            check(row["control"] is True and row["mode"] == "human" and path.suffix == ".wav"
                  and path.resolve() == path.absolute() and path.resolve().is_relative_to(corpus)
                  and store.audio_sha256(path) == row["audioSHA256"])
            half = "held" if row["token"] in selected else "development"
            controls[half].append(row)
    check(len({t["audioSHA256"] for values in controls.values() for t in values}) == sum(map(len, controls.values())))
    return controls, pins


def _controls(layout: store.Layout, cache: Cache, study: Path) -> tuple[dict, dict]:
    rows, pins = public_rows(layout, cache, study)
    controls = {half: [_one(*features.read_wav(take["audio"]), take, cache) for take in takes]
                for half, takes in rows.items()}
    return controls, pins


def _choose(draws: list[dict]) -> list[dict]:
    """Two fixed speaker pairs per language, before looking at delivery, words or identity."""
    groups = defaultdict(dict)
    for row in draws:
        if row["mode"] == "custom":
            groups[(row["language"], row["pair"])][row["cell"]] = row
    picks = []
    for lang in voice_plan.LANGUAGES:
        ordered = sorted((k for k in groups if k[0] == lang), key=lambda k: identity([SCHEMA, k]))
        check(len(ordered) == 9)
        for key in ordered[:2]:
            group = groups[key]
            check(group["neutral"]["text"] == group["instructed"]["text"] != group["second"]["text"])
            picks.append(group)
    return picks


def _stimuli(panel: dict, folder: Path, *, create: bool, selected: list[dict] | None = None) -> list[dict]:
    """Use a quiet offset between real, unedited synthetic passages. Do not reassign failed pairs."""
    rows = []
    trials = _choose(panel["draws"]) if selected is None else selected
    for n, cells in enumerate(trials):
        keys = [cells[tag]["id"] for tag in ("neutral", "instructed", "second")]
        for label, right in (("copy", 0), ("retake", 1), ("foil", 2)):
            first, other = keys[0], keys[right]
            entry = {"arm": label, "language": cells["neutral"]["language"], "group": n}
            rows.append(entry)
            if first not in panel["takes"] or other not in panel["takes"]:
                entry["excluded"] = "notDelivered"
                continue
            source, second = (panel["takes"][k] for k in (first, other))
            same = panel["outcomes"][first]["pcm"] == panel["outcomes"][other]["pcm"]
            if label != "copy" and same:
                entry["excluded"] = "samePCM"
                continue
            a, rate = features.read_wav(source["audio"])
            b, other_rate = features.read_wav(second["audio"])
            check(rate == other_rate == RATE)
            if len(a) + len(b) + RATE // 4 > recurrence.MAX_SECONDS * RATE:
                entry["excluded"] = "length"
                continue
            x = np.concatenate((a, np.zeros(round(.17 * RATE)), b * .63))
            item = speech_controls._variant(folder, f"{label}-{n:02d}", x, create=create)
            full = source["text"] + " " + second["text"]
            item.update(language=source["language"], text=full if label == "foil" else source["text"], both=full,
                        reference=None, referenceSHA256=None, control=True)
            entry.update(item=item, cut=(len(a) / RATE + .085))
    check(len(rows) == 60 and set(folder.glob("*.wav")) == {Path(r["item"]["audio"]) for r in rows if "item" in r})
    return rows


def _trial(layout: store.Layout, cache: Cache, panel: dict, folder: Path, *, fill: bool) -> tuple[list, dict]:
    items = _stimuli(panel, folder, create=fill)
    counts = {}
    if fill:
        verified = models.verify_models(layout, list(cache.evaluators.values()))
        check({v["model"] for v in verified} == {v["id"] for v in cache.evaluators.values()}
              and all(v["status"] == "ok" for v in verified))
        counts = korean_content._evaluate(layout, cache, ASR, [r["item"] for r in items if "item" in r])
    for entry in items:
        if "item" in entry:
            take = entry.pop("item")
            entry.update(_one(*features.read_wav(take["audio"]), take, cache, cut=entry["cut"]))
    return items, counts


def _matrix(archive: dict, cache: Cache) -> list[dict]:
    rows = []
    for data in archive.values():
        for request in data["draws"]:
            key = request["id"]
            row = {"id": key, "language": request["language"], "mode": request["mode"]}
            rows.append(row)
            if key not in data["takes"]:
                row["excluded"] = data["outcomes"][key]["outcome"]
                continue
            take = data["takes"][key]
            row.update(_one(*features.read_wav(take["audio"]), take, cache))
    return rows


def analyze(layout: store.Layout, source: str, session: str, signals: str, voices: str, *, fill: bool) -> dict:
    folder = multimodal.session_dir(layout, session)
    path = folder / "loops.json"
    check(path.absolute() == path.resolve() and (not fill or not folder.exists()))
    with locked(layout, operation="repeat-controls" if fill else "cache-only") as head:
        archive = {}
        panel = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, archive)
        cache = Cache(layout, ASR)
        study = multimodal.session_dir(layout, signals) / "study.json"
        controls, pins = _controls(layout, cache, study)
        cut = _cut(controls["development"])
        check(cut is not None)
        if fill:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        trials, counts = _trial(layout, cache, archive["voices"], folder, fill=fill)
        readings = _matrix(archive, cache)
        summary = {"cutExclusive": cut, "controls": {k: _counts(v, cut) for k, v in controls.items()},
                   "held": {lang: _counts([r for r in controls["held"] if r["language"] == lang], cut)
                            for lang in voice_plan.LANGUAGES},
                   "challenges": {k: _counts([r for r in trials if r["arm"] == k], cut)
                                  for k in ("copy", "retake", "foil")},
                   "matrix": _counts(readings, cut), "neverGates": True, "listening": "NOT_ASSESSED"}
        evidence = {"schema": SCHEMA, "source": pins, "controls": identity(controls), "panel": identity(panel),
                    "stages": {k: identity(v["record"]) for k, v in archive.items()}, "runs": panel["runs"],
                    "runners": cache.runners, "inputs": identity(cache.digests),
                    "pairs": trials, "matrix": readings, "summary": summary}
        if fill:
            store.write_json_atomic(path, {"analysis": evidence, "commit": head, "counts": counts})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(evidence))
    return summary
