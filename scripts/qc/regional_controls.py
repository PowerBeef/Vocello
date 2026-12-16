"""Dictionary contrast, synthetic positive controls and rate-only controls on the same words.

A measurement of two known eSpeak configurations is not proof of a dialect in Qwen speech.
No voice classification, fitting, calibration update or publication.
"""
from __future__ import annotations

import base64
import json
import subprocess
import wave
from collections import Counter, defaultdict
from collections.abc import Callable
from pathlib import Path

from qc import features, korean_content, models, multimodal, phones, regional_reference as ref
from qc import regional_likelihood as likelihood
from qc import review_reserve, runtime, sound_choices as sounds, store, text_coverage as tc, voice_matrix, voice_plan
from qc.speech_cache import Cache, check, identity, locked

SCHEMA = "vocello.qc.regional-controls/1"
PER_LANGUAGE = 20
Scorer = Callable[[Cache, list[list[str]], dict | None], dict]


def _plan(layout: store.Layout, stage: dict) -> list[dict]:
    pool = layout.root / "config/audio-qc-script-pool.json"
    check(store.sha256_file(pool) == voice_plan.POOL)
    excluded = {review_reserve._compact(r["text"], r["language"]) for r in
                review_reserve._frame(layout, review_reserve.contract(layout))[1]}
    planned = []
    for language in ref.VOICES:
        required = {r["text"] for r in stage["draws"] if r["language"] == language and r["trait"] == "accent"
                    and r["cell"] in ("0", "1", "neutral", "instructed")}
        items = [r for r in store.read_json(pool)["entries"] if r["language"] == language
                 and r["split"] == "calibration" and review_reserve._compact(r["text"], language) not in excluded]
        check(len(required) == 2 and required <= {r["text"] for r in items} and len(items) >= PER_LANGUAGE)
        for r in sorted(items, key=lambda r: (r["text"] not in required, identity([SCHEMA, r["id"]])))[:PER_LANGUAGE]:
            check(store.sha256_text(r["text"]) == r["textSHA256"])
            planned.append({"language": language, "text": r["text"], "paired": r["text"] in required})
    check(len({r["text"] for r in planned}) == len(planned))
    return planned


def _broad(ipa: str, lang: str) -> list[str]:
    return phones.normalize(phones.segment_ipa(phones.LANGUAGE_SWITCH.sub(" ", ipa)), keep_rhotics=True, language=lang)


def _synth(layout: store.Layout, folder: Path, planned: list[dict]) -> list[dict]:
    check(not runtime.verify_runtime(layout, "onnx"))
    command = [str(runtime.runtime_python(layout, "onnx")), "-I", "-B", str(Path(ref.__file__).resolve())]
    generated = []
    for start in range(0, len(planned), 5):
        batch = planned[start:start + 5]
        child = subprocess.run(command, capture_output=True, input=json.dumps(batch).encode(), timeout=120)
        check(child.returncode == 0)
        for index, (entry, voices) in enumerate(zip(batch, json.loads(child.stdout), strict=True), start):
            paths, digests = [], []
            lang = entry["language"]
            check(len(voices) == 2)
            for side, voice in enumerate(voices):
                check(voice["rate"] == 22050 and voice["name"] == ref.VOICES[lang][side][1])
                paths.append(_broad(voice["ipa"], lang))
                check(paths[-1] and len(voice["pcm"]) == 2)
                for i, encoded in enumerate(voice["pcm"]):
                    path = folder / f"{index}-{side}-{i}.wav"
                    check(not path.exists() and path.resolve() == path.absolute())
                    pcm = base64.b64decode(encoded, validate=True)
                    check(len(pcm) % 2 == 0 and len(pcm) > voice["rate"] and any(pcm))
                    with wave.open(str(path), "wb") as dest:
                        dest.setparams((1, 2, voice["rate"], 0, "NONE", ""))
                        dest.writeframes(pcm)
                    digests.append(store.audio_sha256(path))
            generated.append({"paths": paths, "digests": digests})
    return generated


def _items(folder: Path, planned: list[dict], rendered: list[dict]) -> list[dict]:
    rows = []
    for index, (entry, evidence) in enumerate(zip(planned, rendered, strict=True)):
        check(len(evidence["paths"]) == 2 and len(evidence["digests"]) == 4)
        for slot, expected in enumerate(evidence["digests"]):
            name = f"{index}-{slot // 2}-{slot % 2}"
            path = folder / f"{name}.wav"
            check(path.absolute() == path.resolve() and store.audio_sha256(path) == expected)
            rows.append({"audio": str(path), "audioSHA256": expected, "token": store.take_token(folder.name, name),
                         "language": entry["language"], "control": True, "takeID": name})
    check(set(folder.glob("*.wav")) == {Path(x["audio"]) for x in rows})
    return rows


