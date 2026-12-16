"""Ask whether the local edit agreed by both recognizers fits the audio better.

Only that edit may change. Re-phonemize both complete normalized texts in the same
language, keeping the surrounding context. Inputs are pinned public speech and verified
synthetic recordings. Make proposals from the recognizers, without the answer key.
"""
from __future__ import annotations

import numpy as np

import quality_screen as screen
from qc import features, models, multimodal, phones, regional_likelihood as ctc, review_reserve, sound_choices
from qc import store, text_coverage as tc, word_locations as loc, wording_controls as wc
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.word-evidence/2"
TESTS = ("original", "substitution", "omission", "extra")
VIEWS = ("sameEdit", "decoded", "posterior", "both")


def alternatives(target: list[str], heard: list[list[str]], positions: dict) -> list[tuple[int, int, list[str]]]:
    """One deterministic hypothesis per unambiguous position, never a combination of edits."""
    a, b = (tc.Alignment(target, h) for h in heard)
    proposals = []
    for i in positions["missing"] + positions["replaced"]:
        edit = loc._single(a, heard[0], i)
        check(edit is not None and edit == loc._single(b, heard[1], i))
        proposals.append((i, 1, [*target[:i], *(edit or ()), *target[i + 1:]]))
    for k in positions["extras"]:
        i = int(k)
        extra = loc._extra(a, heard[0], i)
        check(bool(extra) and extra == loc._extra(b, heard[1], i))
        proposals.append((i, 0, [*target[:i], *(extra or ()), *target[i:]]))
    return proposals


def _plan(entry: tuple, forbidden: set[str]) -> tuple[dict, dict]:
    row, heard, tests, positions = entry
    lang = row["language"]
    join = "" if lang in features.CJK_LANGUAGES else " "
    strings, planned = {}, {}

    def use(units: list[str]) -> str | None:
        text = join.join(units)
        if (not units or features.normalize_text(text, lang) != units
                or review_reserve._compact(text, lang) in forbidden):
            return None
        key = identity([lang, text])
        strings[key] = {"text": text}
        return key

    for kind in TESTS:
        value = positions.get(kind)
        if value is None:
            continue
        planned[kind] = []
        units = features.normalize_text(tests[kind]["text"], lang)
        middle = len(features.normalize_text(row["text"], lang)) // 2
        for i, width, other in alternatives(units, heard, value):
            at = kind == "original" or i == middle and width == int(kind != "extra")
            planned[kind].append((use(units), use(other), at))
        span = None if kind == "original" else (middle, int(kind != "extra"))
        check(any(p[2] for p in planned[kind]) == loc._hit(value, "sameEdit", span))
    return strings, planned


def _scores(expected: list[str], heard: list[str],
            array: tuple[np.ndarray, list[str], list[int]] | None,
            *, compact: bool = True) -> tuple[float | None, float | None]:
    """Costs in each view. A smaller cost favors that reading."""
    decoded, posterior = None, None
    if (expected and heard and max(len(expected), len(heard)) <= tc.MAX_UNITS
            and len(expected) * len(heard) <= tc.MAX_CELLS):
        decoded = float(screen.edit_distance(expected, heard))
    if expected and array is not None:
        mass, _ = ctc._mass(*array, "".join(expected), compact=compact)
        if mass is not None:
            posterior = -mass
    return decoded, posterior


def _compare(a: str | None, b: str | None, targets: dict, scores: dict) -> dict:
    result = {}
    for method, index in (("decoded", 0), ("posterior", 1)):
        decisions = []
        for k in sound_choices.ROLES:
            first, second = scores[k].get(a), scores[k].get(b)
            if first is not None and second is not None and targets[a] != targets[b]:
                x, y = first[index], second[index]
                if x is not None and y is not None:
                    decisions.append(y + 1e-7 < x)
        result[method] = all(decisions) if len(decisions) == 2 else None
    result["sameEdit"] = True
    result["both"] = None if None in result.values() else result["decoded"] and result["posterior"]
    return result


