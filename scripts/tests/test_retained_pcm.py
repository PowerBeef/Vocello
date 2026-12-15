from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
from hashlib import sha256
from io import StringIO
import json
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pcm_identity  # noqa: E402
from lib import retained_pcm as report  # noqa: E402


def _wav(stamp: str, samples: bytes) -> bytes:
    def chunk(key, data):
        return key + struct.pack("<I", len(data)) + data + b"\0" * (len(data) % 2)

    comment = (f"AI-generated audio; generator=Vocello; engine=Qwen3-TTS; model=test; mode=clone; "
               f"created={stamp}; marking=AudioSeal:0x56C0").encode()
    fmt = struct.pack("<HHIIHH", 1, 1, 24000, 48000, 2, 16)
    return chunk(b"RIFF", b"WAVE" + chunk(b"fmt ", fmt) + chunk(b"data", samples)
                 + chunk(b"LIST", b"INFO" + chunk(b"ICMT", comment + b"\0")))


class RetainedAudioTests(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.path = self.root / "take.wav"
        self.run_id = "macos-engine-20260101-102000-abcde001"
        self.req = dict(generationID="test", modelID="test", streaming=True, seed=8, seedSource="requested",
                        modelIntegrityManifestDigest="d" * 64, normalizedTargetTextDigest="a" * 64,
                        requestIdentityDigest="c" * 64, speechTokenizerDigest="e" * 64,
                        normalizedReferenceAudioDigest="f" * 64, samplingPolicy={"effectiveSeed": 8})
        self.record: report.Record = dict(generationID="test", finishReason="eos", requestReceipt=self.req,
                           audioQC={"verdict": "pass", "writtenOutputVerdict": "pass"},
                           timingsMS={"qwen_generated_code_count": 3}, counters={"chunkEventCount": 1},
                           outputMetrics={"atomicallyPublished": True, "readableWAV": True},
                           notes=dict(samplingSeedSource="requested", samplingSeedAgreement="matched",
                                      samplingPlannedSeed="8", samplingObservedSeed="8", samplingSeed="8",
                                      inferenceBackend="metal4", deviceClassForced="false", deviceClass="mac",
                                      samplingAlgorithmVersion="v1"))
        self.take: report.Record = dict(finishReason="completed", status="passed", memoryStatus="qualified",
                         generationID="test", mode="clone", modelID="test", modelIntegrityDigest="d" * 64,
                         seed=8, cell="fixture", length="medium", warmState="warm", thermalState="nominal",
                         variant="speed", modelRevision="r", fixtureDigest="b" * 64, runtimeProfileSignature="t",
                         metrics=dict(peakGPUAllocatedMB=100, mlxPeakMB=150, peakPhysicalFootprintMB=60))

    def rendered(self, stamp="2026-01-01T01:00:00Z", pcm=b"\x01\x02"):
        data = _wav(stamp, pcm)
        self.path.write_bytes(data)
        digest = sha256(data).hexdigest()
        self.record["notes"]["samplingWAVDigest"] = digest
        self.take["output"] = {"fileDigest": digest, "frames": len(pcm) // 2}
        return report._take(self.take, self.record, self.path, 8)

    def cli(self, left, right):
        out, err = StringIO(), StringIO()
        with patch.object(report, "_replay", side_effect=[left, right]), \
                patch.object(sys, "argv", ["pcm_identity", "compare-retained", "a", "b"]), \
                redirect_stdout(out), redirect_stderr(err):
            code = pcm_identity.main()
        return code, out.getvalue(), err.getvalue()

    def test_only_utc_creation_time_is_ignored_and_repeats_are_counted(self):
        a = self.rendered()
        b = self.rendered("2026-01-02T01:00:00Z")
        self.assertNotEqual(a.wav, b.wav)
        code, out, err = self.cli(("same", "old", [a, a]), ("same", "new", [b, b]))
        self.assertEqual((code, err), (0, ""))
        result = json.loads(out)
        self.assertTrue(result["identical"])
        self.assertFalse(result["eligibleForPromotion"])
        self.assertEqual((result["comparedTakes"], result["candidateFrames"], result["distinctCandidateOutputs"]),
                         (2, 2, 1))
        self.assertNotIn("normalizedReference", out)
        self.assertNotIn("AI-generated", out)

    def test_output_and_diagnostic_changes_exit_one_with_ordinal_only(self):
        a = self.rendered()
        b = self.rendered(pcm=b"\x03\x00\x04\x00")
        c = replace(a, chunks=4, codes=8, qc="private-value")
        code, out, err = self.cli(("same", "old", [a, a, a]), ("same", "new", [a, b, c]))
        self.assertEqual((code, err), (1, ""))
        self.assertNotIn("private-value", out)
        self.assertEqual(json.loads(out)["differing"], [
            {"take": 2, "fields": ["pcm", "frames", "wav"]}, {"take": 3, "fields": ["codes", "chunks", "qc"]}])

    def test_memory_maxima_are_separate_from_audio_and_gaps_use_each_take(self):
        a = self.rendered()
        b = replace(a, sampled_mib=200, engine_mib=160, footprint_mib=40)
        code, out, _ = self.cli(("same", "old", [a, a]), ("same", "new", [a, b]))
        self.assertEqual(code, 0)
        memory = json.loads(out)["memoryObservations"]
        self.assertEqual(memory["candidate"], {
            "sampledAllocationPeakMiB": 200, "engineAllocationPeakMiB": 160, "sampledFootprintPeakMiB": 60,
            "sampledBelowEngineTakes": 1, "sampledAboveEngineTakes": 1, "maximumSampledShortfallMiB": 50,
        })
        self.assertEqual(memory["baseline"]["sampledBelowEngineTakes"], 2)
        self.assertEqual(report._memory([b])["maximumSampledShortfallMiB"], 0)

    def test_incompatible_missing_or_damaged_evidence_never_counts_as_difference(self):
        a = self.rendered()
        b = self.rendered("2026-02-31T01:00:00Z")
        for candidate in (("other", "new", [a]), ("same", "new", []), ("same", "new", [b]),
                          ("same", "new", [replace(a, request="other")]), OSError("private-value")):
            with self.subTest(kind=type(candidate).__name__):
                code, out, err = self.cli(("same", "old", [a]), candidate)
                self.assertEqual((code, out), (2, ""))
                self.assertNotIn("private-value", err)
        with self.assertRaises(report.ComparisonError):
            report.compare_runs(self.run_id, self.run_id)

    def test_seed_conditioning_qc_and_file_checks_are_mandatory(self):
        self.rendered()
        for obj, key, value in [(self.req, "seed", 9), (self.req, "normalizedReferenceAudioDigest", ""),
                                (self.record["audioQC"], "verdict", "fail"), (self.take, "finishReason", "failed"),
                                (self.record["notes"], "deviceClassForced", "true"),
                                (self.record["notes"], "samplingSeedAgreement", "mismatch"),
                                (self.record["counters"], "chunkEventCount", None),
                                (self.take["output"], "frames", 4)]:
            with self.subTest(key=key), patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                report._take(self.take, self.record, self.path, 8)
        self.path.write_bytes(_wav("2026-01-01T01:00:00Z", b"\x02\x01"))
        with self.assertRaises(ValueError):
            report._take(self.take, self.record, self.path, 8)

    def test_only_distinct_owned_directories_and_original_files(self):
        base = self.root / "metal4-audit" / self.run_id
        for path in ("runtime/outputs/bench", "runtime/diagnostics"):
            (base / path).mkdir(parents=True)
        with patch.object(report, "ROOT", self.root):
            self.assertEqual(report._location(self.run_id), base)
            with self.assertRaises(ValueError):
                report._location("../" + self.run_id)
            with self.assertRaises(report.ComparisonError):
                report.compare_runs(self.run_id, "other")
            (base / "runtime/outputs/bench/borrowed.wav").symlink_to(self.path)
            with self.assertRaises(ValueError):
                report._location(self.run_id)

    def test_identity_requires_the_original_optimized_build_and_complete_streaming_matrix(self):
        base = self.root / self.run_id
        base.mkdir()
        paths = ["short", "medium", "long"]
        cells = report.evidence.bench_matrix_cells(["custom", "design", "clone"], ["speed"], paths, 3)
        n = len(cells)
        source = dict(commit="d" * 40, dirty=False, changedPaths=[], fingerprintsMatch=True,
                      preFingerprint="a" * 64, postFingerprint="a" * 64, workspaceFingerprint="a" * 64)
        (base / "benchmark-source.json").write_text(json.dumps({"source": source}))
        build = dict(schemaVersion=1, producer="scripts/build.sh cli-optimized", status="passed", platform="macos",
                     configuration="Release", scheme="VocelloCLI", architecture="arm64", optimization="O",
                     gitRevision=source["commit"], executableSHA256="b" * 64, xcodeVersion="Xcode 27\nBuild version A")
        results = dict(runID=self.run_id, schemaVersion=1, telemetryMode="verbose", streaming=True,
                       seed=8, startedAt="s", finishedAt="f", executableSHA256="b" * 64,
                       takes=[{"cell": cell} for cell in cells])
        proof = dict(validatorPassed=True, memoryQualified=True, crashDeltaPassed=True, crashCount=0,
                     expectedTakeCount=n, actualTakeCount=n, sampleSidecarCount=n)
        run = dict(id=self.run_id, kind="engine-generation", matrixScope="canonical", platform="macos",
                   startedAt="s", finishedAt="f", status="passed",
                   runtimePolicy=dict(deviceClassForced=False, deviceClass="mac"))
        history = dict(source=source, run=run, evidence=proof, takes=[{} for _ in cells], models=[],
                       toolchain=dict(optimization="-O", xcodeVersion="27", xcodeBuild="A"),
                       hardware=dict(profileID="host", osBuild="test"),
                       inputs=dict(matrixHash=report.evidence.engine_matrix_hash(cells, "verbose", True, 8)))
        manifest = dict(schemaVersion=2, runID=self.run_id, platform="macos", benchmarkKind=run["kind"],
                        matrixScope="canonical", status="passed", optimization="-O", telemetrySchemaVersion=8,
                        qcAlgorithmVersion=10, crashDeltaPassed=True, crashCount=0,
                        actualTakeCount=n, expectedTakeCount=n, historyRecord=history)
        receipt = base / "cli-receipt.json"
        with self.assertRaises(report.ComparisonError):
            report._identity(base, manifest, results)
        receipt.write_text(json.dumps(build))
        self.assertTrue(report.parity.sha(report._identity(base, manifest, results)))
        for obj, key, value in [(results, "streaming", False), (results, "executableSHA256", "f" * 64),
                                (source, "commit", "e" * 40), (proof, "memoryQualified", False),
                                (manifest, "actualTakeCount", n - 1), (results, "seed", 12)]:
            with self.subTest(key=key), patch.dict(obj, {key: value}), self.assertRaises(ValueError):
                report._identity(base, manifest, results)
