#!/usr/bin/env python3
"""The data steps of scripts/ui_test.sh, as tested functions behind one command line.

The UI runner used to carry these as inline `python3 -` heredocs, which tests could reach
only by cutting the Python out of the shell text. Each subcommand behaves exactly as the
inline code did:

    script-file PATH                  refuse a startup-parity script that is not 1...2000
                                      non-NUL UTF-8 characters
    matrix MODES LENGTHS WARM         refuse a benchmark matrix outside custom,design,clone x
                                      short,medium,long or a warm count below 1
    run-metadata OUT ARG...           write run.json atomically (the 19 values after OUT, in
                                      the order `write_run_metadata` passes them)
    export-attachments RESULT OUT     export an xcresult's attachments in its own process
                                      group, bounded at 60 s, retiring the group on any exit
    index-screenshots ATTACHMENTS OUT gather the exported images under readable names in
                                      OUT with an index.json (test, name, time, failure flag)
                                      for review; text stubs of unfinished captures are skipped
    long-form-model FROM TO           stage a private copy of the installed Built-in Voice model
    design-reuse-models FROM TO       stage isolated Mac loading and generation models
    design-reuse-summary RUN         verify the Design, enrollment and Clone artifacts
    long-form-summary RUN             pair the timed original manifest and its engine rows
                                      in the run's isolated Mac long-form profile
    virtual-mic [PATH]                the recording journey's synthetic microphone WAV

Refusals print `error: ...` to stderr and exit 1. Only the standard library: the runner
uses whichever `python3` is on PATH.
"""
from __future__ import annotations

import contextlib
import hashlib
import json
import math
import os
import re
import shutil
import signal
import sqlite3
import struct
import subprocess
import sys
import tempfile
import wave
from pathlib import Path
from types import FrameType
from typing import Any

if __package__:
    from . import jsonio
else:
    import jsonio

MODES = {"custom", "design", "clone"}
LENGTHS = {"short", "medium", "long"}
VIRTUAL_MIC = "/tmp/vocello-ui-virtual-mic.wav"
# The values `write_run_metadata` passes after the output path, in order.
RUN_METADATA_FIELDS: tuple[str, ...] = (
    "platform", "lane", "run_id", "modes", "lengths", "warm", "label", "started_at", "finished_at",
    "status", "exit_code", "audit_source_id", "control_scenario", "control_resume",
    "control_resume_run_ids", "control_resume_take_start", "control_take_limit",
    "candidate_evidence", "scenario",
)


class Refusal(Exception):
    """An invalid lane argument; the message is printed as the runner's error."""


def check_script_file(data: bytes) -> None:
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise Refusal("error: --script-file must be UTF-8") from None
    if not text.strip() or "\x00" in text or not 1 <= len(text) <= 2000:
        raise Refusal("error: --script-file must contain 1...2000 non-NUL characters")


def check_matrix(modes_argument: str, lengths_argument: str, warm_argument: str) -> None:
    modes = [value.strip() for value in modes_argument.split(",") if value.strip()]
    lengths = [value.strip() for value in lengths_argument.split(",") if value.strip()]
    try:
        warm = int(warm_argument)
    except ValueError:
        raise Refusal("error: --warm must be an integer") from None
    if not modes or len(modes) != len(set(modes)) or set(modes) - MODES:
        raise Refusal("error: --modes must be a unique subset of custom,design,clone")
    if not lengths or len(lengths) != len(set(lengths)) or set(lengths) - LENGTHS:
        raise Refusal("error: --lengths must be a unique subset of short,medium,long")
    if warm < 1:
        raise Refusal("error: --warm must be at least 1")


def _focus(payload: dict[str, Any], scenario: str, evidence_class: str, modes: list[str]) -> None:
    payload["scenario"] = scenario
    payload["evidenceClass"] = evidence_class
    payload["modes"] = modes
    payload["lengths"] = []
    payload["warm"] = 0


