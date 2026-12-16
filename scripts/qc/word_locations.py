"""Position-level agreement on the registered wording controls and primary voice panel.

Never attribute a particular word to one arbitrary optimal alignment. Findings are reasons
to inspect the audio. Even unanimous transcription errors are possible on unchanged speech.
"""
from __future__ import annotations

from collections import Counter

from qc import calibrate, detectors, features, multimodal, store, text_coverage as tc, voice_matrix
from qc import wording_controls as wc
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.word-locations/1"
DIAGONAL = tc.MATCH | tc.SUBSTITUTE
KINDS = ("mismatch", "sameEdit", "soundAlsoDiffers", "phrase")
EDITS = ("substitution", "omission", "extra", "middle", "ending")


def _single(path: tc.Alignment, heard: list[str], index: int) -> tuple | None:
    """Every minimum-edit path must use the same replacement, or every path must delete."""
    if path.options[index] == tc.DELETE:
        return ()
    if path.options[index] != tc.SUBSTITUTE:
        return None
    words = {heard[j - 1] for j in path.columns[index + 1]
             if path.edges[index + 1][j] & tc.SUBSTITUTE}
    return (words.pop(),) if len(words) == 1 else None


def _extra(path: tc.Alignment, heard: list[str], cut: int) -> tuple | None:
    """Only count insertions when the complete inserted interval is fixed on all paths."""
    starts = {0} if not cut else {j for j in path.columns[cut] if path.edges[cut][j] & (tc.DELETE | DIAGONAL)}
    if cut == path.n:
        stops = {path.m}
    else:
        stops = set()
        for j in path.columns[cut + 1]:
            edge = path.edges[cut + 1][j]
            if edge & tc.DELETE:
                stops.add(j)
            if edge & DIAGONAL:
                stops.add(j - 1)
    if len(starts) == len(stops) == 1:
        lo, hi = starts.pop(), stops.pop()
        if hi > lo:
            return tuple(heard[lo:hi])
    return None


def _locations(target: list[str], heard: list[list[str]], sound: float | None) -> dict | None:
    if len(heard) != 2:
        return None
    try:
        a, b = [tc.Alignment(target, items) for items in heard]
    except ValueError:
        return None
    matched, missing, replaced = [], [], []
    extras: dict[str, int] = {}
    for i, (x, y) in enumerate(zip(a.options, b.options, strict=True)):
        if (x | y) & tc.MATCH:
            continue
        matched.append(i)
        edit = _single(a, heard[0], i)
        if edit is not None and edit == _single(b, heard[1], i):
            (replaced if edit else missing).append(i)
    for i in range(len(target) + 1):
        words = _extra(a, heard[0], i)
        if words and words == _extra(b, heard[1], i):
            extras[str(i)] = len(words)
    common = set(missing + replaced)
    adjacent = sorted(i for i in common if i - 1 in common or i + 1 in common)
    return {"units": len(target), "unmatched": matched, "missing": missing, "replaced": replaced,
            "adjacent": adjacent, "extras": extras, "exact": a.distance == b.distance == 0,
            "differentSound": None if sound is None else sound > 0}


def _hit(loc: dict, kind: str, span: tuple[int, int] | None = None) -> bool | None:
    if kind == "soundAlsoDiffers" and loc["differentSound"] is None:
        return None
    if kind == "soundAlsoDiffers" and not loc["differentSound"]:
        return False
    if span is None or span[1]:
        positions = (loc["unmatched"] if kind == "mismatch" else loc["adjacent"] if kind == "phrase"
                     else loc["missing"] + loc["replaced"])
        if span is not None:
            return any(span[0] <= i < span[0] + span[1] for i in positions)
        if positions:
            return True
    # The mismatch view uses every certain unmatched target, plus the same fixed extra as the other views.
    required = 2 if kind == "phrase" else 1
    if span is None:
        return any(v >= required for v in loc["extras"].values())
    return loc["extras"].get(str(span[0]), 0) >= required


def _original(rows: list[dict | None]) -> dict:
    valid = [v for v in rows if v is not None]
    counts = {}
    for kind in KINDS:
        flags = [_hit(v, kind) for v in valid]
        counts[kind] = {"supported": len(flags) - flags.count(None), "flagged": flags.count(True)}
    return {"attempts": len(rows), "aligned": len(valid), "exact": sum(r["exact"] for r in valid),
            "units": sum(v["units"] for v in valid),
            "events": {k: sum(len(v[k]) for v in valid) for k in ("unmatched", "missing", "replaced", "extras")},
            "views": counts}


