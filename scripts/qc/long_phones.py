"""Recheck Korean project audio with bounded, overlapping CTC windows.

This is an independent measurement of window sensitivity. Never synthesize a
whole-file runner result, recompute a gate or silently omit a project.
"""

from __future__ import annotations

from collections import Counter
from collections.abc import Sequence
from dataclasses import dataclass
from pathlib import Path
import wave

import numpy as np

import quality_screen as screen
from qc import evidence, features, input_report, korean_content, lanes, long_form_spans, models, multimodal
from qc import phones, project_evidence, review_coverage, speech_support, store, text_coverage
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

RATE = 24_000
HOP = RATE // 50
GRID = 16 * HOP
CONTEXT = 4 * RATE
ASR = ("asrA", "asrB")
ROLES = korean_content.ROLES


@dataclass(frozen=True)
class Window:
    start: int
    end: int
    first: int
    stop: int

    @property
    def seconds(self) -> float:
        return (self.end - self.start) / RATE


def windows(total: int, pauses: tuple[tuple[int, int], ...]) -> tuple[list[Window], list[Window]]:
    """Own CTC frame starts once. Split only inside verified inserted silence.

    Align input offsets to both the 20 ms clock and a coarser 320 ms
    subsampling grid. Do not add a final blank to compensate for valid convolutions.
    """
    check(1 < len(pauses) <= 32 and pauses[-1][1] == total and pauses[-1][0] <= total)
    edges = [0]
    for left, right in pauses[:-1]:
        cut = ((left + right) // 2 + HOP // 2) // HOP * HOP
        check(edges[-1] < left < cut < right < total)
        edges.append(cut)
    check(edges[-1] < pauses[-1][0])
    edges.append(total)
    sections, joins = [], []
    for a, b in zip(edges, edges[1:]):
        start = max(0, (a - CONTEXT) // GRID * GRID)
        end = min(total, b + CONTEXT)
        check(0 < end - start <= korean_content.MAX_FRAMES)
        sections.append(Window(start, end, a, b))
        if a:
            check(start <= a - CONTEXT and total >= a + CONTEXT and b - a > CONTEXT)
            joins.append(Window(start, a + CONTEXT, a - RATE, a + RATE))
    return sections, joins


def _duration_errors(layout: store.Layout, cache: Cache, flags: dict, takes: list[dict]) -> int:
    """Account for every failed file before using separate, bounded clips. Keep the original error."""
    role = "phonesB"
    model = cache.evaluators[role]
    summary = flags["assessment"]
    check(summary["runnerFailures"] == [{"reason": "runner-failed", "role": role}]
          and summary["execution"] == "error" and summary["coverage"] == "incomplete"
          and summary["decision"] == "not-assessed" and not flags["errors"])
    report = flags["models"][role]
    check(model["runner"] == "qc.runners.wav2vec2_phones"
          and model.get("options", {}).get("maxSeconds", 120) * RATE == korean_content.MAX_FRAMES
          and not store.model_uses_variant(model) and report["id"] == model["id"]
          and report["timedOut"] is False and report["exitCode"] == 1 and not report.get("error")
          and report["ran"] + report["cached"] == len(takes) == flags["modelIdentities"][role]["results"]
          and 0 < report["failed"] <= report["ran"])
    runner = cache.runners[role]["runnerSHA256"]
    rejected = 0
    for take in takes:
        with wave.open(take["audio"], "rb") as stream:
            check(stream.getframerate() == RATE and stream.getnchannels() == 1)
            frames = stream.getnframes()
        seconds = frames / RATE
        status, output = input_report._record(layout, model, take, runner)
        if frames > korean_content.MAX_FRAMES:
            check(status == "lengthError")
            raw = store.read_result(layout, model["id"], take["audioSHA256"], None, runner) or {}
            check(raw.get("error") == "audio-too-long" and "outputs" not in raw
                  and text_coverage.valid_time(raw.get("durationSeconds"))
                  and abs(raw["durationSeconds"] - seconds) <= .001)
            rejected += 1
        else:
            check(status == "outputRecord" and speech_support.track(output, seconds) is not None)
    check(rejected == report["failed"])
    return rejected


def _sources(layout: store.Layout, run: str, cache: Cache) -> tuple[list[dict], dict]:
    review_coverage._private_run(layout, run)
    folder = layout.runs / run
    docs = {n: store.sha256_file(folder / n) for n in ("takes.json", "flags.json", "features.json")}
    flags, _, _, current, effective = lanes._load_run(layout, run, "korean-projects")
    check(current and not str(effective.get("reason", "")).startswith("stale")
          and all(e["detector"] == "content.phoneme" and e["reason"] == "missing-inputs" for e in flags["errors"]))
    for role, runner in cache.runners.items():
        recorded = flags["modelIdentities"][role]
        check(recorded["available"] is True and all(recorded[k] == v for k, v in runner.items()))
    manifest = store.load_takes(folder / "takes.json")
    sources = manifest["takes"]
    check(bool(sources))
    for row in sources:
        path = Path(row["audio"])
        check(row["language"] == "korean" and row["cell"] == "long-form" and row["mode"] == "custom"
              and row["finishReason"] == "eos" and not row.get("control") and not row.get("reference")
              and path.absolute() == path.resolve() and path.is_relative_to(layout.private.resolve())
              and store.audio_sha256(path) == row["audioSHA256"])
    if flags["assessment"]["runnerFailures"] != []:
        # Only the independently bound ko-projects receipt can enter this diagnostic branch.
        path = multimodal.session_dir(layout, manifest["source"]) / "score.json"
        check(path.absolute() == path.resolve() and path.is_file())
        bound = store.read_json(path)
        check(bound["run"] == run and bound["documents"] == docs)
        _duration_errors(layout, cache, flags, sources)
    return sources, docs


def _plan(folder: Path, rows: list[dict], *, create: bool) -> list[dict]:
    plans = []
    for i, row in enumerate(rows):
        path = Path(row["audio"])
        saved = project_evidence.read_saved(path)
        check(saved.snapshot["source"] == "assembly")
        spans = long_form_spans.bind(saved.document["plan"], row["text"], "korean", row["seed"], saved)
        pauses = long_form_spans.verify_assembly(saved, path)
        frames = saved.document["assembly"]["outputFrameCount"]
        sections, joins = windows(frames, pauses)
        check(len(spans) == len(sections))
        cuts = []
        for j, window in enumerate(sections + joins):
            tag = f"window-{i}-{j}"
            clip = folder / (tag + ".wav")
            korean_content._slice(path, window.start, window.end, clip, create=create)
            take = {"audio": str(clip), "audioSHA256": store.audio_sha256(clip), "language": "korean",
                    "token": store.take_token(folder.name, tag), "takeID": tag}
            cuts.append((window, take))
        plans.append({"row": row, "spans": spans, "frames": frames, "pauses": pauses, "sections": cuts[:len(sections)],
                      "joins": cuts[len(sections):], "assembly": identity(saved.snapshot)})
    return plans

def _decode(scores: np.ndarray, vocab: list[str]) -> list[str]:
    return [item["phone"] for item in phones.ctc_greedy(scores, vocab, HOP / RATE)]


def _contrast(first: np.ndarray, other: np.ndarray, vocab: list[str]) -> dict:
    """Separate changes of frame alignment from changes of emitted IPA."""
    check(len(first) == len(other) > 0)
    a, b = _decode(first, vocab), _decode(other, vocab)
    return {"frames": len(first), "differentFrames": int(np.count_nonzero(first.argmax(1) != other.argmax(1))),
            "firstPhones": len(a), "secondPhones": len(b), "edits": screen.edit_distance(a, b)}


def _frames(role: str, samples: int, rate: int = RATE) -> int:
    """Natural ends after speech_common.resample floors the output length at 16 kHz."""
    check(role in ROLES and rate in (16000, 22050, RATE) and samples > 0)
    n = samples * 16000 // rate
    if role == "phones":
        # snip_edges=false, 160-sample Kaldi feature hop, then ZIPA subsampling.
        features_10ms = (n + 80) // 160
        return (features_10ms - 7) // 2
    # XLS-R has a 400-sample receptive field and advances by 320 samples.
    return 1 + (n - 400) // 320


def _combine(sections: list[tuple[Window, np.ndarray]], total: int, role: str) -> np.ndarray:
    blocks, cursor = [], 0
    for w, scores in sections:
        check(w.first == cursor and w.start % GRID == 0 and w.first % HOP == 0
              and (w.stop == total or w.stop % HOP == 0)
              and 0 <= w.start <= w.first < w.stop <= w.end <= total)
        low = (w.first - w.start) // HOP
        high = len(scores) if w.stop == total else (w.stop - w.start) // HOP
        check(low < high <= len(scores))
        blocks.append(scores[low:high])
        cursor = w.stop
    check(cursor == total)
    result = np.concatenate(blocks)
    check(len(result) == _frames(role, total))
    return result


def _owned_phones(role: str, w: Window, output: dict) -> list[str]:
    """Compare runner-native decisions at their starts without opening a whole-recording matrix."""
    check(output["frameSeconds"] == HOP / RATE and output["frames"] == _frames(role, w.end - w.start)
          and speech_support.track(output, w.seconds) is not None)
    return [p["phone"] for p in output["phones"]
            if w.first <= w.start + round(RATE * p["start"]) < w.stop]


def _track(layout: store.Layout, cache: Cache, role: str, plan: dict, expected: list[str]) -> tuple[dict, dict]:
    vocab: list[str] = []
    bindings = []
    native: list[str] = []

    def read(w: Window, item: dict, *, section: bool = False) -> np.ndarray:
        check(store.audio_sha256(item["audio"]) == item["audioSHA256"])
        output = cache.read(item, w.seconds, roles=(role,))[role]
        if section:
            native.extend(_owned_phones(role, w, output))
        post, details = evidence.load_posteriors(layout, cache.runners[role]["id"], item["audioSHA256"], output)
        if post is None:
            raise ValueError("missing posterior evidence")
        scores = post["logprobs"]
        check(post["frameSeconds"] == output["frameSeconds"] == HOP / RATE and output["frames"] == len(scores)
              and len(scores) == _frames(role, w.end - w.start)
              and not output.get("truncated") and np.isfinite(scores.max(axis=1)).all().item()
              and isinstance(output["phones"], list))
        if not vocab:
            vocab.extend(post["vocab"])
        check(vocab == post["vocab"] and len(set(vocab)) == len(vocab))
        # The runner decodes float32 before serializing float16. Ties can move.
        decoded = _decode(scores, vocab)
        original = [entry["phone"] for entry in output["phones"]]
        bindings.append({"pcm": item["audioSHA256"], "posterior": details["sha256"],
                         "bounds": [w.start, w.end, w.first, w.stop],
                         "roundTripSamePhones": original == decoded})
        return scores

    frames = plan["frames"]
    sections = [(w, read(w, item, section=True)) for w, item in plan["sections"]]
    scores = _combine(sections, frames, role)
    contrasts = []
    for j, (w, item) in enumerate(plan["joins"]):
        a, b = w.first // HOP, w.stop // HOP
        center = scores[a:b]
        own = read(w, item)
        offset = w.start // HOP
        seam = _contrast(center, own[a - offset:b - offset], vocab)
        (prior, x), (following, y) = sections[j:j + 2]
        p, q = prior.start // HOP, following.start // HOP
        seam["context"] = _contrast(x[a - p:b - p], y[a - q:b - q], vocab)
        contrasts.append(seam)
    baseline = None
    if frames <= korean_content.MAX_FRAMES:
        # A 110 s XLS-R result fits the runner but exceeds the separate
        # 2M-cell posterior budget. Compare both controls at float32 using
        # the runner's original CTC emissions rather than mixing precisions.
        raw = cache.read(plan["row"], frames / RATE, roles=(role,))[role]
        whole = _owned_phones(role, Window(0, frames, 0, frames), raw)
        baseline = {"firstPhones": len(whole), "secondPhones": len(native),
                    "edits": screen.edit_distance(whole, native), "source": "runner-emissions"}
    track = {"phones": phones.ctc_greedy(scores, vocab, HOP / RATE),
             "frames": len(scores), "frameSeconds": HOP / RATE}
    check(speech_support.track(track, frames / RATE) is not None)
    heard = phones.normalize([v["phone"] for v in track["phones"]], language="korean")
    stats = {"bindings": bindings, "seams": contrasts, "againstWhole": baseline,
             "expected": len(expected), "heard": len(heard), "broadEdits": screen.edit_distance(expected, heard),
             "frames": len(scores), "remainingSamples": frames - HOP * len(scores)}
    return track, stats


def _review(layout: store.Layout, cache: Cache, plan: dict) -> dict:
    row = plan["row"]
    expected, _ = features.expected_phones(row, {}, layout, {})
    if not expected:
        raise ValueError("missing cached Korean reading")
    broad = phones.normalize(expected, language="korean")
    outputs = cache.read(row, plan["frames"] / RATE, roles=ASR)
    details = {}
    for role in ROLES:
        outputs[role], details[role] = _track(layout, cache, role, plan, broad)
    pcm, rate = read_wav_mono_float(row["audio"])
    check(rate == RATE and len(pcm) == plan["frames"])
    support = speech_support.assess(row["text"], "korean", pcm, rate, outputs, pauses=plan["pauses"])
    check(support["content"]["joint"] is not None)
    return {"audio": row["audioSHA256"], "assembly": plan["assembly"], "frames": plan["frames"],
            "expectedSHA256": identity(expected), "roles": details, "support": support}

def _summary(records: list[dict]) -> dict:
    counts = {}
    for role in ROLES:
        tracks = [r["roles"][role] for r in records]
        seams = [s for t in tracks for s in t["seams"]]
        baselines = [t["againstWhole"] for t in tracks if t["againstWhole"] is not None]
        counts[role] = {"wholeControls": len(baselines), "controlPhones": sum(b["firstPhones"] for b in baselines),
                        "controlEdits": sum(b["edits"] for b in baselines),
                        "differentSeamPhones": sum(s["edits"] > 0 for s in seams),
                        "differentContextPhones": sum(s["context"]["edits"] > 0 for s in seams),
                        "float16Disagreements": sum(not b["roundTripSamePhones"] for t in tracks for b in t["bindings"]),
                        "scriptPhones": sum(t["expected"] for t in tracks),
                        "broadEdits": sum(t["broadEdits"] for t in tracks)}
    return {"neverGates": True, "wholeFileQualification": "NOT_ASSESSED", "projects": len(records),
            "seams": sum(len(r["roles"][ROLES[0]]["seams"]) for r in records),
            "terminal": dict(Counter(r["support"]["terminalReview"] for r in records)), "tracks": counts}


def _terminal(records: list[dict]) -> dict:
    """Preserve content-only alerts even when sound continues through the ending."""
    counts = Counter()
    for r in records:
        support = r["support"]
        content = korean_content.content_review(support["content"]["joint"])
        counts[content] += 1
        if content == "review":
            counts["alsoQuietTail" if support["terminalReview"] == "review" else "withoutTailAlert"] += 1
    return dict(counts)


def _intersect(segments: Sequence[tuple[text_coverage.Alignment, int]], units: int) -> dict:
    """Intersect individual expected positions across the two recognizers and both contexts."""
    check(len(segments) == 4 and units > 0 and all(0 <= i and i + units <= a.n for a, i in segments))
    rows = list(zip(*(a.options[i:i + units] for a, i in segments), strict=True))
    unmatched = [all(not x & text_coverage.MATCH for x in row) for row in rows]
    deleted = [all(x == text_coverage.DELETE for x in row) for row in rows]
    replaced = [all(x == text_coverage.SUBSTITUTE for x in row) for row in rows]
    maximum = run = 0
    for unit in deleted:
        run = run + 1 if unit else 0
        maximum = max(maximum, run)
    minimum = min(a.bounds(i, i + units)["deletions"][0] for a, i in segments)
    check(sum(deleted) <= minimum <= units)
    return {"units": units, "unmatchedAll": sum(unmatched), "forcedDeletionAll": sum(deleted),
            "forcedSubstitutionAll": sum(replaced), "longestForcedDeletion": maximum,
            "minimumDeletionsInEveryReading": minimum}


def _concordance(cache: Cache, plans: list[dict], rows: list[dict], takes: list[tuple], alerts: list[dict]) -> dict:
    """Recompute paths only at alerted sentences. Leave the original retained record unchanged."""
    def paths(text: str, take: dict, seconds: float) -> list:
        observed = cache.read(take, seconds)
        expected = screen.normalized_units(text, "korean")
        check(all(text_coverage.usable(observed.get(role), seconds) for role in ASR))
        return [text_coverage.Alignment(expected, screen.normalized_units(observed[role]["text"], "korean"))
                for role in ASR]

    sections = {(r["ordinal"], r["segment"]): (r, pair) for r, pair in zip(rows, takes, strict=True)}
    joined, isolated, records = {}, {}, []
    for alert in alerts:
        i, j, k = (alert[key] - 1 for key in ("project", "section", "sentence"))
        plan = plans[i]
        row, (span, clip) = sections[i, j]
        if i not in joined:
            joined[i] = paths(plan["row"]["text"], plan["row"], plan["frames"] / RATE)
        if (i, j) not in isolated:
            isolated[i, j] = paths(span.text, clip, (row["end"] - row["start"]) / RATE)
        start, end = text_coverage.sentences(span.text, "korean")[k]
        check(end - start == alert["units"])
        offset = span.start - plan["spans"][0].start + start
        indices = [(p, offset) for p in joined[i]] + [(p, start) for p in isolated[i, j]]
        detail = _intersect(indices, end - start)
        check(detail["unmatchedAll"] <= min(alert["joined"], alert["isolated"]))
        records.append({"project": i + 1, "section": j + 1, "sentence": k + 1, **detail})
    return {"alertedOnly": True, "rows": records,
            "totals": {k: sum(r[k] for r in records) for k in
                       ("units", "unmatchedAll", "forcedDeletionAll", "forcedSubstitutionAll")}}


def review_order(rows: list[dict], alerts: list[dict]) -> dict:
    """Rank by requested characters per second of assembled PCM, then show existing alerts.

    Counts describe the requested script. Preserve every section,
    including slow ones. No recognizer result contributes to the ordering.
    """
    sections = {}
    for row in rows:
        key = (row["ordinal"] + 1, row["segment"] + 1)
        samples = row["end"] - row["start"]
        units = sum(r["units"] for r in row["joined"])
        check(key not in sections and samples > 0 and units > 0)
        sections[key] = (units, samples)
    order = sorted(sections, key=lambda key: (-sections[key][0] / sections[key][1], key))
    counts = Counter((a["project"], a["section"]) for a in alerts)
    check(bool(order) and counts.keys() <= sections.keys())
    items, elapsed, found = [], 0, 0
    for key in order:
        units, samples = sections[key]
        elapsed += samples
        found += counts[key]
        items.append({"project": key[0], "section": key[1], "expectedCharacters": units,
                      "seconds": samples / RATE, "expectedPerSecond": units * RATE / samples,
                      "alerts": counts[key], "cumulativeSeconds": elapsed / RATE, "cumulativeAlerts": found})
    return {"neverGates": True, "omissionTruth": "NOT_ASSESSED", "sections": items}


def _sentences(layout: store.Layout, folder: Path, head: str, step: str,
               plans: list[dict], source: dict) -> dict:
    """Bind both ASRs to every delivered section, including those without an alert."""
    directory = folder / "sections"
    target = directory / "sentences.json"
    check(directory.resolve() == directory.absolute() and not target.is_symlink())
    if step == "score":
        directory.mkdir(mode=0o700, exist_ok=False)
    if step == "report":
        check(target.is_file())
    cache = Cache(layout, ASR)
    rows, takes = [], []
    for i, (plan, recorded) in enumerate(zip(plans, source["records"], strict=True)):
        whole, seconds = plan["row"], plan["frames"] / RATE
        coverage, groups = korean_content.sentence_alignment(whole["text"], plan["spans"], seconds,
                                                            cache.read(whole, seconds))
        prior = recorded["support"]["content"]
        check(coverage["joint"]["all"] == prior["joint"]["all"] and
              coverage["joint"]["lastSentence"] == prior["joint"]["lastSentence"])
        start = 0
        for j, (span, (end, after), sentences) in enumerate(zip(
                plan["spans"], plan["pauses"], groups, strict=True)):
            key = f"section-{i}-{j}"
            row = {"arm": "delivered", "ordinal": i, "segment": j, "id": key,
                   "start": start, "end": end, "joined": sentences, "isolated": None}
            if step != "scan":
                wav = directory / (key + ".wav")
                korean_content._slice(Path(whole["audio"]), start, end, wav, create=step == "score")
                row["sha256"] = store.audio_sha256(wav)
                takes.append((span, {"token": store.take_token(folder.name, key), "takeID": key,
                                     "audio": str(wav), "audioSHA256": row["sha256"], "language": "korean"}))
            rows.append(row)
            start = after
    counts = {}
    if step == "score":
        verified = models.verify_models(layout, cache.evaluators.values())
        check(bool(verified) and all(v["status"] == "ok" for v in verified))
        counts = korean_content._evaluate(layout, cache, ASR, [t for _, t in takes])
    if step != "scan":
        for row, (span, take) in zip(rows, takes, strict=True):
            check(store.audio_sha256(take["audio"]) == take["audioSHA256"])
            duration = (row["end"] - row["start"]) / RATE
            _, (isolated,) = korean_content.sentence_alignment(span.text, [span], duration,
                                                              cache.read(take, duration))
            row["isolated"] = isolated
    summary = korean_content._location_summary(rows, 0, paired=step != "scan")
    # These retained WAVs contain deliveries only, without an attempted-project denominator.
    del summary["refused"]
    inputs = identity(cache.digests)
    detail = _concordance(cache, plans, rows, takes, summary["alerts"]) if step != "scan" else None
    check(identity(cache.digests) == inputs)
    analysis = {"schema": "vocello.qc.long-sentences/1", "sourceSHA256": identity(source),
                "models": cache.runners, "cacheSHA256": identity(cache.digests), "rows": rows, "summary": summary}
    if step == "score":
        store.write_json_atomic(target, {"analysis": analysis, "commit": head, "runnerCounts": counts})
    elif step == "report":
        check(identity(store.read_json(target)["analysis"]) == identity(analysis))
    return summary | {"runnerCounts": counts, "terminalContent": _terminal(source["records"]),
                      "fourReadings": detail, "reviewOrder": review_order(rows, summary["alerts"])}


def analyze(layout: store.Layout, run: str, session: str, *, fill: bool = False, sentences: str | None = None,
            omission_session: str | None = None, score_omissions: bool = False,
            subset_session: str | None = None, record_subsets: bool = False,
            placement_session: str | None = None, record_placement: bool = False,
            phone_reference: str | None = None) -> dict:
    check(phone_reference is None or (bool(placement_session) and bool(phone_reference)))
    check((placement_session is None and not record_placement) or
          (bool(placement_session) and bool(subset_session) and not record_subsets and
           placement_session not in (session, omission_session, subset_session)))
    check((subset_session is None and not record_subsets) or
          (bool(subset_session) and subset_session not in (session, omission_session) and
           bool(omission_session) and not score_omissions))
    check((omission_session is None and not score_omissions) or
          (bool(omission_session) and omission_session != session and sentences == "report"))
    folder = multimodal.session_dir(layout, session)
    target = folder / "long-phones.json"
    check(sentences is None or not fill and sentences in ("scan", "score", "report"))
    scoring = fill or sentences == "score" or score_omissions
    with locked(layout, operation="long-phones" if scoring else "cache-only") as head:
        check(folder.resolve() == folder.absolute() and not target.is_symlink())
        cache = Cache(layout, roles=ASR + ROLES)
        rows, docs = _sources(layout, run, cache)
        check(not any(store.model_uses_variant(cache.evaluators[k]) for k in ROLES))
        if fill:
            check(all(r["status"] == "ok" for r in models.verify_models(layout, [cache.evaluators[k] for k in ROLES])))
            folder.mkdir(mode=0o700, exist_ok=False)
        else:
            check(target.is_file())
        try:
            plans = _plan(folder, rows, create=fill)
        except (wave.Error, EOFError) as error:
            raise ValueError("invalid project waveform") from error
        counts = {}
        if fill:
            controls = [p["row"] for p in plans if p["frames"] <= korean_content.MAX_FRAMES]
            clips = [item for p in plans for _, item in p["sections"] + p["joins"]]
            counts = korean_content._evaluate(layout, cache, ROLES, controls + clips)
        records = [_review(layout, cache, plan) for plan in plans]
        check(docs == _sources(layout, run, cache)[1])
        result = {"schema": "vocello.qc.long-phones/1", "models": cache.runners, "sourceSHA256": docs,
                  "cacheSHA256": identity(cache.digests), "neverGates": True, "records": records,
                  "summary": _summary(records)}
        if fill:
            store.write_json_atomic(target, {"commit": head, "analysis": result, "runnerCounts": counts})
        else:
            check(identity(store.read_json(target)["analysis"]) == identity(result))
        if sentences:
            report = _sentences(layout, folder, head, sentences, plans, result)
            if omission_session is not None:
                from qc import korean_omissions
                return korean_omissions.analyze_locked(layout, folder, plans, result, head, omission_session, run,
                                                       fill=score_omissions, subset_session=subset_session,
                                                       record_subsets=record_subsets,
                                                       placement_session=placement_session,
                                                       record_placement=record_placement, phone_reference=phone_reference)
            return report
    return result["summary"] | {"runnerCounts": counts, "terminalContent": _terminal(records)}
