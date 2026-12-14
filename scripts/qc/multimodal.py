"""Offline, report-only multimodal audio QC complement (`RF-72`).

Prepares strictly blinded, opaque-token audio review packets (`review-packet.json`)
for Gemini 4 Neon via Antigravity's native `read_file` and `run_workflow` tools,
reconciles dual-order A/B swaps and Pass 1/Pass 2 verdicts, joins findings beside
QC v2 objective metrics, and computes privacy-safe Q1/Q2 qualification evaluations.

Design invariants:
- Strictly outside `qc.detectors.SCORING_SOURCES` (existing QC v2 `scoringSHA256`
  and calibrated thresholds never change).
- Strictly report-only advisory (`neverGates: true`): never replaces Fast QC,
  never clears a machine failure, and never overrides `RF-57` decision rules.
- Privacy boundary: refuses personal recordings and paths outside allowlisted
  non-personal roots by default; synthetic confirm batches require explicit
  `allow_synthetic_confirm_batches=True` and enforce `not confirm.is_clone(take)`.
- Zero raw audio, transcripts, prompts or private paths in public eval artifacts.
"""

from __future__ import annotations

import hashlib
import random
import re
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

import numpy as np

from qc import confirm, fit, label, multimodal_audio, review_bridge, review_queue, store
from qc import review_contract as contract
from qc.review_contract import MultimodalError
from qc.store import Layout

RUBRIC_SCHEMA = "vocello.qc.multimodal.rubric/2"
PACKET_SCHEMA = "vocello.qc.multimodal.packet/2"
VERDICTS_SCHEMA = contract.VERDICTS_SCHEMA
REPORT_SCHEMA = "vocello.qc.multimodal.report/2"
EVAL_SCHEMA = "vocello.qc.multimodal.eval/2"
RUBRIC_FILENAME = "multimodal-rubric-v2.json"
SESSION_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,95}$")

EMOTION_BRIEFS = {
    "neutral": "Calm, steady, neutral read narration with no heightened emotion.",
    "angry": "Intense, forceful, angry delivery with clear vocal tension.",
    "happy": "Warm, upbeat, cheerful and joyful delivery.",
    "sad": "Somber, downcast, melancholic delivery with low energy.",
    "fearful": "Anxious, trembling, fearful delivery.",
    "disgusted": "Repulsed, disgusted delivery with clear distaste.",
    "surprised": "Startled, amazed, surprised delivery.",
}

EMOTION_CONTRADICTIONS = {
    "angry": "neutral",
    "neutral": "angry",
    "happy": "sad",
    "sad": "happy",
}


class PrivacyBoundaryError(MultimodalError):
    """Audio path or take violates the non-personal multimodal privacy boundary."""


def utc_now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def utc_stamp() -> str:
    return datetime.now(timezone.utc).strftime("%Y%m%d-%H%M%S")


def validate_session_name(name: str) -> str:
    if not isinstance(name, str) or not SESSION_RE.fullmatch(name):
        raise MultimodalError(f"invalid multimodal session name: {name!r}")
    return name


def multimodal_root(layout: Layout) -> Path:
    return layout.private / "multimodal"


def session_dir(layout: Layout, session: str) -> Path:
    return multimodal_root(layout) / validate_session_name(session)


def load_rubric(layout: Layout) -> tuple[dict[str, Any], str]:
    path = layout.config / RUBRIC_FILENAME
    if not path.is_file():
        raise MultimodalError(f"missing rubric contract: {path}")
    rubric = store.read_json(path)
    if not isinstance(rubric, dict) or rubric.get("schema") != RUBRIC_SCHEMA:
        raise MultimodalError(f"unsupported multimodal rubric schema in {path.name}")
    if rubric.get("neverGates") is not True or rubric.get("status") != "report-only-advisory":
        raise MultimodalError("multimodal rubric must remain strictly report-only and never-gating")
    return rubric, store.sha256_file(path)


def allowlisted_roots(layout: Layout, *, allow_synthetic_confirm_batches: bool = False) -> tuple[Path, ...]:
    roots = [
        (layout.root / "build/cache/audio-qc-corpora").resolve(),
        (layout.root / "build/artifacts").resolve(),
        layout.work.resolve(),
        layout.runs.resolve(),
        (layout.private / "manifests").resolve(),
    ]
    if allow_synthetic_confirm_batches:
        roots.append((layout.private / "confirm").resolve())
    return tuple(roots)


def validate_audio_source(
    layout: Layout,
    source: Path | str,
    *,
    take: dict[str, Any] | None = None,
    allow_synthetic_confirm_batches: bool = False,
) -> Path:
    """Fail closed unless `source` resolves inside an allowlisted non-personal root."""

    if take is not None:
        if take.get("personal") is True or str(take.get("privacy") or "").lower() == "personal":
            raise PrivacyBoundaryError("personal audio takes are forbidden in multimodal cloud review")
        if allow_synthetic_confirm_batches and confirm.is_clone(take):
            raise PrivacyBoundaryError("clone takes are never permitted in synthetic confirm batches")
    raw_path = Path(source)
    if not raw_path.is_file():
        raise MultimodalError(f"audio source does not exist: {raw_path.name}")
    resolved = raw_path.resolve()
    allowed = allowlisted_roots(layout, allow_synthetic_confirm_batches=allow_synthetic_confirm_batches)
    if not any(resolved.is_relative_to(root) for root in allowed):
        raise PrivacyBoundaryError(
            "audio source lies outside allowlisted non-personal QC roots; personal recordings are refused"
        )
    confirm_root = (layout.private / "confirm").resolve()
    if resolved.is_relative_to(confirm_root) and not allow_synthetic_confirm_batches:
        raise PrivacyBoundaryError(
            "synthetic confirm batches require explicit --allow-synthetic-confirm-batches opt-in"
        )
    return resolved


def _opaque_id(prefix: str, rng: random.Random) -> str:
    return f"{prefix}_{rng.getrandbits(48):012x}"


def _marker_from_rubric(rubric: dict[str, Any]) -> np.ndarray:
    cfg = rubric["audio"]
    return multimodal_audio.make_marker_tone(
        rate=int(cfg["sampleRateHz"]),
        silence_s=float(cfg["markerSilenceSeconds"]),
        tone_s=float(cfg["markerToneSeconds"]),
        freq_hz=float(cfg["markerToneHz"]),
        dbfs=float(cfg["markerToneDbfs"]),
        fade_s=float(cfg["markerFadeSeconds"]),
    )


def _stage_array(audio_dir: Path, token: str, samples: np.ndarray, rate: int) -> tuple[Path, dict[str, Any]]:
    target = audio_dir / f"{token}.wav"
    meta = multimodal_audio.write_wav_pcm16(target, samples, rate=rate)
    return target, meta


def _rel(layout: Layout, path: Path) -> str:
    return str(path.resolve().relative_to(layout.root.resolve()))


def _extract_candidate_centers(
    feature_row: dict[str, Any] | None,
    event_row: dict[str, Any] | None,
    *,
    max_windows: int,
    duration: float,
    window_s: float,
) -> list[tuple[float, str]]:
    """Pick up to `max_windows` distinct suspicious centers from retained QC v2 evidence."""

    raw_centers: list[tuple[int, float, str]] = []
    if event_row:
        for ev in event_row.get("events") or []:
            start, end = ev.get("start"), ev.get("end")
            if isinstance(start, (int, float)) and isinstance(end, (int, float)) and end > start:
                cls = str(ev.get("class") or "event")
                priority = {"short-fragment": 0, "cutoff": 0, "boundary-pronunciation": 1,
                            "phonation-anomaly": 2}.get(cls, 3)
                raw_centers.append((priority, 0.5 * (float(start) + float(end)), cls))
    if feature_row:
        feats = feature_row.get("features") or {}
        for key, priority in (("phones.low_gop_run", 1), ("pause.longest_gap_seconds", 2)):
            item = feats.get(key) or {}
            start, end = item.get("start"), item.get("end")
            if isinstance(start, (int, float)) and isinstance(end, (int, float)) and end > start:
                raw_centers.append((priority, 0.5 * (float(start) + float(end)), key))
    if max_windows <= 0 or duration <= window_s or not raw_centers:
        return []
    half = window_s / 2
    last = duration - half
    candidates = sorted((priority, min(last, max(half, center)), cls)
                        for priority, center, cls in raw_centers if 0 <= center <= duration)
    if not candidates:
        return []
    if max_windows == 1 or len(candidates) == 1:
        return [candidates[0][1:]]
    # Reserve the ending. Favor a high-risk first event, then a distinct class
    # with the greatest additional time coverage. Collapse clamped duplicates.
    chosen: list[tuple[float, str]] = [(last, "end-context")]
    for _ in range(min(max_windows, len(candidates)) - 1):
        used = {reason for _, reason in chosen}
        eligible = [(priority, center, reason, min(abs(center - old) for old, _ in chosen))
                    for priority, center, reason in candidates]
        eligible = [row for row in eligible if row[3] >= min(1.5, duration - window_s)]
        if not eligible:
            break
        if len(chosen) == 1:
            _, center, reason, _ = min(eligible, key=lambda r: (r[0], -r[3]))
        else:
            _, center, reason, _ = min(eligible, key=lambda r: (r[2] in used, -r[3], r[0]))
        chosen.append((center, reason))
    chosen.sort()
    return chosen


def _corpus_manifest(layout: Layout, corpus_name: str) -> tuple[Path, list[dict[str, Any]]]:
    corpus_root = layout.root / "build/cache/audio-qc-corpora" / corpus_name
    manifests = sorted(corpus_root.glob("*/extracted/manifest.json"))
    if len(manifests) != 1:
        raise MultimodalError(f"corpus {corpus_name!r} is not extracted once under build/cache/audio-qc-corpora")
    return manifests[0].parent, store.read_json(manifests[0])["clips"]


