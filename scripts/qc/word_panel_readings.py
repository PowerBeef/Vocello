"""Calibrate transcript agreement on the *same sentences* as the generated word test.

Only the local public evaluation recordings may enter the additional recognition
run. A repeated transcript or acoustic event is diagnostic. Never override the
original content result, reclassify a refusal or accept a pronunciation here.
"""
from __future__ import annotations

from collections import Counter

import numpy as np

from qc import detectors, extra_intervals, features, korean_content, models, multimodal
from qc import recurrence, repeated_reading as copies, store, text_coverage as tc, voice_measure
from qc import word_panel_plan as panel
from qc.speech_cache import Cache, check, identity, screen

SCHEMA = "vocello.qc.word-panel-readings/1"
ASR = voice_measure.ASR


def select(lines: list, files: list, tested: list) -> dict:
    """Refer to source rows by the verified language, sentence and context only."""
    available = {f["takeID"]: f for f in files}
    check(len(available) == len(files) == len(lines) == len({r["name"] for r in lines}))
    reads = {}
    for draw in tested:
        if draw["cell"] != "custom":
            continue
        chosen = [r for r in lines if r["language"] == draw["language"]
                  and r["text"] == draw["text"] and r["context"] == draw["context"]]
        check(len({r["speaker"] for r in chosen}) == len(chosen) == draw["observations"]
              and sum(r["label"] == draw["label"] for r in chosen) == draw["support"] >= 8)
        for row in chosen:
            key = row["name"]
            take = available[key]
            check(key not in reads and take["mode"] == "human" and take["control"] is True
                  and take["language"] == row["language"] and take["audioSHA256"] == row["audioSHA256"]
                  and not any(field in take for field in ("text", "reference", "referenceSHA256", "referenceText")))
            reads[key] = row, draw, take
    return reads


