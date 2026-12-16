"""One-sound sensitivity on public held-out readings with two independent phone decoders.

The challenge is to distinguish two canonical sequences differing at exactly one position.
Either side may be linguistically acceptable. A preference is not a pronunciation label.
"""
from __future__ import annotations

from collections import Counter, defaultdict
from statistics import mean

import numpy as np

from qc import detectors, features, models, multimodal, phones, repeat_controls, runtime, store
from qc import text_coverage as tc
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.sound-choices/1"
ROLES = ("phones", "phonesB")
CONTRASTS = {
    "vowels": ("iu", "ia", "ae", "ao", "eɛ", "ou", "iy"),
    "voicing": ("pb", "td", "kg", "sz", "fv"),
    "place": ("mn", "nŋ", "tk", "pt", "sʃ", "sʂ"),
    "rhotics": ("ɾr", "ɹʁ", "ɾɹ"),
}
MIN_SIDE = 10


def _prefix(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    """Unit-cost distances for all prefix pairs. Close over horizontal steps with a cumulative minimum."""
    indices = np.arange(len(b) + 1, dtype=np.int32)
    matrix = np.empty((len(a) + 1, len(b) + 1), dtype=np.int32)
    matrix[0] = indices
    for i, unit in enumerate(a):
        row = matrix[i] + 1
        row[1:] = np.minimum(row[1:], matrix[i, :-1] + (unit != b))
        matrix[i + 1] = np.minimum.accumulate(row - indices) + indices
    return matrix


def _votes(expected: list[str], heard: list[str], probes: list[dict]) -> list[int] | None:
    """Positive prefers the original. Negative prefers the changed sound. A tie abstains.

    A path either deletes position i or crosses the diagonal into some observed sound.
    Reuse optimal prefix and suffix costs to allow every other position to realign.
    """
    if (not expected or not heard or max(len(expected), len(heard)) > tc.MAX_UNITS
            or len(expected) * len(heard) > tc.MAX_CELLS):
        return None
    symbols = sorted(set(expected + heard) | {sample["other"] for sample in probes})
    ids = {s: k for k, s in enumerate(symbols)}
    a, b = (np.asarray([ids[w] for w in words], dtype=np.int32) for words in (expected, heard))
    left = _prefix(a, b)
    right = _prefix(a[::-1], b[::-1])[::-1, ::-1]
    total = int(left[-1, -1])
    check(total == int(right[0, 0]))
    votes = []
    for p in probes:
        i = p["index"]
        check(0 <= i < len(expected) and expected[i] != p["other"])
        remove = int((left[i] + right[i + 1]).min()) + 1
        diagonal = left[i, :-1] + right[i + 1, 1:] + (b != ids[p["other"]])
        difference = min(remove, int(diagonal.min())) - total
        check(difference in (-1, 0, 1))
        votes.append(difference)
    return votes


def _select(expected: list[str], optional: list[bool], digest: str) -> list[dict]:
    """At most one position per direction, per item. Do not consult either recognition."""
    check(len(expected) == len(optional))
    result = []
    for group, pairs in CONTRASTS.items():
        for pair in pairs:
            for side in (0, 1):
                candidates = [i for i, item in enumerate(expected) if item == pair[side] and not optional[i]]
                if candidates:
                    rank = int(identity([SCHEMA, digest, pair, side])[:12], 16) % len(candidates)
                    result.append({"kind": group, "pair": pair, "side": side, "index": candidates[rank],
                                   "other": pair[1 - side]})
    return result


def _extended(take: dict, record: dict, out: dict) -> list[dict]:
    items = record["phones"]
    language = take["language"]
    expected, owner = phones.normalize_with_owners(items, keep_rhotics=True, language=language)
    flags = features.expected_optional(record.get("words") or [], len(items))
    optional = [bool(flags and flags[j]) for j in owner]
    probes = _select(expected, optional, take["audioSHA256"])
    for role in ROLES:
        recognized = phones.recognized_phones(out.get(role, {}).get("phones") or [], keep_rhotics=True, language=language)
        choices = _votes(expected, [r["phone"] for r in recognized], probes)
        for i, probe in enumerate(probes):
            probe[role] = choices[i] if choices is not None else None
    return probes


def _response(p: dict, role: str) -> str:
    choices = [p[r] for r in ROLES] if role == "joint" else [p[role]]
    if any(v is None for v in choices):
        return "missing"
    if len(set(choices)) > 1:
        return "mixed" if 0 in choices else "opposed"
    return {0: "tie", 1: "original", -1: "alternative"}[choices[0]]


def _summarize(rows: list[dict], role: str) -> dict:
    cells = defaultdict(lambda: (Counter(), Counter()))
    totals = Counter()
    for row in rows:
        for p in row["probes"]:
            response = _response(p, role)
            cells[(row["language"], p["pair"])][p["side"]][response] += 1
            totals[response] += 1
    base = []
    for sides in cells.values():
        if min(sum(a.values()) for a in sides) < MIN_SIDE:
            continue
        for a in sides:
            base.append([a["original"] / sum(a.values()), a["alternative"] / sum(a.values())])
    rates = [round(mean(p[i] for p in base), 7) if base else None for i in (0, 1)]
    return {"directions": sum(totals.values()), "outcomes": dict(totals), "cells": len(cells),
            "balancedCells": len(base) // 2, "originalShare": rates[0], "alternativeShare": rates[1]}


def _both(rows: list[dict]) -> dict:
    return {role: _summarize(rows, role) for role in (*ROLES, "joint")}


def _summary(rows: list[dict]) -> dict:
    by_language = {lang: _both([r for r in rows if r["language"] == lang]) for lang in store.LANGUAGES}
    groups = {group: _both([{"language": r["language"], "probes": [p for p in r["probes"] if p["kind"] == group]}
                            for r in rows]) for group in CONTRASTS}
    return {"count": len(rows), "withExpected": sum(v["expected"] for v in rows),
            "withProbes": sum(bool(r["probes"]) for r in rows), "minimumPerSide": MIN_SIDE,
            "all": _both(rows), "languages": by_language, "byGroup": groups,
            "neverGates": True, "heardPronunciation": "NOT_ASSESSED", "regionalAccent": "NOT_ASSESSED"}


def analyze(layout: store.Layout, session: str, signals: str, *, create: bool,
            posterior_session: str | None = None, omissions_session: str | None = None,
            placement_session: str | None = None, record_placement: bool = False,
            phone_reference: str | None = None) -> dict:
    from qc import omission_controls, sound_likelihood
    check(phone_reference is None or (phone_reference == signals and bool(placement_session)))
    check((placement_session is None and not record_placement) or
          (bool(placement_session) and not create and bool(omissions_session) and
           placement_session not in (session, signals, omissions_session)))
    check(omissions_session is None or (bool(omissions_session) and omissions_session not in (session, signals)
                                       and posterior_session is None))
    directory = multimodal.session_dir(layout, session)
    path = directory / "sounds.json"
    check(path.absolute() == path.resolve() and posterior_session not in (session, signals))
    output = (path if posterior_session is None else
              multimodal.session_dir(layout, posterior_session) / "likelihood.json")
    if omissions_session is not None:
        output = multimodal.session_dir(layout, omissions_session) / "omissions.json"
    check(output.absolute() == output.resolve() and (not create or not output.parent.exists()))
    with locked(layout) as head:
        comparison = sound_likelihood.Comparison(output, create=create) if posterior_session is not None else None
        readings = Cache(layout, repeat_controls.ASR) if omissions_session is not None else None
        packets = []
        cache = Cache(layout, (*repeat_controls.ASR, *ROLES))
        study = multimodal.session_dir(layout, signals) / "study.json"
        groups, pins = repeat_controls.public_rows(layout, cache, study)
        ids = detectors.load_config(layout)["models"]
        g2p = next(v for v in models.load_registry(layout) if v["id"] == ids["g2p"])
        versions = {**cache.runners, "g2p": {"id": g2p["id"], "runnerSHA256": runtime.runner_identity(layout, g2p)}}
        if readings is not None:
            check(all(versions[k] == v for k, v in readings.runners.items()))
        for run in pins["runs"]:
            recorded = store.read_json(layout.runs / run / "flags.json")["modelIdentities"]
            check(all(recorded[k]["available"] and all(recorded[k][name] == value for name, value in pin.items())
                      for k, pin in versions.items()))
        rows = []
        for take in groups["held"]:
            samples, rate = features.read_wav(take["audio"])
            results = cache.read(take, len(samples) / rate, roles=ROLES)
            record = features.g2p_cached(take["text"], take["language"], layout, ids)
            available = bool(record and record.get("phones"))
            rows.append({"input": take["audioSHA256"], "language": take["language"], "expected": available,
                         "script": identity(record), "probes": _extended(take, record, results)
                         if record and available else []})
            if comparison is not None:
                comparison.add(cache, rows[-1], record, results, len(samples), rate)
            if readings is not None:
                duration = len(samples) / rate
                raw = results | readings.read(take, duration)
                packets.append(omission_controls.packet(take, record, raw, duration))
        check(len(rows) == 1141 and set(r["language"] for r in rows) == set(store.LANGUAGES))
        result = _summary(rows)
        analysis = {"schema": SCHEMA, "inputs": pins, "evaluators": versions, "records": identity(cache.digests),
                    "probes": identity(rows), "scripts": identity([r["script"] for r in rows]), "inventory": CONTRASTS, "summary": result}
        if comparison is not None:
            check(identity(store.read_json(path)["analysis"]) == identity(analysis))
            analysis = comparison.finish(analysis, rows)
            result = analysis["summary"]
        if readings is not None:
            check(identity(store.read_json(path)["analysis"]) == identity(analysis))
            analysis = omission_controls.analyze(analysis, packets, readings.digests)
            result = analysis["summary"]
        if create:
            output.parent.mkdir(mode=0o700, parents=True, exist_ok=False)
            store.write_json_atomic(output, {"commit": head, "analysis": analysis})
        else:
            check(identity(store.read_json(output)["analysis"]) == identity(analysis))
            if placement_session is not None:
                from qc import passage_placement, phone_reference_controls
                reference = phone_reference_controls.learn(layout, signals) if phone_reference else None
                return passage_placement.public(layout, placement_session, head, analysis, packets,
                                                 record=record_placement, reference=reference)
    return result
