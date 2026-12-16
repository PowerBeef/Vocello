"""Exact-output evidence for the Metal 4 RF-57 screens. Raw values stay in the private arm."""

from __future__ import annotations

import hashlib
import io
import json
import platform
import re
import struct
import subprocess
import wave
from datetime import datetime
from pathlib import Path
from typing import Any, Callable, Iterator


SWITCH = "QWENVOICE_METAL4_PARITY"
AUDIO_ONLY = "QVOICE_IOS_CLONE_AUDIO_ONLY"
FIELDS = ("prompt", "reference", "codes", "introspection", "decoder", "unmarked")
REQUEST = (
    "modelID", "modelArtifactVersion", "modelIntegrityManifestDigest", "speechTokenizerDigest",
    "normalizedTargetTextDigest", "instructionDigest", "speakerID", "conditioningMode",
    "languageTokenMode", "finalModelLanguage", "samplingPolicy", "variation", "streaming",
    "referenceTranscriptDigest", "normalizedReferenceAudioDigest", "referenceAudioDigest",
)


class ParityError(ValueError):
    """The comparison cannot be trusted. Keep the arm for diagnosis."""


def digest(value: Any) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, allow_nan=False).encode()).hexdigest()


def sha(value: object) -> bool:
    return isinstance(value, str) and re.fullmatch("[a-f0-9]{64}", value) is not None


def context(screen: dict, receipt: dict) -> dict:
    """Keep the CPU family and OS build, never a device ID, machine name or absolute path."""
    def sysctl(key: str) -> str:
        process = subprocess.run(["sysctl", "-n", key], capture_output=True, text=True, check=False)
        if process.returncode or not process.stdout.strip():
            raise ParityError(f"cannot verify {key}")
        return process.stdout.strip()

    if not receipt.get("xcodeVersion") or receipt.get("configuration") != "Release":
        raise ParityError("parity needs a Release receipt identifying the compiler toolchain")
    return {"schema": 1, "architecture": platform.machine(), "chip": sysctl("machdep.cpu.brand_string"),
            "osBuild": sysctl("kern.osversion"), "xcode": receipt["xcodeVersion"],
            "screenSHA256": digest(screen)}


def require_context(screen: dict, a: dict, b: dict) -> None:
    if a.get("parity") != b.get("parity"):
        raise ParityError("parity needs the same chip, OS, toolchain and registered protocol")
    require_arm(screen, a)
    require_arm(screen, b)


def require_arm(screen: dict, arm: dict) -> None:
    machine = arm.get("parity") or {}
    if (machine.get("schema") != 1 or machine.get("screenSHA256") != digest(screen)
            or not all(machine.get(key) for key in ("architecture", "chip", "osBuild", "xcode"))
            or not arm.get("commit") or not sha(arm.get("executableSHA256"))
            or arm.get("dirtyPaths") != 0 or arm.get("optimization") != "-O"
            or arm.get("environment") != {SWITCH: "1"} or arm.get("activeOverrideKeys") != [SWITCH]
            or arm.get("variant") != screen["variant"] or arm.get("manifestSHA256")
            or arm.get("transcriptForm") != "as-given"):
        raise ParityError("missing clean optimized build, exact screen or override identity")


def _chunks(data: bytes) -> Iterator[tuple[bytes, bytes]]:
    offset = 0
    while offset < len(data):
        if len(data) - offset < 8:
            raise ParityError("truncated WAV chunk header")
        tag, count = struct.unpack_from("<4sI", data, offset)
        start = offset + 8
        offset = start + count + count % 2
        if offset > len(data):
            raise ParityError("truncated WAV chunk")
        yield tag, data[start:start + count]