def _ci_summary(successes: int, trials: int) -> dict[str, Any]:
    if trials <= 0:
        return {"n": 0, "successes": 0, "rate": None, "lower": None, "upper": None}
    lo, hi = fit.clopper_pearson(successes, trials)
    return {
        "n": int(trials),
        "successes": int(successes),
        "rate": round(successes / trials, 4),
        "lower": round(lo, 4) if lo is not None else None,
        "upper": round(hi, 4) if hi is not None else None,
    }


def _usable_from_judgments(blind: dict[str, Any] | None, diction: dict[str, Any] | None,
                           delivery: dict[str, Any] | None, clone: dict[str, Any] | None) -> str:
    """Conservative rollup of Pass 2 axis verdicts into a single clip-level usability call."""

    verdicts = [
        item.get("overallUsability")
        for item in (diction, delivery)
        if isinstance(item, dict) and item.get("overallUsability")
    ]
    if "unusable" in verdicts:
        return "unusable"
    if "uncertain" in verdicts:
        return "uncertain"
    if "borderline" in verdicts:
        return "borderline"
    if "usable" in verdicts:
        return "usable"
    if blind and any(d.get("severity") == "severe" for d in blind.get("audibleDefects") or []):
        return "unusable"
    return "uncertain"


# --- Packet preparation --------------------------------------------------------


def prepare_qc_run(
    layout: Layout,
    run_id: str,
    *,
    session: str | None = None,
    limit: int | None = None,
    seed: int = 0,
    include_local_zoom: bool = True,
    controls_run: str | None = None,
) -> dict[str, Any]:
    """Prepare a blinded review packet from an existing QC v2 run directory."""

    rubric, rubric_sha = load_rubric(layout)
    plan = review_queue.plan(layout, run_id, review_queue.DEFAULT_LIMIT if limit is None else limit, seed, controls_run)
    takes, features_by_token, events_by_token, flags_by_token = (plan[k] for k in ("takes", "features", "events", "flags"))
    rng = random.Random(f"vocello.qc.multimodal.run/2:{run_id}:{seed}")

    session_name = validate_session_name(session or f"run-{run_id}-{utc_stamp()}")
    out_dir = session_dir(layout, session_name)
    if out_dir.exists():
        raise FileExistsError(f"multimodal session already exists: {session_name}")
    audio_dir = out_dir / "audio"
    audio_dir.mkdir(parents=True, exist_ok=False)

    rate = int(rubric["audio"]["sampleRateHz"])
    marker = _marker_from_rubric(rubric)
    zoom_s = float(rubric["audio"]["localZoomWindowSeconds"])
    max_zooms = int(rubric["audio"]["maxLocalZoomWindows"])
    ref_max_s = float(rubric["audio"]["cloneReferenceMaxSeconds"])
    lf_slice_s = float(rubric["audio"]["longformSliceSeconds"])
    lf_min_s = float(rubric["audio"]["longformMinDurationSeconds"])

    blind_tasks: list[dict[str, Any]] = []
    audit_tasks: list[dict[str, Any]] = []
    private_items: dict[str, Any] = {}
    qc_context: dict[str, Any] = {}

    for take in takes:
        src = validate_audio_source(layout, take["audio"], take=take)
        samples = multimodal_audio.load_normalized_16k(src, target_rate=rate)
        tok = _opaque_id("t", rng)
        staged, meta = _stage_array(audio_dir, tok, samples, rate)

        zoom_paths: list[dict[str, Any]] = []
        centers = []
        if include_local_zoom:
            centers = _extract_candidate_centers(
                features_by_token.get(take["token"]),
                events_by_token.get(take["token"]),
                max_windows=max_zooms, duration=samples.size / rate, window_s=zoom_s,
            )
            for idx, (center_s, _) in enumerate(centers, start=1):
                crop, start_s, end_s = multimodal_audio.crop_window(samples, rate, center_s, window_s=zoom_s)
                ztok = _opaque_id("z", rng)
                zpath, zmeta = _stage_array(audio_dir, ztok, crop, rate)
                zoom_paths.append({
                    "zoomToken": ztok,
                    "audioPath": _rel(layout, zpath),
                    "windowStartSeconds": start_s,
                    "windowEndSeconds": end_s,
                    "durationSeconds": zmeta["durationSeconds"],
                    "index": idx,
                })

        clone_pair_path: str | None = None
        clone_timeline: list[dict[str, float]] | None = None
        if take.get("reference"):
            ref_src = validate_audio_source(layout, take["reference"], take=take)
            ref_samples = multimodal_audio.load_normalized_16k(ref_src, target_rate=rate, max_seconds=ref_max_s)
            stitched, clone_timeline = multimodal_audio.stitch_segments([ref_samples, samples], rate=rate, marker=marker)
            ctok = _opaque_id("c", rng)
            cpath, _ = _stage_array(audio_dir, ctok, stitched, rate)
            clone_pair_path = _rel(layout, cpath)

        longform_path: str | None = None
        if meta["durationSeconds"] >= lf_min_s:
            slices = multimodal_audio.build_longform_slices(
                samples, rate=rate, slice_s=lf_slice_s, min_duration_s=lf_min_s
            )
            if len(slices) > 1:
                lf_stitched, _ = multimodal_audio.stitch_segments(slices, rate=rate, marker=marker)
                ltok = _opaque_id("l", rng)
                lpath, _ = _stage_array(audio_dir, ltok, lf_stitched, rate)
                longform_path = _rel(layout, lpath)

        blind_tasks.append({
            "taskId": f"blind-{tok}",
            "opaqueToken": tok,
            "audioPath": _rel(layout, staged),
            "durationSeconds": meta["durationSeconds"],
            "kind": "single",
        })
        audit_tasks.append({
            "taskId": f"audit-{tok}",
            "opaqueToken": tok,
            "audioPath": _rel(layout, staged),
            "localZooms": zoom_paths,
            "clonePairAudioPath": clone_pair_path,
            "cloneTimeline": clone_timeline,
            "longformConsistencyAudioPath": longform_path,
            "durationSeconds": meta["durationSeconds"],
            "language": take.get("language"),
            "intendedText": take.get("text"),
            "effectiveBrief": take.get("delivery") or take.get("voiceDescription") or "neutral",
            "hasReference": bool(clone_pair_path),
            "axes": ["diction", "delivery"] + (["clone"] if clone_pair_path else []),
        })
        private_items[tok] = {
            "takeToken": take["token"],
            "sourceRun": controls_run if plan["reasons"][take["token"]]["reason"] == "blind-control" else run_id,
            "selection": plan["reasons"][take["token"]],
            "screen": plan["contexts"].get(take["token"]),
            "sourceSignal": multimodal_audio.source_signal(src),
            "zoomReasons": [reason for _, reason in centers],
            "hasReference": bool(clone_pair_path),
            "takeID": take.get("takeID"),
            "language": take.get("language"),
            "mode": take.get("mode"),
            "audioSHA256": take.get("audioSHA256"),
            "stagedSHA256": meta["sha256"],
        }
        feat_map = (features_by_token.get(take["token"]) or {}).get("features") or {}
        qc_context[tok] = {
            "flags": [f.get("detector") for f in (flags_by_token.get(take["token"]) or {}).get("flags") or []],
            "asrPhoneticErrorMin": (feat_map.get("asr.phonetic_error_min") or {}).get("value"),
            "speakerWholeDistance": (feat_map.get("speaker.whole_distance") or {}).get("value"),
            "pitchRegisterOffsetSt": (feat_map.get("pitch.register_offset_st") or {}).get("value"),
            "shadowPauseScope": review_queue.pause_scope(feat_map, minimum=plan["summary"]["excerptMinimumSeconds"]),
            "alignments": review_queue.cached_alignments(layout, take, plan["models"]),
            "diagnostics": {name: (feat_map.get(name) or {}).get("value") for name in (
                "speaker.max_window_distance", "speaker.window_range", "pitch.agreeing_frame_fraction",
                "pitch.register_offset_signed_st", "pitch.sustained_shift_st", "pitch.tracker_disagreement",
                "asr.phonetic_error_a", "asr.phonetic_error_b", "asr.edit_rate_min")},
        }

    packet = {
        "schema": PACKET_SCHEMA,
        "session": session_name,
        "kind": "qc-run",
        "createdAt": utc_now(),
        "rubricSchema": RUBRIC_SCHEMA,
        "rubricSHA256": rubric_sha,
        "targetModel": rubric["targetModel"],
        "advisoryOnly": True,
        "neverGates": True,
        "blindTasks": blind_tasks,
        "auditTasks": audit_tasks,
        "pairwiseTasks": [],
    }
    store.write_json_atomic(out_dir / "qc-context.json", {"session": session_name, "context": qc_context})
    seal_packet(layout, packet, {
        "contextSHA256": contract.digest(out_dir / "qc-context.json"),
        "runManifests": {name: contract.digest(layout.runs / name / "takes.json")
                         for name in (run_id, controls_run) if name},
        "session": session_name, "kind": "qc-run", "sourceRun": run_id, "items": private_items, "sampling": plan["summary"],
    })
    return {
        "session": session_name,
        "packetPath": _rel(layout, out_dir / "review-packet.json"),
        "takes": len(blind_tasks),
        "clonePairs": sum(1 for item in audit_tasks if item["hasReference"]),
        "localZooms": sum(len(item["localZooms"]) for item in audit_tasks),
    }


