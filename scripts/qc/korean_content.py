"""Analyze the exact PCM between planned pauses without passing a long WAV to a capped model."""

from __future__ import annotations

from collections import Counter
from dataclasses import dataclass
from pathlib import Path
import wave

import quality_screen as screen
from qc import korean_block, long_form_spans, models, multimodal, project_evidence, runtime, speech_support, store
from qc import text_coverage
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


@dataclass(frozen=True)
class _Project:
    arm: str
    ordinal: int
    take: dict
    spans: list[long_form_spans.Span]
    coverage: dict


def _windows(home: Path, session: Path, evidence: dict, *,
             create: bool) -> tuple[list[dict], list[dict], list[_Project]]:
    takes, records, projects = [], [], []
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
            whole = {"text": spec["text"], "language": "korean", "audio": str(path),
                     "seconds": saved.document["assembly"]["outputFrameCount"] / 24_000,
                     "audioSHA256": row["evidence"]["finalSHA256"]}
            projects.append(_Project(arm, i, whole, spans, project["coverage"]))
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
    return records, takes, projects


def _evaluate(layout: store.Layout, cache: Cache, roles: tuple[str, ...], takes: list[dict]) -> dict:
    counts = {}
    for role in roles:
        model = cache.evaluators[role]
        unique = {(t["audioSHA256"], store.take_variant(model, t)): t for t in takes}
        if not unique:
            continue
        run = runtime.run_runner(model, list(unique.values()), layout=layout, echo=lambda _: None)
        check(not run.failed and not run.skipped and not run.timed_out and run.exit_code in (0, None))
        counts[role] = {"ran": run.ran, "cached": run.cached}
    return counts


def sentence_alignment(
    text: str, spans: list[long_form_spans.Span], seconds: float, outputs: dict,
) -> tuple[dict, list[list[dict]]]:
    """Use the same saved positions for a joined reading and its isolated sections."""
    check(bool(spans) and screen.normalized_units(text, "korean") ==
          [u for s in spans for u in screen.normalized_units(s.text, "korean")])
    origin = spans[0].start
    coordinates = []
    for span in spans:
        start = span.start - origin
        check(start == (coordinates[-1][-1][1] if coordinates else 0))
        rows = [(start + a, start + b) for a, b in text_coverage.sentences(span.text, "korean")]
        check(bool(rows) and rows[-1][1] == span.end - origin)
        coordinates.append(rows)
    regions = {f"{i}-{j}": span for i, rows in enumerate(coordinates) for j, span in enumerate(rows)}
    result = text_coverage.compare(text, "korean", seconds, outputs, regions)
    joint = result["joint"]
    check(joint and result["units"] == spans[-1].end - origin)
    return result, [[joint[f"{i}-{j}"] for j in range(len(rows))] for i, rows in enumerate(coordinates)]


def _location_summary(rows: list[dict], refused: int, *, paired: bool) -> dict:
    locations = []
    check(bool(rows) and len({row["id"] for row in rows}) == len(rows))
    counters: Counter = Counter()
    for row in rows:
        together, alone = row["joined"], row["isolated"]
        check(bool(together) and (alone is None or paired and len(together) == len(alone)))
        for index, a in enumerate(together):
            b = None if alone is None else alone[index]
            check(b is None or a["units"] == b["units"])
            first = sentence_review(a) == "review"
            second = sentence_review(b) == "review"
            last = index + 1 == len(together)
            if paired:
                if b is None:
                    counters["unavailable"] += 1
                elif first and second:
                    counters["both"] += 1
                elif first or second:
                    counters["onlyJoined" if first else "onlyIsolated"] += 1
                else:
                    counters["neither"] += 1
            if first or second:
                locations.append({"arm": row["arm"], "project": row["ordinal"] + 1, "section": row["segment"] + 1,
                                  "sentence": index + 1, "last": last, "units": a["units"],
                                  "joined": a["unmatchedBoth"], "isolated": b["unmatchedBoth"] if b else None})
    return {"neverGates": True, "independentEvaluation": "NOT_ASSESSED", "refused": refused,
            "projects": len({(r["arm"], r["ordinal"]) for r in rows}), "sections": len(rows),
            "sentences": sum(len(row["joined"]) for row in rows), "comparison": dict(counters) if paired else None,
            "alerts": locations}


