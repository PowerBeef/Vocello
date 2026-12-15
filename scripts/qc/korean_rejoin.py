"""Counterbalance saved Korean sections to separate content loss from join/ASR context.

Never synthesize, retry, rank or publish. Both originals must reproduce before
any new ASR runs. Inspect both directions, including Fast QC warnings/failures.
"""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
import hashlib
import json
import math
from pathlib import Path
import wave

import quality_screen as screen
from lib import quality_parity
from qc import korean_block, korean_content, long_form_spans, models, multimodal, project_evidence
from qc import korean_voice, runtime, speech_support, store
from qc.speech_cache import Cache, check, identity, locked

ARMS = (("control", 40), ("noise", 50))
ORDERS = ((0, 0), (1, 1), (0, 1), (1, 0))
ROLES = ("asrA", "asrB", "speaker")
MODEL = "pro_custom_speed"


@dataclass(frozen=True)
class Reading:
    wav: Path
    saved: project_evidence.Saved
    spans: list[long_form_spans.Span]
    text: str
    coverage: dict


def _file(path: Path) -> Path:
    check(path.resolve() == path.absolute() and path.is_file())
    return path


def _verify_wav(path: Path, sha: str, pcm: str) -> int:
    return quality_parity.verify_wav(_file(path).read_bytes(), file_digest=sha, pcm_digest=pcm,
                                     model=MODEL, mode="custom")


def _paired_ordinals(source: dict) -> list[int]:
    """Match on frozen plan position, never on quality, duration or recognition."""
    control, noise = (source["blocks"][name] for name, _ in ARMS)
    for key in ("commit", "executableSHA256"):
        check(control["receipts"][key] == noise["receipts"][key])
    available = []
    for i, projects in enumerate(zip(control["projects"], noise["projects"], strict=True)):
        check(all(row["ordinal"] == i and row["outcome"] in ("generated", "refused") for row in projects))
        if all(row["outcome"] == "generated" for row in projects):
            available.append(i)
    check(0 < len(available) <= 8)
    return available


def _sources(home: Path, source: dict, folder: Path, *, create: bool) -> tuple[dict, list[tuple[Reading, Reading]]]:
    indices = _paired_ordinals(source)
    plans, readings = [], []
    for order, (arm, seed) in enumerate(ARMS):
        base = home / str(seed)
        block = source["blocks"][arm]
        plan = screen.checked_plan(base / "plan.json")
        view = screen.arm_view(base, arm, plan, read_scores=False)
        check(all(view["arm"][k] == v for k, v in block["receipts"].items()))
        plans.append(plan["takes"])
        by_index = []
        for p, i in enumerate(indices):
            spec = plan["takes"][i]
            row = view["rows"][spec["takeID"]]
            check(row["outcome"] == "generated" and spec["language"] == "korean" and spec["mode"] == "custom")
            wav = _file(base / "arms" / arm / "wav" / (spec["takeID"] + ".wav"))
            _verify_wav(wav, row["evidence"]["finalSHA256"], row["pcmSHA256"])
            saved = project_evidence.read_saved(wav)
            recipe = saved.document["plan"]
            spans = long_form_spans.bind(recipe, spec["text"], "korean", spec["seed"], saved)
            check(len(spans) == 2 and [(s["boundary"], s["intendedPauseMilliseconds"]) for s in recipe["segments"]]
                  == [("sentence", 300), ("end_of_text", 0)])
            for j, part in enumerate(saved.snapshot["saved"]):
                path = saved.paths[j]
                _verify_wav(path, part["wavSHA256"], part["pcmSHA256"])
                staged = folder / f"part-{p}-{order}-{j}.wav"
                if create:
                    with staged.open("xb") as out:
                        out.write(path.read_bytes())
                check(store.sha256_file(_file(staged)) == part["wavSHA256"])
            by_index.append(Reading(wav, saved, spans, spec["text"], block["projects"][i]["coverage"]))
        readings.append(by_index)

    pairs = list(zip(readings[0], readings[1], strict=True))
    rows = []
    for i, pair in zip(indices, pairs, strict=True):
        for field in ("text", "scriptID", "speaker", "mode", "language", "voice", "variation"):
            check(plans[0][i][field] == plans[1][i][field])
        a, b = pair
        check(all(u.segment_id == v.segment_id and u.text == v.text and u.seed != v.seed
                  for u, v in zip(a.spans, b.spans, strict=True)))
        digests = [[s["wavSHA256"] for s in r.saved.snapshot["saved"]] for r in pair]
        rows.append({"ordinal": i, "ids": [s.segment_id for s in a.spans],
                     "text": [s.text for s in a.spans], "digests": digests})
    return {"schemaVersion": 1, "sourceSHA256": identity(source), "pairs": rows}, pairs


