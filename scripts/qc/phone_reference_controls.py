"""Language-specific location controls. Use disjoint development scripts only.

Keep exits, production thresholds, gate logic and the fixed-cutoff check
unchanged. This estimates recognition difficulty, not pronunciation.
"""
from __future__ import annotations

from fractions import Fraction

import quality_screen as screen
from qc import detectors, features, korean_content as ko, models, multimodal, omission_controls as controls
from qc import passage_placement as placement, repeat_controls, runtime, store
from qc.speech_cache import Cache, check, identity

SCHEMA = "vocello.qc.passage-phone-reference/1"


def threshold(examples: list[tuple[Fraction, Fraction]]) -> dict:
    """Accept at or below the lowest cost ratio maximizing balanced accuracy."""
    check(len(examples) >= 2 and all(0 <= a <= 1 and 0 <= b <= 1 for a, b in examples))
    pool = sorted({a for a, _ in examples})
    scores = []
    for limit in pool:
        correct = sum(a <= limit for a, _ in examples)
        other = sum(b <= limit for _, b in examples)
        scores.append((correct-other, -other, -limit, correct))
    delta, wrong, relative, hits = max(scores)
    cut = -relative
    return {"count": len(examples), "positive": hits, "negative": -wrong,
            "fixedPositive": sum(2*a < 1 for a, _ in examples), "fixedNegative": sum(2*b < 1 for _, b in examples),
            "usable": delta > 0, "limit": [cut.numerator, cut.denominator]}


def fit(groups: list, role: str) -> dict:
    """Same length in passages. Swap out exactly the target for the fifth recording."""
    values = []
    for group in groups:
        check(len(group) == 5)
        scripts = [r["phones"] for r in group]
        intact = placement.locate(scripts[:4], controls._observed(group[:4], role))
        if not intact:
            continue
        for i, (cost, _, _) in enumerate(intact):
            if scripts[i] == scripts[4]:
                continue
            trial = group[:i] + [group[4]] + group[i+1:4]
            missing = placement.locate([scripts[i]], controls._observed(trial, role))
            if missing:
                values.append((Fraction(cost, len(scripts[i])), Fraction(missing[0][0], len(scripts[i]))))
    return {"attempted": 4*len(groups), **threshold(values)}


def learn(layout: store.Layout, study: str) -> dict:
    cache = Cache(layout, (*controls.ASR, *ko.ROLES))
    source = multimodal.session_dir(layout, study)/"study.json"
    groups, pins = repeat_controls.public_rows(layout, cache, source)
    ids = detectors.load_config(layout)["models"]
    model = models.find_model(models.load_registry(layout), ids["g2p"])
    versions = {**cache.runners, "g2p": {"id": model["id"], "runnerSHA256": runtime.runner_identity(layout, model)}}
    for run in pins["runs"]:
        saved = store.read_json(layout.runs/run/"flags.json")["modelIdentities"]
        check(all(saved[k]["available"] and all(saved[k][tag] == v for tag, v in pin.items())
                  for k, pin in versions.items()))
    report, digests = {}, {}
    for language in store.LANGUAGES:
        held = {tuple(screen.normalized_units(r["text"], language))
                for r in groups["held"] if r["language"] == language}
        records, overlap = [], 0
        for row in groups["development"]:
            if row["language"] != language:
                continue
            if tuple(screen.normalized_units(row["text"], language)) in held:
                overlap += 1
                continue
            samples, rate = features.read_wav(row["audio"])
            seconds = len(samples)/rate
            raw = cache.read(row, seconds, roles=ko.ROLES)
            script = features.g2p_cached(row["text"], language, layout, ids)
            records.append(controls.packet(row, script, raw, seconds))
        draws, excluded = controls.groups(records)
        report[language] = {"overlap": overlap, "exclusions": excluded, "groups": len(draws),
                            "roles": {k: fit(draws, k) for k in ko.ROLES}}
        digests[language] = identity(records)
    return {"schema": SCHEMA, "versions": versions, "records": identity(cache.digests),
            "sources": pins, "draws": digests, "languages": report}