def run_metadata(values: dict[str, str], directory: Path) -> dict[str, Any]:
    """run.json's payload: the matrix as run, narrowed for focused and special lanes.

    `directory` is where run.json lives; a candidate run reads candidate-identity.json
    beside it."""
    payload: dict[str, Any] = {
        "platform": values["platform"], "lane": values["lane"], "runID": values["run_id"],
        "modes": values["modes"].split(","), "lengths": values["lengths"].split(","),
        "warm": int(values["warm"]), "label": values["label"], "status": values["status"],
        "startedAt": values["started_at"], "finishedAt": values["finished_at"] or None,
        "exitCode": int(values["exit_code"]) if values["exit_code"] else None,
        "schemaVersion": 2,
    }
    platform, lane, scenario = payload["platform"], payload["lane"], values["scenario"]
    if lane == "marketing":
        payload["evidenceClass"] = "marketing-assets"
        payload["scenario"] = scenario
        payload["warm"] = 0
        payload["lengths"] = []
    if platform == "macos" and lane == "smoke" and scenario:
        payload["scenario"] = scenario
        payload["evidenceClass"] = "focused-smoke"
        if scenario in ("design-enrollment", "clone-reference", "long-form", "line-batch", "preview-switch"):
            mode = {"design-enrollment": "design", "clone-reference": "clone"}.get(scenario, "custom")
            _focus(payload, scenario, "focused-smoke", [mode])
        if scenario == "design-reuse":
            _focus(payload, scenario, "focused-smoke", ["design", "clone"])
        if scenario in ("long-form-recovery", "saved-voices-states", "model-update"):
            _focus(payload, scenario, "focused-smoke", [])
    if platform == "ios" and lane == "smoke":
        if scenario == "foreground-exit":
            payload["scenario"] = scenario
            payload["evidenceClass"] = "focused-smoke"
        elif scenario in ("startup-retry", "record-then-play", "studio-layout"):
            _focus(payload, scenario, "focused-smoke", [])
        elif scenario == "background-warmup":
            _focus(payload, scenario, "focused-smoke", ["clone", "custom"])
        elif scenario == "long-form":
            _focus(payload, scenario, "focused-smoke", ["custom"])
        elif scenario == "update-models":
            _focus(payload, scenario, "device-maintenance", [])
    if values["audit_source_id"]:
        payload["treeFingerprint"] = values["audit_source_id"]
        payload["controlAuditScenario"] = values["control_scenario"]
        payload["controlObservationSchemaVersion"] = 2
        payload["controlEvidenceVersion"] = 2
        payload["controlTakeStart"] = int(values["control_resume_take_start"])
        payload["controlTakeLimit"] = int(values["control_take_limit"])
    if values["control_resume"]:
        payload["resumedFrom"] = values["control_resume"]
    if values["control_resume_run_ids"]:
        payload["resumeRunIDs"] = values["control_resume_run_ids"].split(",")
    if values["candidate_evidence"]:
        payload["evidenceClass"] = "preinstalled-candidate-black-box"
        payload["lane"] = "candidate-smoke"
        payload["scenario"] = scenario or "navigation"
        payload["modes"] = []
        payload["lengths"] = []
        payload["warm"] = 0
        identity = directory / "candidate-identity.json"
        if identity.is_file():
            payload["candidateIdentity"] = json.loads(identity.read_text())
    if scenario == "history-transcript":
        _focus(payload, scenario, "read-only-history-observation", [])
    return payload


def write_json_atomically(path: Path, payload: dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=f".{path.name}.", dir=path.parent)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
            json.dump(payload, stream, indent=2, sort_keys=True)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


class ExportInterrupted(BaseException):
    def __init__(self, signum: int) -> None:
        super().__init__(signum)
        self.signum = signum


def _interrupted(signum: int, _frame: FrameType | None) -> None:
    raise ExportInterrupted(signum)


