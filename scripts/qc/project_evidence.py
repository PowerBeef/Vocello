"""Private CLI attempt receipts. Only typed fields survive the process boundary."""

from __future__ import annotations

from dataclasses import dataclass
import hashlib
from pathlib import Path
import re
from typing import Any
import wave

from qc import store
from qc.review_contract import MultimodalError

MAX_SEGMENTS = 100  # CLILimits.longFormMaximumSegments
FINISH = ("eos", "max_tokens", "failed", "cancelled")
QC_REASONS = ("audio.quality_rejected", "audio.quality_rejected.silent_gap",
              "audio.quality_rejected.no_speech", "audio.quality_rejected.unstable")
FLAGS = ("nonfinite", "empty", "near_silent", "low_level", "silent", "dropout", "cadence",
         "terminal_silence", "clipping", "clicks", "hot", "onset_step_burst", "dc_offset",
         "speaking_rate_slow", "speaking_rate_fast")


def categories(raw: Any) -> list[str] | None:
    if not isinstance(raw, list):
        return None
    keys = [item.partition(":")[0] if isinstance(item, str) else "" for item in raw]
    return sorted({key if key in FLAGS else "unknown" for key in keys})


def _stop(document: dict, outcome: str) -> dict:
    error = document.get("error")
    error = error if isinstance(error, dict) else {}
    detail = error.get("detail")
    detail = detail if isinstance(detail, dict) else {}
    reason = detail.get("reason")
    index = detail.get("segment")
    if type(index) is not int or not 0 <= index < MAX_SEGMENTS:
        index = None
    stage = "joined" if detail.get("stage") == "joined" else "segment" if index is not None else None
    if outcome == "generated":
        return {"reason": None, "stage": None, "stopIndex": None, "requiredFailures": None}
    if outcome == "refused" and error.get("code") == "qc_rejected":
        category = reason if reason in QC_REASONS else "qc_rejected"
    elif outcome == "refused" and error.get("code") == "generation_failed" and reason == "generation.incomplete":
        category = reason
    else:
        category = "unknown"
    return {"reason": category, "stage": stage, "stopIndex": index if stage == "segment" else None,
            "requiredFailures": categories(detail.get("qcRequiredFailures"))}


@dataclass(frozen=True)
class Saved:
    # Paths and the raw document stay in memory. Only snapshot is written.
    paths: dict[int, Path]
    document: dict
    snapshot: dict


def _require(condition: bool) -> None:
    if not condition:
        raise MultimodalError("inconsistent saved project evidence")


def _audio(path: Path) -> dict:
    _require(path.is_file() and not path.is_symlink())
    with wave.open(str(path), "rb") as audio:
        frames = audio.getnframes()
        _require(audio.getnchannels() == 1 and audio.getsampwidth() == 2
                 and audio.getframerate() == 24000 and frames > 0)
        payload = audio.readframes(frames)
        _require(len(payload) == frames * 2)
    return {"frames": frames, "wavSHA256": store.audio_sha256(path),
            "pcmSHA256": hashlib.sha256(payload).hexdigest()}


def _contents(wav: Path) -> Saved:
    folder = wav.with_name(wav.stem + "_segments")
    _require(not wav.parent.is_symlink() and not wav.is_symlink() and not folder.is_symlink())
    # CLI uses an alternate folder only on collision. These arms always start empty.
    _require(not any(folder.parent.glob(folder.name + "-*")))
    paths: dict[int, Path] = {}
    metadata = None
    if folder.exists():
        _require(folder.is_dir())
        for path in folder.iterdir():
            _require(not path.is_symlink() and path.is_file())
            if match := re.fullmatch(r"segment_(\d{3})(?:_[a-fA-F0-9-]{36})?\.wav", path.name):
                index = int(match[1])
                _require(index < MAX_SEGMENTS and index not in paths)
                paths[index] = path
            elif path.name == "retained-segments.json" or re.fullmatch(r"long_form_manifest_[\w-]+\.json", path.name):
                _require(metadata is None)
                metadata = path
            else:
                raise MultimodalError("unexpected saved project artifact")
    mode = "unindexed" if paths else "none"
    document: dict = {}
    planned = plan_digest = None
    records: list = []
    plan: dict = {}
    assembly: dict = {}
    if metadata:
        document = store.read_json(metadata)
        if metadata.name == "retained-segments.json":
            mode = "recovery"
            _require(document["schemaVersion"] == 1)
            records, plan_digest = document["segments"], document["planDigest"]
        else:
            mode = "assembly"
            _require(document["schemaVersion"] == 4 and document["manifestKind"] == "long_form_generation")
            plan = document["plan"]
            assembly = document["assembly"]
            records, plan_digest = document["execution"]["segments"], plan["planDigest"]
            planned = len(plan["segments"])
            _require(0 < planned == len(paths) == plan["segmentCount"] == assembly["segmentCount"]
                     == len(assembly["segments"]) and sorted(paths) == list(range(planned)))
            _require(wav.is_file() and assembly["outputDigest"] == store.audio_sha256(wav))
        _require(isinstance(plan_digest, str) and re.fullmatch("[0-9a-f]{64}", plan_digest) is not None)
        _require(isinstance(records, list) and len(records) == len(paths) > 0)

    segments = []
    for ordinal, index in enumerate(sorted(paths)):
        path = paths[index]
        audio = _audio(path)
        row = records[ordinal] if records else {}
        if records:
            # CLI and recovery indices are zero-based. Plan and execution are one-based.
            _require(type(row["index"]) is int and row["index"] == index + int(mode == "assembly"))
            if mode == "recovery":
                _require(Path(row["audioPath"]) == path.absolute() and row["outputWAVDigest"] == audio["wavSHA256"])
            else:
                step = plan["segments"][index]
                joined = assembly["segments"][index]
                _require(type(step["index"]) is int and step["index"] == index + 1
                         and step["segmentID"] == row["segmentID"] == joined["segmentID"]
                         and row["effectiveSeed"] == step["effectiveSubseed"] and row["generated"] is True
                         and joined["sourceFrameCount"] == audio["frames"])
        finish = row.get("finishReason")
        segments.append({"index": index, **audio, "warnings": categories(row.get("qcWarnings")),
                         "finishReason": finish if finish in FINISH else None})
    return Saved(paths, document, {"source": mode, "manifestSHA256": store.sha256_file(metadata) if metadata else None,
                                   "planDigest": plan_digest, "planned": planned, "saved": segments})


