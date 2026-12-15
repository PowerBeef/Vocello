"""Analyze the exact PCM between planned pauses without passing a long WAV to a capped model."""

from __future__ import annotations

from collections import Counter
from pathlib import Path
import wave

import quality_screen as screen
from qc import korean_block, long_form_spans, models, multimodal, project_evidence, runtime, speech_support, store
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

ROLES = ("phones", "phonesB")
MAX_FRAMES = 24_000 * 120  # wav2vec2_phones default, never override it


def content_review(joint: dict) -> str:
    """Screen a possible final-sentence mismatch, including continued sound without a quiet tail."""
    return sentence_review(joint.get("lastSentence"))


def sentence_review(span: dict | None) -> str:
    """Require joint mismatches on the same units, even if the whole-take error rate looks low."""
    if not span or not span.get("units"):
        return "unavailable"
    loss = span["unmatchedBoth"]
    rule = speech_support.SCREEN
    return ("review" if loss >= rule["minimumUnmatched"] and loss >= span["units"] * rule["terminalFraction"]
            else "noTrigger")


def _slice(wav: Path, start: int, end: int, output: Path, *, create: bool) -> None:
    """No gain, resampling, boundary search, scratch audio replacement or fabricated padding."""
    check(not output.is_symlink() and not wav.is_symlink() and 0 <= start < end <= start + MAX_FRAMES)
    with wave.open(str(wav), "rb") as src:
        check(src.getnchannels() == 1 and src.getsampwidth() == 2 and src.getframerate() == 24_000
              and end <= src.getnframes())
        src.setpos(start)
        expected = src.readframes(end - start)
    check(len(expected) == 2 * (end - start))
    if create:
        with output.open("xb") as stream, wave.open(stream, "wb") as dst:
            dst.setparams((1, 2, 24_000, 0, "NONE", ""))
            dst.writeframes(expected)
    with wave.open(str(output), "rb") as probe:
        check(probe.getnchannels() == 1 and probe.getsampwidth() == 2 and probe.getframerate() == 24_000
              and probe.getnframes() == end - start and probe.readframes(end - start) == expected)


def _windows(home: Path, session: Path, evidence: dict, *, create: bool) -> tuple[list[dict], list[dict]]:
    takes, records = [], []
    for arm, num in (("control", 40), ("noise", 50)):
        base = home / str(num)
        plan = screen.checked_plan(base / "plan.json")
        block = evidence["blocks"][arm]
        check(plan["planSHA256"] == block["receipts"]["planSHA256"])
        view = screen.arm_view(base, arm, plan, read_scores=False)
        check(view["arm"]["projectEvidenceSHA256"] == block["receipts"]["projectEvidenceSHA256"])
        for i, project in enumerate(block["projects"]):
            spec = plan["takes"][i]
            row = view["rows"][spec["takeID"]]
            check(i == project["ordinal"] and row["outcome"] == project["outcome"])
            if row["outcome"] != "generated":
                continue
            path = base / "arms" / arm / row["wav"]
            check(path.resolve() == path.absolute() and path.is_relative_to(home)
                  and store.audio_sha256(path) == row["evidence"]["finalSHA256"])
            saved = project_evidence.read_saved(path)
            pauses = long_form_spans.verify_assembly(saved, path)
            spans = long_form_spans.bind(saved.document["plan"], spec["text"], "korean", spec["seed"], saved)
            joint = project["coverage"]["joint"] or {}
            start = 0
            for j, (span, (end, after)) in enumerate(zip(spans, pauses, strict=True)):
                tag = f"content-{num}-{i+1}-{j+1}"
                content = {k: joint.get(f"{j}-{k}") for k in ("lastSentence", "lastThree")}
                record = {"id": tag, "arm": arm, "ordinal": i, "segment": j, "content": content,
                          "startFrame": start, "endFrame": end, "pauseFrames": after - end,
                          "contentReview": content_review(content)}
                records.append(record)
                if end - start <= MAX_FRAMES:
                    clip = session / (tag + ".wav")
                    _slice(path, start, end, clip, create=create)
                    record["digest"] = store.audio_sha256(clip)
                    takes.append({"token": store.take_token(session.name, tag), "takeID": tag,
                                  "audio": str(clip), "audioSHA256": record["digest"],
                                  "language": "korean", "text": span.text, "seed": span.seed})
                else:
                    record["unavailable"] = "overLimit"
                start = after
    return records, takes


def analyze(layout: store.Layout, session: str, control: str, *, fill: bool = False) -> dict:
    source = korean_block.analyze(layout, control)
    folder = multimodal.session_dir(layout, session)
    target = folder / "content.json"
    counts = {}
    with locked(layout, operation="korean-content" if fill else "cache-only") as head:
        check(folder.resolve() == folder.absolute() and not target.is_symlink())
        cache = Cache(layout)
        if fill:
            check(all(r["status"] == "ok" for r in models.verify_models(layout, [cache.evaluators[k] for k in ROLES])))
            folder.mkdir(mode=0o700, exist_ok=False)
        else:
            check(target.is_file())
        try:
            records, takes = _windows(layout.private / control, folder, source, create=fill)
        except (wave.Error, EOFError) as error:
            raise ValueError("unreadable Korean PCM") from error
        if fill:
            for k in ROLES:
                model = cache.evaluators[k]
                unique = {(t["audioSHA256"], store.take_variant(model, t)): t for t in takes}
                run = runtime.run_runner(model, list(unique.values()), layout=layout, echo=lambda _: None)
                check(not run.failed and not run.skipped and not run.timed_out and run.exit_code in (0, None))
                counts[k] = {"ran": run.ran, "cached": run.cached}
        by_id = {t["takeID"]: t for t in takes}
        for row in records:
            row["terminalReview"] = "unavailable"
            if "unavailable" in row:
                continue
            item = by_id.pop(row["id"])
            check(item["audioSHA256"] == store.audio_sha256(Path(item["audio"])))
            pcm, hz = read_wav_mono_float(item["audio"])
            outputs = cache.read(item, len(pcm) / hz, roles=ROLES)
            audio = speech_support.acoustic(pcm, hz, outputs)
            row.update(acoustics=audio, terminalReview=speech_support.ending(audio["tracks"], row["content"]))
        check(not by_id and bool(records))
        summary = {"terminal": dict(Counter(r["terminalReview"] for r in records)),
                   "lastSentence": dict(Counter(r["contentReview"] for r in records)),
                   "intersection": sum(r["contentReview"] == r["terminalReview"] == "review" for r in records),
                   "textOnly": sum(r["contentReview"] == "review" and r["terminalReview"] == "noTrigger"
                                   for r in records)}
        result = {"schema": "vocello.qc.korean-content/1", "neverGates": True, "sourceSHA256": identity(source),
                  "independentEvaluation": "NOT_ASSESSED", "cacheSHA256": identity(cache.digests),
                  "screen": speech_support.SCREEN, "models": {k: cache.runners[k] for k in ROLES},
                  "records": records, "counts": summary}
        if fill:
            store.write_json_atomic(target, {"analysis": result, "commit": head, "runnerCounts": counts})
        else:
            check(identity(store.read_json(target)["analysis"]) == identity(result))
    return {"counts": summary, "runnerCounts": counts, "neverGates": True,
            "segments": len(records), "overLimit": len(records) - len(takes)}