def _load(folder: Path, expected: dict) -> tuple[dict, list[dict]]:
    raw = _file(folder / "rejoin.json").read_bytes()
    native = folder / "native"
    encoded = _file(native / "joins.json").read_bytes()
    check(_file(native / "complete.sha256").read_bytes() ==
          hashlib.sha256(raw).digest() + hashlib.sha256(encoded).digest())
    plan, joins = json.loads(raw), json.loads(encoded)
    check(isinstance(plan.get("commit"), str) and identity(plan) == identity({**expected, "commit": plan["commit"]}))
    check([v["name"] for v in joins] == [f"join-{p}-{a}-{b}" for p in range(len(plan["pairs"])) for a, b in ORDERS])
    return plan, joins


def _common_audio(old: Path, prior: dict, new: Path, current: dict) -> int:
    """Return exact matching frames through the end after aligning the two leading edges."""
    def start(step: dict) -> int:
        return step["trimmedLeadingFrames"] + step["verifiedNonSpeechFadeInFrames"]

    check(prior["sourceFrameCount"] == current["sourceFrameCount"]
          and prior["trimmedTrailingFrames"] == current["trimmedTrailingFrames"]
          and abs(prior["trimmedLeadingFrames"] - current["trimmedLeadingFrames"]) < 320)
    offset = max(start(prior), start(current))
    count = current["sourceFrameCount"] - current["trimmedTrailingFrames"] - offset
    check(count > 0)

    def samples(path: Path, step: dict) -> bytes:
        with wave.open(str(path), "rb") as src:
            src.setpos(step["contentOutputRange"]["lowerBound"] + offset - step["trimmedLeadingFrames"])
            data = src.readframes(count)
        check(len(data) == 2 * count)
        return data

    check(samples(old, prior) == samples(new, current))
    return count


def _verify_join(folder: Path, pair: tuple[Reading, Reading], join: dict, first: int, second: int) -> dict:
    name = join["name"]
    output = folder / "native" / (name + ".wav")
    info = join["assembly"]
    frames = _verify_wav(output, info["outputDigest"], screen.pcm_digest(_file(output)))
    planned = pair[0].saved.document["plan"]["segments"]
    check(info["segmentCount"] == len(info["segments"]) == 2 and frames == info["outputFrameCount"])
    paths = {}
    for j, arm in enumerate((first, second)):
        paths[j] = pair[arm].saved.paths[j]
        step = info["segments"][j]
        check(step["segmentID"] == planned[j]["segmentID"] and step["boundary"] == planned[j]["boundary"]
              and step["sourceFrameCount"] == pair[arm].saved.snapshot["saved"][j]["frames"]
              and (step["contentOutputRange"]["lowerBound"] - step["trimmedLeadingFrames"]) % 320 == 0)
    long_form_spans.verify_join(paths, planned, info, output, shipping_grid=True)
    matched = [_common_audio(pair[arm].wav, pair[arm].saved.document["assembly"]["segments"][j],
                             output, info["segments"][j]) for j, arm in enumerate((first, second))]
    if first == second:
        # Score the original file only after checking that the rebuilt one
        # differs at most in its creation time. Do not copy cache entries.
        prior = pair[first].wav
        check(quality_parity.same_scoring_audio(prior.read_bytes(), output.read_bytes()))
        output = prior
    check(join["verdict"] in ("pass", "warn", "fail") and type(join["algorithm"]) is int and join["algorithm"] > 0
          and project_evidence.categories(join["warnings"]) is not None)
    return {"takeID": name, "token": store.take_token(folder.name, name), "text": pair[0].text, "language": "korean",
            "audio": str(output), "audioSHA256": store.audio_sha256(output), "seconds": frames / 24_000,
            "matchedFrames": matched}