def _position(paths: list[list[str]], heard: list[str], distance: int) -> int | None:
    if not distance or not heard:
        return None
    try:
        a, b = [tc.Alignment(text, heard).distance for text in paths]
    except ValueError:
        return None
    check(abs(a - b) <= distance)
    return a - b


def _scores(cache: Cache, paths: list[list[str]], row: dict | None) -> dict:
    distance = tc.Alignment(*paths).distance
    if row is None:
        return {k: None for k in sounds.ROLES}
    samples, rate = features.read_wav(row["audio"])
    signals = cache.read(row, len(samples) / rate, roles=sounds.ROLES)
    result = {}
    for k in sounds.ROLES:
        decoded = phones.recognized_phones(signals.get(k, {}).get("phones") or [], keep_rhotics=True,
                                           language=row["language"])
        result[k] = _position(paths, [t["phone"] for t in decoded], distance)
    return result


def _response(first: dict, second: dict) -> str:
    """Can both decoders distinguish a change from the first dictionary to the second?"""
    if any(r[k] is None for r in (first, second) for k in sounds.ROLES):
        return "unavailable"
    if all(first[k] < 0 < second[k] for k in sounds.ROLES):
        return "bothTargets"
    if all(first[k] < second[k] for k in sounds.ROLES):
        return "toward"
    if all(first[k] > second[k] for k in sounds.ROLES):
        return "opposite"
    return "tiedOrMixed"


def _controls(scores: list[dict]) -> dict:
    slow, quick, other, fast = scores
    independent = all(s[k] is not None for s in scores for k in sounds.ROLES)
    specific = None
    if independent:
        specific = all(min(other[k] - slow[k], fast[k] - quick[k]) >
                       max(abs(slow[k] - quick[k]), abs(other[k] - fast[k])) for k in sounds.ROLES)
    return {"normal": _response(slow, other), "fast": _response(quick, fast),
            "firstRate": _response(slow, quick), "secondRate": _response(other, fast),
            "aboveRate": specific}


def _panel(cache: Cache, stage: dict, examples: dict, language: str, score: Scorer = _scores) -> list[dict]:
    groups = defaultdict(dict)
    for r in stage["draws"]:
        if r["language"] == language and r["trait"] == "accent":
            groups[r["pair"]][r["cell"]] = r
    result = []
    for group in groups.values():
        if "instructed" in group:
            a, b = group["neutral"], group["instructed"]
            if b["side"] == 0:
                a, b = b, a
        else:
            a, b = group["0"], group["1"]
        check(a["seed"] == b["seed"] and a["text"] == b["text"])
        info = examples[a["text"]]
        scores = [score(cache, info["paths"], stage["takes"].get(row["id"])) for row in (a, b)]
        readings = [stage["record"]["measurements"][r["id"]] for r in (a, b)]
        result.append({"pair": a["pair"], "mode": a["mode"], "scores": scores,
                       "response": _response(*scores), "aboveRate": info["controls"]["aboveRate"],
                       "exact": all(r.get("content") == "dualExact" for r in readings)})
    return result


def _summary(controls: list[dict], panel: list[dict]) -> dict:
    def tally(rows: list[dict]) -> dict:
        return {"total": len(rows), "results": dict(Counter(r["response"] for r in rows))}

    changes = [v["controls"] for v in controls]
    by_mode = {}
    for mode in ("design", "custom"):
        subset = [r for r in panel if r["mode"] == mode]
        by_mode[mode] = {"all": tally(subset), "specific": tally([r for r in subset if r["aboveRate"]]),
                         "specificExact": tally([r for r in subset if r["aboveRate"] and r["exact"]])}
    return {"texts": len(controls), "identical": sum(r["paths"][0] == r["paths"][1] for r in controls),
            "instrument": {k: dict(Counter(c[k] for c in changes))
                           for k in ("normal", "fast", "firstRate", "secondRate")},
            "aboveRate": sum(c["aboveRate"] is True for c in changes), "panel": by_mode}


def _assess(cache: Cache, stage: dict, planned: list[dict], rendered: list[dict], clips: list[dict],
            score: Scorer) -> tuple[dict, dict, dict]:
    examples = {}
    for i, (entry, data) in enumerate(zip(planned, rendered, strict=True)):
        scores = [score(cache, data["paths"], item) for item in clips[i * 4:i * 4 + 4]]
        examples[entry["text"]] = {"language": entry["language"], "paths": data["paths"], "scores": scores,
                                   "controls": _controls(scores)}
    panels = {lang: _panel(cache, stage, examples, lang, score) for lang in ref.VOICES}
    summary = {k: _summary([x for x in examples.values() if x["language"] == k], rows)
               for k, rows in panels.items()}
    result = {"byLanguage": summary, "otherLanguages": sorted(set(store.LANGUAGES) - set(panels)),
              "neverGates": True, "accentAuthenticity": "NOT_ASSESSED"}
    return examples, panels, result