def level(samples: np.ndarray, rate: int, db: float) -> dict:
    """Complete 20 ms bins. Level and silence are not speech or phoneme labels."""
    check(rate in (16_000, 24_000) and samples.ndim == 1 and len(samples) >= rate//50 and bool(np.isfinite(samples).all()))
    width = rate // 50
    x = samples[:len(samples) // width * width].astype(np.float64).reshape(-1, width)
    mask = np.mean(x * x, axis=1) >= 10. ** (db/10.)
    on = np.flatnonzero(mask)
    edges = np.flatnonzero(np.diff(np.r_[0, (~mask).astype(int), 0]))
    spans = [(int(i), int(j)) for i, j in zip(edges[::2], edges[1::2], strict=True)]
    check(sum(j-i for i, j in spans) == len(mask)-len(on))
    start, end = max(spans, key=lambda t: t[1]-t[0], default=(0, 0))
    return {"active": len(on)/50, "quiet": (len(mask)-len(on))/50, "longest": (end-start)/50,
            "gap": [start/50, end/50], "first": int(on[0])/50 if len(on) else None,
            "last": (int(on[-1])+1)/50 if len(on) else None}


def _follow(cache: Cache, take: dict, raw: dict, samples: np.ndarray, rate: int, ids: dict) -> dict:
    target = copies._target(cache.layout, ids, take)
    interval = extra_intervals._measure(cache, take, target)
    tracks = korean_content.ROLES
    two = None
    if all(k in raw and not raw[k].get("truncated") for k in tracks):
        two = copies._pair(target, copies._listen(take, cache))
    return {"levels": {str(db): level(samples, rate, db) for db in (-60, -50, -40)},
            "interval": interval, "twoCopies": two,
            "repeat": recurrence.lexical(take, len(samples)/rate, raw)}


def _reading(cache: Cache, draw: dict, take: dict, ids: dict, control: dict | None = None,
             kana: dict | None = None) -> dict:
    check(take["control"] is True and take["language"] == draw["language"]
          and store.audio_sha256(take["audio"]) == take["audioSHA256"])
    samples, rate = features.read_wav(take["audio"])
    seconds = len(samples)/rate
    output = cache.read(take, seconds, roles=ASR if control is not None else None)
    language = draw["language"]
    coverage = tc.compare(draw["text"], language, seconds, output)
    target = screen.normalized_units(draw["text"], language)
    pair = [screen.normalized_units(output[k]["text"], language)
            for k in ASR if tc.usable(output.get(k), seconds)]
    valid = len(pair) == 2 and all(pair)
    content = voice_measure._content(coverage)
    body = {"language": language, "label": draw["label"], "pair": draw["pair"],
            "content": content, "signature": identity(pair) if valid else None,
            "units": len(target), "recognized": [len(s) for s in pair] if valid else None,
            "edits": [screen.edit_distance(target, s) for s in pair] if valid else None}
    if kana is not None and language == "japanese":
        from qc import word_panel_kana
        key = (control if control is not None else draw)["name"]
        check(key not in kana)
        kana[key] = draw["text"], word_panel_kana.transcripts(output, body)
    if control is not None:
        return {**body, "cell": "natural", "speaker": control["speaker"],
                "recordedLabel": control["label"]}
    check(take["text"] == draw["text"] and take["mode"] == draw["mode"])
    return {**body, "cell": draw["cell"], "duration": _follow(cache, take, output, samples, rate, ids)}


def support(probe: dict, bank: list[dict]) -> str:
    """Do both recognizers repeat their own outputs on two distinct speakers?

    Compare the ordered pair of transcripts on one recording. Never
    assemble the two matching halves from different recordings.
    """
    if not probe["signature"]:
        return "unavailable"
    others = [t for t in bank if t["pair"] == probe["pair"] and t["language"] == probe["language"]
              and t["speaker"] != probe.get("speaker") and t["signature"] == probe["signature"]]
    target, rival = [{r["speaker"] for r in others if (r["label"] == probe["label"]) == same}
                     for same in (True, False)]
    if len(target) >= 2:
        return "both" if len(rival) >= 2 else "targetOnly"
    return "rivalOnly" if len(rival) >= 2 else "neither"


def _summary(rows: list, attempted: int) -> dict:
    counts = Counter(row["content"] for row in rows)
    check(0 <= len(rows) <= attempted)
    return {"attempts": attempted, "audio": len(rows), "content": dict(counts),
            "support": dict(Counter(t["support"] for t in rows)),
            "nonExact": dict(Counter(t["support"] for t in rows if t["content"] != "dualExact")),
            "severe": dict(Counter(t["support"] for t in rows if t["content"] == "dualSevere"))}


def summarize(natural: dict, generated: dict, tested: list) -> dict:
    bank = list(natural.values())
    for sample in [*bank, *generated.values()]:
        sample["support"] = support(sample, bank)
    languages = {}
    for language in panel.BUILTIN:
        controls = [r for r in bank if r["language"] == language]
        produced = [r for r in generated.values() if r["language"] == language]
        requests = [r for r in tested if r["language"] == language]
        eligible = [r for r in controls if r["label"] == r["recordedLabel"]]
        cells = {k: _summary([t for t in produced if t["cell"] == k],
                             sum(r["cell"] == k for r in requests)) for k in panel.ROUTES}
        languages[language] = {"natural": _summary(controls, len(controls)),
                               "asMarked": _summary(eligible, len(eligible)),
                               "generated": _summary(produced, len(requests)), "paths": cells}
    return {"natural": len(natural), "attempts": len(tested), "delivered": len(generated), "languages": languages,
            "neverGates": True, "pronunciation": "NOT_ASSESSED"}


def analyze_locked(layout: store.Layout, session: str, head: str, previous: dict, lines: list, files: list,
                   tested: list, takes: dict, *, measure: bool, kana_controls: dict | None = None) -> dict:
    check(not measure or kana_controls is None)
    dest = multimodal.session_dir(layout, session)
    path = dest / "readings.json"
    check(path.absolute() == path.resolve() and (not dest.exists() if measure else path.is_file()))
    selected = select(lines, files, tested)
    cache = Cache(layout, (*ASR, *korean_content.ROLES))
    control_takes = [t for _, _, t in selected.values()]
    check(len(tested) == 128 and 256 <= len(selected) <= 320 and
          len({t["audioSHA256"] for t in control_takes}) == len(selected))
    check(all(not store.model_uses_variant(cache.evaluators[k]) for k in ASR))
    if measure:
        models_ok = models.verify_models(layout, [cache.evaluators[k] for k in ASR])
        check({v["model"] for v in models_ok} == {cache.evaluators[k]["id"] for k in ASR}
              and all(v["status"] == "ok" for v in models_ok))
        dest.mkdir(mode=0o700, parents=True, exist_ok=False)
        work = korean_content._evaluate(layout, cache, ASR, control_takes)
    else:
        work = {}
    ids = detectors.load_config(layout)["models"]
    kana: dict | None = {} if kana_controls is not None else None
    natural = {k: _reading(cache, draw, t, ids, r, kana) for k, (r, draw, t) in selected.items()}
    generated = {d["name"]: _reading(cache, d, takes[d["name"]], ids, kana=kana)
                 for d in tested if d["name"] in takes}
    delivered = {r["name"]: r["content"] for r in previous["items"] if r["outcome"] == "generated"}
    check(delivered == {k: v["content"] for k, v in generated.items()})
    summary = summarize(natural, generated, tested)
    record = {"schema": SCHEMA, "results": identity(previous), "runners": cache.runners, "inputs": identity(cache.digests),
              "natural": natural, "generated": generated, "summary": summary}
    if measure:
        store.write_json_atomic(path, {"commit": head, "analysis": record, "work": work})
    else:
        check(identity(store.read_json(path)["analysis"]) == identity(record))
        if kana is not None and kana_controls is not None:
            from qc import word_panel_kana
            return word_panel_kana.compare(layout, record, kana, kana_controls, previous["evidence"]["scores"])
    return summary