def _assess(take: dict, spans: list[long_form_spans.Span], outputs: dict) -> dict:
    """Use sentence boundaries from the plan, before ASR. Never cut an ASR transcript in half."""
    result, per_section = korean_content.sentence_alignment(take["text"], spans, take["seconds"], outputs)
    spread = screen.window_spread(outputs["speaker"])
    check(spread is not None and math.isfinite(spread))
    sections = []
    for counts in per_section:
        sections.append({"sentences": len(counts), "last": counts[-1], "alerts": [
            {"sentence": j, **r} for j, r in enumerate(counts, 1) if korean_content.sentence_review(r) == "review"]})
    return {"sections": sections, "speakerWindowSpread": spread, "units": result["units"],
            "edits": {r: result["recognizers"][r]["edits"] for r in ("asrA", "asrB")},
            "targetLanguage": {r: outputs[r].get("language") == "korean" for r in ("asrA", "asrB")}}


def _summary(rows: list[dict]) -> dict:
    """Each crossing is one new join, also two one-section contrasts against different originals."""
    check(bool(rows) and len(rows) % 4 == 0)
    changes: Counter = Counter()
    for i in range(0, len(rows), 4):
        group = rows[i:i + 4]
        for mixed, order in zip(group[2:], ORDERS[2:], strict=True):
            for j, arm in enumerate(order):
                source = group[arm]["sections"][j]
                observed = mixed["sections"][j]
                check(source["sentences"] == observed["sentences"])
                original = {s["sentence"] for s in source["alerts"]}
                after = {s["sentence"] for s in observed["alerts"]}
                changes.update(stillFlagged=len(original & after), onlyOriginal=len(original - after),
                               onlyCrossed=len(after - original), neither=source["sentences"] - len(original | after))
    totals = {}
    for key, group in (("originals", [r for i, r in enumerate(rows) if i % 4 < 2]),
                       ("crossed", [r for i, r in enumerate(rows) if i % 4 >= 2])):
        totals[key] = {"joins": len(group), "fastQC": dict(Counter(r["verdict"] for r in group)),
                       "sentenceAlerts": sum(len(s["alerts"]) for r in group for s in r["sections"]),
                       "nonTargetLabels": sum(not v for r in group for v in r["targetLanguage"].values())}
    return {"neverGates": True, "independentEvaluation": "NOT_ASSESSED", **totals, "sameRecording": dict(changes)}