def export_attachments(result: str, output: str) -> int:
    """`xcresulttool export attachments` in a new session: 124 after 60 s, 128+N on
    SIGINT or SIGTERM, else its own status. Whatever happens, the group is sent SIGTERM,
    given 2 s, then SIGKILL, so no descendant outlives the export."""
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, _interrupted)
    process: subprocess.Popen[bytes] | None = None
    status = 1
    try:
        process = subprocess.Popen(["xcrun", "xcresulttool", "export", "attachments", "--path", result,
                                    "--output-path", output], start_new_session=True)
        status = process.wait(timeout=60)
    except subprocess.TimeoutExpired:
        status = 124
    except ExportInterrupted as interruption:
        status = 128 + interruption.signum
    finally:
        # Signals can arrive while the export group is being retired. Preserve the
        # first outcome and always finish cleanup before returning it to the shell.
        signal.signal(signal.SIGINT, signal.SIG_IGN)
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        if process is not None:
            def stop_group(sig: int) -> None:
                assert process is not None
                try:
                    os.killpg(process.pid, sig)
                except ProcessLookupError:
                    pass
            stop_group(signal.SIGTERM)
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
            # Retire descendants even when the export parent already exited.
            stop_group(signal.SIGKILL)
            process.wait()
    return status


_EXPORT_SUFFIX = re.compile(r"_\d+_[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}(?:\.[A-Za-z0-9]+)?$")


def _image_kind(path: Path) -> str | None:
    """png, jpeg or heic from the file's own bytes; None for anything else, such as the
    'Finished test run with pending attachment' text an unfinished capture leaves."""
    try:
        with path.open("rb") as handle:
            head = handle.read(16)
    except OSError:
        return None
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if head.startswith(b"\xff\xd8\xff"):
        return "jpeg"
    if head[4:8] == b"ftyp" and head[8:12] in {b"heic", b"heix", b"mif1", b"msf1"}:
        return "heic"
    return None


def _slug(name: str) -> str:
    stem = _EXPORT_SUFFIX.sub("", name)
    stem = re.sub(r"[^A-Za-z0-9._-]+", "-", stem).strip("-.")
    return stem[:80] or "attachment"


def named_failure_capture(name: object) -> bool:
    """Recognize Vocello failure attachments even if XCTest did not mark them."""
    return isinstance(name, str) and (
        name in {"app-at-failure", "window-at-failure", "desktop-at-failure"}
        or re.fullmatch(r"failure--\[[\w.]+ \w+\]", name) is not None
    )


def index_screenshots(attachments: Path, out: Path) -> int:
    """Every exported image in time order as NNN-<name>.png|jpg in `out`, hard-linked
    when it can be (HEIC converted to PNG with sips), plus out/index.json. The index
    names the test, the attachment name, its time, whether XCTest or the runner flagged a failure
    and whether a test named it or XCTest captured it automatically; no device fields."""
    manifest_path = attachments / "manifest.json"
    entries: list[dict[str, Any]] = []
    if manifest_path.is_file():
        for test in json.loads(manifest_path.read_text()):
            for item in test.get("attachments") or []:
                entries.append({**item, "_test": test.get("testIdentifier", "")})
    entries.sort(key=lambda item: (float(item.get("timestamp") or 0), str(item.get("exportedFileName"))))
    out.mkdir(parents=True, exist_ok=True)
    indexed: list[dict[str, Any]] = []
    skipped = 0
    seen: set[str] = set()
    for item in entries:
        exported = str(item.get("exportedFileName") or "")
        source = attachments / exported
        kind = _image_kind(source)
        if not exported or kind is None or exported in seen:
            skipped += kind is None
            continue
        seen.add(exported)
        human = str(item.get("suggestedHumanReadableName") or exported)
        name = _EXPORT_SUFFIX.sub("", human)
        automatic = human.startswith("Screenshot ")
        extension = "jpg" if kind == "jpeg" else "png"
        target = out / f"{len(indexed) + 1:03d}-{_slug(human)}.{extension}"
        if kind == "heic":
            converted = subprocess.run(["sips", "-s", "format", "png", str(source), "--out", str(target)],
                                       capture_output=True)
            if converted.returncode != 0:
                skipped += 1
                continue
        else:
            try:
                os.link(source, target)
            except OSError:
                shutil.copy2(source, target)
        indexed.append({
            "file": target.name,
            "test": item["_test"],
            "name": name,
            "timestamp": item.get("timestamp"),
            "failure": bool(item.get("isAssociatedWithFailure")) or named_failure_capture(name),
            "source": "automatic" if automatic else "named",
        })
    write_json_atomically(out / "index.json", {
        "schemaVersion": 1, "screenshots": indexed, "skippedNonImages": skipped,
    })
    return len(indexed)


