"""Challenge the existing ASR alarm on changed expectations for exactly the same public speech."""
from __future__ import annotations

from collections import Counter, defaultdict
from pathlib import Path

from qc import calibrate, detectors, features, fit, fleurs, hint_controls, lanes, models, multimodal
from qc import review_reserve, runtime, store, text_coverage
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.wording-controls/1"
ALARM = "content.asr"
ROLES = ("asrA", "asrB")
FIELDS = ("asr.edit_rate_min", "asr.phonetic_error_min")
CASES = ("original", "normalized", "different", "substitution", "extra", "omission", "middle", "ending")


def _pair(rows: list[dict]) -> dict[str, dict]:
    """Prefer distinct normalized scripts of the nearest length. Never use a recognizer response to choose."""
    texts = {r["token"]: features.normalize_text(r["text"], r["language"]) for r in rows}
    check(len(texts) == len(rows) and len({r["language"] for r in rows}) == 1)
    peers = {}
    for row in rows:
        key = row["token"]
        target = texts[key]
        if not 4 <= len(target) <= 200:
            continue
        need = frozenset(target)
        choices = [r for r in rows if 4 <= len(texts[r["token"]]) <= 200 and set(texts[r["token"]]) - need]
        if choices:
            peers[key] = min(choices, key=lambda r: (abs(len(texts[r["token"]]) - len(target)), r["token"]))
    return peers