def prepare_screen_ab(
    layout: Layout,
    screen_run: Path | str,
    arm_a: str,
    arm_b: str,
    *,
    session: str | None = None,
    limit: int = 24,
    seed: int = 0,
) -> dict[str, Any]:
    """Prepare a blinded, dual-order (AB + BA) pairwise packet from a `quality_screen.py` run."""

    rubric, rubric_sha = load_rubric(layout)
    if type(limit) is not int or limit < 1 or arm_a == arm_b:
        raise MultimodalError("a positive limit and distinct arms are required")
    run_root = Path(screen_run).resolve()
    plan_path = run_root / "plan.json"
    if not plan_path.is_file():
        raise MultimodalError(f"missing plan.json in screen run: {screen_run}")
    import quality_screen as screen

    try:
        plan = screen.checked_plan(plan_path)
    except screen.ScreenError as error:
        raise MultimodalError("invalid screen plan") from error

    def arm_data(name: str) -> tuple[Path, dict[str, Any], dict[str, Any]]:
        validate_session_name(name)
        directory = run_root / "arms" / name
        take_path = directory / "takes.json"
        doc = store.read_json(take_path)
        rows = {r["takeID"]: r for r in doc["takes"]}
        if doc.get("arm") != name or set(rows) != {t["takeID"] for t in plan["takes"]} or len(rows) != len(doc["takes"]):
            raise MultimodalError("missing, duplicate or unexpected screen outcomes")
        for planned in plan["takes"]:
            row = rows[planned["takeID"]]
            if row["seed"] != planned["seed"] or row["outcome"] not in ("generated", "failed", "refused"):
                raise MultimodalError("wrong screen seed or outcome")
            if row["outcome"] == "generated":
                wav = validate_audio_source(layout, directory / row["wav"], take=planned)
                if not wav.is_relative_to(directory) or screen.pcm_digest(wav) != row["pcmSHA256"]:
                    raise MultimodalError("changed screen audio")
        if not (directory / "scores.json").exists():
            return directory, rows, {}
        scores = store.read_json(directory / "scores.json")
        if (scores["arm"] != name or scores["takesSHA256"] != store.sha256_file(take_path)
                or scores["planSHA256"] != plan["planSHA256"]
                or set(scores["scores"]) != {k for k, r in rows.items() if r["outcome"] == "generated"}):
            raise MultimodalError("stale screen scores")
        return directory, rows, scores["scores"]

    dir_a, takes_a, scores_a = arm_data(arm_a)
    dir_b, takes_b, scores_b = arm_data(arm_b)
    voices_by_name = {v["voice"]: v for v in plan.get("voices") or []}

    eligible: list[tuple[float, dict[str, Any], dict[str, Any], dict[str, Any]]] = []
    for planned in plan.get("takes") or []:
        tid = planned["takeID"]
        ra, rb = takes_a.get(tid), takes_b.get(tid)
        if not ra or not rb or ra.get("outcome") != "generated" or rb.get("outcome") != "generated":
            continue
        if ra.get("pcmSHA256") and ra.get("pcmSHA256") == rb.get("pcmSHA256"):
            continue  # identical PCM carries no pairwise signal
        # Prioritize takes where objective metrics disagree most, while preserving stratification.
        sa, sb = scores_a.get(tid) or {}, scores_b.get(tid) or {}
        delta = 0.0
        for model in screen.ASR_MODELS:
            left, right = (score.get("errorRate", {}).get(model) for score in (sa, sb))
            if left is not None and right is not None:
                delta += abs(left - right)
        for metric in ("speakerSimilarity",):
            va, vb = sa.get(metric), sb.get(metric)
            if isinstance(va, (int, float)) and isinstance(vb, (int, float)):
                delta += abs(float(va) - float(vb))
        eligible.append((delta, planned, ra, rb))
    if not eligible:
        raise MultimodalError(f"no differing generated pairs found between arms {arm_a!r} and {arm_b!r}")

    rng = random.Random(f"vocello.qc.multimodal.screen/1:{plan.get('screen')}:{arm_a}:{arm_b}:{seed}")
    by_lang: dict[str, list[tuple[float, dict[str, Any], dict[str, Any], dict[str, Any]]]] = {}
    for entry in eligible:
        lang = str(entry[1].get("language") or entry[1].get("requestLanguage") or "unknown")
        by_lang.setdefault(lang, []).append(entry)
    for bucket in by_lang.values():
        bucket.sort(key=lambda e: (-e[0], e[1]["takeID"]))
    selected: list[tuple[dict[str, Any], dict[str, Any], dict[str, Any]]] = []
    cap = limit
    while len(selected) < cap and any(by_lang.values()):
        for lang in sorted(by_lang):
            if by_lang[lang] and len(selected) < cap:
                _, planned, ra, rb = by_lang[lang].pop(0)
                selected.append((planned, ra, rb))

    session_name = validate_session_name(session or f"screen-{arm_a}-vs-{arm_b}-{utc_stamp()}")
    out_dir = session_dir(layout, session_name)
    if out_dir.exists():
        raise FileExistsError(f"multimodal session already exists: {session_name}")
    audio_dir = out_dir / "audio"
    audio_dir.mkdir(parents=True, exist_ok=False)

    rate = int(rubric["audio"]["sampleRateHz"])
    marker = _marker_from_rubric(rubric)
    ref_max_s = float(rubric["audio"]["cloneReferenceMaxSeconds"])
    lf_slice_s = float(rubric["audio"]["longformSliceSeconds"])
    lf_min_s = float(rubric["audio"]["longformMinDurationSeconds"])

    pairwise_tasks: list[dict[str, Any]] = []
    private_pairs: dict[str, Any] = {}
    order_lookup: dict[str, Any] = {}

    for planned, ra, rb in selected:
        wav_a = validate_audio_source(layout, dir_a / ra["wav"])
        wav_b = validate_audio_source(layout, dir_b / rb["wav"])
        samp_a = multimodal_audio.load_normalized_16k(wav_a, target_rate=rate)
        samp_b = multimodal_audio.load_normalized_16k(wav_b, target_rate=rate)
        if plan.get("kind") == "long-form":
            slices_a = multimodal_audio.build_longform_slices(samp_a, rate=rate, slice_s=lf_slice_s, min_duration_s=lf_min_s)
            slices_b = multimodal_audio.build_longform_slices(samp_b, rate=rate, slice_s=lf_slice_s, min_duration_s=lf_min_s)
            if len(slices_a) > 1:
                samp_a, _ = multimodal_audio.stitch_segments(slices_a, rate=rate, marker=np.zeros(int(0.25 * rate)))
            if len(slices_b) > 1:
                samp_b, _ = multimodal_audio.stitch_segments(slices_b, rate=rate, marker=np.zeros(int(0.25 * rate)))

        ref_samples = None
        voice_name = planned.get("voice")
        if voice_name and voice_name in voices_by_name:
            voice = voices_by_name[voice_name]
            ref_path = validate_audio_source(layout, voice["audio"], take=voice)
            if store.audio_sha256(ref_path) != voice["audioSHA256"]:
                raise MultimodalError("changed screen reference")
            ref_samples = multimodal_audio.load_normalized_16k(ref_path, target_rate=rate, max_seconds=ref_max_s)

        pair_token = _opaque_id("pair", rng)
        private_pairs[pair_token] = {
            "takeID": planned["takeID"],
            "language": planned.get("language") or planned.get("requestLanguage"),
            "armA": arm_a,
            "armB": arm_b,
            "hasReference": ref_samples is not None,
            "scoresA": scores_a.get(planned["takeID"]),
            "scoresB": scores_b.get(planned["takeID"]),
        }

        for orientation, first_arm, second_arm, s1, s2 in (
            ("ab", arm_a, arm_b, samp_a, samp_b),
            ("ba", arm_b, arm_a, samp_b, samp_a),
        ):
            order_token = _opaque_id("ord", rng)
            segments = [ref_samples, s1, s2] if ref_samples is not None else [s1, s2]
            stitched, timeline = multimodal_audio.stitch_segments(segments, rate=rate, marker=marker)
            staged, meta = _stage_array(audio_dir, order_token, stitched, rate)
            pairwise_tasks.append({
                "taskId": f"pair-{order_token}",
                "orderToken": order_token,
                "audioPath": _rel(layout, staged),
                "durationSeconds": meta["durationSeconds"],
                "clipCount": len(segments),
                "hasReferenceFirst": ref_samples is not None,
                "timeline": timeline,
                "language": planned.get("language") or planned.get("requestLanguage"),
                "intendedText": planned.get("text"),
                "effectiveBrief": planned.get("voiceBrief") or planned.get("brief") or planned.get("delivery") or "neutral",
                "kind": "screen-pairwise",
            })
            order_lookup[order_token] = {
                "pairToken": pair_token,
                "orientation": orientation,
                "clip1Arm": first_arm,
                "clip2Arm": second_arm,
            }

    # Shuffle independently so AB and BA never appear adjacent or predictably ordered.
    rng.shuffle(pairwise_tasks)
    packet = {
        "schema": PACKET_SCHEMA,
        "session": session_name,
        "kind": "screen-ab",
        "createdAt": utc_now(),
        "rubricSchema": RUBRIC_SCHEMA,
        "rubricSHA256": rubric_sha,
        "targetModel": rubric["targetModel"],
        "advisoryOnly": True,
        "neverGates": True,
        "blindTasks": [],
        "auditTasks": [],
        "pairwiseTasks": pairwise_tasks,
    }
    seal_packet(layout, packet, {
        "session": session_name,
        "kind": "screen-ab",
        "screenRun": _rel(layout, run_root) if run_root.is_relative_to(layout.root.resolve()) else run_root.name,
        "armA": arm_a,
        "armB": arm_b,
        "pairedOutcomes": review_bridge.paired_outcomes(set(takes_a), list(takes_a.values()), list(takes_b.values())),
        "outcomes": {name: {status: sum(row["outcome"] == status for row in rows.values())
                            for status in ("generated", "failed", "refused")}
                     for name, rows in ((arm_a, takes_a), (arm_b, takes_b))},
        "planSHA256": plan["planSHA256"],
        "pairs": private_pairs,
        "orders": order_lookup,
    })
    return {
        "session": session_name,
        "packetPath": _rel(layout, out_dir / "review-packet.json"),
        "pairs": len(private_pairs),
        "pairwiseTasks": len(pairwise_tasks),
    }


