"""Local comparison of speaker embeddings on the frozen Clone recordings. No identity gate."""

from __future__ import annotations

from collections import Counter
import json
import math
from pathlib import Path
import statistics

import quality_screen as screen
from qc import clone_isolation as isolation, clone_support, fidelity, multimodal, store
from qc.multimodal_audio import read_wav_mono_float
from qc.speech_cache import Cache, check, identity, locked

ORIGINAL = ("base", "noise")
AUDIO = ("speaker40", "speaker41")
SWAP = ("swap40", "swap41")
BOTH = ("both40", "both41")


def _similarity(left: list, right: list) -> float:
    score = fidelity.similarity(left, right)
    if score is None or not math.isfinite(score):
        raise multimodal.MultimodalError("invalid speaker embedding")
    return score


def _rank(voice: str, vector: list, bank: dict, languages: dict) -> dict:
    """The nearest rival is another recording, never the same recording in a different take."""
    scores = {v: _similarity(vector, ref) for v, ref in bank.items()}
    own = scores.pop(voice)
    same = [score for v, score in scores.items() if languages[voice] == languages[v]]
    check(bool(same))
    return {"own": own, "margin": own - max(scores.values()), "sameLanguageMargin": own - max(same)}


def _change(values: list[float]) -> dict:
    if not values:
        return {"pairs": 0, "lower": 0, "higher": 0, "medianDelta": None}
    return {"pairs": len(values), "lower": sum(x < 0 for x in values), "higher": sum(x > 0 for x in values),
            "medianDelta": round(statistics.median(values), 5)}


def _contrasts(rule: dict, current: dict, ranks: dict) -> dict:
    """Same text and seed. Only compare whole voices when the reference stays fixed."""
    def mode(left: tuple, right: tuple, targets: list) -> dict:
        group = [(f"{a}-{i}", f"{b}-{i}") for i in targets for a, b in zip(left, right, strict=True)]
        delivered = [(a, b) for a, b in group if a in current and b in current]
        check(all(current[a][0] == current[b][0] for a, b in delivered))
        changes = {}
        for key in ("own", "margin", "sameLanguageMargin", "supported"):
            changes[key] = _change([ranks[b][key] - ranks[a][key] for a, b in delivered
                                    if ranks[a][key] is not None and ranks[b][key] is not None])
        return {"planned": len(group), "bothDelivered": len(delivered), **changes}

    changes = []
    for n in rule["targets"]:
        for names in zip(ORIGINAL, AUDIO, SWAP, BOTH, strict=True):
            ids = [f"{name}-{n}" for name in names]
            if not all(k in current for k in ids):
                continue
            a, b, c, d = (current[k] for k in ids)
            check(a[0] == b[0] and c[0] == d[0] and a[0] != c[0])
            changes.append(_similarity(b[1], d[1]) - _similarity(a[1], c[1]))
    return {"targets": mode(ORIGINAL, AUDIO, rule["targets"]),
            "controls": mode(ORIGINAL, AUDIO, rule["control"]),
            "alternates": mode(SWAP, BOTH, rule["targets"]),
            "betweenRecordingsSameScript": _change(changes)}


def _conditioning(root: Path, cells: list, *, expected_references: int = 6, expected_prompts: int = 12) -> dict:
    """Bind enrolled WAVs and check the same actual reference prompt in each enrollment mode."""
    bounds, prompts = {}, {}
    for name, mode, entries in cells:
        data = root / name / "data"
        files = list(data.rglob("*.wav"))
        check(all(p.resolve() == p.absolute() for p in files))
        audio = {store.audio_sha256(p): p for p in files}
        logs = [json.loads(line) for line in (data / "diagnostics/engine/generations.jsonl").read_text().splitlines()]
        check(len(logs) == len(entries))
        for record in logs:
            receipt, notes = record["requestReceipt"], record["notes"]
            raw, norm = receipt["referenceAudioDigest"], receipt["normalizedReferenceAudioDigest"]
            check(raw in audio and norm in audio and receipt["conditioningMode"] == mode)
            if norm not in bounds:
                x, hz = read_wav_mono_float(audio[norm])
                check(hz == 24000)
                left, end = clone_support.trim_edges(x)
                bounds[norm] = [left, len(x) - end, math.ceil((end - left) / 1920)]
            if record.get("finishReason") == "eos":
                expected = bounds[norm][2] if mode == isolation.TEXT else 0
                prompt = notes["metal4ReferenceSHA256"]
                check(int(notes["metal4ReferenceFrames"]) == expected
                      and prompts.setdefault((norm, mode), prompt) == prompt)
    check(len(bounds) == expected_references and len(prompts) == len(set(prompts.values())) == expected_prompts)
    return {"referenceCount": len(bounds), "modeFingerprints": len(prompts),
            "estimatedTrimSHA256": identity(bounds)}


