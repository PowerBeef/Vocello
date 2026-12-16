"""Fresh Japanese passages using exactly the original dictionary and pitch check.

Do not inspect recordings to choose this cohort. Repeated speakers are unknown. The
resampling calculation describes sensitivity to passages and cannot stand in for listeners.
"""
from __future__ import annotations

import numpy as np

from qc import detectors, fleurs, japanese_nuclei as jp, models, multimodal, review_reserve, runtime, store
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.japanese-check/1"
RESAMPLES = 2000


def _separate(previous: list[dict], extra: list[dict]) -> None:
    """Within a language, neither a source sentence nor a file can supply two different observations."""
    rows = [r for r in previous if r["language"] == "japanese"] + extra
    check(all(r["control"] is True and r["language"] == "japanese" for r in rows)
          and len({review_reserve._compact(r["text"], "japanese") for r in rows}) == len(rows))
    for key in ("audioSHA256", "token"):
        check(len({r[key] for r in rows}) == len(rows))


def _resample(records: list[dict]) -> dict:
    """Resample passages, not individual boundaries. Omit replicas with only one class."""
    random = np.random.default_rng(19031)
    rows = [[p for p in r["positions"] if p["delta"] is not None] for r in records]
    rows = [r for r in rows if r]
    scores = []
    if rows:
        for sample in random.integers(len(rows), size=(RESAMPLES, len(rows))):
            value = jp._compare([p for i in sample for p in rows[i]])["auc"]
            if value is not None:
                scores.append(value)
    return {"passages": len(rows), "containingFall": sum(any(p["fall"] for p in r) for r in rows),
            "attempts": RESAMPLES if rows else 0, "valid": len(scores),
            "range": [round(float(q), 6) for q in np.percentile(scores, (2.5, 97.5))] if scores else None}


def _measure(layout: store.Layout, rows: list[dict], ids: dict, *, fill: bool) -> dict:
    cache = Cache(layout, ("asrA", "asrB", *jp.TRACKS))
    g2p = next(m for m in models.load_registry(layout) if m["id"] == ids["g2p"])
    selected = [g2p, *(cache.evaluators[k] for k in jp.TRACKS)]
    runners = {m["id"]: runtime.runner_identity(layout, m) for m in selected}
    if fill:
        verified = models.verify_models(layout, selected)
        check({v["model"] for v in verified} == set(runners) and all(v["status"] == "ok" for v in verified))
        for model in selected:
            job = runtime.run_runner(model, rows, layout=layout, echo=lambda _: None)
            check(not job.failed and not job.skipped and not job.timed_out and job.exit_code in (None, 0)
                  and job.runner_sha == runners[model["id"]])
    parsed, pins = jp._dictionary(layout, rows, ids)
    groups = {s: [jp._record(cache, r, parsed[r["text"]]) for r in rows if r["split"] == s] for s in fleurs.SPLITS}
    check({s: len(group) for s, group in groups.items()} == fleurs.ADDITIONAL_JA)
    known = {p["reading"] for row in groups["train"] for p in row["positions"]}
    reports = {s: {**jp._summary(group, known), "resampling": _resample(group)} for s, group in groups.items()}
    return {"runners": runners, "dictionary": pins, "data": identity(groups), "cache": identity(cache.digests),
            "summary": {"groups": reports, "neverGates": True, "lexicalAccuracy": "NOT_ASSESSED"}}


def analyze(layout: store.Layout, source: str, session: str, signals: str, *, fill: bool) -> dict:
    inputs = layout.private / multimodal.validate_session_name(source) / "fleurs" / "data"
    parent = multimodal.session_dir(layout, signals)
    folder = multimodal.session_dir(layout, session)
    path, manifest = folder / "additional.json", folder / "takes.json"
    check(session != signals and (not folder.exists() if fill else path.is_file())
          and all(p.absolute() == p.resolve() for p in (inputs, parent / "takes.json", path, manifest)))
    with locked(layout, operation="fleurs" if fill else "cache-only") as head:
        original = fleurs._manifest(layout, inputs, parent, create=False)
        check(original == store.load_takes(parent / "takes.json"))
        if fill:
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        following = fleurs._manifest(layout, inputs, folder, create=fill, extra_japanese=True)
        _separate(original["takes"], following["takes"])
        if fill:
            store.write_json_atomic(manifest, following)
        check(following == store.load_takes(manifest))
        analysis = _measure(layout, following["takes"], detectors.load_config(layout)["models"], fill=fill)
        record = {"schema": SCHEMA, "source": identity(original), "manifest": identity(following), **analysis}
        if fill:
            store.write_json_atomic(path, {"commit": head, "analysis": record})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(record))
        return record["summary"]