def _score(layout: store.Layout, pairs: list[tuple[Reading, Reading]], folder: Path, plan: dict,
           joins: list[dict], *, fill: bool,
           content: korean_content.Sections | None = None) -> tuple[dict, dict, list[dict]]:
    inputs = [(pair, first, second) for pair in pairs for first, second in ORDERS]
    takes = [_verify_join(folder, pair, row, a, b)
             for (pair, a, b), row in zip(inputs, joins, strict=True)]
    check(len({v["algorithm"] for v in joins}) == 1)
    cache = Cache(layout, ROLES)
    counts = {}
    if fill:
        # Only the crossed files are new. The originals must have an exact cache hit.
        check(all(r["status"] == "ok" for r in models.verify_models(layout, cache.evaluators.values())))
        changed = [t for t, (_, a, b) in zip(takes, inputs, strict=True) if a != b]
        for role in ROLES:
            report = runtime.run_runner(cache.evaluators[role], changed, layout=layout, echo=lambda _: None)
            check(not report.failed and not report.skipped and not report.timed_out and report.exit_code in (0, None))
            counts[role] = {"ran": report.ran, "cached": report.cached}
    rows, voices = [], []
    for n, (take, (pair, first, second), row) in enumerate(zip(takes, inputs, joins, strict=True)):
        check(store.audio_sha256(take["audio"]) == take["audioSHA256"])
        outputs = cache.read(take, take["seconds"])
        result = _assess(take, pair[0].spans, outputs)
        if content is not None:
            ordinal = plan["pairs"][n // len(ORDERS)]["ordinal"]
            arms = [ARMS[k][0] for k in (first, second)]
            tracks = [content.tracks.get((arm, ordinal, j)) for j, arm in enumerate(arms)]
            voice = korean_voice.compare(outputs["speaker"], row["assembly"], take["matchedFrames"], tracks)
            voices.append({"project": ordinal + 1, "sections": arms, "name": row["name"], **voice})
        if first == second:
            prior = pair[first].coverage
            check(all(prior["joint"][f"{i}-lastSentence"] == v["last"] for i, v in enumerate(result["sections"]))
                  and all(prior["recognizers"][k]["edits"] == count for k, count in result["edits"].items()))
        rows.append({**result, "name": row["name"], "verdict": row["verdict"], "matchedFrames": take["matchedFrames"],
                     "categories": project_evidence.categories(row["warnings"]), "seconds": take["seconds"]})
    return {"schema": "vocello.qc.korean-rejoin/1", "planSHA256": identity(plan), "joinsSHA256": identity(joins),
            "cacheSHA256": identity(cache.digests), "models": cache.runners, "rows": rows,
            "summary": _summary(rows)}, counts, voices


def run(layout: store.Layout, session: str, control: str, step: str, *, voice_content: str | None = None,
        audit_cuts: bool = False) -> dict:
    check(not audit_cuts or bool(voice_content))
    check(step in ("prepare", "score", "report") and (voice_content is None or step == "report"))
    folder = multimodal.session_dir(layout, session)
    home = layout.private / multimodal.validate_session_name(control)
    source = korean_block.analyze(layout, control)
    fill = step == "score"
    with locked(layout, operation="korean-rejoin" if fill else "cache-only") as head:
        check(home.resolve() == home.absolute() and folder.resolve() == folder.absolute()
              and store.read_json(_file(home / "block.json"))["analysis"] == source)
        if step == "prepare":
            folder.mkdir(mode=0o700, exist_ok=False)
        expected, pairs = _sources(home, source, folder, create=step == "prepare")
        if step == "prepare":
            store.write_json_atomic(folder / "rejoin.json", {**expected, "commit": head})
            return {"neverGates": True, "pairedProjects": len(pairs), "sourceProjects": sum(
                len(b["projects"]) for b in source["blocks"].values()), "originalOutcomes": {
                    k: b["outcomes"] for k, b in source["blocks"].items()}}
        plan, joins = _load(folder, expected)
        target = folder / "comparison.json"
        if fill:
            check(head == plan["commit"] and not target.exists() and not target.is_symlink())
        content = None
        if voice_content is not None:
            content = korean_content.sections(layout, multimodal.session_dir(layout, voice_content), control, source,
                                              keep_tracks=True)
        analysis, counts, voices = _score(layout, pairs, folder, plan, joins, fill=fill, content=content)
        check(_load(folder, expected) == (plan, joins))
        if fill:
            store.write_json_atomic(target, {"analysis": analysis, "runnerCounts": counts})
        else:
            check(identity(store.read_json(_file(target))["analysis"]) == identity(analysis))
        result = {**analysis["summary"], "runnerCounts": counts}
        if content is not None:
            if audit_cuts:
                from qc import korean_cuts
                result["cuts"] = korean_cuts.audit(plan, pairs, content)
            result["voice"] = {"schema": "vocello.qc.korean-voice/1", "comparisonSHA256": identity(analysis),
                               "contentSHA256": identity(content.analysis), "neverGates": True,
                               "minimumPhoneFraction": speech_support.SCREEN["lowWindowPhoneFraction"],
                               "unavailable": sum(v["status"] == "unavailable" for v in voices), "rows": voices}
        return result