def same_scoring_audio(control: bytes, candidate: bytes) -> bool:
    """Both files already passed verify_wav. Only the UTC creation time can differ."""
    def normalized(data: bytes) -> bytes:
        comments = [body for tag, chunk in _chunks(data[12:]) if tag == b"LIST" and chunk[:4] == b"INFO"
                    for field, body in _chunks(chunk[4:]) if field == b"ICMT"]
        if len(comments) != 1 or not comments[0] or data.count(comments[0]) != 1:
            raise ParityError("score reuse needs a unique INFO comment")
        comment = comments[0]
        stamp = rb"(?<=; created=)[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z(?=; marking=)"
        match = re.search(stamp, comment)
        if match is None or comment.count(b"; created=") != 1:
            raise ParityError("score reuse needs one creation time")
        try:
            datetime.strptime(match.group().decode("ascii"), "%Y-%m-%dT%H:%M:%SZ")
        except ValueError as error:
            raise ParityError("score reuse needs a valid UTC creation time") from error
        canonical = comment[:match.start()] + b"0" * 20 + comment[match.end():]
        return data.replace(comment, canonical, 1)

    return normalized(control) == normalized(candidate)


def verify_wav(data: bytes, *, file_digest: str, pcm_digest: str, model: str, mode: str) -> int:
    """Validate each receipt against its own WAV. Only the sample payload crosses arms."""
    if (hashlib.sha256(data).hexdigest() != file_digest or data[:4] != b"RIFF" or data[8:12] != b"WAVE"
            or int.from_bytes(data[4:8], "little") != len(data) - 8):
        raise ParityError("published WAV does not match its receipt")
    formats, samples, comments = [], [], []
    for tag, body in _chunks(data[12:]):
        if tag == b"fmt ":
            formats.append(body[:16])
        elif tag == b"data":
            samples.append(body)
        elif tag == b"LIST" and body[:4] == b"INFO":
            comments.extend(value.rstrip(b"\0").split(b"; ") for name, value in _chunks(body[4:]) if name == b"ICMT")
    if (formats != [struct.pack("<HHIIHH", 1, 1, 24000, 48000, 2, 16)] or len(samples) != 1
            or not samples[0] or len(samples[0]) % 2 or hashlib.sha256(samples[0]).hexdigest() != pcm_digest):
        raise ParityError("expected a single complete 24 kHz mono PCM16 stream matching the take")
    required = [b"AI-generated audio", b"generator=Vocello", b"engine=Qwen3-TTS", b"marking=AudioSeal:0x56C0",
                f"model={model}".encode(), f"mode={mode}".encode()]
    if len(comments) != 1 or any(comments[0].count(field) != 1 for field in required):
        raise ParityError("missing or inconsistent generation or marking declaration")
    return len(samples[0]) // 2


def probe_keys(mode: str, instrument: str, *, audio_only: bool = False) -> list[str]:
    """Only the fixed single-take phone harness and its one selected observation."""
    keys = [instrument, "QVOICE_IOS_DEVICE_RUN_ID", "QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC",
            "QVOICE_IOS_DEVICE_DIAGNOSTICS_SEED", "QVOICE_MAC_BENCH_RUN_ID", "QVOICE_MAC_BENCH_CELL",
            "QVOICE_MAC_BENCH_TAKE_INDEX", "QWENVOICE_NATIVE_TELEMETRY_MODE"]
    if mode == "clone":
        if audio_only:
            keys.append(AUDIO_ONLY)
        keys.extend(["QVOICE_IOS_DEVICE_DIAGNOSTICS_CLONE_VOICE_ID",
                     "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_AUDIO_SHA256",
                     "QVOICE_IOS_DEVICE_DIAGNOSTICS_EXPECTED_CLONE_TRANSCRIPT_SHA256"])
    return sorted(keys)