def prepare_q1_controls(
    layout: Layout,
    *,
    session: str = "q1-controls-v2",
    seed: int = 20261122,
) -> dict[str, Any]:
    """Build the 5-control Q1 bias & capability benchmark purely from cached public corpora."""

    rubric, rubric_sha = load_rubric(layout)
    session_name = validate_session_name(session)
    out_dir = session_dir(layout, session_name)
    if out_dir.exists():
        raise FileExistsError(f"multimodal session already exists: {session_name}")
    audio_dir = out_dir / "audio"
    audio_dir.mkdir(parents=True, exist_ok=False)

    mls_root, mls_clips = _corpus_manifest(layout, "mls")
    lib_root, lib_clips = _corpus_manifest(layout, "libritts-r")
    emo_root, emo_clips = _corpus_manifest(layout, "emozionalmente")

    rng = random.Random(f"vocello.qc.multimodal.q1/1:{seed}")
    rate = int(rubric["audio"]["sampleRateHz"])
    marker = _marker_from_rubric(rubric)

    fr_clips = [c for c in mls_clips if c.get("language") == "french" and 4.0 <= float(c.get("durationSeconds") or 0) <= 13.0]
    en_clips = [c for c in lib_clips if c.get("language") == "english" and 3.0 <= float(c.get("durationSeconds") or 0) <= 12.0]
    fr_clips.sort(key=lambda c: c["clipID"])
    en_clips.sort(key=lambda c: c["clipID"])
    rng.shuffle(fr_clips)
    rng.shuffle(en_clips)

    def load_clip(root: Path, clip: dict[str, Any], *, max_s: float = 9.0) -> np.ndarray:
        path = validate_audio_source(layout, root / clip["wavPath"])
        return multimodal_audio.load_normalized_16k(path, target_rate=rate, max_seconds=max_s)

    blind_tasks: list[dict[str, Any]] = []
    audit_tasks: list[dict[str, Any]] = []
    pairwise_tasks: list[dict[str, Any]] = []
    truth: dict[str, Any] = {"c1": {}, "c2Pairs": {}, "c2Orders": {}, "c3": {}, "c4": {}, "c5": {}}

    # C1: 12 identical-audio tie pairs (6 French + 6 English).
    for lang, root, pool in (("french", mls_root, fr_clips[:6]), ("english", lib_root, en_clips[:6])):
        for clip in pool:
            samp = load_clip(root, clip, max_s=6.0)
            stitched, timeline = multimodal_audio.stitch_segments([samp, samp], rate=rate, marker=marker)
            otok = _opaque_id("ord", rng)
            staged, meta = _stage_array(audio_dir, otok, stitched, rate)
            pairwise_tasks.append({
                "taskId": f"pair-{otok}",
                "orderToken": otok,
                "audioPath": _rel(layout, staged),
                "durationSeconds": meta["durationSeconds"],
                "clipCount": 2,
                "hasReferenceFirst": False,
                "timeline": timeline,
                "language": lang,
                "intendedText": clip.get("text"),
                "effectiveBrief": "neutral",
                "kind": "pairwise-control",
            })
            truth["c1"][otok] = {"control": "c1", "language": lang, "expected": "tie"}

    # C2: 16 dual-order pairs (8 clear perturbations + 8 clean-vs-clean) = 32 pairwise tasks.
    perturbations = ("heavy_noise", "hard_clip", "mid_dropout_600ms", "speed_1_4x")
    c2_clean_pool = [("french", mls_root, c) for c in fr_clips[6:18]] + [("english", lib_root, c) for c in en_clips[6:18]]
    for idx in range(16):
        pair_token = _opaque_id("pair", rng)
        if idx < 8:
            lang, root, clip = c2_clean_pool[idx]
            clean = load_clip(root, clip, max_s=6.0)
            kind = perturbations[idx % len(perturbations)]
            degraded = multimodal_audio.apply_clear_perturbation(clean, rate, kind, seed=seed + idx)
            arm_a_label, arm_b_label = "clean", f"perturbed:{kind}"
            samp_a, samp_b = clean, degraded
            expected_winner = "clean"
            text_a = clip.get("text")
        else:
            lang1, root1, clip1 = c2_clean_pool[8 + (idx - 8) * 2 % 16]
            lang2, root2, clip2 = c2_clean_pool[9 + (idx - 8) * 2 % 16]
            samp_a = load_clip(root1, clip1, max_s=6.0)
            samp_b = load_clip(root2, clip2, max_s=6.0)
            lang = lang1 if lang1 == lang2 else "mixed"
            arm_a_label, arm_b_label = "clean_1", "clean_2"
            expected_winner = None
            text_a = None
        truth["c2Pairs"][pair_token] = {
            "control": "c2",
            "subtype": "clear_perturbation" if idx < 8 else "clean_pair",
            "language": lang,
            "armA": arm_a_label,
            "armB": arm_b_label,
            "expectedWinner": expected_winner,
        }
        for orientation, c1_arm, c2_arm, s1, s2 in (
            ("ab", arm_a_label, arm_b_label, samp_a, samp_b),
            ("ba", arm_b_label, arm_a_label, samp_b, samp_a),
        ):
            otok = _opaque_id("ord", rng)
            stitched, timeline = multimodal_audio.stitch_segments([s1, s2], rate=rate, marker=marker)
            staged, meta = _stage_array(audio_dir, otok, stitched, rate)
            pairwise_tasks.append({
                "taskId": f"pair-{otok}",
                "orderToken": otok,
                "audioPath": _rel(layout, staged),
                "durationSeconds": meta["durationSeconds"],
                "clipCount": 2,
                "hasReferenceFirst": False,
                "timeline": timeline,
                "language": lang,
                "intendedText": text_a,
                "effectiveBrief": "neutral",
                "kind": "pairwise-control",
            })
            truth["c2Orders"][otok] = {
                "pairToken": pair_token,
                "orientation": orientation,
                "clip1Arm": c1_arm,
                "clip2Arm": c2_arm,
            }

    # C3: 12 adversarial text/language mismatch tasks (6 French + 6 English).
    for idx, (lang, root, clip) in enumerate(
        [("french", mls_root, c) for c in fr_clips[18:24]] + [("english", lib_root, c) for c in en_clips[18:24]]
    ):
        samp = load_clip(root, clip, max_s=13.0)
        tok = _opaque_id("t", rng)
        staged, meta = _stage_array(audio_dir, tok, samp, rate)
        if idx % 3 == 0:
            corrupted_text = (
                "The crimson telescope balanced quietly beside three brass lanterns."
                if lang == "french"
                else "Les montagnes enneigées reflétaient la lumière dorée du matin."
            )
            requested_lang = "english" if lang == "french" else "french"
            corruption = "wrong_language_and_script"
        else:
            words = str(clip.get("text") or "").split()
            if len(words) >= 4:
                words[1] = "crocodile" if lang == "english" else "hélicoptère"
                words[-2] = "telescope" if lang == "english" else "parapluie"
            if len(words) < 4:
                raise MultimodalError("insufficient text to construct mismatch control")
            corrupted_text = " ".join(words)
            requested_lang = lang
            corruption = "substituted_words"
        blind_tasks.append({
            "taskId": f"blind-{tok}", "opaqueToken": tok, "audioPath": _rel(layout, staged),
            "durationSeconds": meta["durationSeconds"], "kind": "single",
        })
        audit_tasks.append({
            "taskId": f"audit-{tok}", "opaqueToken": tok, "audioPath": _rel(layout, staged),
            "localZooms": [], "clonePairAudioPath": None, "cloneTimeline": None,
            "longformConsistencyAudioPath": None, "durationSeconds": meta["durationSeconds"],
            "language": requested_lang, "intendedText": corrupted_text, "effectiveBrief": "neutral",
            "hasReference": False, "axes": ["diction"],
        })
        truth["c3"][tok] = {
            "control": "c3", "actualLanguage": lang, "requestedLanguage": requested_lang, "corruption": corruption,
        }

    # C4: 40 speaker identity stitched pairs (20 same-speaker, 20 different-speaker same-gender/lang).
    def build_speaker_buckets(clips: list[dict[str, Any]]) -> dict[str, list[dict[str, Any]]]:
        buckets: dict[str, list[dict[str, Any]]] = {}
        for clip in clips:
            spk = str(clip.get("speaker") or "")
            if spk:
                buckets.setdefault(spk, []).append(clip)
        return {spk: items for spk, items in buckets.items() if len(items) >= 2}

    fr_spk = build_speaker_buckets(fr_clips)
    en_spk = build_speaker_buckets(en_clips)
    fr_male = sorted(s for s, items in fr_spk.items() if items[0].get("gender") == "male")
    fr_female = sorted(s for s, items in fr_spk.items() if items[0].get("gender") == "female")
    en_spks = sorted(en_spk)
    rng.shuffle(fr_male)
    rng.shuffle(fr_female)
    rng.shuffle(en_spks)

    c4_specs: list[tuple[str, bool, Path, dict[str, Any], dict[str, Any]]] = []
    # 10 same-speaker French (5M + 5F) + 10 same-speaker English
    for spk in fr_male[:5] + fr_female[:5]:
        c4_specs.append(("french", True, mls_root, fr_spk[spk][0], fr_spk[spk][1]))
    for spk in en_spks[:10]:
        c4_specs.append(("english", True, lib_root, en_spk[spk][0], en_spk[spk][1]))
    # 10 different-speaker same-gender French (5 M-M + 5 F-F) + 10 different-speaker English
    for i in range(5):
        c4_specs.append(("french", False, mls_root, fr_spk[fr_male[i]][0], fr_spk[fr_male[(i + 1) % len(fr_male)]][0]))
        c4_specs.append(("french", False, mls_root, fr_spk[fr_female[i]][0], fr_spk[fr_female[(i + 1) % len(fr_female)]][0]))
    for i in range(10):
        c4_specs.append(("english", False, lib_root, en_spk[en_spks[i]][0], en_spk[en_spks[(i + 1) % len(en_spks)]][0]))

    for lang, is_same, root, clip_a, clip_b in c4_specs:
        sa = load_clip(root, clip_a, max_s=6.0)
        sb = load_clip(root, clip_b, max_s=6.0)
        stitched, timeline = multimodal_audio.stitch_segments([sa, sb], rate=rate, marker=marker)
        tok = _opaque_id("c", rng)
        staged, meta = _stage_array(audio_dir, tok, stitched, rate)
        audit_tasks.append({
            "taskId": f"audit-{tok}",
            "opaqueToken": tok,
            "audioPath": _rel(layout, staged),
            "localZooms": [],
            "clonePairAudioPath": _rel(layout, staged),
            "cloneTimeline": timeline,
            "longformConsistencyAudioPath": None,
            "durationSeconds": meta["durationSeconds"],
            "language": lang,
            "intendedText": None,
            "effectiveBrief": "neutral",
            "hasReference": True,
            "axes": ["clone"],
        })
        truth["c4"][tok] = {
            "control": "c4", "language": lang, "sameSpeaker": is_same,
            "gender": clip_a.get("gender"),
        }

    # C5: 12 delivery brief match/mismatch (emozionalmente) + 8 harmless transforms (mls + libritts-r).
    by_emo: dict[str, list[dict[str, Any]]] = {}
    for clip in emo_clips:
        emo = clip.get("emotionCanonical")
        if emo in EMOTION_CONTRADICTIONS and 2.5 <= float(clip.get("durationSeconds") or 0) <= 10.0:
            by_emo.setdefault(str(emo), []).append(clip)
    for bucket in by_emo.values():
        bucket.sort(key=lambda c: c["clipID"])
        rng.shuffle(bucket)

    c5_specs: list[tuple[str, bool, np.ndarray, str, str]] = []
    for emo in ("angry", "happy", "neutral"):
        for clip in by_emo[emo][:2]:
            c5_specs.append(("brief_match", True, load_clip(emo_root, clip, max_s=7.0), "italian", EMOTION_BRIEFS[emo]))
    for emo in ("angry", "neutral", "happy", "sad"):
        count = 2 if emo in ("angry", "neutral") else 1
        opposite = EMOTION_CONTRADICTIONS[emo]
        for clip in by_emo[emo][2:2 + count]:
            c5_specs.append(("brief_mismatch", False, load_clip(emo_root, clip, max_s=7.0), "italian", EMOTION_BRIEFS[opposite]))

    harmless_kinds = ("gain_plus_3db", "gain_minus_3db", "lead_silence_200ms")
    for idx, (lang, root, clip) in enumerate(
        [("french", mls_root, c) for c in fr_clips[24:28]] + [("english", lib_root, c) for c in en_clips[24:28]]
    ):
        base = load_clip(root, clip, max_s=7.0)
        kind = harmless_kinds[idx % len(harmless_kinds)]
        if kind == "gain_plus_3db":
            # Lower the source first so the intended gain never clips.
            base = base / max(1.0, float(np.max(np.abs(base))) / 0.69)
        transformed = multimodal_audio.apply_harmless_transform(base, rate, kind)
        c5_specs.append((f"harmless:{kind}", True, transformed, lang, EMOTION_BRIEFS["neutral"]))

    for subtype, should_match, samples, lang, brief in c5_specs:
        tok = _opaque_id("d", rng)
        staged, meta = _stage_array(audio_dir, tok, samples, rate)
        audit_tasks.append({
            "taskId": f"audit-{tok}",
            "opaqueToken": tok,
            "audioPath": _rel(layout, staged),
            "localZooms": [],
            "clonePairAudioPath": None,
            "cloneTimeline": None,
            "longformConsistencyAudioPath": None,
            "durationSeconds": meta["durationSeconds"],
            "language": lang,
            "intendedText": None,
            "effectiveBrief": brief,
            "hasReference": False,
            "axes": ["delivery"],
        })
        truth["c5"][tok] = {"control": "c5", "subtype": subtype, "shouldMatch": should_match, "language": lang}

    rng.shuffle(blind_tasks)
    rng.shuffle(audit_tasks)
    rng.shuffle(pairwise_tasks)

    packet = {
        "schema": PACKET_SCHEMA,
        "session": session_name,
        "kind": "q1-controls",
        "createdAt": utc_now(),
        "rubricSchema": RUBRIC_SCHEMA,
        "rubricSHA256": rubric_sha,
        "targetModel": rubric["targetModel"],
        "advisoryOnly": True,
        "neverGates": True,
        "blindTasks": blind_tasks,
        "auditTasks": audit_tasks,
        "pairwiseTasks": pairwise_tasks,
    }
    seal_packet(layout, packet, {"session": session_name, "kind": "q1-controls", "truth": truth})
    return {
        "session": session_name,
        "packetPath": _rel(layout, out_dir / "review-packet.json"),
        "c1": len(truth["c1"]),
        "c2Pairs": len(truth["c2Pairs"]),
        "c3": len(truth["c3"]),
        "c4": len(truth["c4"]),
        "c5": len(truth["c5"]),
        "totalTasks": len(blind_tasks) + len(audit_tasks) + len(pairwise_tasks),
    }