def _embeddings(layout: store.Layout, directory: str, plans: dict, arms: dict, manifest: dict, report: dict,
                rule: dict) -> tuple[dict, str]:
    cache = Cache(layout, ("asrA", "asrB", "speaker"))
    voices = {v["voice"]: v for v in plans[40]["voices"]}
    languages = {k: v["language"] for k, v in voices.items()}
    bank, pilot, previous, current = {}, {}, {}, {}

    def read(take: dict, seconds: float, *, compare: bool) -> tuple:
        voice = take["voice"]
        check(take["referenceSHA256"] == voices[voice]["audioSHA256"])
        outputs = cache.read(take, seconds, roles=None if compare else ("speaker",))
        speaker = outputs["speaker"]
        check(bank.setdefault(voice, speaker["reference"]) == speaker["reference"])
        return voice, speaker["whole"], identity(outputs)

    ids = {t["takeID"] for t in manifest["takes"]}
    home = screen.managed_output_path("QVOICE_ARTIFACTS_MACOS") / "quality-screen" / directory
    for seed, name in zip((40, 41), ORIGINAL, strict=True):
        rows, plan = arms[seed]["rows"], plans[seed]
        old = screen.scoring_inputs(home / f"seed{seed}/arms" / name, name, plan, rows)
        nums = {s["takeID"]: i for i, s in enumerate(plan["takes"], 1)}
        for take in old:
            key = take["takeID"]
            label = f"{name}-{nums[key]}"
            voice, vector, digest = read(take, rows[key]["durationSeconds"], compare=label in ids)
            pilot[label] = (voice, vector)
            if label in ids:
                previous[label] = digest
    check(len(bank) == len(voices) == len({identity(x) for x in bank.values()}) == 48 and len(pilot) == 383
          and len(set(languages.values())) == 6 and set(Counter(languages.values()).values()) == {8})
    old_ranks = [_rank(v, x, bank, languages) for v, x in pilot.values()]
    rows = {r["id"]: r for r in report["rows"]}
    ranks, replays, identical, same_vectors = {}, 0, 0, 0
    for take in manifest["takes"]:
        key = take["takeID"]
        row = rows[key]
        voice, vector, digest = read(take, row["duration"], compare=True)
        if key in previous:
            replays += 1
            identical += int(previous.pop(key) == digest)
            same_vectors += int(pilot[key] == (voice, vector))
        current[key] = (voice, vector)
        rank = _rank(voice, vector, bank, languages)
        check(abs(rank["own"] - row["wholeSimilarity"]) < 1e-6)
        rank["supported"] = (((row.get("speaker") or {}).get("worstSupported")) or {}).get("similarity")
        ranks[key] = rank
    check(not previous and len(current.keys() & pilot.keys()) == replays == 13)
    summary = {"pilotDelivered": len(pilot), "delivered": len(current), "replayed": replays,
               "sameSpeakerAndASRPayloads": identical, "sameWholeEmbeddings": same_vectors,
               "pilotOwnFirst": sum(r["margin"] > 0 for r in old_ranks),
               "ownFirst": sum(r["margin"] > 0 for r in ranks.values()),
               "modeChanges": _contrasts(rule, current, ranks)}
    return summary, identity(cache.digests)


def _conflicts(layout: store.Layout, run: str, report: dict) -> dict:
    """The historical screen includes capped recognition. Only compare two usable outputs here."""
    path = layout.runs / run / "flags.json"
    check(store.sha256_file(path) == report["source"]["documentsSHA256"]["flags.json"])
    rows = {r["takeID"]: r for r in store.read_json(path)["takes"]}
    high = [rows[r["id"]] for r in report["rows"] if r["outcome"] == "generated"
            and r["usable"] == 2 and min(r["rates"]) >= screen.GROSS_ERROR_RATE]
    passed = [r for r in high if r["assessment"]["content.asr"]["decision"] == "pass"]
    return {"bothHighUsable": len(high), "contentPass": len(passed),
            "languageReportOnlyOnPass": sum(any(f["detector"] == "language.wrong" and f["level"] == "report-only"
                                                for f in r["flags"]) for r in passed)}


def _sources(layout: store.Layout, head: str, directory: str, session: str, run: str, references: str) -> tuple:
    study, rule, plans, arms, cells = isolation.design(layout, directory)
    home = multimodal.session_dir(layout, session)
    obs, manifest, digest = isolation._observe(layout, home, study, rule, cells, plans, arms, head, render=False)
    report = isolation._report(layout, run, references, rule, plans[40]["voices"], obs, manifest, digest)
    check(identity(store.read_json(home / "report.json")["report"]) == identity(report))
    summary, evidence = _embeddings(layout, directory, plans, arms, manifest, report, rule)
    conditioning = _conditioning(home, cells)
    summary.update(conditioning=conditioning, recognition=_conflicts(layout, run, report))
    return rule, report["rows"], manifest["takes"], summary, identity([report, evidence, conditioning])


def analyze(layout: store.Layout, directory: str, session: str, run: str, references: str,
            step: str, panel: str | None) -> dict:
    from qc import clone_panel

    check(step in ("plan", "blind", "fidelity", "identity", "report") and (step == "plan") == (panel is None))
    with locked(layout) as head:
        rule, rows, takes, summary, receipt = _sources(layout, head, directory, session, run, references)
        root = multimodal.session_dir(layout, panel) if panel is not None else None
        selected = clone_panel.select(rule, rows, takes)
        return {**summary, **clone_panel.study(root, selected, receipt, step)}
