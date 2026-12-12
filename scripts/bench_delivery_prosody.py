#!/usr/bin/env python3
"""Analyze only the current ``vocello bench --delivery`` run's WAVs.

The immutable ``bench-results.json`` manifest is mandatory: it selects the exact
delivery and neutral outputs in the run archive, even after the working directory
has been reused by another seed. The resulting sidecar is written
before the telemetry summary so the current summary and history record include
the same prosody evidence.

Each sidecar row carries instruction provenance: the run seed, exact bench
instruction echo, and engine ``instructChars``/``instructDigest`` receipt. The
receipt must match the instruction, and the neutral reference must have none.
Script/prompt length is not evidence that a delivery instruction reached the
engine. Missing or inconsistent receipt identity fails closed.

Usage:
    scripts/bench_delivery_prosody.py <diagnostics_dir> \
        --results-manifest <run-artifact-dir>/bench-results.json

Output:
    <diagnostics_dir>/bench-prosody.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
from pathlib import Path
import re
import sys
import tempfile
from typing import Any

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from delivery_quality_gate import (
    ANALYSIS_FAILURE_FLAGS,
    delivery_cell_key,
    evaluate_delivery,
    evaluate_delivery_cell,
)
from prosody_profile import builtin_profile, load_profile, prosody_effect
from prosody_quality_gate import evaluate_metrics


def analyze(path: str) -> dict[str, Any]:
    """Load the optional NumPy analyzer only when signal analysis is requested."""
    from analyze_prosody import analyze as analyze_wav

    return analyze_wav(path)


def parse_filename(name: str) -> dict[str, Any] | None:
    """Parse ``<mode>_<modelID>_<len>_<stateToken>_<n>.wav``."""
    if not name.endswith(".wav"):
        return None
    match = re.match(
        r"^(custom|design|clone)_(.+?)_(short|medium|long)_(warm|cold|warm_d-[^_]+)_(\d+)\.wav$",
        name,
    )
    if not match:
        return None
    mode, model, length, state_token, repetition = match.groups()
    delivery = None
    state = state_token
    if state_token.startswith("warm_d-"):
        state = "warm"
        delivery = state_token[len("warm_d-") :]
    return {
        "mode": mode,
        "model": model,
        "length": length,
        "state": state,
        "delivery": delivery,
        "n": int(repetition),
        "name": name,
    }


def claims_rejection(failure: dict[str, Any]) -> bool:
    return (failure.get("rejectedOutputStatus") == "retained"
            or any(failure.get(key) is not None for key in
                   ("rejectedOutputFileName", "rejectedOutputSHA256", "rejectedOutputByteCount")))


def verified_rejection(bench_dir: Path, failure: dict[str, Any], names: set[str]) -> Path:
    """Only a matching failed take may contribute rejected audio to diagnostics."""
    index = failure["takeIndex"]
    name = failure.get("rejectedOutputFileName")
    size = failure.get("rejectedOutputByteCount")
    digest = failure.get("rejectedOutputSHA256")
    if (failure.get("reasonCode") not in ("fast_qc_dropout", "fast_qc_failure")
            or failure.get("rejectedOutputStatus") != "retained"
            or not isinstance(name, str) or name in names or Path(name).name != name
            or name != f"rejected_{failure['generationID']}.wav"
            or type(size) is not int or size <= 0
            or not isinstance(digest, str) or not re.fullmatch(r"[0-9a-f]{64}", digest)):
        raise ValueError(f"attempt {index} has no verified rejected WAV")
    output = bench_dir / name
    if (output.is_symlink() or not output.is_file() or output.stat().st_size != size
            or hashlib.sha256(output.read_bytes()).hexdigest() != digest):
        raise ValueError(f"attempt {index} rejected WAV is missing or differs from its receipt")
    return output


def collect_run_outputs(
    bench_dir: Path, results_manifest: Path
) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    """Resolve and validate the exact output set named by one run manifest."""
    try:
        manifest = json.loads(results_manifest.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise ValueError(f"invalid results manifest {results_manifest}: {error}") from error
    if not isinstance(manifest, dict) or manifest.get("schemaVersion") != 1:
        raise ValueError("results manifest must be a schema-v1 object")
    run_id = manifest.get("runID")
    custom_speaker_id = manifest.get("customSpeakerID")
    if custom_speaker_id is not None and (
        not isinstance(custom_speaker_id, str) or not custom_speaker_id.strip()
    ):
        raise ValueError("results manifest has an invalid customSpeakerID")
    takes = manifest.get("takes")
    reference_failures = manifest.get("referenceFailures", [])
    failures = manifest.get("deliveryFailures", [])
    if not isinstance(run_id, str) or not run_id:
        raise ValueError("results manifest has no runID")
    # Every matrix uses the same working filenames. An archived manifest
    # must only resolve its own immutable WAVs. Prefer that copy for a live
    # manifest too when it exactly matches the retained run.
    parent = results_manifest.resolve().parent
    if parent.parent.name == "bench-archive":
        if parent.name != run_id:
            raise ValueError("delivery archive folder does not match the run ID")
        bench_dir = parent
    elif bench_dir.name == "bench" and run_id not in (".", "..") and Path(run_id).name == run_id:
        archive = bench_dir.parent / "bench-archive" / run_id
        if archive.is_dir():
            archived = archive / "bench-results.json"
            if not archived.is_file() or archived.read_bytes() != results_manifest.read_bytes():
                raise ValueError("delivery archive and live manifest do not match")
            bench_dir = archive
    if not bench_dir.is_dir():
        raise ValueError(f"bench outputs dir not found: {bench_dir}")
    if not isinstance(takes, list) or not takes:
        raise ValueError("results manifest has no takes")
    if not isinstance(failures, list):
        raise ValueError("results manifest deliveryFailures must be an array")
    if not isinstance(reference_failures, list):
        raise ValueError("results manifest referenceFailures must be an array")

    parsed_outputs: list[dict[str, Any]] = []
    names: set[str] = set()
    generation_ids: set[str] = set()
    attempt_indices: set[int] = set()
    for take in takes:
        index = take.get("takeIndex") if isinstance(take, dict) else None
        if not isinstance(index, int) or isinstance(index, bool) or index < 1:
            raise ValueError("results manifest take indices must be positive integers")
        if index in attempt_indices:
            raise ValueError(f"results manifest repeats attempt index {index}")
        attempt_indices.add(index)
        name = take.get("outputFileName")
        generation_id = take.get("generationID")
        if (
            not isinstance(name, str)
            or not name
            or Path(name).name != name
            or name in names
        ):
            raise ValueError(f"take {index} has an invalid or duplicate output filename")
        if not isinstance(generation_id, str) or not generation_id or generation_id in generation_ids:
            raise ValueError(f"take {index} has an invalid or duplicate generation ID")
        parsed = parse_filename(name)
        if parsed is None:
            raise ValueError(f"take {index} output filename does not match the bench contract: {name}")
        expected = {
            "mode": take.get("mode"),
            "model": take.get("modelID"),
            "length": take.get("length"),
            "state": take.get("warmState"),
            "delivery": take.get("delivery"),
            "n": take.get("repetition"),
        }
        mismatches = [key for key, value in expected.items() if parsed[key] != value]
        if mismatches:
            raise ValueError(
                f"take {index} output filename disagrees with manifest fields: {', '.join(mismatches)}"
            )
        output_path = bench_dir / name
        if output_path.is_symlink() or not output_path.is_file():
            raise ValueError(f"current run output is missing: {name}")
        parsed["path"] = str(output_path)
        parsed["generationID"] = generation_id
        parsed["deliveryInstruction"] = take.get("deliveryInstruction")
        parsed["speakerID"] = custom_speaker_id if parsed["mode"] == "custom" else None
        parsed_outputs.append(parsed)
        names.add(name)
        generation_ids.add(generation_id)

    allowed_reasons = {
        "fast_qc_dropout",
        "fast_qc_failure",
        "cancelled",
        "generation_token_limit",
        "generation_failed",
    }
    for failure in reference_failures:
        index = failure.get("takeIndex") if isinstance(failure, dict) else None
        if not isinstance(index, int) or isinstance(index, bool) or index < 1:
            raise ValueError("reference failure indices must be positive integers")
        if index in attempt_indices:
            raise ValueError(f"results manifest repeats attempt index {index}")
        attempt_indices.add(index)
        generation_id = failure.get("generationID")
        if (
            not isinstance(generation_id, str)
            or not generation_id
            or generation_id in generation_ids
        ):
            raise ValueError(f"reference failure {index} has an invalid generation ID")
        generation_ids.add(generation_id)
        if failure.get("reasonCode") not in allowed_reasons:
            raise ValueError(f"reference failure {index} has an invalid reason code")
        digest = failure.get("errorDigest")
        if not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
            raise ValueError(f"reference failure {index} has an invalid errorDigest")
        quality_flags = failure.get("qualityFlags")
        if not isinstance(quality_flags, list) or any(
            not isinstance(flag, str) or not flag for flag in quality_flags
        ):
            raise ValueError(f"reference failure {index} has invalid qualityFlags")
        if not claims_rejection(failure):
            # Keep this failed attempt in the manifest. Only a retained,
            # verified WAV can supply a neutral reference to the analyzer.
            continue
        output_path = verified_rejection(bench_dir, failure, names)
        name = output_path.name
        parsed_outputs.append({
            "name": name,
            "path": str(output_path),
            "generationID": generation_id,
            "mode": failure.get("mode"),
            "model": failure.get("modelID"),
            "length": failure.get("length"),
            "state": failure.get("warmState"),
            "n": failure.get("repetition"),
            "delivery": None,
            "deliveryInstruction": None,
            "speakerID": custom_speaker_id if failure.get("mode") == "custom" else None,
            "referenceRejected": True,
            "referenceQualityFlags": quality_flags,
        })
        names.add(name)
    for failure in failures:
        index = failure.get("takeIndex") if isinstance(failure, dict) else None
        if not isinstance(index, int) or isinstance(index, bool) or index < 1:
            raise ValueError("delivery failure indices must be positive integers")
        if index in attempt_indices:
            raise ValueError(f"results manifest repeats attempt index {index}")
        attempt_indices.add(index)
        generation_id = failure.get("generationID")
        if (
            not isinstance(generation_id, str)
            or not generation_id
            or generation_id in generation_ids
        ):
            raise ValueError(f"delivery failure {index} has an invalid generation ID")
        generation_ids.add(generation_id)
        if failure.get("reasonCode") not in allowed_reasons:
            raise ValueError(f"delivery failure {index} has an invalid reason code")
        if claims_rejection(failure):
            names.add(verified_rejection(bench_dir, failure, names).name)
        if not isinstance(failure.get("delivery"), str) or not failure["delivery"]:
            raise ValueError(f"delivery failure {index} has no delivery id")
        for key in ("deliveryInstructionDigest", "errorDigest"):
            digest = failure.get(key)
            if not isinstance(digest, str) or re.fullmatch(r"[0-9a-f]{64}", digest) is None:
                raise ValueError(f"delivery failure {index} has an invalid {key}")

    if sorted(attempt_indices) != list(range(1, len(attempt_indices) + 1)):
        raise ValueError(
            "results manifest attempt indices must be contiguous and one-based across takes and failures"
        )
    return manifest, parsed_outputs


def rejection_duration_matches(qc: dict[str, Any], notes: dict[str, Any]) -> bool:
    measured = qc.get("durationSeconds")
    if (not isinstance(measured, (int, float)) or isinstance(measured, bool)
            or not isinstance(notes.get("rejectedAudioDurationSeconds"), str)):
        return False
    try:
        encoded = float(notes["rejectedAudioDurationSeconds"])
        return (0 < measured < math.inf and 0 < encoded < math.inf
                and abs(measured - encoded) <= 0.0000005 + math.ulp(measured))
    except (KeyError, ValueError, TypeError, OverflowError):
        return False


def note_count(value: object) -> int | None:
    """Telemetry stores counts as decimal strings. Older fixtures may use integers."""
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        return value
    if isinstance(value, str) and re.fullmatch("[0-9]+", value):
        try:
            return int(value)
        except ValueError:
            return None
    return None


def load_engine_provenance(
    diagnostics_dir: Path, run_id: str, required: set[str] | None = None,
) -> dict[str, dict[str, Any]]:
    """Per-generation prompt provenance from the engine's own telemetry rows.

    The engine stamps synthesis rows with the character count and digest of the
    input script (``notes.promptChars`` / ``notes.promptDigest`` — the script
    text, which never includes the delivery instruction), the observed
    sampling seed, and — when the request payload carried a delivery
    instruction — the instruction receipt (``notes.instructChars`` /
    ``notes.instructDigest``). Joining the receipt back to the bench
    manifest's instruction echo is what lets the sidecar prove, from evidence
    alone, that a delivery cell's instruction actually entered the engine
    request. Resolve the unique final attempt first. An earlier attempt or
    unrelated preparation failure can legitimately have no prompt metadata.
    """
    rows_path = diagnostics_dir / "engine" / "generations.jsonl"
    if not rows_path.is_file():
        raise ValueError(f"engine telemetry rows not found: {rows_path}")
    provenance: dict[str, dict[str, Any]] = {}
    final: dict[str, tuple[int, dict[str, Any] | None]] = {}
    unparsable = 0
    # Old --keep rows can be incomplete. A damaged row that still names a
    # selected generation could be a later retry and cannot be discarded.
    selected_ids = tuple(json.dumps(key) for key in required or ())
    with rows_path.open("r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if not line:
                continue
            try:
                row = json.loads(line)
            except json.JSONDecodeError:
                row = None
            generation_id = row.get("generationID") if isinstance(row, dict) else None
            if not isinstance(row, dict) or not isinstance(generation_id, str) or not generation_id:
                if any(key in line for key in selected_ids):
                    raise ValueError("unreadable engine row for a selected benchmark generation")
                unparsable += 1
                continue
            receipt = row.get("requestReceipt")
            if required is not None and generation_id not in required:
                nested = receipt.get("generationID") if isinstance(receipt, dict) else None
                if isinstance(nested, str) and nested in required:
                    raise ValueError("conflicting engine and receipt IDs for a selected benchmark generation")
                continue
            notes = row.get("notes")
            if (not isinstance(notes, dict) or notes.get("benchRunID") != run_id
                    or row.get("layer", "engine") != "engine"):
                if required is not None:
                    raise ValueError("invalid or mismatched engine evidence for a selected benchmark generation")
                continue
            if receipt is None:
                attempt = 0
            elif isinstance(receipt, dict):
                attempt = receipt.get("retryAttempt", 0)
                if receipt.get("generationID", generation_id) != generation_id:
                    raise ValueError(f"engine row {generation_id} has a mismatched request receipt")
            else:
                raise ValueError(f"engine row {generation_id} has an invalid request receipt")
            if type(attempt) is not int or attempt < 0:
                raise ValueError(f"engine row {generation_id} has an invalid retry attempt")
            previous, _ = final.get(generation_id, (-1, None))
            if attempt >= previous:
                # Duplicate terminal records are ambiguous. A unique higher
                # retry can still replace them, regardless of log order.
                evidence = {key: row.get(key) for key in ("notes", "layer", "finishReason", "audioQC")}
                final[generation_id] = (attempt, evidence if attempt > previous else None)

    for generation_id, (_, candidate) in final.items():
        if candidate is None:
            continue
        row = candidate
        notes = row["notes"]
        chars = note_count(notes.get("promptChars"))
        if chars is None:
            raise ValueError(
                f"engine row {generation_id} carries no promptChars note; "
                "prompt provenance cannot be established"
            )
        entry: dict[str, Any] = {"promptChars": chars}
        qc = row.get("audioQC")
        if (row.get("layer") == "engine" and row.get("finishReason") == "failed"
                and isinstance(qc, dict) and qc.get("verdict") == "fail"
                and notes.get("rejectedAudioSchemaVersion") == "1"
                and rejection_duration_matches(qc, notes)):
            entry["rejection"] = {
                key: notes.get(key) for key in
                ("benchCell", "benchTakeIndex", "rejectedAudioSHA256", "rejectedAudioByteCount")
            }
        if "samplingWAVDigest" in notes:
            entry["wavDigest"] = notes["samplingWAVDigest"]
        digest = notes.get("promptDigest")
        if isinstance(digest, str) and digest:
            entry["promptDigest"] = digest
        instruct_digest = notes.get("instructDigest")
        if isinstance(instruct_digest, str) and instruct_digest:
            entry["instructDigest"] = instruct_digest
        if "instructChars" in notes:
            instruction_length = note_count(notes["instructChars"])
            if instruction_length is None:
                raise ValueError(f"engine row {generation_id} has an invalid instructChars note")
            entry["instructChars"] = instruction_length
        seed = note_count(notes.get("samplingObservedSeed", notes.get("samplingSeed")))
        if seed is not None:
            entry["seed"] = seed
        provenance[generation_id] = entry
    if unparsable:
        print(
            f"warning: {unparsable} engine telemetry row(s) could not be parsed and "
            "supply no prompt provenance",
            file=sys.stderr,
        )
    return provenance


def find_neutral(parsed: list[dict[str, Any]], target: dict[str, Any]) -> dict[str, Any] | None:
    """Find the closest neutral reference within the selected current run."""
    same_length = [
        item
        for item in parsed
        if item["delivery"] is None
        and item["mode"] == target["mode"]
        and item["model"] == target["model"]
        and item.get("speakerID") == target.get("speakerID")
        and item["length"] == target["length"]
        and item["state"] == target["state"]
    ]
    candidates = same_length or [
        item
        for item in parsed
        if item["delivery"] is None
        and item["mode"] == target["mode"]
        and item["model"] == target["model"]
        and item.get("speakerID") == target.get("speakerID")
        and item["state"] == target["state"]
    ]
    if not candidates:
        return None
    candidates.sort(key=lambda item: (abs(item["n"] - target["n"]), item["n"]))
    return candidates[0]


def check_rejection_receipts(manifest: dict[str, Any], provenance: dict[str, dict[str, Any]]) -> None:
    for group in ("referenceFailures", "deliveryFailures"):
        for failure in manifest.get(group, []):
            if failure.get("rejectedOutputStatus") != "retained":
                continue
            row = provenance.get(failure["generationID"], {})
            expected = {
                "benchCell": failure.get("cell"), "benchTakeIndex": str(failure["takeIndex"]),
                "rejectedAudioSHA256": failure["rejectedOutputSHA256"],
                "rejectedAudioByteCount": str(failure["rejectedOutputByteCount"]),
            }
            if not expected["benchCell"] or row.get("rejection") != expected:
                raise ValueError(f"attempt {failure['takeIndex']} lacks matching engine rejection evidence")


def analyze_run(
    diagnostics_dir: Path,
    results_manifest: Path,
    profile: dict[str, Any] | None = None,
) -> list[dict[str, Any]]:
    bench_dir = diagnostics_dir.parent / "outputs" / "bench"
    manifest, parsed = collect_run_outputs(bench_dir, results_manifest)
    run_id = manifest["runID"]
    deliveries = [item for item in parsed if item["delivery"]]
    if not deliveries:
        raise ValueError("current results manifest contains no delivery takes")

    # Structural pairing first, so a missing neutral surfaces before any IO.
    pairs = []
    for delivery in deliveries:
        neutral = find_neutral(parsed, delivery)
        if neutral is None:
            raise ValueError(f"current run has no neutral reference for {delivery['name']}")
        pairs.append((delivery, neutral))

    required = {entry["generationID"] for pair in pairs for entry in pair}
    required.update(
        failure["generationID"] for key in ("referenceFailures", "deliveryFailures")
        for failure in manifest.get(key, []) if failure.get("rejectedOutputStatus") == "retained"
    )
    provenance = load_engine_provenance(diagnostics_dir, run_id, required)
    check_rejection_receipts(manifest, provenance)
    for entry in parsed:
        evidence = provenance.get(entry["generationID"], {})
        if "wavDigest" in evidence and not entry.get("referenceRejected"):
            actual = hashlib.sha256(Path(entry["path"]).read_bytes()).hexdigest()
            if actual != evidence["wavDigest"]:
                raise ValueError(f"{entry['name']}: WAV does not match the engine digest")

    resolved_profile = profile if profile is not None else builtin_profile()
    profile_digest = hashlib.sha256(
        json.dumps(
            resolved_profile,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=True,
        ).encode("utf-8")
    ).hexdigest()

    results: list[dict[str, Any]] = []
    for delivery, neutral in pairs:
        instructed_provenance = provenance.get(delivery["generationID"])
        neutral_provenance = provenance.get(neutral["generationID"])
        if instructed_provenance is None or neutral_provenance is None:
            raise ValueError(
                f"no engine telemetry row for {delivery['name']} or its neutral pair; "
                "prompt provenance cannot be established"
            )
        # The end-to-end plumbing proof (v2, DP-18): the engine stamps an
        # instruction receipt (length + digest of the payload's delivery
        # instruction) on every instructed row. The instructed take must carry
        # a receipt, its digest must match the manifest's instruction echo when
        # both exist, and the paired neutral reference must carry none — an
        # instruction on the reference would poison every delta. The previous
        # guard compared promptChars, but that counts only the script text
        # (identical across the pair by design), so it could never pass live.
        instruct_echo = delivery.get("deliveryInstruction")
        if instruct_echo is not None and not str(instruct_echo).strip():
            raise ValueError(
                f"{delivery['name']}: manifest carries an empty deliveryInstruction"
            )
        receipt_chars = instructed_provenance.get("instructChars")
        if not isinstance(receipt_chars, int) or receipt_chars <= 0:
            raise ValueError(
                f"{delivery['name']}: engine row carries no delivery-instruction "
                "receipt (instructChars); the delivery instruction did not reach "
                "the engine"
            )
        receipt_digest = instructed_provenance.get("instructDigest")
        if instruct_echo is not None and receipt_digest is not None:
            echo_digest = hashlib.sha256(str(instruct_echo).encode("utf-8")).hexdigest()
            if echo_digest != receipt_digest:
                raise ValueError(
                    f"{delivery['name']}: engine instruction receipt does not match "
                    "the manifest's deliveryInstruction echo; a different "
                    "instruction reached the engine"
                )
        if neutral_provenance.get("instructChars"):
            raise ValueError(
                f"{delivery['name']}: the paired neutral reference carries a "
                "delivery-instruction receipt; the reference is not neutral"
            )
        instructed_metrics = analyze(delivery["path"])
        neutral_metrics = analyze(neutral["path"])
        if "error" in instructed_metrics or "error" in neutral_metrics:
            raise ValueError(f"prosody analysis failed for current output {delivery['name']}")
        deltas = {
            "dF0Std": round(instructed_metrics["f0_std_hz"] - neutral_metrics["f0_std_hz"], 2),
            "dRateCV": round(instructed_metrics["rate_cv"] - neutral_metrics["rate_cv"], 3),
            "dPauseRatio": round(
                instructed_metrics["pause_ratio"] - neutral_metrics["pause_ratio"], 3
            ),
            "dRoughness": round(
                instructed_metrics["energy_roughness"] - neutral_metrics["energy_roughness"], 3
            ),
        }
        results.append(
            {
                "runID": run_id,
                "runLabel": manifest.get("label"),
                "seed": instructed_provenance.get("seed", manifest.get("seed")),
                "instructEcho": instruct_echo,
                "promptChars": instructed_provenance["promptChars"],
                "neutralPromptChars": neutral_provenance["promptChars"],
                "promptDigest": instructed_provenance.get("promptDigest"),
                "neutralPromptDigest": neutral_provenance.get("promptDigest"),
                "generationID": delivery["generationID"],
                "neutralGenerationID": neutral["generationID"],
                "neutralReferenceAccepted": not neutral.get("referenceRejected", False),
                "neutralReferenceQualityFlags": list(
                    neutral.get("referenceQualityFlags") or []
                ),
                "mode": delivery["mode"],
                "model": delivery["model"],
                "speakerID": delivery.get("speakerID"),
                "length": delivery["length"],
                "delivery": delivery["delivery"],
                "profileDigest": profile_digest,
                "deliveryWav": delivery["name"],
                "neutralWav": neutral["name"],
                "durationSec": instructed_metrics["durationSec"],
                **deltas,
                # Legacy key, kept byte-compatible: this is the instructed
                # take's ABSOLUTE expressiveness (the formula over its own
                # metrics), published as deliveryProsodyEffect since the
                # delivery bench began. It is not a paired effect (audit #9).
                "prosodyEffect": round(
                    prosody_effect(
                        {
                            key: instructed_metrics[key]
                            for key in ("f0_std_hz", "rate_cv", "pause_ratio", "energy_roughness")
                        },
                        profile,
                    ),
                    2,
                ),
                # The paired effect prosody_effect() is defined on: the same
                # formula over the instructed-minus-neutral deltas above. It is
                # computed from the rounded deltas this row publishes, so a
                # record reproduces it exactly from its deliveryD* metrics.
                "pairedProsodyEffect": round(
                    prosody_effect(
                        {
                            "f0_std_hz": deltas["dF0Std"],
                            "rate_cv": deltas["dRateCV"],
                            "pause_ratio": deltas["dPauseRatio"],
                            "energy_roughness": deltas["dRoughness"],
                        },
                        resolved_profile,
                    ),
                    2,
                ),
                "deliveryMetrics": instructed_metrics,
                "neutralMetrics": neutral_metrics,
                # Per-take prosody gate verdict from the same analysis pass, so
                # downstream typed quality reports can fold a real verdict
                # instead of re-deriving thresholds.
                "qualityGate": evaluate_metrics(instructed_metrics, resolved_profile),
                # Per-preset adherence verdict against the same-seed neutral
                # pair; carries the profile's delivery_expectations identity
                # through the shared profileDigest.
                "deliveryGate": evaluate_delivery(
                    instructed_metrics,
                    neutral_metrics,
                    delivery["delivery"],
                    resolved_profile,
                ),
            }
        )
    attach_cell_verdicts(results, resolved_profile)
    return results


def attach_cell_verdicts(results: list[dict[str, Any]], profile: dict[str, Any]) -> None:
    """Give every row its cell's adherence verdict (audit #39).

    The per-take `deliveryGate` flags stay as diagnostics; the verdict of the
    cell (all of this run's takes sharing mode, model, speaker, length and
    delivery) is the adherence verdict. A cell with fewer takes than the
    minimum is `insufficient`.
    """
    cells: dict[tuple[Any, ...], list[dict[str, Any]]] = {}
    for row in results:
        cells.setdefault(delivery_cell_key(row), []).append(row)
    for rows in cells.values():
        verdict = evaluate_delivery_cell(
            [
                row["deliveryGate"].get("metrics") or {}
                for row in rows
                if not set(row["deliveryGate"].get("flags") or []) & set(ANALYSIS_FAILURE_FLAGS)
            ],
            rows[0]["delivery"],
            profile,
        )
        for row in rows:
            row["deliveryCellGate"] = verdict


def write_results(diagnostics_dir: Path, results: list[dict[str, Any]]) -> Path:
    diagnostics_dir.mkdir(parents=True, exist_ok=True)
    output_path = diagnostics_dir / "bench-prosody.json"
    descriptor, temporary_name = tempfile.mkstemp(
        prefix=".bench-prosody-", suffix=".json", dir=diagnostics_dir
    )
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(results, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary_name, output_path)
    except BaseException:
        try:
            os.unlink(temporary_name)
        except FileNotFoundError:
            pass
        raise
    return output_path


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Post-process the current bench run's delivery WAVs with prosody analysis."
    )
    parser.add_argument("diagnostics_dir", type=Path, help="current runtime diagnostics directory")
    parser.add_argument(
        "--results-manifest",
        type=Path,
        required=True,
        help="current run's immutable bench-results.json",
    )
    parser.add_argument(
        "--prosody-profile",
        default="",
        help="path to a prosody profile JSON (default: built-in)",
    )
    args = parser.parse_args()
    try:
        profile = load_profile(args.prosody_profile) if args.prosody_profile else None
        results = analyze_run(args.diagnostics_dir, args.results_manifest, profile)
        output_path = write_results(args.diagnostics_dir, results)
    except (OSError, ValueError) as error:
        raise SystemExit(f"delivery prosody analysis failed: {error}") from error
    print(f"wrote {output_path} ({len(results)} current-run delivery/neutral pairs)")


if __name__ == "__main__":
    main()
