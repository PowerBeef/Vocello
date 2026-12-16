"""Known omissions in actual WAVs made from four separately generated Built-in takes.

Keep all registered speakers. Rotate the passage roles without looking at
outcomes and never replace an unavailable clip. This tests a measurement
on an edited stimulus, not the product's own long-form assembly.
"""
from __future__ import annotations

from collections import defaultdict
from pathlib import Path
import wave

from qc import detectors, features, korean_content, models, multimodal, omission_controls as oc
from qc import store, voice_matrix, voice_plan
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.passage-loss/1"
ARMS = ("intact", "middle", "double", "last")
ROLES = (*oc.ASR, *korean_content.ROLES)
RATE = 24_000
GAP = RATE // 5


def blocks(main: dict, pitch: dict) -> list:
    pairs = defaultdict(dict)
    for j, (stage, choices) in enumerate(((main, ("neutral", "second")), (pitch, ("low", "second")))):
        for item in stage["draws"]:
            if item["mode"] == "custom" and item["cell"] in choices:
                key = item["language"], item["speaker"]
                order = 2 * choices.index(item["cell"]) + j
                check(order not in pairs[key])
                pairs[key][order] = item
    result = []
    for language in voice_plan.LANGUAGES:
        keys = sorted((k for k in pairs if k[0] == language), key=lambda k: identity([SCHEMA, k]))
        check(len(keys) == 9)
        for i, key in enumerate(keys):
            batch = pairs[key]
            check(set(batch) == set(oc.FULL) and len({r["text"] for r in batch.values()}) == 4)
            order = [(n + i) % 4 for n in oc.FULL]
            result.append([(n % 2, batch[n]["id"]) for n in order])
    return result


def _frames(path: Path) -> bytes:
    check(path.resolve() == path.absolute())
    with wave.open(str(path), "rb") as stream:
        n = stream.getnframes()
        check(stream.getnchannels() == 1 and stream.getsampwidth() == 2 and stream.getframerate() == RATE
              and 0 < n <= korean_content.MAX_FRAMES)
        pcm = stream.readframes(n)
        check(len(pcm) == 2*n)
        return pcm


def _prepare(folder: Path, n: int, parts: list, *, create: bool) -> dict:
    source = []
    for take in parts:
        check(take["control"] is True and take["mode"] == "custom" and not take.get("reference")
              and store.audio_sha256(take["audio"]) == take["audioSHA256"])
        source.append(_frames(Path(take["audio"])))
    check(len(set(source)) == len(source) == 4 and len({t["language"] for t in parts}) == 1)
    output = {}
    for name in ARMS:
        take_id = f"case-{n:02d}-{name}"
        path = folder / (take_id + ".wav")
        pcm = bytes(GAP * 2).join(source[i] for i in oc.ARMS[name])
        check(path.resolve() == path.absolute() and len(pcm) <= 2 * korean_content.MAX_FRAMES)
        if create:
            with path.open("xb") as dest, wave.open(dest, "wb") as out:
                out.setparams((1, 2, RATE, 0, "NONE", "not compressed"))
                out.writeframes(pcm)
        check(_frames(path) == pcm)
        output[name] = {"audio": str(path), "token": store.take_token(folder.name, take_id),
                        "takeID": take_id, "audioSHA256": store.audio_sha256(path), "language": parts[0]["language"],
                        "text": " ".join(t["text"] for t in parts), "control": True, "mode": "custom",
                        "reference": None, "referenceSHA256": None}
    return output


def _read(cache: Cache, take: dict, script: dict | None) -> dict:
    n = len(_frames(Path(take["audio"]))) // 2
    result = cache.read(take, n / RATE, roles=ROLES)
    return oc.packet(take, script, result, n / RATE)


def _compare(cache: Cache, parts: list, trials: dict, ids: dict, placed: list | None = None,
             reference: dict | None = None) -> dict:
    readings = [features.g2p_cached(r["text"], r["language"], cache.layout, ids) for r in parts]
    group = [_read(cache, v, s) for v, s in zip(parts, readings, strict=True)]
    tracks = {k: _read(cache, t, None) for k, t in trials.items()}
    if placed is not None:
        from qc import passage_placement
        placed.append({"language": parts[0]["language"],
                       "views": {k: passage_placement.trial(group, [tracks[k]], reference) for k in ARMS}})
    return {"language": parts[0]["language"], "input": identity([r["audioSHA256"] for r in parts]),
            "scripts": identity(readings), "assembled": identity([v["audioSHA256"] for v in trials.values()]),
            "separate": {k: oc.trial(group, [group[i] for i in oc.ARMS[k]]) for k in ARMS},
            "whole": {k: oc.trial(group, [tracks[k]]) for k in ARMS}}