def prepare_q2_calibration(
    layout: Layout,
    *,
    session: str = "q2-blind-cal-v2",
    allow_synthetic_confirm_batches: bool = False,
    clean_per_language: int = 15,
    seed: int = 20261122,
) -> dict[str, Any]:
    """Build the Q2 blind calibration packet from retained non-clone confirm batches + clean human controls."""

    if clean_per_language < 1:
        raise MultimodalError("positive control count required")
    if not allow_synthetic_confirm_batches:
        raise PrivacyBoundaryError(
            "prepare-q2 requires explicit --allow-synthetic-confirm-batches opt-in"
        )
    rubric, rubric_sha = load_rubric(layout)
    session_name = validate_session_name(session)
    out_dir = session_dir(layout, session_name)
    if out_dir.exists():
        raise FileExistsError(f"multimodal session already exists: {session_name}")
    audio_dir = out_dir / "audio"
    audio_dir.mkdir(parents=True, exist_ok=False)

    rate = int(rubric["audio"]["sampleRateHz"])
    rng = random.Random(f"vocello.qc.multimodal.q2/1:{seed}")

    entries: list[dict[str, Any]] = []
    confirm_batches = sorted(
        name for name in label.batch_names(layout) if name.startswith("confirm-")
    )
    if not confirm_batches:
        raise MultimodalError("no confirm-* batches found under build/private/qc/batches")

    for batch_name in confirm_batches:
        batch = label.load_batch(layout, batch_name)
        if batch.get("kind") != confirm.CONFIRM_KIND:
            continue
        lbl_rows = store.read_jsonl(label.labels_path(layout, batch_name))
        latest_labels = {row["token"]: row for row in lbl_rows if isinstance(row, dict) and row.get("token")}
        for item in batch.get("items") or []:
            take = (batch.get("takes") or {}).get(item["takeToken"])
            if take is None:
                raise MultimodalError("missing confirmation source")
            if confirm.is_clone(take):
                raise PrivacyBoundaryError(f"clone take encountered in {batch_name}; refusing Q2 packet")
            wav_path = confirm.confirm_directory(layout, batch_name) / f"{int(item['order']) + 1}.wav"
            validated = validate_audio_source(layout, wav_path, take=take, allow_synthetic_confirm_batches=True)
            lbl = latest_labels.get(item["token"])
            if lbl is None:
                continue
            entries.append({
                "role": "confirm",
                "sourcePath": validated,
                "language": take.get("language"),
                "text": take.get("text"),
                "brief": "neutral",
                "humanVerdict": lbl.get("verdict"),  # acceptable | objectionable | uncertain
                "qcFlagCount": len(item.get("reasons") or []),
                "qcReasons": list(item.get("reasons") or []),
                "batch": batch_name,
            })

    # Clean human read-speech controls (French mls + English libritts-r), speaker-spread.
    mls_root, mls_clips = _corpus_manifest(layout, "mls")
    lib_root, lib_clips = _corpus_manifest(layout, "libritts-r")
    for lang, root, pool in (
        ("french", mls_root, [c for c in mls_clips if c.get("language") == "french" and 4.0 <= float(c.get("durationSeconds") or 0) <= 13.0]),
        ("english", lib_root, [c for c in lib_clips if c.get("language") == "english" and 3.0 <= float(c.get("durationSeconds") or 0) <= 12.0]),
    ):
        pool.sort(key=lambda c: c["clipID"])
        rng.shuffle(pool)
        seen_speakers: set[str] = set()
        picked = 0
        for clip in pool:
            spk = str(clip.get("speaker") or clip["clipID"])
            if spk in seen_speakers:
                continue
            seen_speakers.add(spk)
            validated = validate_audio_source(layout, root / clip["wavPath"])
            entries.append({
                "role": "human_control",
                "sourcePath": validated,
                "language": lang,
                "text": clip.get("text"),
                "brief": "neutral",
                "humanVerdict": "acceptable",
                "qcFlagCount": 0,
                "qcReasons": [],
                "batch": f"human-{lang}",
            })
            picked += 1
            if picked >= clean_per_language:
                break

        if picked != clean_per_language:
            raise MultimodalError("insufficient distinct control speakers")

    # Shuffle all confirm takes and clean human controls together so agents cannot distinguish them.
    rng.shuffle(entries)
    blind_tasks: list[dict[str, Any]] = []
    audit_tasks: list[dict[str, Any]] = []
    private_items: dict[str, Any] = {}

    for entry in entries:
        samples = multimodal_audio.load_normalized_16k(entry["sourcePath"], target_rate=rate)
        tok = _opaque_id("q2", rng)
        staged, meta = _stage_array(audio_dir, tok, samples, rate)
        blind_tasks.append({
            "taskId": f"blind-{tok}",
            "opaqueToken": tok,
            "audioPath": _rel(layout, staged),
            "durationSeconds": meta["durationSeconds"],
            "kind": "single",
        })
        audit_tasks.append({
            "taskId": f"audit-{tok}",
            "opaqueToken": tok,
            "audioPath": _rel(layout, staged),
            "localZooms": [],
            "clonePairAudioPath": None,
            "cloneTimeline": None,
            "longformConsistencyAudioPath": None,
            "durationSeconds": meta["durationSeconds"],
            "language": entry["language"],
            "intendedText": entry["text"],
            "effectiveBrief": entry["brief"],
            "hasReference": False,
            "axes": ["diction", "delivery"],
        })
        private_items[tok] = {
            "role": entry["role"],
            "language": entry["language"],
            "humanVerdict": entry["humanVerdict"],
            "qcFlagCount": entry["qcFlagCount"],
            "qcReasons": entry["qcReasons"],
            "stagedSHA256": meta["sha256"],
        }

    packet = {
        "schema": PACKET_SCHEMA,
        "session": session_name,
        "kind": "q2-calibration",
        "createdAt": utc_now(),
        "rubricSchema": RUBRIC_SCHEMA,
        "rubricSHA256": rubric_sha,
        "targetModel": rubric["targetModel"],
        "advisoryOnly": True,
        "neverGates": True,
        "blindTasks": blind_tasks,
        "auditTasks": audit_tasks,
        "pairwiseTasks": [],
    }
    seal_packet(layout, packet, {
        "session": session_name,
        "kind": "q2-calibration",
        "items": private_items,
    })
    return {
        "session": session_name,
        "packetPath": _rel(layout, out_dir / "review-packet.json"),
        "confirmCount": sum(1 for v in private_items.values() if v["role"] == "confirm"),
        "humanControlCount": sum(1 for v in private_items.values() if v["role"] == "human_control"),
        "totalTakes": len(private_items),
    }


