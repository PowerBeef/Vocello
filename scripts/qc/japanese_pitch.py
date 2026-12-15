"""Recheck the Japanese acoustic time budget with two independent pitch tracks."""

from __future__ import annotations

import numpy as np

from qc import japanese_timing, multimodal, pitch, speech_support, speech_trace, store, text_influence
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

LANE = "japanese-pitch"
ROLES = ("pitchA", "pitchB")


def _manifest(pairs: list, clips: dict, plan: list) -> tuple[dict, list]:
    takes, inputs = [], []
    for row in pairs:
        i = row["index"]
        spec = plan[i]
        bound = clips.pop(spec["expectedPCM"])
        check(spec["cell"] == row["case"] and spec["language"] == "japanese")
        for arm in ("stable", "candidate"):
            take, evidence = bound[arm][:2]
            check(take["mode"] == "custom" and not take.get("reference")
                  and all(take[k] == spec[k] for k in ("language", "cell", "text", "seed")))
            tag = f"{arm}-{i}"
            takes.append(dict(take, token=store.take_token(LANE, tag), takeID=tag))
            inputs.append((row[arm], evidence, arm))
    check(not clips and len({t["token"] for t in takes}) == len(takes) == 36)
    return {"schema": store.TAKES_SCHEMA, "source": LANE, "takes": takes}, inputs


def _measure(db: np.ndarray, coverage: np.ndarray, tracks: dict) -> dict:
    samples = []
    for k in ROLES:
        item = tracks[k]
        parsed = pitch.as_track(item)
        check(item.get("truncated", False) is False and 0 < parsed.hop <= .05
              and all(v is None or type(v) in (float, int) and 0 <= v < float("inf") for v in item["f0Hz"])
              and abs(parsed.hop * parsed.f0.size - len(db) / 50) <= .12)
        # 10 ms, 30 ms, ... are the same bin centers as the phone accounting.
        samples.append(pitch.resample_track(parsed, .01, frames=2 * len(db))[1::2])
    agreement = pitch.agreeing_frames((.02, samples[0]), (.02, samples[1]), hop=.02)
    check(agreement.agree.shape == coverage.shape == db.shape)
    result = {}
    for floor in speech_support.FLOORS:
        unassigned = (db >= floor) & (coverage == 0)
        both = agreement.both_voiced
        either = np.isfinite(samples[0]) | np.isfinite(samples[1])
        counts = [int((unassigned & cond).sum()) for cond in (
            agreement.agree, both & ~agreement.agree, either & ~both, ~either)]
        check(sum(counts) == int(unassigned.sum()))
        result[str(floor)] = dict(zip(("agree", "different", "one", "neither"), [n / 50 for n in counts], strict=True))
    return result


def analyze(layout: store.Layout, session: str, run: str | None) -> dict:
    proof = japanese_timing.analyze(layout, session)
    with locked(layout) as head:
        root = multimodal.session_dir(layout, session)
        source, probe, _ = text_influence.replay(layout, root, "japanese")
        prior = store.read_json(speech_trace._file(root, "timing.json"))["report"]
        check(prior["probeSHA256"] == identity(probe) and identity(prior) == proof["digest"])
        trace, plan = speech_trace._load(layout, multimodal.session_dir(layout, source["trace"]))
        clips = {}
        for i, name in enumerate(("original", "followup")):
            group, proof = japanese_timing._bridge(layout, multimodal.session_dir(layout, trace[name]))
            check(prior["bridges"][i] == proof and not clips.keys() & group.keys())
            clips.update(group)
        japanese_timing._check_speaker(plan, set(clips))
        manifest, inputs = _manifest(prior["pairs"], clips, plan)
        path = root / "pitch-takes.json"
        check(not path.is_symlink())
        if run is None:
            check(not path.exists())
            store.write_json_atomic(path, manifest)
            return {"neverGates": True, "planned": len(inputs), "manifestSHA256": identity(manifest)}
        cache = Cache(layout, ("asrA", "asrB", *ROLES))
        receipt, takes = cache.retained(run, LANE)
        check(takes == manifest["takes"] and store.read_json(path) == manifest)
        rows = []
        for take, (item, evidence, arm) in zip(takes, inputs, strict=True):
            pcm, rate = read_wav_mono_float(take["audio"])
            check(rate == 24_000 and len(pcm) / rate == item["seconds"])
            db, covered = japanese_timing._partition(pcm, evidence)
            check(japanese_timing._budget(db, covered) == item["budget"])
            values = cache.read(take, item["seconds"], roles=ROLES)
            check(set(values) == set(ROLES))
            rows.append({"index": item["index"], "case": item["case"], "arm": arm,
                         "activeNeither": _measure(db, covered, values),
                         "pitch": pitch.summarize(values[ROLES[0]], values[ROLES[1]], pcm, rate)})
        report = {"schema": "vocello.qc.japanese-pitch/1", "timingSHA256": identity(prior),
                  "neverGates": True, "independentEvaluation": "NOT_ASSESSED", "cacheSHA256": identity(cache.digests),
                  "receipt": receipt, "rows": rows}
        target = root / "pitch.json"
        check(not target.is_symlink())
        if not target.exists():
            store.write_json_atomic(target, {"commit": head, "report": report})
        check(identity(store.read_json(target)["report"]) == identity(report))
        return {"neverGates": True, "strictDecision": receipt["decision"], "measurements": len(rows),
                "reportSHA256": identity(report)}