def _case(cache: Cache, ids: dict, row: dict, strings: dict, planned: dict, *, compact: bool) -> dict:
    audio, rate = features.read_wav(row["audio"])
    digest = row["audioSHA256"]
    lang = row["language"]
    check(store.audio_sha256(row["audio"]) == digest)
    outputs = cache.read(row, len(audio) / rate, roles=sound_choices.ROLES)
    scores, inputs, targets = {}, {}, {}
    for key, item in strings.items():
        script = features.g2p_cached(item["text"], lang, cache.layout, ids)
        targets[key] = phones.normalize((script or {}).get("phones", []), keep_rhotics=True, language=lang)
    for k in sound_choices.ROLES:
        packet = outputs.get(k, {})
        recognized = phones.recognized_phones(packet.get("phones") or [], keep_rhotics=True, language=lang)
        heard = [r["phone"] for r in recognized]
        post, inputs[k] = ctc.saved(cache, k, digest, packet, len(audio), rate)
        array = ctc.inputs(post) if post is not None else None
        costs = {}
        scores[k] = {}
        for key, sequence in targets.items():
            if tuple(sequence) not in costs:
                costs[tuple(sequence)] = _scores(sequence, heard, array, compact=compact)
            scores[k][key] = costs[tuple(sequence)]
    tests = {}
    for kind, pairs in planned.items():
        probes = [{**_compare(a, b, targets, scores), "position": at} for a, b, at in pairs]
        tests[kind] = probes
    return {"language": lang, "input": digest, "token": identity(row["token"]), "tests": tests,
            "bind": identity([inputs, targets, planned, scores])}


def _any(probes: list[dict], view: str) -> bool | None:
    votes = [item[view] for item in probes if item["position"]]
    return True if any(votes) else None if None in votes else False


def _counts(rows: list[dict], test: str) -> dict:
    values = [{v: _any(r["tests"][test], v) for v in VIEWS} for r in rows if test in r["tests"]]
    shared = [x for x in values if None not in x.values()]
    return {"planned": len(rows), "aligned": len(values), "shared": len(shared),
            "views": {v: {"signals": sum(x[v] is True for x in values), "missing": sum(x[v] is None for x in values),
                          "matched": sum(x[v] is True for x in shared)} for v in VIEWS}}


def analyze_locked(layout: store.Layout, cases: list, primary: list, record: dict, config: dict,
                   session: str, head: str, *, fill: bool) -> dict:
    directory = multimodal.session_dir(layout, session)
    target = directory / "phone-words.json"
    check(target.resolve() == target.absolute() and (not fill or not directory.exists()))
    schema, compact = ctc.revision(SCHEMA, target, create=fill)
    cache = Cache(layout, (*wc.ROLES, *sound_choices.ROLES))
    ids = config["models"]
    prior = record["summary"]
    check(len(cases) == 1141 and len(primary) == prior["outcomes"]["generated"])
    sources = record["inputs"]["source"]["inputs"]
    for run in sources:
        registered = store.read_json(layout.runs / run / "flags.json")["modelIdentities"]
        for role in sound_choices.ROLES:
            check(registered[role]["available"] and all(registered[role][k] == v for k, v in cache.runners[role].items()))
    reserve = review_reserve._frame(layout, review_reserve.contract(layout))[1]
    forbidden = {review_reserve._compact(r["text"], r["language"]) for r in reserve}
    prepared = [(item[0], *_plan(item, forbidden)) for item in cases + primary]
    work = 0
    if fill:
        model = next(v for v in models.load_registry(layout) if v["id"] == ids["g2p"])
        directory.mkdir(mode=0o700, parents=True, exist_ok=False)
        work = wc._fill(layout, prepared, model, ids)
    rows = [_case(cache, ids, *item, compact=compact) for item in prepared]
    controls, panel = rows[:len(cases)], rows[len(cases):]

    def counts(group):
        return {k: _counts(group, k) for k in TESTS}

    totals = counts(controls)
    voices = _counts(panel, "original")
    for summary, base in [(totals["original"], prior["controls"]["original"]), (voices, prior["voices"])]:
        check(summary["views"]["sameEdit"]["signals"] == base["views"]["sameEdit"]["flagged"])
    for k in TESTS[1:]:
        check(totals[k]["views"]["sameEdit"]["signals"] ==
              prior["controls"]["matched"][k]["all"]["views"]["sameEdit"]["located"])
    result = {"controls": totals, "languages": {k: counts([r for r in controls if r["language"] == k])
                                               for k in store.LANGUAGES},
              "panel": voices, "outcomes": prior["outcomes"], "binding": "observed-cache-bytes-not-runner-attested",
              "neverGates": True, "wordErrorTruth": "NOT_ASSESSED"}
    analysis = {"schema": schema, "parent": identity(record), "runners": cache.runners,
                "read": identity(cache.digests), "rows": identity(rows), "summary": result}
    if fill:
        store.write_json_atomic(target, {"commit": head, "analysis": analysis, "work": work})
    else:
        check(identity(store.read_json(target)["analysis"]) == identity(analysis))
    return result