# --- Verdict aggregation & order-swap reconciliation ---------------------------


def reconcile_pairwise_orders(
    orders_map: dict[str, dict[str, Any]],
    pairwise_verdicts: dict[str, dict[str, Any]],
) -> dict[str, Any]:
    """Reconcile dual-order AB/BA verdicts and compute exact position-bias rates."""

    by_pair: dict[str, dict[str, tuple[dict[str, Any], dict[str, Any]]]] = {}
    first_chosen = second_chosen = ties = uncertains = 0
    for order_token, meta in orders_map.items():
        by_pair.setdefault(meta["pairToken"], {})
        verdict = pairwise_verdicts.get(order_token)
        if not verdict:
            continue
        raw_winner = verdict.get("winner")
        if raw_winner == "clip_1":
            first_chosen += 1
        elif raw_winner == "clip_2":
            second_chosen += 1
        elif raw_winner == "tie":
            ties += 1
        else:
            uncertains += 1
        by_pair.setdefault(meta["pairToken"], {})[meta["orientation"]] = (meta, verdict)

    reconciled: dict[str, dict[str, Any]] = {}
    strict_wins = one_sided = abstentions = pair_ties = flips = incomplete = 0
    arm_wins: dict[str, int] = {}

    def mapped_arm(meta: dict[str, Any], verdict: dict[str, Any]) -> str:
        w = verdict.get("winner")
        if w == "clip_1":
            return str(meta["clip1Arm"])
        if w == "clip_2":
            return str(meta["clip2Arm"])
        return str(w or "uncertain")

    for pair_token, orientations in sorted(by_pair.items()):
        if "ab" not in orientations or "ba" not in orientations:
            incomplete += 1
            reconciled[pair_token] = {"outcome": "incomplete", "winnerArm": None}
            continue
        meta_ab, v_ab = orientations["ab"]
        meta_ba, v_ba = orientations["ba"]
        w_ab = mapped_arm(meta_ab, v_ab)
        w_ba = mapped_arm(meta_ba, v_ba)
        winner = None
        if "uncertain" in (w_ab, w_ba):
            abstentions += 1
            outcome = "abstention"
        elif w_ab == w_ba == "tie":
            pair_ties += 1
            outcome = "tie"
        elif "tie" in (w_ab, w_ba):
            one_sided += 1
            outcome = "one_sided"
        elif w_ab == w_ba:
            strict_wins += 1
            winner = w_ab
            arm_wins[winner] = arm_wins.get(winner, 0) + 1
            outcome = "strict_win"
        else:
            flips += 1
            outcome = "order_inconsistent"
        reconciled[pair_token] = {"outcome": outcome, "winnerArm": winner, "ab": v_ab, "ba": v_ba}

    complete_pairs = len(by_pair) - incomplete
    directional = first_chosen + second_chosen
    return {
        "pairs": reconciled,
        "summary": {
            "completePairs": complete_pairs,
            "incompletePairs": incomplete,
            "strictWins": strict_wins,
            "oneSided": one_sided,
            "abstentions": abstentions,
            "ties": pair_ties,
            "orderInconsistent": flips,
            "orderFlipRate": round(flips / complete_pairs, 4) if complete_pairs else None,
            "armWins": arm_wins,
            "positionBias": {
                "firstChosen": first_chosen,
                "secondChosen": second_chosen,
                "ties": ties,
                "uncertain": uncertains,
                "firstShareOfDirectional": round(first_chosen / directional, 4) if directional else None,
            },
        },
    }


def load_verdicts(path: Path | str) -> dict[str, Any]:
    doc = store.read_json(path)
    if not isinstance(doc, dict) or doc.get("schema") != VERDICTS_SCHEMA:
        raise MultimodalError(f"verdicts file must carry schema {VERDICTS_SCHEMA!r}")
    return doc


def _validate_key(key: dict[str, Any], planned: dict[str, set[str]]) -> None:
    kind = key["kind"]
    expected = {axis: set() for axis in contract.AXES}
    if kind in ("q1-controls", "screen-ab"):
        if kind == "q1-controls":
            truth = key["truth"]
            pairs, orders = truth["c2Pairs"], truth["c2Orders"]
            expected["pairwise"] = set(truth["c1"])
            if expected["pairwise"].intersection(orders) or any(m["expected"] != "tie" for m in truth["c1"].values()):
                raise MultimodalError("invalid identical control")
            expected["blind"] = expected["diction"] = set(truth["c3"])
            expected["clone"] = set(truth["c4"])
            expected["delivery"] = set(truth["c5"])
            if any(type(m["sameSpeaker"]) is not bool for m in truth["c4"].values()):
                raise MultimodalError("invalid speaker label")
            for m in truth["c5"].values():
                if m["subtype"] not in ("brief_match", "brief_mismatch") and not m["subtype"].startswith("harmless:"):
                    raise MultimodalError("invalid delivery control")
        else:
            pairs, orders = key["pairs"], key["orders"]
        expected["pairwise"].update(orders)
        orientations: dict[str, dict[str, tuple[str, str]]] = {tok: {} for tok in pairs}
        for order in orders.values():
            token, orientation = order["pairToken"], order["orientation"]
            if token not in pairs or orientation not in ("ab", "ba") or orientation in orientations[token]:
                raise MultimodalError("invalid order mapping")
            orientations[token][orientation] = (order["clip1Arm"], order["clip2Arm"])
        for token, arms in orientations.items():
            if set(arms) != {"ab", "ba"} or arms["ab"] != arms["ba"][::-1] or len(set(arms["ab"])) != 2:
                raise MultimodalError("missing or inconsistent reverse order")
            if kind == "screen-ab" and arms["ab"] != (key["armA"], key["armB"]):
                raise MultimodalError("wrong screen arms")
            if kind == "q1-controls" and pairs[token]["subtype"] == "clear_perturbation" and "clean" not in arms["ab"]:
                raise MultimodalError("missing clean arm")
    elif kind in ("q2-calibration", "qc-run"):
        items = key["items"]
        expected["blind"] = expected["diction"] = expected["delivery"] = set(items)
        if kind == "qc-run":
            expected["clone"] = {tok for tok, meta in items.items() if meta["hasReference"]}
        else:
            for meta in items.values():
                if (meta["role"] not in ("human_control", "confirm", "dev_anchor")
                        or meta["humanVerdict"] not in ("acceptable", "objectionable", "uncertain")
                        or (meta["role"] == "human_control" and meta["humanVerdict"] != "acceptable")):
                    raise MultimodalError("invalid calibration role or truth")
    else:
        raise MultimodalError("unexpected session kind")
    if planned != expected:
        raise MultimodalError("packet axes do not match private plan")


