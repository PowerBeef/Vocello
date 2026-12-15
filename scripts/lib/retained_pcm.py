"""Replay two completed, seeded Metal 4 Mac runs without generating or publishing anything."""
from __future__ import annotations

from dataclasses import dataclass, field
import hashlib
import io
from pathlib import Path
import re
from typing import Any
import wave

import publish_benchmark_history as evidence
from lib import quality_parity as parity

ROOT = evidence.ROOT / "build/artifacts/macos"
Record = dict[str, Any]


class ComparisonError(ValueError):
    """Only fixed diagnostics and one-based positions may leave the private run."""


def require(value: bool) -> None:
    if not value:
        raise ValueError("unverified Mac audio evidence")


def _location(run_id: str) -> Path:
    require(re.fullmatch(r"(?:macos-engine|mac-memory-qualification)-[0-9]{8}-[0-9]{6}-[0-9a-f]{8}", run_id) is not None)
    base, = [path for folder in ("memory", "metal4-audit") if (path := ROOT / folder / run_id).is_dir()]
    require(base.resolve(strict=True) == base)
    # Models and voices can link to the installed fixtures. Never read them.
    for name in ("runtime/outputs/bench", "runtime/diagnostics"):
        path = base / name
        require(path.is_dir() and path.resolve(strict=True) == path and not any(p.is_symlink() for p in path.rglob("*")))
    return base


def _read(path: Path) -> Record:
    require(path.is_file() and path.resolve(strict=True) == path)
    return evidence.load_json(path)


def _identity(base: Path, manifest: Record, results: Record) -> str:
    history = manifest["historyRecord"]
    source, run, proof = history["source"], history["run"], history["evidence"]
    receipt = base / "cli-receipt.json"
    if not receipt.is_file():
        raise ComparisonError("missing optimized CLI receipt")
    build = _read(receipt)
    tools, host = history["toolchain"], history["hardware"]
    count = len(results["takes"])
    kind = "memory-qualification" if base.name.startswith("mac-memory-") else "engine-generation"
    require(
        manifest["schemaVersion"] == 2 and results["schemaVersion"] == 1
        and manifest["runID"] == run["id"] == results["runID"] == base.name
        and manifest["platform"] == run["platform"] == build["platform"] == "macos"
        and manifest["benchmarkKind"] == run["kind"] == kind
        and manifest["status"] == run["status"] == build["status"] == "passed"
        and manifest["optimization"] == tools["optimization"] == "-O"
        and build["producer"] == "scripts/build.sh cli-optimized" and build["schemaVersion"] == 1
        and build["configuration"] == "Release" and build["optimization"] == "O"
        and build["scheme"] == "VocelloCLI" and build["architecture"] == "arm64"
        and build["executableSHA256"] == results["executableSHA256"] and parity.sha(results["executableSHA256"])
        and build["xcodeVersion"].splitlines() == [f"Xcode {tools['xcodeVersion']}", f"Build version {tools['xcodeBuild']}"]
        and source == _read(base / "benchmark-source.json")["source"]
        and source["dirty"] is False and source["changedPaths"] == [] and source["fingerprintsMatch"] is True
        and source["preFingerprint"] == source["postFingerprint"] == source["workspaceFingerprint"]
        and parity.sha(source["workspaceFingerprint"]) and build["gitRevision"] == source["commit"]
        and re.fullmatch("[0-9a-f]{40}", source["commit"]) is not None
        and proof["validatorPassed"] is True and proof["memoryQualified"] is True
        and proof["crashDeltaPassed"] is True and manifest["crashDeltaPassed"] is True
        and proof["crashCount"] == manifest["crashCount"] == 0
        and count == manifest["expectedTakeCount"] == manifest["actualTakeCount"] == len(history["takes"])
        and count == proof["expectedTakeCount"] == proof["actualTakeCount"] == proof["sampleSidecarCount"]
        and results["telemetryMode"] == "verbose" and results["streaming"] is True
        and type(results["seed"]) is int and 0 <= results["seed"] < 2**64
        and run["runtimePolicy"]["deviceClassForced"] is False and bool(run["runtimePolicy"]["deviceClass"])
        and all(run[key] == results[key] for key in ("startedAt", "finishedAt"))
        and bool(host["osBuild"]) and bool(host["profileID"])
    )
    cells = [item["cell"] for item in results["takes"]]
    scope = evidence.canonical_engine_matrix_scope(results["takes"])
    require(
        ((kind == "memory-qualification" and count == 11 and "memoryQualification" in results)
         or (kind == "engine-generation" and scope == "canonical"))
        and manifest["matrixScope"] == run["matrixScope"] == scope
        and history["inputs"]["matrixHash"] == evidence.engine_matrix_hash(cells, "verbose", True, results["seed"])
    )
    return parity.digest([host["profileID"], host["osBuild"], tools, run["runtimePolicy"], kind, history["inputs"],
                          history["models"], manifest["telemetrySchemaVersion"], manifest["qcAlgorithmVersion"]])