def _challenged(rows: list[dict], label: str) -> dict:
    pairs = [(r["tests"]["original"], r["tests"][label], r["spans"][label])
             for r in rows if r["tests"].get("original") is not None and r["tests"].get(label) is not None]
    views = {}
    for kind in KINDS:
        valid = [(base, changed, span) for base, changed, span in pairs
                 if _hit(base, kind) is not None and _hit(changed, kind) is not None]
        quiet = [(changed, span) for base, changed, span in valid if not _hit(base, kind)]
        exact = [(changed, span) for base, changed, span in valid if base["exact"]]
        views[kind] = {"supported": len(valid), "cleanPairs": len(quiet),
                       "newFlags": sum(_hit(changed, kind) is True for changed, _ in quiet),
                       "located": sum(_hit(changed, kind, span) is True for changed, span in quiet),
                       "exact": len(exact),
                       "locatedWhenExact": sum(_hit(changed, kind, span) is True for changed, span in exact)}
    return {"planned": len(rows), "aligned": len(pairs), "views": views}


def _same_cases(rows: list[dict], label: str) -> dict:
    """Compare methods on exactly the same inputs, including controls with recognition errors.

    Do not require an initially quiet control or assume that the corpus transcription was spoken.
    The whole-file method has no position estimate. Score both off-target and local changes.
    """
    common = []
    for row in rows:
        before, after = row["tests"].get("original"), row["tests"].get(label)
        if before is None or after is None:
            continue
        if any(t["whole"] == "unavailable" or t["differentSound"] is None for t in (before, after)):
            continue
        check(all(t["whole"] in ("quiet", "alarm") for t in (before, after)))
        common.append((before, after, row["spans"][label]))

    def group(eligible: list) -> dict:
        views = {}
        for kind in ("whole", *KINDS):
            def flagged(t: dict) -> bool:
                return t["whole"] == "alarm" if kind == "whole" else _hit(t, kind) is True

            matrix = Counter((flagged(base), flagged(modified)) for base, modified, _ in eligible)
            located = None if kind == "whole" else sum(_hit(modified, kind, span) is True
                                                        for _, modified, span in eligible)
            views[kind] = {"quietBoth": matrix[False, False], "both": matrix[True, True],
                           "appeared": matrix[False, True], "disappeared": matrix[True, False],
                           "located": located}
        return {"n": len(eligible), "views": views}

    return {"planned": len(rows), "all": group(common), "inexact": group([t for t in common if not t[0]["exact"]]),
            "exact": group([t for t in common if t[0]["exact"]])}


def _summary(rows: list[dict]) -> dict:
    return {"original": _original([r["tests"]["original"] for r in rows]),
            "matched": {key: _same_cases(rows, key) for key in EDITS},
            "edits": {key: _challenged(rows, key) for key in EDITS}}


def _heard(asrs: dict, lang: str) -> list[list[str]]:
    return [features.normalize_text(asrs[k].get("text") or "", lang) for k in wc.ROLES if k in asrs]