def analyze(layout: store.Layout, source: str, session: str, voices: str, step: str, *,
            posterior_session: str | None = None, create: bool = False, targeted: bool = False) -> dict:
    from qc import regional_panel
    check((posterior_session is None and not create)
          or (bool(posterior_session) and posterior_session not in (session, voices) and step == "report"))
    folder = multimodal.session_dir(layout, session)
    manifest, output = folder / "controls.json", folder / "analysis.json"
    check(manifest.absolute() == manifest.resolve() and output.absolute() == output.resolve()
          and (not folder.exists() if step == "prepare" else output.exists() == (step == "report")))
    with locked(layout, operation="regional-controls" if step != "report" else "cache-only") as head:
        archive = {}
        primary = voice_matrix._run_locked(layout, source, voices, "report", "voices", head, False, archive)
        stage = archive["voices"]
        planned = _plan(layout, stage)
        if targeted:
            planned = regional_panel.candidates(layout, source, planned)
        pins = {"schema": SCHEMA, "study": identity(primary), "inputs": identity(planned),
                "runtime": runtime.environment_identity(layout, "onnx"), "voices": identity(ref.VOICES),
                "rates": list(ref.RATES), "source": store.sha256_file(Path(ref.__file__))}
        if targeted:
            pins["targeted"] = regional_panel.VERSION
        if step == "prepare":
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            rendered = _synth(layout, folder, planned)
            clips = _items(folder, planned, rendered)
            extra_plan = regional_panel.panel(layout, source, folder, planned, rendered, head, step) if targeted else {}
            store.write_json_atomic(manifest, {"commit": head, "inputs": pins, "controls": rendered})
            return {"recordings": len(clips), "texts": len(planned), "neverGates": True, **extra_plan}
        saved = store.read_json(manifest)
        check(saved["inputs"] == pins)
        rendered = saved["controls"]
        clips = _items(folder, planned, rendered)
        if targeted:
            stage = regional_panel.panel(layout, source, folder, planned, rendered, head, step)
        cache = Cache(layout, ("asrA", "asrB", *sounds.ROLES))
        work = {}
        if step == "score":
            verified = models.verify_models(layout, [cache.evaluators[k] for k in sounds.ROLES])
            check({r["model"] for r in verified} == {cache.evaluators[k]["id"] for k in sounds.ROLES}
                  and all(v["status"] == "ok" for v in verified))
            work = korean_content._evaluate(layout, cache, sounds.ROLES, clips)
        examples, panels, result = _assess(cache, stage, planned, rendered, clips, _scores)
        if targeted:
            result["paired"] = regional_panel.details(stage, examples)
        record = {"schema": SCHEMA, "manifest": store.sha256_file(manifest), "controls": identity(examples),
                  "panel": panels, "cache": identity(cache.digests), "models": cache.runners, "summary": result}
        if targeted:
            record["panelEvidence"] = identity(stage["record"])
        if step == "score":
            store.write_json_atomic(output, {"commit": head, "analysis": record, "counts": work})
        else:
            check(identity(store.read_json(output)["analysis"]) == identity(record))
        if posterior_session:
            extra = multimodal.session_dir(layout, posterior_session)
            path = extra / "regional-likelihood.json"
            check(path.absolute() == path.resolve() and (not extra.exists() if create else path.is_file()))
            schema, compact = likelihood.revision(likelihood.SCHEMA, path, create=create)
            score = likelihood.PosteriorScores(compact=compact)
            other, additional, result = _assess(cache, stage, planned, rendered, clips, score)
            if targeted:
                result["paired"] = regional_panel.details(stage, other)
            check(identity(cache.digests) == record["cache"] and set(score.vocabularies) == set(sounds.ROLES))
            result["matched"] = {k: likelihood.matched(examples, other, k) for k in panels}
            result["coverage"] = {k: dict(v) for k, v in score.counts.items()}
            result["binding"] = "observed-cache-bytes-not-runner-attested"
            data = {"schema": schema, "base": identity(record), "controls": identity(other),
                    "vocabularies": score.vocabularies, "inputs": identity(score.bindings),
                    "panel": additional, "summary": result}
            if create:
                extra.mkdir(mode=0o700, parents=True, exist_ok=False)
                store.write_json_atomic(path, {"commit": head, "analysis": data})
            else:
                check(identity(store.read_json(path)["analysis"]) == identity(data))
        return result