def read_saved(wav: Path) -> Saved:
    try:
        return _contents(wav)
    except (OSError, EOFError, wave.Error, KeyError, IndexError, ValueError, TypeError, AttributeError) as error:
        raise MultimodalError("unverifiable saved project evidence") from error


def _verify_result(saved: Saved, result: dict) -> list[str | None]:
    rows = result.get("longFormSegments") or []
    snapshot = saved.snapshot
    _require(snapshot["source"] == "assembly" and snapshot["planDigest"] == result["longFormPlanDigest"]
             and len(rows) == len(saved.paths))
    finishes = []
    for i, segment in enumerate(rows):
        audio = snapshot["saved"][i]
        step = saved.document["plan"]["segments"][i]
        _require(type(segment["index"]) is int and segment["index"] == i
                 and Path(segment["audioPath"]) == saved.paths[i].absolute()
                 and segment["segmentID"] == step["segmentID"]
                 and segment["effectiveSeed"] == str(step["effectiveSubseed"])
                 and segment.get("outputWAVDigest") in (None, audio["wavSHA256"])
                 and categories(segment.get("qcWarnings")) == audio["warnings"])
        finish = segment.get("finishReason")
        finishes.append(finish if finish in FINISH else None)
    return finishes


def capture(wav: Path, document: dict, outcome: str) -> dict:
    """Record a malformed attempt before stopping. Never infer a failure index from a count."""
    receipt: dict[str, Any] = {"schemaVersion": 1, "cliOutcome": outcome, **_stop(document, outcome),
                               "finalOutput": wav.exists() or wav.is_symlink(), "valid": False}
    try:
        saved = read_saved(wav)
        receipt["project"] = saved.snapshot
        _require(receipt["finalOutput"] == (outcome == "generated"))
        _require(saved.snapshot["source"] != "recovery" or not receipt["finalOutput"])
        if receipt["finalOutput"]:
            _require(wav.is_file())
            receipt["finalSHA256"] = store.audio_sha256(wav)
            result = document["result"]
            _require(isinstance(result, dict))
            if result.get("longForm") or result.get("longFormSegments") or saved.paths:
                receipt["finishReasons"] = _verify_result(saved, result)
        _require(receipt["stopIndex"] not in saved.paths)
        receipt["valid"] = True
    except (OSError, KeyError, IndexError, TypeError, AttributeError, ValueError):
        pass
    return receipt


def verify(wav: Path, outcome: str, receipt: dict) -> None:
    """Old outcomes have no receipt. A present receipt must still match every retained file."""
    if (not isinstance(receipt, dict) or receipt.get("schemaVersion") != 1
            or receipt.get("valid") is not True or receipt.get("cliOutcome") != outcome
            or receipt.get("finalOutput") is not (outcome == "generated") or wav.is_symlink()
            or receipt.get("finalOutput") is not wav.exists()
            or (wav.exists() and (not wav.is_file() or store.audio_sha256(wav) != receipt.get("finalSHA256")))
            or store.canonical_json(read_saved(wav).snapshot) != store.canonical_json(receipt.get("project"))):
        raise MultimodalError("changed project receipt")


def refusal_signature(receipt: dict) -> tuple:
    """Compare reproducible facts only. Container metadata can vary between repeats."""
    project = receipt["project"]
    return (receipt["reason"], receipt["stage"], receipt["stopIndex"], receipt["requiredFailures"],
            project["source"], project["planDigest"],
            [(s["index"], s["pcmSHA256"], s["finishReason"], s["warnings"]) for s in project["saved"]])