def _controls(layout: store.Layout, cache: Cache, signals: str, wording: str, config: dict,
              proposals: list | None = None) -> tuple[list, dict]:
    study = multimodal.session_dir(layout, signals) / "study.json"
    recorded = multimodal.session_dir(layout, wording) / "wording.json"
    check(all(x.absolute() == x.resolve() for x in (recorded, study)))
    expected = store.read_json(recorded)["analysis"]
    alarm = next(r for r in config["detectors"] if r["id"] == wc.ALARM)
    cases, tables, _, pins = wc._source(layout, study, cache, config)
    check(expected["schema"] == wc.SCHEMA and expected["source"] == pins)
    original = []
    rows = []
    for row, tests, observed in cases:
        samples, rate = features.read_wav(row["audio"])
        asrs = cache.read(row, len(samples) / rate)
        lang = row["language"]
        scores = {k: wc._score(layout, lang, v, asrs, config["models"], alarm, tables[lang]) for k, v in tests.items()}
        check(all(calibrate._value(observed, field) == scores["original"]["values"][field] for field in wc.FIELDS))
        original.append({"item": identity(row["token"]), "language": lang, "variants": identity(tests), "tests": scores})
        heard = _heard(asrs, lang)
        locations, spans = {}, {}
        for key in ("original", *EDITS):
            if key not in tests:
                continue
            edit = tests[key]
            target = features.normalize_text(edit["text"], lang)
            if key != "original":
                # 'extra' deletes the middle target, leaving the corresponding insertion boundary.
                spans[key] = [len(features.normalize_text(row["text"], lang)) // 2, 0] if key == "extra" else [
                    edit["start"], edit["size"]]
                lo, width = spans[key]
                check(0 <= lo <= lo + width <= len(target))
            value = scores[key]["values"]["asr.phonetic_error_min"]
            loc = _locations(target, heard, value)
            joint = scores[key]["joint"]
            check((loc is None) == (joint is None))
            if loc is not None:
                loc["whole"] = scores[key]["result"]
                check(joint["unmatched"] == len(loc["unmatched"]) and joint["identical"] == loc["exact"])
            locations[key] = loc
        rows.append({"item": identity(row["token"]), "language": lang, "tests": locations, "spans": spans})
        if proposals is not None:
            proposals.append((row, heard, tests, locations))
    check(identity(original) == expected["observations"] and identity(cache.digests) == expected["recordings"]
          and wc._count(original) == expected["summary"]["totals"])
    return rows, {"source": pins, "wording": store.sha256_file(recorded)}


def _matrix(layout: store.Layout, cache: Cache, archive: dict, ids: dict,
            proposals: list | None = None) -> list[dict]:
    result = []
    for stage in archive.values():
        for draw in stage["draws"]:
            key, lang = draw["id"], draw["language"]
            item = {"id": key, "mode": draw["mode"], "language": lang, "outcome": stage["outcomes"][key]["outcome"]}
            result.append(item)
            if key not in stage["takes"]:
                check(item["outcome"] != "generated")
                continue
            take = stage["takes"][key]
            record = stage["record"]["measurements"][key]
            samples, rate = features.read_wav(take["audio"])
            seconds = len(samples) / rate
            check(take["language"] == lang and rate == 24000 and abs(seconds - record["seconds"]) < .001)
            asrs = cache.read(take, seconds)
            raw = {k: {"outputs": v} for k, v in asrs.items()}
            score = features.asr_phonetic_features(take, raw, layout, ids)
            value = calibrate._value(score, "asr.phonetic_error_min")
            heard = _heard(asrs, lang)
            item["evidence"] = _locations(features.normalize_text(take["text"], lang), heard, value)
            if proposals is not None:
                proposals.append((take, heard, {"original": take}, {"original": item["evidence"]}))
    return result


def analyze(layout: store.Layout, source: str, session: str, signals: str, wording: str, voices: str,
            *, create: bool, phone_session: str | None = None, fill: bool = False) -> dict:
    check((phone_session is None and not fill) or
          (bool(phone_session) and phone_session not in (session, signals, wording, voices) and not create))
    folder = multimodal.session_dir(layout, session)
    path = folder / "locations.json"
    check(path.absolute() == path.resolve() and (not create or not folder.exists()))
    with locked(layout, operation="wording-controls" if fill else "cache-only") as head:
        archive = {}
        panel = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, archive)
        cache = Cache(layout, wc.ROLES)
        config = detectors.load_config(layout)
        base, primary = [], []
        controls, pins = _controls(layout, cache, signals, wording, config, base if phone_session else None)
        study = _matrix(layout, cache, archive, config["models"], primary if phone_session else None)
        check(len(study) == 620 and len(controls) == 1141 and len({r["item"] for r in controls}) == len(controls))
        result = {"controls": _summary(controls),
                  "languages": {k: _summary([r for r in controls if r["language"] == k]) for k in store.LANGUAGES},
                  "voices": _original([r.get("evidence") for r in study]),
                  "outcomes": dict(Counter(r["outcome"] for r in study)),
                  "neverGates": True, "wordErrorTruth": "NOT_ASSESSED"}
        record = {"schema": SCHEMA, "inputs": pins, "panel": identity(panel), "controlRows": identity(controls),
                  "cache": identity(cache.digests), "matrix": study, "summary": result}
        if create:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(path, {"commit": head, "analysis": record})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(record))
        if phone_session is not None:
            from qc import word_evidence
            return word_evidence.analyze_locked(layout, base, primary, record, config, phone_session, head, fill=fill)
        return result