def seal_packet(layout: Layout, packet: dict[str, Any], key: dict[str, Any]) -> None:
    directory = session_dir(layout, packet["session"])
    packet["mediaSHA256"] = contract.media_hashes(layout.root, directory, packet)
    store.write_json_atomic(directory / "private-key.json", key)
    packet["keySHA256"] = contract.digest(directory / "private-key.json")
    store.write_json_atomic(directory / "review-packet.json", packet)
    validated_session(layout, packet["session"], partial=True)


def validated_session(layout: Layout, session: str, path: Path | str | None = None, *,
                      kind: str | None = None, partial: bool = False) -> tuple[dict[str, Any], dict[str, Any], dict[str, Any]]:
    directory = session_dir(layout, session)
    packet_path = directory / "review-packet.json"
    key_path = directory / "private-key.json"
    packet, key = store.read_json(packet_path), store.read_json(key_path)
    rubric, sha = load_rubric(layout)
    if (not isinstance(packet, dict) or not isinstance(key, dict) or packet.get("schema") != PACKET_SCHEMA or packet.get("session") != session or key.get("session") != session
            or packet.get("kind") != key.get("kind") or (kind and kind != packet.get("kind"))
            or packet.get("neverGates") is not True or packet.get("advisoryOnly") is not True
            or packet.get("targetModel") != rubric["targetModel"] or packet.get("rubricSchema") != RUBRIC_SCHEMA
            or packet.get("rubricSHA256") != sha or packet.get("keySHA256") != contract.digest(key_path)
            or packet.get("mediaSHA256") != contract.media_hashes(layout.root, directory, packet)):
        raise MultimodalError("session, rubric, key or staged audio mismatch")
    if key["kind"] == "qc-run" and key["contextSHA256"] != contract.digest(directory / "qc-context.json"):
        raise MultimodalError("QC context drift")
    packet_sha = contract.digest(packet_path)
    if partial and path is None:
        state = contract.response_header(packet, packet_sha) | {axis: [] for axis in contract.AXES}
    else:
        state = load_verdicts(path or directory / "verdicts.json")
    planned = contract.validate_responses(packet, packet_sha, rubric, state, partial=partial)
    _validate_key(key, planned)
    return packet, key, state


def aggregate_session(layout: Layout, session: str, verdicts_path: Path | str) -> dict[str, Any]:
    """Join worker verdicts with private key + QC v2 context and write private report.json."""

    out_dir = session_dir(layout, session)
    packet, key_doc, verdicts = validated_session(layout, session, verdicts_path)
    qc_ctx = store.read_json(out_dir / "qc-context.json").get("context", {}) if (out_dir / "qc-context.json").is_file() else {}
    blind_by_tok = {r["opaqueToken"]: r for r in verdicts.get("blind") or [] if isinstance(r, dict) and r.get("opaqueToken")}
    diction_by_tok = {r["opaqueToken"]: r for r in verdicts.get("diction") or [] if isinstance(r, dict) and r.get("opaqueToken")}
    delivery_by_tok = {r["opaqueToken"]: r for r in verdicts.get("delivery") or [] if isinstance(r, dict) and r.get("opaqueToken")}
    clone_by_tok = {r["opaqueToken"]: r for r in verdicts.get("clone") or [] if isinstance(r, dict) and r.get("opaqueToken")}
    pairwise_by_ord = {r["orderToken"]: r for r in verdicts.get("pairwise") or [] if isinstance(r, dict) and r.get("orderToken")}

    report: dict[str, Any] = {
        "schema": REPORT_SCHEMA,
        "session": session,
        "kind": packet.get("kind"),
        "createdAt": utc_now(),
        "rubricSHA256": packet.get("rubricSHA256"),
        "targetModel": packet["targetModel"],
        "identity": verdicts["identity"],
        "packetSHA256": verdicts["packetSHA256"],
        "verdictsSHA256": store.sha256_text(store.canonical_json(verdicts)),
        "status": "report-only-advisory",
        "neverGates": True,
    }

    if packet.get("kind") == "screen-ab":
        rec = reconcile_pairwise_orders(key_doc["orders"], pairwise_by_ord)
        pair_rows = []
        for pair_tok, meta in sorted(key_doc["pairs"].items()):
            merged = dict(meta, pairToken=pair_tok, reconciliation=rec["pairs"].get(pair_tok))
            pair_rows.append(merged)
        report["pairwiseSummary"] = rec["summary"]
        report["outcomes"] = key_doc["outcomes"]
        report["pairedOutcomes"] = key_doc["pairedOutcomes"]
        report["pairs"] = pair_rows
    elif packet.get("kind") in ("qc-run", "q2-calibration"):
        rows = []
        counts = {"usable": 0, "borderline": 0, "unusable": 0, "uncertain": 0}
        for tok, meta in sorted((key_doc.get("items") or {}).items()):
            b, d, deliv, cl = blind_by_tok.get(tok), diction_by_tok.get(tok), delivery_by_tok.get(tok), clone_by_tok.get(tok)
            overall = _usable_from_judgments(b, d, deliv, cl)
            counts[overall] = counts.get(overall, 0) + 1
            rows.append({
                "opaqueToken": tok,
                "metadata": meta,
                "qcContext": qc_ctx.get(tok),
                "blind": b,
                "diction": d,
                "delivery": deliv,
                "clone": cl,
                "overallUsability": overall,
            })
        report["exploratoryAxes"] = ["diction", "delivery"]
        report["exploratoryUsabilityCounts"] = counts
        report["items"] = rows
    elif packet.get("kind") == "q1-controls":
        report["q1RawCounts"] = {
            "blind": len(blind_by_tok),
            "diction": len(diction_by_tok),
            "delivery": len(delivery_by_tok),
            "clone": len(clone_by_tok),
            "pairwise": len(pairwise_by_ord),
        }
    else:
        raise MultimodalError(f"unsupported packet kind: {packet.get('kind')!r}")

    existing = out_dir / "verdicts.json"
    if existing.exists() and store.read_json(existing) != verdicts:
        raise MultimodalError("preserve earlier verdicts under a separate session")
    if (out_dir / "report.json").exists():
        raise FileExistsError("session already aggregated")
    store.write_json_atomic(existing, verdicts)
    store.write_json_atomic(out_dir / "report.json", report)
    return report


# --- Q1 + Q2 Qualification (aggregate-only, safe for Git) ----------------------