def _sentences(layout: store.Layout, folder: Path, head: str, step: str, content: dict, projects: list[_Project],
               takes: list[dict], refused: int) -> dict:
    """Replay all full readings first. Isolate every eligible section or none, with no redrawing."""
    target = folder / "sentences.json"
    check(step in ("scan", "score", "report") and not target.is_symlink())
    if step != "scan":
        check(not target.exists() if step == "score" else target.is_file())
    cache = Cache(layout, ("asrA", "asrB"))
    joined = {}
    for project in projects:
        whole, spans, prior = project.take, project.spans, project.coverage
        check(store.audio_sha256(whole["audio"]) == whole["audioSHA256"])
        seconds = whole["seconds"]
        result, sections = sentence_alignment(whole["text"], spans, seconds, cache.read(whole, seconds))
        check(all(prior["recognizers"][r]["edits"] == result["recognizers"][r]["edits"] for r in cache.runners))
        for j, section in enumerate(sections):
            check(prior["joint"][f"{j}-lastSentence"] == section[-1])
            joined[project.arm, project.ordinal, j] = (section, spans[j])
    # Bind the entire sample before any model call, including clips with
    # no whole-project alert and oversized sections without a clip.
    by_id = {t["takeID"]: t for t in takes}
    check(len(by_id) == len(takes))
    bound = []
    for record in content["records"]:
        group, span = joined.pop((record["arm"], record["ordinal"], record["segment"]))
        item = by_id.pop(record["id"], None)
        if item is None:
            check(record.get("unavailable") == "overLimit")
        else:
            check("unavailable" not in record and item["text"] == span.text
                  and item["audioSHA256"] == record["digest"] == store.audio_sha256(item["audio"]))
        bound.append((record, group, span, item))
    check(not joined and not by_id)
    counts = {}
    if step == "score":
        check(all(r["status"] == "ok" for r in models.verify_models(layout, cache.evaluators.values())))
        counts = _evaluate(layout, cache, tuple(cache.evaluators), takes)
    rows = []
    for record, group, span, item in bound:
        row = {k: record[k] for k in ("id", "arm", "ordinal", "segment")}
        isolated = None
        if item is not None and step != "scan":
            check(item["audioSHA256"] == store.audio_sha256(item["audio"]))
            seconds = (record["endFrame"] - record["startFrame"]) / 24_000
            _, (isolated,) = sentence_alignment(span.text, [span], seconds, cache.read(item, seconds))
        rows.append({**row, "joined": group, "isolated": isolated})
    summary = _location_summary(rows, refused, paired=step != "scan")
    analysis = {"schema": "vocello.qc.korean-sentences/1", "sourceSHA256": identity(content),
                "models": cache.runners, "cacheSHA256": identity(cache.digests), "rows": rows, "summary": summary}
    if step == "score":
        store.write_json_atomic(target, {"analysis": analysis, "commit": head, "runnerCounts": counts})
    elif step == "report":
        check(identity(store.read_json(target)["analysis"]) == identity(analysis))
    return {**summary, "analysisSHA256": identity(analysis), "runnerCounts": counts}


@dataclass(frozen=True)
class Sections:
    analysis: dict
    counts: dict
    takes: list[dict]
    projects: list[_Project]
    tracks: dict[tuple[str, int, int], tuple[int, dict]]


def sections(layout: store.Layout, folder: Path, control: str, source: dict, *,
             fill: bool = False, keep_tracks: bool = False) -> Sections:
    """Rebind the exact PCM and both phone tracks under the caller's host and cache locks."""
    target = folder / "content.json"
    counts = {}
    check(folder.resolve() == folder.absolute() and not target.is_symlink())
    cache = Cache(layout)
    if fill:
        check(all(r["status"] == "ok" for r in models.verify_models(layout, [cache.evaluators[k] for k in ROLES])))
        folder.mkdir(mode=0o700, exist_ok=False)
    else:
        check(target.is_file())
    try:
        records, takes, projects = _windows(layout.private / control, folder, source, create=fill)
    except (wave.Error, EOFError) as error:
        raise ValueError("unreadable Korean PCM") from error
    if fill:
        counts = _evaluate(layout, cache, ROLES, takes)
    tracks = {}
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
        check(hz == 24_000 and len(pcm) == row["endFrame"] - row["startFrame"])
        if keep_tracks and all(audio["tracks"].values()):
            tracks[row["arm"], row["ordinal"], row["segment"]] = (len(pcm), outputs)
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
    if not fill:
        check(identity(store.read_json(target)["analysis"]) == identity(result))
    return Sections(result, counts, takes, projects, tracks)


def analyze(layout: store.Layout, session: str, control: str, *, fill: bool = False,
            sentences: str | None = None) -> dict:
    check(sentences is None or not fill and sentences in ("scan", "score", "report"))
    source = korean_block.analyze(layout, control)
    folder = multimodal.session_dir(layout, session)
    with locked(layout, operation="korean-content" if fill or sentences == "score" else "cache-only") as head:
        bound = sections(layout, folder, control, source, fill=fill)
        if fill:
            store.write_json_atomic(folder / "content.json", {"analysis": bound.analysis, "commit": head,
                                                              "runnerCounts": bound.counts})
        if sentences is not None:
            refused = sum(block["outcomes"].get("refused", 0) for block in source["blocks"].values())
            return _sentences(layout, folder, head, sentences, bound.analysis, bound.projects, bound.takes, refused)
    size = len(bound.analysis["records"])
    return {"counts": bound.analysis["counts"], "runnerCounts": bound.counts, "neverGates": True,
            "segments": size, "overLimit": size - len(bound.takes)}