def evidence(record: dict, row: dict, wav: bytes, mode: str, *, phone: bool = False, audio_only: bool = False) -> dict:
    receipt, notes = record.get("requestReceipt") or {}, record.get("notes") or {}
    qc = record.get("audioQC") or {}
    provenance = ((record.get("summary") or {}).get("runEnvironment") or {}).get("runtimeDebugProvenance") or {}
    codes = (record.get("timingsMS") or {}).get("qwen_generated_code_count")
    expected = probe_keys(mode, SWITCH, audio_only=audio_only) if phone else [SWITCH]
    if (notes.get("metal4Parity") != "v1" or provenance.get("activeOverrideKeys") != expected
            or notes.get("inferenceBackend") != "metal4" or notes.get("deviceClassForced") != "false"
            or not notes.get("deviceClass") or record.get("mode") != mode
            or record.get("finishReason") != "eos" or row.get("finishReason") != "eos"
            or type(codes) is not int or codes < 1 or codes != row.get("generatedCodeCount")
            or (record.get("outputMetrics") or {}).get("atomicallyPublished") is not True
            or qc.get("verdict") not in ("pass", "warn") or qc.get("writtenOutputVerdict") not in ("pass", "warn")):
        raise ParityError("missing Metal 4, EOS, code count, publication or Fast QC evidence")
    if (receipt.get("seed") != row["seed"] or receipt.get("seedSource") != "requested"
            or notes.get("samplingSeedAgreement") != "matched"
            or any(notes.get(key) != str(row["seed"]) for key in ("samplingObservedSeed", "samplingPlannedSeed"))
            or not notes.get("samplingAlgorithmVersion") or not isinstance(receipt.get("samplingPolicy"), dict)
            or receipt["samplingPolicy"].get("effectiveSeed") != row["seed"]
            or not receipt.get("modelID") or receipt.get("modelID") != record.get("modelID")
            or not all(sha(receipt.get(key)) for key in ("normalizedTargetTextDigest", "modelIntegrityManifestDigest",
                                                          "speechTokenizerDigest"))
            or (mode == "clone" and not sha(receipt.get("normalizedReferenceAudioDigest")))):
        raise ParityError("missing or inconsistent request identity")
    values = {key: notes.get(f"metal4{key.title()}SHA256") for key in FIELDS if key != "reference" or mode == "clone"}
    if not all(sha(value) for value in values.values()):
        raise ParityError("incomplete parity digests")
    frames = verify_wav(wav, file_digest=notes.get("samplingWAVDigest", ""), pcm_digest=row["pcmSHA256"],
                        model=record["modelID"], mode=mode)
    inputs = {key: receipt.get(key) for key in REQUEST}
    for key in ("metal4PrefillRows", "metal4TargetTokens", "metal4ReferenceFrames"):
        count = notes.get(key)
        if not isinstance(count, str) or not re.fullmatch(r"0|[1-9][0-9]{0,8}", count):
            raise ParityError("missing prompt dimensions")
        inputs[key] = int(count)
    if not inputs["metal4PrefillRows"] or (mode != "clone" and inputs["metal4ReferenceFrames"]):
        raise ParityError("inconsistent prompt dimensions")
    # Checked against this take's seed above. Only the noise control varies the seed.
    inputs["samplingPolicy"] = {k: v for k, v in receipt["samplingPolicy"].items() if k != "effectiveSeed"}
    inputs.update(deviceClass=notes["deviceClass"], algorithm=notes["samplingAlgorithmVersion"])
    return {**values, "inputs": digest(inputs), "frames": frames, "codeCount": codes,
            "fastQC": digest(qc), "pcm": row["pcmSHA256"]}


def speaker_ends(wav: bytes, receipt: dict) -> tuple[bytes, bytes]:
    """First and last two seconds of a bound mono 24 kHz take. Never pad, trim silence or resynthesize."""
    streams = [body for tag, body in _chunks(wav[12:]) if tag == b"data"]
    size = 2 * 24_000 * 2
    if (len(streams) != 1 or len(streams[0]) <= size or len(streams[0]) != 2 * receipt["frames"]
            or hashlib.sha256(streams[0]).hexdigest() != receipt["pcm"]):
        raise ParityError("speaker endpoints need distinct spans of the verified PCM stream")

    def excerpt(samples: bytes) -> bytes:
        output = io.BytesIO()
        with wave.open(output, "wb") as handle:
            handle.setparams((1, 2, 24_000, 0, "NONE", "not compressed"))
            handle.writeframes(samples)
        return output.getvalue()

    samples = streams[0]
    return excerpt(samples[:size]), excerpt(samples[-size:])