@dataclass(frozen=True)
class Take:
    request: str
    pcm: str
    frames: int
    codes: int
    chunks: int
    qc: str
    sampled_mib: float
    engine_mib: float
    footprint_mib: float
    wav: bytes = field(repr=False)


def _take(take: Record, row: Record, path: Path, seed: int) -> Take:
    req, notes, qc = row["requestReceipt"], row["notes"], row["audioQC"]
    codes, chunks = row["timingsMS"]["qwen_generated_code_count"], row["counters"]["chunkEventCount"]
    require(
        row["finishReason"] == "eos" and take["finishReason"] == "completed" and take["status"] == "passed"
        and take["memoryStatus"] == "qualified" and take["thermalState"] == "nominal"
        and req["generationID"] == row["generationID"] == take["generationID"]
        and req["modelID"] == take["modelID"] and req["modelIntegrityManifestDigest"] == take["modelIntegrityDigest"]
        and req["streaming"] is True and req["seedSource"] == notes["samplingSeedSource"] == "requested"
        and req["seed"] == req["samplingPolicy"]["effectiveSeed"] == take["seed"] == seed
        and notes["samplingSeedAgreement"] == "matched"
        and notes["samplingPlannedSeed"] == notes["samplingObservedSeed"] == notes["samplingSeed"] == str(seed)
        and notes["inferenceBackend"] == "metal4" and notes["deviceClassForced"] == "false"
        and bool(notes["deviceClass"]) and bool(notes["samplingAlgorithmVersion"])
        and "metal4Parity" not in notes and row.get("metal4SubmissionProfile") is None
        and all(parity.sha(req[k]) for k in ("requestIdentityDigest", "modelIntegrityManifestDigest",
                                              "normalizedTargetTextDigest", "speechTokenizerDigest"))
        and (take["mode"] != "clone" or parity.sha(req["normalizedReferenceAudioDigest"]))
        and type(codes) is int and codes > 0 and type(chunks) is int and chunks > 0
        and qc["verdict"] == qc["writtenOutputVerdict"] == "pass"
        and row["outputMetrics"]["atomicallyPublished"] is True and row["outputMetrics"]["readableWAV"] is True
        and notes["samplingWAVDigest"] == take["output"]["fileDigest"]
    )
    data = path.read_bytes()
    try:
        with wave.open(io.BytesIO(data)) as stream:
            pcm = hashlib.sha256(stream.readframes(stream.getnframes())).hexdigest()
    except (wave.Error, EOFError) as error:
        raise ValueError("unreadable Mac output") from error
    frames = parity.verify_wav(data, file_digest=notes["samplingWAVDigest"], pcm_digest=pcm,
                               model=req["modelID"], mode=take["mode"])
    require(frames == take["output"]["frames"])
    request = parity.digest([
        {key: req.get(key) for key in (*parity.REQUEST, "requestIdentityDigest", "seed", "seedSource")},
        {key: take[key] for key in ("cell", "mode", "variant", "length", "warmState", "modelRevision",
                                    "fixtureDigest", "runtimeProfileSignature")},
        notes["deviceClass"], notes["samplingAlgorithmVersion"],
    ])
    metrics = take["metrics"]
    return Take(request, pcm, frames, codes, chunks, parity.digest(qc), metrics["peakGPUAllocatedMB"],
                metrics["mlxPeakMB"], metrics["peakPhysicalFootprintMB"], data)