def summary(records: list[dict]) -> dict:
    same = {}
    for arm in ARMS:
        sub = [v for v in records if all(v[method][arm][k] is not None for k in oc.SOURCES
                                        for method in ("separate", "whole"))]
        values = {}
        intended = sorted(set(oc.FULL) - set(oc.ARMS[arm]))
        for key in oc.SOURCES:
            matched = [(v["separate"][arm][key], v["whole"][arm][key]) for v in sub]
            values[key] = {"shared": len(matched), "changed": sum(a != b for a, b in matched),
                           "newExact": sum(a != intended and b == intended for a, b in matched),
                           "lostExact": sum(a == intended and b != intended for a, b in matched)}
        same[arm] = values
    return {"groups": len(records), "paired": same,
            **{k: oc._summary([v[k] for v in records], ARMS) for k in ("separate", "whole")}}


def analyze(layout: store.Layout, source: str, session: str, voices: str, pitch: str, *, fill: bool,
            placement_session: str | None = None, record_placement: bool = False,
            phone_reference: str | None = None) -> dict:
    check(phone_reference is None or (bool(placement_session) and bool(phone_reference)))
    check(len({session, voices, pitch}) == 3)
    check((placement_session is None and not record_placement) or
          (bool(placement_session) and not fill and placement_session not in (session, voices, pitch, source)))
    folder = multimodal.session_dir(layout, session)
    path = folder / "losses.json"
    check(path.absolute() == path.resolve() and (not folder.exists() if fill else path.is_file()))
    with locked(layout, operation="passage-loss" if fill else "cache-only") as head:
        base, register = {}, {}
        voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, base)
        voice_matrix._run_locked(layout, source, pitch, "report", "voices", head, False, register, pitch_panel=True)
        stages = base["voices"], register["voices"]
        ids = detectors.load_config(layout)["models"]
        cache = Cache(layout, ROLES)
        for part in stages:
            old = part["record"]
            check(not old["errors"] and not old["runnerFailures"]
                  and all(old["runners"][k] == v for k, v in cache.runners.items()))
        plan = blocks(*stages)
        rows, trials, missing = [], [], []
        if fill:
            checked = models.verify_models(layout, list(cache.evaluators.values()))
            check({m["model"] for m in checked} == {v["id"] for v in cache.evaluators.values()}
                  and all(v["status"] == "ok" for v in checked))
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
        for i, block in enumerate(plan):
            if any(k not in stages[j]["takes"] for j, k in block):
                missing.append(i)
                continue
            takes = [stages[j]["takes"][k] for j, k in block]
            group = _prepare(folder, i, takes, create=fill)
            trials.extend(group.values())
            rows.append((takes, group))
        check(len(rows) + len(missing) == len(plan) == 90)
        check(set(folder.glob("*.wav")) == {Path(t["audio"]) for t in trials})
        counts = korean_content._evaluate(layout, cache, ROLES, trials) if fill else {}
        placed = [] if placement_session is not None else None
        reference = None
        if phone_reference is not None:
            from qc import phone_reference_controls
            reference = phone_reference_controls.learn(layout, phone_reference)
        records = [_compare(cache, parts, clips, ids, placed, reference) for parts, clips in rows]
        languages = {k: summary([r for r in records if r["language"] == k]) for k in voice_plan.LANGUAGES}
        result = {"planned": len(plan), "excluded": len(missing), "scored": len(trials), "total": summary(records),
                  "languages": languages, "neverGates": True, "productAssembly": "NOT_ASSESSED"}
        evidence = {"schema": SCHEMA, "parents": [identity(a["record"]) for a in stages],
                    "models": cache.runners, "records": identity(cache.digests), "plan": identity(plan),
                    "missing": missing, "silenceFrames": GAP, "rows": records, "summary": result}
        if fill:
            store.write_json_atomic(path, {"commit": head, "analysis": evidence, "work": counts})
        else:
            check(identity(store.read_json(path)["analysis"]) == identity(evidence))
            if placement_session is not None and placed is not None:
                from qc import passage_placement
                return passage_placement.assembled(layout, placement_session, head, evidence, placed,
                                                    record=record_placement, reference=reference)
    return result