def copy_profile_models(source: Path, destination: Path, *, design_reuse: bool = False) -> None:
    """Keep model inventory and writable install metadata local to one smoke profile."""
    catalog_path = Path(__file__).resolve().parents[2] / "Sources/Resources/qwenvoice_production_model_catalog.json"
    catalog = json.loads(catalog_path.read_text(encoding="utf-8"))
    requested = ("pro_custom", "pro_design", "pro_clone") if design_reuse else ("pro_custom",)
    folders = []
    for model_id in requested:
        names = [item["folder"] for item in catalog["artifacts"]
                 if item["modelID"] == model_id and item["variantID"] == "speed" and "macOS" in item["platforms"]]
        if len(names) != 1 or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]+", names[0]):
            raise Refusal("missing or ambiguous installed model")
        model = source / names[0]
        if not model.is_dir() or model.is_symlink() or any(p.is_symlink() for p in model.rglob("*")):
            raise Refusal("isolated smoke needs installed models without nested links")
        folders.append(model)
    if destination.is_symlink() or not destination.is_dir() or any(destination.iterdir()):
        raise Refusal("expected a new empty profile models directory")
    for model in folders:
        target = destination / model.name
        if sys.platform == "darwin":
            # Prefer filesystem cloning like copy_tree_clone_first in build_cache.sh.
            subprocess.run(["/bin/cp", "-cR", str(model), str(target)], check=True, capture_output=True)
        else:
            shutil.copytree(model, target)


def _read_studio_take(directory: Path) -> tuple[Path, int, bytes]:
    """Exactly one complete mono PCM16 generation. Compare the audio separately from WAV metadata."""
    if directory.is_symlink() or not directory.is_dir():
        raise Refusal("missing a private Studio output directory")
    paths = list(directory.glob("*.wav"))
    if len(paths) != 1 or paths[0].is_symlink() or not paths[0].is_file():
        raise Refusal("expected one regular Studio WAV per mode")
    with wave.open(str(paths[0]), "rb") as audio:
        frames = audio.getnframes()
        if (audio.getnchannels(), audio.getsampwidth(), audio.getframerate()) != (1, 2, 24000) or frames < 1:
            raise Refusal("expected a 24 kHz mono PCM16 Studio take")
        digest = hashlib.sha256()
        remaining, audible = frames, False
        while remaining:
            width = min(remaining, 24000)
            chunk = audio.readframes(width)
            if len(chunk) != width * 2:
                raise Refusal("truncated Studio take")
            audible |= bool(chunk.strip(b"\x00"))
            digest.update(chunk)
            remaining -= width
        if not audible:
            raise Refusal("empty Studio waveform")
    return paths[0], frames, digest.digest()