def control_digest(plan: dict, view: dict) -> str:
    """Bind the retained pilot to the replication without persisting any per-take information."""
    observations = []
    for take in plan["takes"]:
        key = take["takeID"]
        row = view["rows"][key]
        score = view["scores"].get(key, {})
        observed = {name: score.get(name) for name in ("errorRate", "speakerWindowSpread", "tooShortToScore")}
        observations.append((key, row["seed"], row["outcome"], row.get("reason"), row.get("parity"), observed))
    return digest([view["runners"], observations])


def preserve_records(arm_dir: Path, index: int) -> None:
    """Rotate between fresh CLI processes, well before the engine's 8 MiB front trim."""
    if index <= 1 or (index - 1) % 48:
        return
    log = arm_dir / "data/diagnostics/engine/generations.jsonl"
    if not log.exists():
        return
    archived = log.with_name(f"generations-panel-{index - 1}.jsonl")
    if not log.is_file() or log.is_symlink() or archived.exists() or archived.is_symlink():
        raise ParityError("unable to preserve individual take records")
    log.rename(archived)


def request_key(record: dict) -> str:
    """Both terminal failures and successes carry this receipt. The independent seed can differ."""
    receipt = record["requestReceipt"]
    inputs = {key: receipt.get(key) for key in REQUEST}
    inputs["samplingPolicy"] = {k: v for k, v in receipt["samplingPolicy"].items() if k != "effectiveSeed"}
    return digest([inputs, record["notes"].get("deviceClass"), record["notes"].get("samplingAlgorithmVersion")])


def bind_limit(arm_dir: Path, take: dict, mode: str, row: dict, records: dict) -> None:
    """Old screens labeled generation.incomplete as failed. Recover only an attested product refusal."""
    seed = take["seed"]
    matches = [key for key, item in records.items() if (item.get("requestReceipt") or {}).get("seed") == seed]
    if len(matches) != 1:
        raise ParityError("generation limit requires one terminal record with the requested seed")
    record = records.pop(matches[0])
    receipt, notes = record["requestReceipt"], record["notes"]
    provenance = record["summary"]["runEnvironment"]["runtimeDebugProvenance"]
    wav = arm_dir / "wav" / (take["takeID"] + ".wav")
    if (row["seed"] != seed or record["mode"] != mode or record["finishReason"] != "failed"
            or receipt["generationID"].lower() != matches[0] or receipt["seedSource"] != "requested"
            or receipt["samplingPolicy"].get("effectiveSeed") != seed or notes.get("samplingSeed") != str(seed)
            or notes.get("samplingSeedSource") != "requested" or not notes.get("samplingAlgorithmVersion")
            or not receipt.get("modelID") or record.get("modelID") != receipt["modelID"]
            or not all(sha(receipt.get(key)) for key in ("normalizedTargetTextDigest", "modelIntegrityManifestDigest",
                                                         "speechTokenizerDigest"))
            or (mode == "clone" and not sha(receipt.get("normalizedReferenceAudioDigest")))
            or provenance.get("activeOverrideKeys") != [SWITCH] or notes.get("inferenceBackend") != "metal4"
            or not notes.get("deviceClass") or notes.get("deviceClassForced") != "false"
            or notes.get("nativeRuntimeFailureCode") != "generation.incomplete"
            or (record.get("outputMetrics") or {}).get("atomicallyPublished")
            or row.get("wav") or row.get("pcmSHA256") or wav.exists() or wav.is_symlink()):
        raise ParityError("generation-limit receipt does not prove an unpublished take")
    # Derived view only. Never edit the original take table, arm totals or engine event.
    row.update(outcome="refused", boundGenerationLimit=True, boundRequest=request_key(record))


