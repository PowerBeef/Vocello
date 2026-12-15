"""Read-only content checks beside the original listening draw. Never rescore or redraw."""

from __future__ import annotations

from collections import Counter
from pathlib import Path
import wave

import quality_screen as screen
from qc import korean_content, review_coverage, review_queue, store, text_coverage
from qc.speech_cache import Cache, check, identity, locked

ROLES = ("asrA", "asrB")


def classify(take: dict, seconds: float, outputs: dict) -> tuple[str, bool, str]:
    """Keep caps separate even when the historical screen scored their partial recognition."""
    language = take["language"]
    records = [outputs.get(key, {}) for key in ROLES]
    if any(r.get("truncated") is True for r in records):
        return "truncated", False, "unavailable"
    result = text_coverage.compare(take["text"], language, seconds, outputs)
    if not result["joint"]:
        return "unavailable", False, "unavailable"
    rates = [result["recognizers"][role]["edits"] / result["units"] for role in ROLES]
    high = sum(rate >= screen.GROSS_ERROR_RATE for rate in rates)
    labels = [r.get("language") for r in records]
    both_other = all(isinstance(label, str) and label.strip().lower() not in ("", "unknown", language)
                     for label in labels)
    terminal = "outOfScope"
    if language == "korean":
        last = result["joint"].get("lastSentence")
        if not last:
            terminal = "unavailable"
        elif last["units"] < result["units"]:
            terminal = korean_content.content_review(result["joint"])
    return ("below", "split", "bothHigh")[high], both_other, terminal


def summarize(takes: list, plan: dict, cache: Cache) -> dict:
    """Count source rows, not inferred independent examples. Selection is exact by token."""
    selected = {t["token"] for t in plan["takes"]}
    rates: dict[str, Counter] = {}
    labels: Counter = Counter()
    endings: dict[str, Counter] = {}
    attention: Counter = Counter()
    controls = 0
    for take in takes:
        if take.get("control"):
            controls += 1
            continue
        token = take["token"]
        row = plan["flags"][token]
        path = Path(take["audio"])
        check(not path.is_symlink() and store.audio_sha256(path) == take["audioSHA256"])
        with wave.open(str(path), "rb") as wav:
            seconds = wav.getnframes() / wav.getframerate()
        category, other, terminal = classify(take, seconds, cache.read(take, seconds))
        flagged = any(v["level"] in ("warn", "fail") for v in row["flags"])
        counted = {"rows": 1, "selected": int(token in selected), "noWarnOrFail": int(not flagged),
                   "contentPass": int(row["assessment"]["content.asr"]["decision"] == "pass")}
        rates.setdefault(category, Counter()).update(counted)
        if other:
            labels.update(counted)
        if take["language"] == "korean":
            endings.setdefault(terminal, Counter()).update(counted)
        if category in ("bothHigh", "truncated", "unavailable") or other or terminal == "review":
            attention.update(counted)
    return {"neverGates": True, "controlsExcluded": controls, "fullEdits": rates,
            "bothNonTarget": labels, "koreanLastSentence": endings, "reviewUnion": attention,
            "cacheSHA256": identity(cache.digests)}


def plan(layout: store.Layout, run: str, limit: int, seed: int, controls_run: str | None) -> dict:
    with locked(layout):
        for name in (run, controls_run):
            if name is not None:
                review_coverage._private_run(layout, name)
        cache = Cache(layout, ROLES)
        folder = layout.runs / run
        check(not (folder / "events.json").is_symlink())
        lane = store.read_json(folder / "flags.json")["lane"]
        source, takes = cache.retained(run, lane)
        original = review_queue.plan(layout, run, limit, seed, controls_run)
        check(original["summary"]["sourceAssessment"]["execution"] == "complete")
        try:
            content = summarize(takes, original, cache)
        except (wave.Error, EOFError) as error:
            raise ValueError("unreadable recording") from error
        check(all(store.sha256_file(folder / key) == digest
                  for key, digest in source["documentsSHA256"].items()))
        return {**original["summary"], "contentCheck": content}