def _check_studio_history(profile: Path, design: Path, clone: Path, transcript: str | None) -> str:
    """Bind the two published files to the actual model inputs. Only read the new run's History."""
    database = profile / "history.sqlite"
    if (not database.is_file() or any(p.is_symlink() for p in profile.glob("history.sqlite*"))
            or database.resolve() != profile.resolve() / database.name):
        raise Refusal("missing isolated Studio History")
    uri = database.absolute().as_uri() + "?mode=ro"
    with contextlib.closing(sqlite3.connect(uri, uri=True)) as conn:
        rows = conn.execute("SELECT mode, audioPath, completionReceipt FROM generations LIMIT 3").fetchall()
    if len(rows) != 2 or {r[0] for r in rows} != {"design", "clone"}:
        raise Refusal("expected one Design and one Clone History row")
    conditioning = "clone_transcript_backed" if transcript else "clone_audio_only"
    digest = hashlib.sha256(transcript.encode("utf-8")).hexdigest() if transcript else None
    for mode, path, raw in rows:
        take = design if mode == "design" else clone
        if not isinstance(path, str) or not Path(path).is_absolute() or Path(path).resolve() != take.resolve():
            raise Refusal("unexpected Studio file in History")
        receipt = json.loads(raw) if isinstance(raw, (bytes, str)) else None
        if (not isinstance(receipt, dict) or receipt.get("schemaVersion") != 1
                or receipt.get("outputWAVDigest") != jsonio.sha256_file(take)):
            raise Refusal("Studio output digest differs from History")
        request = receipt.get("request")
        if (not isinstance(request, dict) or request.get("schemaVersion") != 3
                or request.get("conditioningMode") != ("voice_design" if mode == "design" else conditioning)
                or request.get("referenceAudioDigest") != (jsonio.sha256_file(design) if mode == "clone" else None)
                or request.get("referenceTranscriptDigest") != (digest if mode == "clone" else None)):
            raise Refusal("Studio conditioning differs from the saved Design voice")
    return conditioning


def design_reuse_summary(run: Path) -> dict[str, Any]:
    profile = run / "design-reuse-profile"
    takes, voices = profile / "takes", profile / "voices"
    if any(p.is_symlink() or not p.is_dir() for p in (run, profile, takes, voices)):
        raise Refusal("expected private Design and Clone directories")
    design, first, source = _read_studio_take(takes / "VoiceDesign")
    clone, second, reused = _read_studio_take(takes / "Clones")
    enrolled, saved_frames, saved = _read_studio_take(voices)
    if (source == reused or (source, first) != (saved, saved_frames) or design.samefile(enrolled)
            or jsonio.sha256_file(design) != jsonio.sha256_file(enrolled)):
        raise Refusal("expected an independent copy of the Design take and a distinct Clone waveform")
    path = enrolled.with_suffix(".voice.json")
    if path.is_symlink() or not path.is_file():
        raise Refusal("missing enrollment metadata")
    metadata = json.loads(path.read_text(encoding="utf-8"))
    if (not isinstance(metadata, dict) or metadata.get("schemaVersion") != 1
            or metadata.get("generatedSourceMode") != "design"):
        raise Refusal("expected a saved voice from Voice Design")
    sidecar = enrolled.with_suffix(".txt")
    route = metadata.get("transcriptSource")
    if (sidecar.is_symlink() or route not in ("sidecar", "automatic", "manual", "audio_only")
            or (sidecar.exists() if route == "audio_only" else not sidecar.is_file())):
        raise Refusal("enrollment transcript source and sidecar disagree")
    transcript = None if route == "audio_only" else sidecar.read_bytes().decode("utf-8").strip()
    if transcript == "":
        raise Refusal("empty enrollment transcript")
    conditioning = _check_studio_history(profile, design, clone, transcript)
    return {"schemaVersion": 1, "sampleRate": 24000, "designFrames": first, "cloneFrames": second,
            "conditioningMode": conditioning, "historyReceiptsVerified": True,
            "referenceCopyVerified": True, "differentClonePCM": True, "transcriptSource": route}