def bind(arm_dir: Path, plan: dict, rows: dict, *, on_delivery: Callable[[dict], None] | None = None) -> None:
    """Require one engine record per published take, including single-take long-form plans."""
    log = arm_dir / "data/diagnostics/engine/generations.jsonl"
    records: dict[str, dict] = {}
    try:
        logs = sorted(log.parent.glob("generations-panel-*.jsonl"))
        if log.exists() or log.is_symlink():
            logs.append(log)
        if not logs:
            raise ParityError("missing engine records")
        for source in logs:
            if not source.is_file() or source.resolve() != arm_dir.resolve() / source.relative_to(arm_dir):
                raise ParityError("unexpected engine record location")
            with source.open(encoding="utf-8") as data:
                for line in data:
                    record = json.loads(line)
                    key = record["generationID"].lower()
                    if not key or key in records:
                        raise ParityError("duplicate or missing engine identity")
                    records[key] = record
        for take in plan["takes"]:
            row = rows[take["takeID"]]
            if row["outcome"] in ("failed", "refused") and row.get("reason") == "generation.incomplete":
                bind_limit(arm_dir, take, take.get("mode") or plan["mode"], row, records)
                continue
            if row["outcome"] == "refused" and row.get("reason"):
                continue
            if row["outcome"] != "generated":
                raise ParityError("failed or unknown take cannot qualify for parity")
            record = records.pop(row["generationID"].lower())
            wav = arm_dir / row["wav"]
            if wav.resolve() != arm_dir.resolve() / "wav" / (take["takeID"] + ".wav"):
                raise ParityError("unexpected WAV location")
            row["parity"] = evidence(record, row, wav.read_bytes(), take.get("mode") or plan["mode"])
            # A single take routed through the long-form runner has no segments.
            # Rebuild its warning fields from the same record bound into the QC
            # digest. Keep the frozen take file, scored inputs and metric set intact.
            qc = record["audioQC"]
            row["fastQC"] = {**(row.get("fastQC") or {}), "verdict": qc["verdict"],
                             "writtenOutputVerdict": qc["writtenOutputVerdict"], "flags": qc.get("flags")}
            row["boundRequest"] = request_key(record)
            if on_delivery is not None:
                on_delivery(record)
    except (OSError, AttributeError, KeyError, TypeError, json.JSONDecodeError) as error:
        raise ParityError("unreadable or incomplete per-take evidence") from error
    if any((row.get("outputMetrics") or {}).get("atomicallyPublished") for row in records.values()):
        raise ParityError("unaccounted published take")


def compare(takes: list[dict], a: dict, b: dict, *, noise: bool = False) -> dict:
    """Report the first differing boundary for every pair, keeping refused attempts in the denominator."""
    changed: dict[str, int] = {}
    for take in takes:
        left, right = (arm["rows"][take["takeID"]] for arm in (a, b))
        if (left.get("boundGenerationLimit") or right.get("boundGenerationLimit")) and (
                not left.get("boundRequest") or left["boundRequest"] != right.get("boundRequest")):
            raise ParityError("generation limit changed model, request, reference or policy")
        if left["outcome"] != right["outcome"] or left.get("reason") != right.get("reason"):
            stage = "outcome"
        elif left["outcome"] == "refused":
            continue
        else:
            first, second = left["parity"], right["parity"]
            if first["inputs"] != second["inputs"]:
                raise ParityError("different model, prompt, policy or reference inputs")
            stage = next((key for key in ("reference", "prompt", "codeCount", "codes", "introspection", "decoder",
                                          "unmarked", "frames", "pcm", "fastQC")
                          if first.get(key) != second.get(key)), None)
            if noise and stage not in ("reference", "prompt"):
                continue
            if (stage is None and a.get("scores") and b.get("scores")
                    and a["scores"][take["takeID"]] != b["scores"][take["takeID"]]):
                stage = "scores"
        if stage:
            changed[stage] = changed.get(stage, 0) + 1
    return changed