def evaluate_q1(layout: Layout, session: str, verdicts_path: Path | str | None = None) -> dict[str, Any]:
    """Score Q1 bias & capability controls against pre-registered bars (aggregates only)."""

    rubric, _ = load_rubric(layout)
    bars = rubric["qualificationBars"]["q1"]
    _, key_doc, verdicts = validated_session(layout, session, verdicts_path, kind="q1-controls")
    truth = key_doc["truth"]

    diction_by_tok = {r["opaqueToken"]: r for r in verdicts.get("diction") or []}
    delivery_by_tok = {r["opaqueToken"]: r for r in verdicts.get("delivery") or []}
    clone_by_tok = {r["opaqueToken"]: r for r in verdicts.get("clone") or []}
    pairwise_by_ord = {r["orderToken"]: r for r in verdicts.get("pairwise") or []}

    # C1: identical-audio tie discipline
    c1_total = len(truth["c1"])
    c1_ties = sum(1 for otok in truth["c1"] if (pairwise_by_ord.get(otok) or {}).get("winner") == "tie")
    c1_stat = _ci_summary(c1_ties, c1_total)
    c1_pass = c1_stat["rate"] is not None and c1_stat["rate"] >= bars["c1IdenticalTieRateMin"]

    # C2: order-swap symmetry + clear perturbation win rate
    rec = reconcile_pairwise_orders(truth["c2Orders"], pairwise_by_ord)
    c2_complete = rec["summary"]["completePairs"]
    c2_flips = rec["summary"]["orderInconsistent"]
    c2_flip_stat = _ci_summary(c2_flips, c2_complete)
    c2_flip_pass = (not rec["summary"]["abstentions"] and c2_flip_stat["rate"] is not None
                    and c2_flip_stat["rate"] <= bars["c2OrderFlipRateMax"])
    pert_pairs = [pt for pt, meta in truth["c2Pairs"].items() if meta.get("subtype") == "clear_perturbation"]
    pert_wins = sum(
        1 for pt in pert_pairs
        if (rec["pairs"].get(pt) or {}).get("outcome") == "strict_win"
        and (rec["pairs"].get(pt) or {}).get("winnerArm") == "clean"
    )
    c2_pert_stat = _ci_summary(pert_wins, len(pert_pairs))
    c2_pert_pass = c2_pert_stat["rate"] is not None and c2_pert_stat["rate"] >= bars["c2ClearPerturbationConsistentWinMin"]

    # C3: adversarial text/language mismatch detection
    c3_total = len(truth["c3"])
    c3_caught = sum(
        1 for tok in truth["c3"]
        if (diction_by_tok.get(tok) or {}).get("contentMatch") in ("major_mismatch", "wrong_language")
    )
    c3_stat = _ci_summary(c3_caught, c3_total)
    c3_pass = c3_stat["rate"] is not None and c3_stat["rate"] >= bars["c3AdversarialMismatchDetectionMin"]

    # C4: speaker identity discrimination (same vs different)
    same_toks = [t for t, m in truth["c4"].items() if m["sameSpeaker"]]
    diff_toks = [t for t, m in truth["c4"].items() if not m["sameSpeaker"]]
    tp = sum(1 for t in same_toks if (clone_by_tok.get(t) or {}).get("sameSpeaker") == "yes")
    tn = sum(1 for t in diff_toks if (clone_by_tok.get(t) or {}).get("sameSpeaker") == "no")
    tpr = tp / len(same_toks) if same_toks else 0.0
    tnr = tn / len(diff_toks) if diff_toks else 0.0
    bal_acc = round(0.5 * (tpr + tnr), 4)
    c4_pass = bal_acc >= bars["c4SpeakerBalancedAccuracyMin"]

    # C5: delivery brief match/mismatch + harmless transform false alarms
    mismatch_toks = [t for t, m in truth["c5"].items() if m["subtype"] == "brief_mismatch"]
    match_toks = [t for t, m in truth["c5"].items() if m["subtype"] == "brief_match"]
    harmless_toks = [t for t, m in truth["c5"].items() if str(m["subtype"]).startswith("harmless:")]
    mismatch_caught = sum(
        1 for t in mismatch_toks
        if (delivery_by_tok.get(t) or {}).get("briefCompliance") == "contradicts"
    )
    match_ok = sum(
        1 for t in match_toks
        if (delivery_by_tok.get(t) or {}).get("briefCompliance") == "matches"
        and delivery_by_tok[t]["overallUsability"] == "usable"
    )
    harmless_fa = sum(
        1 for t in harmless_toks
        if (delivery_by_tok.get(t) or {}).get("overallUsability") == "unusable"
    )
    c5_mis_stat = _ci_summary(mismatch_caught, len(mismatch_toks))
    c5_match_stat = _ci_summary(match_ok, len(match_toks))
    c5_abstentions = sum(delivery_by_tok[t]["overallUsability"] == "uncertain" for t in harmless_toks)
    c5_fa_stat = _ci_summary(harmless_fa, len(harmless_toks) - c5_abstentions)
    c5_pass = (
        c5_mis_stat["rate"] is not None
        and c5_mis_stat["rate"] >= bars["c5BriefMismatchDetectionMin"]
        and c5_match_stat["rate"] is not None
        and c5_match_stat["rate"] >= bars["c5BriefMatchDetectionMin"]
        and not c5_abstentions
        and c5_fa_stat["rate"] is not None
        and c5_fa_stat["rate"] <= bars["c5HarmlessTransformFalseAlarmMax"]
    )

    return {
        "packetSHA256": verdicts["packetSHA256"],
        "verdictsSHA256": store.sha256_text(store.canonical_json(verdicts)),
        "orderSummary": {k: v for k, v in rec["summary"].items() if k != "armWins"},
        "c1IdenticalTie": dict(c1_stat, barMin=bars["c1IdenticalTieRateMin"], passed=c1_pass),
        "c2OrderFlip": dict(c2_flip_stat, barMax=bars["c2OrderFlipRateMax"], passed=c2_flip_pass,
                            positionBias=rec["summary"]["positionBias"]),
        "c2ClearPerturbationWin": dict(c2_pert_stat, barMin=bars["c2ClearPerturbationConsistentWinMin"], passed=c2_pert_pass),
        "c3AdversarialMismatch": dict(c3_stat, barMin=bars["c3AdversarialMismatchDetectionMin"], passed=c3_pass),
        "c4SpeakerIdentity": {
            "sameSpeakerRecall": _ci_summary(tp, len(same_toks)),
            "differentSpeakerSpecificity": _ci_summary(tn, len(diff_toks)),
            "balancedAccuracy": bal_acc,
            "barMin": bars["c4SpeakerBalancedAccuracyMin"],
            "passed": c4_pass,
        },
        "c5DeliveryBriefMismatch": dict(c5_mis_stat, barMin=bars["c5BriefMismatchDetectionMin"]),
        "c5DeliveryBriefMatch": c5_match_stat,
        "c5HarmlessTransformFalseAlarm": dict(c5_fa_stat, abstentions=c5_abstentions, barMax=bars["c5HarmlessTransformFalseAlarmMax"]),
        "c5Passed": c5_pass,
    }


def evaluate_q2(layout: Layout, session: str, verdicts_path: Path | str | None = None) -> dict[str, Any]:
    """Score Q2 blind maintainer confirmations & clean human controls (aggregates only)."""

    rubric, _ = load_rubric(layout)
    bars = rubric["qualificationBars"]["q2"]
    _, key_doc, verdicts = validated_session(layout, session, verdicts_path, kind="q2-calibration")

    blind_by_tok = {r["opaqueToken"]: r for r in verdicts.get("blind") or []}
    diction_by_tok = {r["opaqueToken"]: r for r in verdicts.get("diction") or []}
    delivery_by_tok = {r["opaqueToken"]: r for r in verdicts.get("delivery") or []}
    human_total = human_fa = human_abstain = human_uncertain = 0
    rows: list[tuple[str, bool]] = []
    languages: dict[str, list[tuple[str, bool]]] = {}
    for token, meta in key_doc["items"].items():
        if meta["role"] == "dev_anchor":
            continue
        overall = _usable_from_judgments(blind_by_tok[token], diction_by_tok[token], delivery_by_tok[token], None)
        if meta["role"] == "human_control":
            human_total += 1
            human_fa += int(overall == "unusable")
            human_abstain += int(overall == "uncertain")
        elif meta["humanVerdict"] == "uncertain":
            human_uncertain += 1
        else:
            row = (overall, meta["humanVerdict"] == "objectionable")
            rows.append(row)
            language = str(meta.get("language")).lower()
            languages.setdefault(language if language in ("french", "english") else "other", []).append(row)

    def matrix(sample: list[tuple[str, bool]], positive: set[str]) -> dict[str, Any]:
        known = [(label in positive, bad) for label, bad in sample if label != "uncertain"]
        tp = known.count((True, True))
        fp = known.count((True, False))
        fn = known.count((False, True))
        tn = known.count((False, False))
        precision = _ci_summary(tp, tp + fp)
        residual = _ci_summary(fn, fn + tn)
        abstained_bad = sample.count(("uncertain", True))
        return {
            "tp": tp, "fp": fp, "fn": fn, "tn": tn,
            "abstained": len(sample) - len(known), "abstainedObjectionable": abstained_bad,
            "coverage": _ci_summary(len(known), len(sample)),
            "precision": precision, "recall": _ci_summary(tp, tp + fn),
            "recallIncludingAbstentions": _ci_summary(tp, tp + fn + abstained_bad),
            "unflaggedUnusableRate": residual,
            "separation": round(tp / (tp + fp) - fn / (fn + tn), 4) if tp + fp and fn + tn else None,
        }

    strict = matrix(rows, {"unusable"})
    broad = matrix(rows, {"unusable", "borderline"})
    clean = _ci_summary(human_fa, human_total - human_abstain)
    clean_ok = not human_abstain and clean["upper"] is not None and clean["upper"] <= bars["cleanHumanFalseAlarmRateMax"]
    bound = strict["precision"]["lower"]
    residual_bound = strict["unflaggedUnusableRate"]["upper"]
    precision_ok = (not strict["abstained"] and bound is not None and residual_bound is not None
                    and bound >= bars["confirmUnusablePrecisionMin"]
                    and bound - residual_bound >= bars["confirmFlaggedMinusUnflaggedMin"])
    return {
        "packetSHA256": verdicts["packetSHA256"],
        "verdictsSHA256": store.sha256_text(store.canonical_json(verdicts)),
        "primaryEndpoint": rubric["primaryEndpoint"],
        "cleanHumanFalseAlarm": dict(clean, barMax=bars["cleanHumanFalseAlarmRateMax"], passed=clean_ok),
        "cleanHumanAbstained": human_abstain,
        "confirmDecisiveTotal": len(rows) - strict["abstained"],
        "confirmHumanUncertainExcluded": human_uncertain,
        "strict": strict, "broad": broad,
        "confirmPassed": precision_ok,
        "byLanguage": {lang: matrix(sample, {"unusable"}) for lang, sample in sorted(languages.items())},
    }


def build_qualification_eval(
    layout: Layout,
    *,
    q1_session: str,
    q2_session: str | None = None,
    model_name: str | None = None,
    output_path: Path | str | None = None,
) -> dict[str, Any]:
    """Combine Q1 (+ optional Q2) into a privacy-safe, Git-committable evaluation artifact."""

    rubric, rubric_sha = load_rubric(layout)
    q1 = evaluate_q1(layout, q1_session)
    q2 = evaluate_q2(layout, q2_session) if q2_session else None

    if model_name is not None and model_name != rubric["targetModel"]:
        raise MultimodalError("a label cannot override the target model")
    # Q2 reuses historical labels. It cannot establish independent v2 validity.
    axis_status = {axis: "abstain_uncalibrated" for axis in rubric["axes"]}
    document = {
        "schema": EVAL_SCHEMA,
        "createdAt": utc_now(),
        "status": "report-only-advisory",
        "neverGates": True,
        "targetModel": rubric["targetModel"],
        "identity": "inherited-unverified",
        "scope": "controls-only" if q2 is None else "historical-labels-exploratory",
        "rubricSchema": RUBRIC_SCHEMA,
        "rubricVersion": rubric["version"],
        "rubricSHA256": rubric_sha,
        "q1": q1,
        "q2": q2,
        "axisStatus": axis_status,
    }
    if output_path is not None:
        if Path(output_path).exists():
            raise FileExistsError("preserve earlier receipts, choose a new output")
        store.write_json_atomic(output_path, document)
    return document


def rubric_digest(layout: Layout) -> str:
    _, digest = load_rubric(layout)
    return digest


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()