def _read_project_manifest(path: Path) -> dict[str, Any]:
    """A successful project, with one durable identity for each generated segment."""
    if path.is_symlink() or not path.is_file():
        raise Refusal("missing long-form project receipt")
    data = json.loads(path.read_text(encoding="utf-8"))
    if (not isinstance(data, dict) or data.get("schemaVersion") != 4
            or data.get("manifestKind") != "long_form_generation"):
        raise Refusal("invalid long-form project receipt")
    plan, assembly, execution = (data.get(key) for key in ("plan", "assembly", "execution"))
    if (not isinstance(plan, dict) or not isinstance(assembly, dict) or not isinstance(execution, dict)
            or not isinstance(plan.get("planDigest"), str) or not re.fullmatch("[0-9a-f]{64}", plan["planDigest"])
            or assembly.get("outputReadable") is not True
            or not isinstance(assembly.get("outputDigest"), str)
            or not re.fullmatch("[0-9a-f]{64}", assembly["outputDigest"])
            or any(type(assembly.get(k)) is not int or assembly[k] <= 0 for k in ("sampleRate", "outputFrameCount"))):
        raise Refusal("missing plan or unreadable long-form assembly")
    segments = execution.get("segments")
    if (not isinstance(segments, list) or not segments
            or any(type(x.get("segmentCount")) is not int or x["segmentCount"] != len(segments)
                   for x in (plan, assembly))):
        raise Refusal("inconsistent long-form segment counts")
    seen: set[str] = set()
    for index, row in enumerate(segments, 1):
        if (not isinstance(row, dict) or type(row.get("index")) is not int or row["index"] != index
                or row.get("generated") is not True or row.get("qcPassed") is not True
                or not isinstance(row.get("segmentID"), str) or not row["segmentID"]
                or not isinstance(row.get("generationID"), str) or not row["generationID"].strip()
                or row["generationID"].lower() in seen or not _finite_metric(row.get("audioDurationSeconds"))
                or row["audioDurationSeconds"] <= 0):
            raise Refusal("incomplete or duplicate long-form segment evidence")
        seen.add(row["generationID"].lower())
    return data


def _verify_joined_audio(outputs: Path, original: dict[str, Any], revised: dict[str, Any]) -> None:
    """Both accepted History revisions keep a WAV. Equal bytes still need two files."""
    expected = [(item["outputDigest"], item["outputFrameCount"], item["sampleRate"])
                for item in (original, revised)]
    joins = list(outputs.glob("long_form_joined_*.wav"))
    if len(joins) != len(expected):
        raise Refusal("expected a retained joined WAV for each revision")
    for path in joins:
        if path.is_symlink() or not path.is_file():
            raise Refusal("expected a regular joined WAV")
        try:
            with wave.open(str(path), "rb") as audio:
                frames, rate = audio.getnframes(), audio.getframerate()
                if frames < 1 or audio.getnchannels() != 1 or audio.getsampwidth() != 2:
                    raise Refusal("expected a mono PCM16 joined WAV")
                # A header may advertise frames beyond the actual end of the file.
                audio.setpos(frames - 1)
                if len(audio.readframes(1)) != 2:
                    raise Refusal("truncated joined WAV")
            retained = (jsonio.sha256_file(path), frames, rate)
        except (OSError, EOFError, wave.Error, struct.error, ValueError, RuntimeError) as error:
            raise Refusal("unreadable joined WAV") from error
        if retained not in expected:
            raise Refusal("joined WAV does not match the recorded digest, frame count and sample rate")
        expected.remove(retained)


def _finite_metric(value: Any) -> bool:
    return type(value) in (int, float) and math.isfinite(value)