def _replay(run_id: str) -> tuple[str, str, list[Take]]:
    base = _location(run_id)
    diag = base / "runtime/diagnostics"
    output = base / "runtime/outputs/bench"
    manifest = _read(base / "benchmark-evidence.json")
    history = manifest["historyRecord"]
    results = _read(diag / "bench-results.json")
    context = _identity(base, manifest, results)
    items, seed = results["takes"], results["seed"]
    ids = [item["generationID"] for item in items]
    names = [item["outputFileName"] for item in items]
    require(
        len({key.lower() for key in ids}) == len(ids) == len(set(names))
        and all(re.fullmatch(r"[0-9a-fA-F-]{36}", key) for key in ids)
        and all(Path(name).name == name and name.endswith(".wav") and (output / name).is_file() for name in names)
        and all(item["takeIndex"] == i and not item.get("delivery") for i, item in enumerate(items, 1))
    )
    raw = evidence.load_engine_rows(diag)
    require(len(raw) == len(items) and not evidence.armed_runtime_overrides(raw))
    rows = evidence.rows_by_generation(raw, ids)
    # Reuse the same publication validators without creating a record or consulting a live CLI.
    takes = [evidence.engine_take(i, item, row, output, run_id=run_id, platform="macos")
             for i, (item, row) in enumerate(zip(items, rows, strict=True), 1)]
    for take in takes:
        take["seed"] = seed
    evidence.require_fixture_cross_check(takes, results["fixtureDigests"], source="bench-results")
    qualified, memory = evidence.qualify_memory_rows(rows=rows, diagnostics=diag, platform="macos")
    evidence.apply_memory_qualification(takes, qualified)
    proof = history["evidence"]
    digest = evidence.digest_bytes(evidence.canonical_bytes({
        "telemetry": rows, "prosody": [], "sampleSidecars": memory["digestPayload"],
    }))
    require(
        memory["memoryQualified"] is True and proof["sampleSidecarsDigest"] == memory["sampleSidecarsDigest"]
        and manifest["rawTelemetryDigest"] == proof["rawTelemetryDigest"] == digest
        and history["inputs"]["corpusHash"] == evidence.prompt_corpus_digest(rows)
        and history["models"] == evidence.exact_models("macos", takes)
        and history["run"]["runtimePolicy"] == evidence.runtime_policy_provenance(rows)
        and parity.digest(history["takes"]) == parity.digest(takes)
    )
    if manifest["benchmarkKind"] == "memory-qualification":
        retention, policy = evidence.memory_retention_evidence(results, takes, "macos")
        require(policy == history["inputs"]["analysisProfileHash"] and proof["retentionPassed"] is True
                and all(proof[key] == value for key, value in retention.items()))
    verified = [_take(take, row, output / name, seed) for take, row, name in zip(takes, rows, names, strict=True)]
    return context, history["source"]["commit"], verified


def _checked(label: str, run_id: str) -> tuple[str, str, list[Take]]:
    try:
        return _replay(run_id)
    except ComparisonError as error:
        raise ComparisonError(f"{label}: {error}") from None
    except (OSError, RuntimeError, ValueError, LookupError, TypeError, AttributeError, ArithmeticError, EOFError, wave.Error):
        # The underlying validators can include private filenames or raw values.
        raise ComparisonError(f"{label} evidence is missing, unsupported or inconsistent") from None


def _memory(takes: list[Take]) -> Record:
    """Report independent maxima. Neither allocation series is a continuous peak or process charge."""
    return {
        "sampledAllocationPeakMiB": max(t.sampled_mib for t in takes),
        "engineAllocationPeakMiB": max(t.engine_mib for t in takes),
        "sampledFootprintPeakMiB": max(t.footprint_mib for t in takes),
        "sampledBelowEngineTakes": sum(t.sampled_mib < t.engine_mib for t in takes),
        "sampledAboveEngineTakes": sum(t.sampled_mib > t.engine_mib for t in takes),
        "maximumSampledShortfallMiB": max(0.0, max(t.engine_mib - t.sampled_mib for t in takes)),
    }


def compare_runs(baseline: str, candidate: str) -> Record:
    """Identity on delivered takes only. No speed, RF-57, listening or promotion verdict."""
    if baseline == candidate:
        raise ComparisonError("choose two distinct runs")
    context, before, left = _checked("baseline", baseline)
    other, after, right = _checked("candidate", candidate)
    if context != other or not left or len(left) != len(right):
        raise ComparisonError("incompatible run context or matrix")
    differences = []
    for i, (a, b) in enumerate(zip(left, right, strict=True), 1):
        if a.request != b.request:
            raise ComparisonError(f"incompatible request at take {i}")
        changed = [key for key in ("pcm", "frames", "codes", "chunks", "qc") if getattr(a, key) != getattr(b, key)]
        try:
            same = parity.same_scoring_audio(a.wav, b.wav)
        except parity.ParityError:
            raise ComparisonError(f"invalid WAV provenance at take {i}") from None
        if not same:
            changed.append("wav")
        if changed:
            differences.append({"take": i, "fields": changed})
    return {
        "schemaVersion": 1, "scope": "macos-retained-output", "eligibleForPromotion": False,
        "baseline": baseline, "candidate": candidate, "baselineCommit": before, "candidateCommit": after,
        "identical": not differences, "comparedTakes": len(left),
        "distinctCandidateOutputs": len({item.pcm for item in right}),
        "candidateFrames": sum(item.frames for item in right), "differing": differences,
        "memoryObservations": {"baseline": _memory(left), "candidate": _memory(right)},
    }