def _variants(row: dict, peer: dict) -> dict[str, dict]:
    """Omission means the script expects additional words. Extra means the recording includes more."""
    language = row["language"]
    body, other = (features.normalize_text(r["text"], language) for r in (row, peer))
    check(language == peer["language"] and row["token"] != peer["token"] and min(len(body), len(other)) >= 4)
    middle = len(body) // 2
    novel = next((x for x in other if x not in body), None)
    check(novel is not None)
    chunk = other[:max(2, len(body) // 4)]
    start, rest = body[:middle], body[middle:]
    spec = {
        "normalized": (body, None, 0),
        "substitution": (start + [novel] + rest[1:], middle, 1),
        "extra": (start + rest[1:], None, 0),
        "omission": (start + [novel] + rest, middle, 1),
        "middle": (start + chunk + rest, middle, len(chunk)),
        "ending": (body + chunk, len(body), len(chunk)),
    }
    data = {"original": {"text": row["text"]}, "different": {"text": peer["text"]}}
    for label, (units, offset, size) in spec.items():
        rendered = ("" if language in features.CJK_LANGUAGES else " ").join(units)
        if features.normalize_text(rendered, language) == units:
            data[label] = {"text": rendered, "start": offset, "size": size}
    return data


def _joint(target: list[str], transcriptions: list[list[str]], edit: dict) -> dict | None:
    """Retain all tied alignments, including in Korean where this alarm uses words."""
    if len(transcriptions) != 2 or not all(transcriptions):
        return None
    try:
        a, b = [text_coverage.Alignment(target, words) for words in transcriptions]
    except ValueError:
        return None
    unmatched = [not (x | y) & text_coverage.MATCH for x, y in zip(a.options, b.options, strict=True)]
    start, width = edit.get("start"), edit.get("size")
    return {"units": len(target), "unmatched": sum(unmatched), "identical": a.distance == b.distance == 0,
            "atEdit": sum(unmatched[start:start + width]) if start is not None else None,
            "width": width if start is not None else None}


def _score(layout: store.Layout, language: str, edit: dict, asrs: dict, ids: dict, alarm: dict, table: dict) -> dict:
    take = {"language": language, "text": edit["text"]}
    results = {k: {"outputs": v} for k, v in asrs.items()}
    pairs = features.asr_features(take, results) | features.asr_phonetic_features(take, results, layout, ids)
    values = {key: calibrate._value(pairs, key) for key in FIELDS}
    complete = all(value is not None and key in table["features"] for key, value in values.items())
    best = detectors.human_reference_best(alarm, pairs, table)
    status = "unavailable" if not complete or best is None else "alarm" if best[0] >= table["cut"] else "quiet"
    target = features.normalize_text(take["text"], language)
    heard = [features.normalize_text(asrs[k].get("text") or "", language) for k in ROLES if k in asrs]
    return {"values": values, "result": status, "joint": _joint(target, heard, edit)}


def _source(layout: store.Layout, study: Path, cache: Cache, detector: dict) -> tuple[list, dict, dict, dict]:
    threshold = fit.latest_thresholds(layout)
    if threshold is None:
        raise ValueError("missing thresholds")
    saved = store.read_json(study)["analysis"]
    sources, tables = hint_controls._holdout(layout, threshold, saved, key=ALARM)
    model = next(m for m in models.load_registry(layout) if m["id"] == detector["models"]["g2p"])
    runner = runtime.runner_identity(layout, model)
    pins = {"thresholds": store.sha256_file(threshold), "study": store.sha256_file(study),
            "inputs": {}, "asr": cache.runners, "g2p": runner, "tables": identity(tables)}
    cases = []
    reserved = review_reserve._frame(layout, review_reserve.contract(layout))[1]
    forbidden = {review_reserve._compact(t["text"], t["language"]) for t in reserved}
    for run, selected in sources.items():
        folder = layout.runs / run
        flags, _, measured, current, _ = lanes._load_run(layout, run)
        ids = flags["modelIdentities"]
        check(current and all(ids[k]["runnerSHA256"] == cache.runners[k]["runnerSHA256"] for k in ROLES)
              and ids["g2p"]["runnerSHA256"] == runner)
        pins["inputs"][run] = {k: store.sha256_file(folder / k) for k in ("flags.json", "features.json", "takes.json")}
        corpus = study.parent if run.startswith(fleurs.LANE + "-") else layout.root / "build/cache/audio-qc-corpora"
        by_language = defaultdict(list)
        for row in store.load_takes(folder / "takes.json")["takes"]:
            if row["token"] not in selected:
                continue
            wav = Path(row["audio"])
            check(row["control"] is True and row["mode"] == "human" and wav.suffix == ".wav"
                  and wav.absolute() == wav.resolve() and wav.resolve().is_relative_to(corpus)
                  and store.audio_sha256(wav) == row["audioSHA256"])
            by_language[row["language"]].append(row)
        for lang, rows in by_language.items():
            peers = _pair(rows)
            for row in rows:
                key = row["token"]
                variants = _variants(row, peers[key]) if key in peers else {"original": {"text": row["text"]}}
                kept = {k: v for k, v in variants.items()
                        if review_reserve._compact(v["text"], lang) not in forbidden}
                check("original" in kept)
                cases.append((row, kept, measured[key]["features"]))
    check(bool(cases) and len({r["audioSHA256"] for r, _, _ in cases}) == len(cases) == sum(map(len, sources.values())))
    return cases, tables, model, pins


def _fill(layout: store.Layout, cases: list, model: dict, ids: dict) -> int:
    """The only possible new evaluator is local text to phones. Never rescore the recording."""
    verified = models.verify_models(layout, [model])
    check(bool(verified) and all(v["status"] == "ok" for v in verified))
    pending = {}
    for row, variants, _ in cases:
        language = row["language"]
        for label, variant in variants.items():
            if label in ("original", "different") or features.g2p_cached(variant["text"], language, layout, ids):
                continue
            digest = identity([SCHEMA, language, variant["text"]])
            pending[digest] = {"token": "w" + digest[:14], "audioSHA256": digest, "audio": row["audio"],
                               "text": variant["text"], "language": language, "reference": None, "referenceSHA256": None}
    if pending:
        run = runtime.run_runner(model, list(pending.values()), layout=layout, echo=lambda _: None)
        check(not run.failed and not run.skipped and not run.timed_out and run.exit_code in (0, None))
    return len(pending)


def _count(rows: list[dict]) -> dict:
    out = {}
    for label in CASES:
        pairs = [(r["tests"]["original"], r["tests"][label]) for r in rows if label in r["tests"]]
        clean = [(a, b) for a, b in pairs if a["result"] == "quiet" and b["result"] != "unavailable"]
        exact = [b for a, b in clean if (a["joint"] or {}).get("identical")]
        locations = [b["joint"] for b in exact if b["joint"] and b["joint"].get("width")]
        out[label] = {"possible": len(rows), "eligible": len(pairs), "excluded": len(rows) - len(pairs),
                      "alarms": dict(Counter(b["result"] for _, b in pairs)), "cleanPairs": len(clean),
                      "newAlarms": sum(b["result"] == "alarm" for _, b in clean),
                      "alsoExact": len(exact), "alarmsWhenExact": sum(b["result"] == "alarm" for b in exact),
                      "localizable": len(locations), "allMarked": sum(v["atEdit"] == v["width"] for v in locations),
                      "anyMarked": sum(v["atEdit"] > 0 for v in locations),
                      "anyJointMismatch": sum(bool(b["joint"] and b["joint"]["unmatched"]) for _, b in pairs),
                      "noAlignment": sum(not b["joint"] for _, b in pairs)}
    return out


def analyze(layout: store.Layout, signals: str, session: str, *, fill: bool) -> dict:
    study = multimodal.session_dir(layout, signals) / "study.json"
    dest = multimodal.session_dir(layout, session) / "wording.json"
    check(study.resolve() == study.absolute() and dest.resolve() == dest.absolute() and (not fill or not dest.parent.exists()))
    with locked(layout, operation="wording-controls" if fill else "cache-only") as head:
        config = detectors.load_config(layout)
        alarm = next(r for r in config["detectors"] if r["id"] == ALARM)
        check({r["name"] for r in alarm["features"]} == set(FIELDS))
        ids = config["models"]
        cache = Cache(layout, ROLES)
        cases, tables, model, pins = _source(layout, study, cache, config)
        pending = _fill(layout, cases, model, ids) if fill else 0
        rows = []
        for row, tests, observed in cases:
            samples, rate = features.read_wav(row["audio"])
            asrs = cache.read(row, len(samples) / rate)
            lang = row["language"]
            scores = {k: _score(layout, lang, v, asrs, ids, alarm, tables[lang]) for k, v in tests.items()}
            check(all(calibrate._value(observed, field) == scores["original"]["values"][field] for field in FIELDS))
            rows.append({"item": identity(row["token"]), "language": lang, "variants": identity(tests), "tests": scores})
        per_language = {k: _count([r for r in rows if r["language"] == k]) for k in tables}
        result = {"totals": _count(rows), "languages": per_language, "neverGates": True, "liveCalibration": False,
                  "perceivedPronunciation": "NOT_ASSESSED"}
        record = {"schema": SCHEMA, "source": pins, "observations": identity(rows),
                  "recordings": identity(cache.digests), "summary": result}
        if fill:
            dest.parent.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(dest, {"commit": head, "analysis": record, "newG2PRequests": pending})
        else:
            check(store.read_json(dest)["analysis"] == record)
    return result