def _segment_memory(profile: Path, segments: list[dict[str, Any]], sample_rate: int) -> list[str]:
    """Join the first revision by generation ID, even when a batch completes out of order."""
    missing = ["per-segment memory: unavailable (missing or inconsistent engine telemetry)"]
    log = profile / "diagnostics/engine/generations.jsonl"
    if not log.is_file() or log.is_symlink() or not log.resolve().is_relative_to(profile.resolve()):
        return missing
    ids = {row["generationID"].lower() for row in segments}
    rows: dict[str, dict[str, Any]] = {}
    try:
        with log.open(encoding="utf-8") as stream:
            for line in stream:
                if not line.strip():
                    continue
                row = json.loads(line)
                identity = row.get("generationID") if isinstance(row, dict) else None
                if not isinstance(identity, str) or identity.lower() not in ids:
                    continue
                if identity.lower() in rows or row.get("layer") != "engine":
                    return missing
                rows[identity.lower()] = row
    except (ValueError, OSError):
        return missing

    lines = ["per-segment memory (engine physical footprint, MB, matched by generation ID):"]
    cumulative = 0.0
    ends: list[float] = []
    for segment in segments:
        receipt = rows.get(segment["generationID"].lower(), {})
        metrics, output = receipt.get("summary"), receipt.get("outputMetrics")
        if not isinstance(metrics, dict) or not isinstance(output, dict):
            return missing
        audio = output.get("durationSeconds", 0)
        start, end, peak = (metrics.get(f"physFootprint{key}MB", 0) for key in ("Start", "End", "Peak"))
        if (not all(_finite_metric(value) and value > 0 for value in (audio, start, end, peak))
                or abs(audio - segment["audioDurationSeconds"]) > 1 / sample_rate):
            return missing
        cumulative += audio
        ends.append(end)
        lines.append(
            f"  segment {segment['index']:>2}: audio={audio:6.1f}s cumulative={cumulative:7.1f}s "
            f"start={start:7.1f} end={end:7.1f} peak={peak:7.1f}"
        )
    if len(ends) >= 2:
        growth = ends[-1] - ends[0]
        lines.append(f"  end-footprint growth first→last: {growth:+.1f} MB ({100 * growth / ends[0]:+.2f}% of first segment end)")
    return lines


def long_form_summary(run: Path) -> list[str]:
    """Pair the timer with the original join. Regeneration overwrites the live manifest."""
    profile = run / "long-form-profile"
    outputs = profile / "project-audio/CustomVoice"
    if profile.is_symlink() or not outputs.resolve().is_relative_to(profile.resolve()):
        raise Refusal("expected an isolated long-form profile")
    with (run / "xcodebuild.log").open(encoding="utf-8", errors="replace") as stream:
        # XCTest prints the activity and the runner echoes the same value.
        times = {float(v) for line in stream for v in re.findall(r"\bLONGFORM_WALL_SECONDS=([0-9]+(?:\.[0-9]+)?)\s*$", line)}
    if len(times) != 1:
        raise Refusal("missing or ambiguous long-form wall time")
    wall = times.pop()
    if not _finite_metric(wall) or wall <= 0:
        raise Refusal("invalid long-form wall time")
    original = _read_project_manifest(profile / "timed-manifest.json")
    manifests = list(outputs.glob("long_form_manifest_*.json"))
    if len(manifests) != 1:
        raise Refusal("expected exactly one long-form project in this run")
    latest = _read_project_manifest(manifests[0])
    segments = original["execution"]["segments"]
    revised = latest["execution"]["segments"]
    changes = latest.get("replacements")
    if (original.get("replacements") or original["plan"] != latest["plan"]
            or not isinstance(changes, list) or len(changes) != 1 or not isinstance(changes[0], dict)
            or changes[0].get("revision") != 2 or changes[0].get("segmentID") != segments[0]["segmentID"]
            or changes[0].get("qcPassed") is not True or segments[0]["segmentID"] != revised[0]["segmentID"]
            or revised[0]["generationID"].lower() in {s["generationID"].lower() for s in segments}
            or segments[1:] != revised[1:]):
        raise Refusal("replacement does not match the timed long-form project")
    assembly = original["assembly"]
    _verify_joined_audio(outputs, assembly, latest["assembly"])
    audio = assembly["outputFrameCount"] / assembly["sampleRate"]
    return [
        f"long-form project: {len(segments)} segments, audio {audio:.1f}s, "
        f"wall {wall:.1f}s (Generate All to first join), project RTF {wall / audio:.2f}",
        *_segment_memory(profile, segments, assembly["sampleRate"]),
    ]


def virtual_mic_frames(sample_rate: int = 24000, seconds: float = 12.0) -> bytes:
    """Speech-like 16-bit PCM: a 175/330 Hz tone gated into syllables and phrases."""
    data = bytearray()
    for index in range(int(sample_rate * seconds)):
        t = index / sample_rate
        syllable = abs(math.sin(2 * math.pi * 2.4 * t))
        phrase = 1.0 if math.sin(2 * math.pi * 0.22 * t) > -0.55 else 0.0
        tone = 0.7 * math.sin(2 * math.pi * 175 * t) + 0.3 * math.sin(2 * math.pi * 330 * t)
        data += struct.pack("<h", int(0.28 * tone * syllable * phrase * 32767))
    return bytes(data)


def write_virtual_mic(path: str, sample_rate: int = 24000) -> None:
    with wave.open(path, "wb") as stream:
        stream.setnchannels(1)
        stream.setsampwidth(2)
        stream.setframerate(sample_rate)
        stream.writeframes(virtual_mic_frames(sample_rate))


# Each command's positional arity. The values are passed through untouched (a label or a
# warm count may start with a dash), so there is no option parsing.
ARITY = {
    "script-file": (1, 1), "matrix": (3, 3), "run-metadata": (1 + len(RUN_METADATA_FIELDS),) * 2,
    "export-attachments": (2, 2), "index-screenshots": (2, 2), "long-form-summary": (1, 1), "long-form-model": (2, 2),
    "design-reuse-models": (2, 2),
    "design-reuse-summary": (1, 1),
    "virtual-mic": (0, 1),
}


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    command, values = (argv[0], argv[1:]) if argv else ("", [])
    if command not in ARITY or not ARITY[command][0] <= len(values) <= ARITY[command][1]:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        if command == "script-file":
            check_script_file(Path(values[0]).read_bytes())
        elif command == "matrix":
            check_matrix(*values)
    except Refusal as refusal:
        print(refusal, file=sys.stderr)
        return 1
    if command == "run-metadata":
        path = Path(values[0])
        fields: dict[str, str] = dict(zip(RUN_METADATA_FIELDS, values[1:]))
        write_json_atomically(path, run_metadata(fields, path.parent))
    elif command == "export-attachments":
        return export_attachments(values[0], values[1])
    elif command == "index-screenshots":
        count = index_screenshots(Path(values[0]), Path(values[1]))
        print(f"==> {count} screenshot(s) indexed in {values[1]}")
    elif command in ("long-form-model", "design-reuse-models"):
        try:
            copy_profile_models(Path(values[0]), Path(values[1]), design_reuse=command == "design-reuse-models")
        except Refusal as refusal:
            print(f"error: {refusal}", file=sys.stderr)
            return 1
        except (KeyError, TypeError, ValueError, OSError, subprocess.CalledProcessError):
            print("error: could not stage the installed smoke models", file=sys.stderr)
            return 1
    elif command == "design-reuse-summary":
        run = Path(values[0])
        try:
            data = design_reuse_summary(run)
            write_json_atomically(run / "design-reuse-summary.json", data)
        except Refusal as refusal:
            print(f"error: {refusal}", file=sys.stderr)
            return 1
        except (OSError, EOFError, OverflowError, wave.Error, ValueError, struct.error, RuntimeError, sqlite3.Error):
            print("error: invalid or unreadable Design and Clone evidence", file=sys.stderr)
            return 1
        print("==> Verified the enrolled Design WAV and a distinct Clone waveform.")
    elif command == "long-form-summary":
        run = Path(values[0])
        try:
            lines = long_form_summary(run)
            (run / "long-form-project-summary.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")
        except Refusal as refusal:
            print(f"error: {refusal}", file=sys.stderr)
            return 1
        except (OSError, ValueError, OverflowError, RecursionError):
            print("error: invalid or unreadable long-form evidence", file=sys.stderr)
            return 1
        for line in lines:
            print(f"==> {line}")
    elif command == "virtual-mic":
        write_virtual_mic(values[0] if values else VIRTUAL_MIC)
    return 0


if __name__ == "__main__":
    sys.exit(main())
