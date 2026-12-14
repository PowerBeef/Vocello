"""CLI outcome, partial recovery and assembly evidence without a model or playback."""

from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

import quality_screen as screen  # noqa: E402
from qc import bridge_analysis, bridge_render, project_evidence as evidence, store  # noqa: E402


def audio(path: Path, value: int = 2):
    with wave.open(str(path), "wb") as output:
        output.setparams((1, 2, 24000, 0, "NONE", ""))
        output.writeframes(bytes([value, 0]) * 240)


class ProjectEvidenceTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.wav = self.root / "01.wav"
        self.folder = self.root / "01_segments"
        self.folder.mkdir()
        self.first = self.folder / "segment_000.wav"
        self.metadata = self.folder / "retained-segments.json"
        self.error = {"error": {"code": "qc_rejected", "detail": {"segment": 1,
                       "qcRequiredFailures": ["dropout:1234ms", "private"]}}}

    def segment(self):
        audio(self.first)
        return {"index": 0, "segmentID": "lfseg_" + "a" * 24, "effectiveSeed": "123",
                "audioPath": str(self.first), "outputWAVDigest": store.audio_sha256(self.first),
                "finishReason": "eos", "qcWarnings": ["dropout:450ms"]}

    def recovery(self):
        data = {"schemaVersion": 1, "planDigest": "1" * 64, "segments": [self.segment()]}
        store.write_json_atomic(self.metadata, data)
        return data

    def assembly(self):
        row = self.segment()
        audio(self.wav)
        step = {"segmentID": row["segmentID"], "index": 1, "effectiveSubseed": 123}
        data = {"schemaVersion": 4, "manifestKind": "long_form_generation",
                "plan": {"planDigest": "1" * 64, "segments": [step], "segmentCount": 1},
                "execution": {"segments": [dict(row, generated=True, index=1, effectiveSeed=123)]},
                "assembly": {"outputDigest": store.audio_sha256(self.wav), "segmentCount": 1,
                             "segments": [{"segmentID": row["segmentID"], "sourceFrameCount": 240}]}}
        store.write_json_atomic(self.folder / "long_form_manifest_test.json", data)
        return {"ok": True, "result": {"longFormPlanDigest": "1" * 64, "longFormSegments": [row]}}

    def test_private_reasons_and_indices(self):
        for code, reason, expected in (("generation_failed", "generation.incomplete", "generation.incomplete"),
                                       ("qc_rejected", "audio.quality_rejected.no_speech", "audio.quality_rejected.no_speech"),
                                       ("qc_rejected", "private", "qc_rejected"), ("internal_error", "private", "unknown")):
            for index in (True, -1, 100, 0, "1", None):
                doc = {"error": {"code": code, "detail": {"reason": reason, "segment": index}}}
                outcome, _ = screen.outcome_of(1, doc)
                item = evidence.capture(self.wav, doc, outcome)
                self.assertEqual(item["reason"], expected)
                self.assertTrue(item["valid"])
                self.assertEqual(item["stopIndex"], 0 if type(index) is int and index == 0 else None)
                self.assertNotIn("private", str(item))
        joined = {"error": {"code": "qc_rejected", "detail": {"stage": "joined"}}}
        self.assertEqual(evidence.capture(self.wav, joined, "refused")["stage"], "joined")
        self.assertEqual(screen.outcome_of(1, {"error": "private"})[0], "failed")
        self.assertEqual(bridge_analysis.refusal_counts([{"outcome": "refused"}]),
                         {"reasons": {"unknown": 1}, "stages": {"unknown": 1}})

    def test_retained_receipts_bind_only_reproducible_fields(self):
        self.recovery()
        item = evidence.capture(self.wav, self.error, "refused")
        self.assertTrue(item["valid"])
        self.assertEqual(item["requiredFailures"], ["dropout", "unknown"])
        self.assertEqual(item["project"]["saved"][0]["warnings"], ["dropout"])
        self.assertEqual(item["project"]["saved"][0]["finishReason"], "eos")
        self.assertNotIn(str(self.root), str(item))
        self.assertNotIn("private", str(item))
        evidence.verify(self.wav, "refused", item)
        other = dict(item, project=dict(item["project"], manifestSHA256="2" * 64))
        def repeat(copy):
            row = {"outcome": "refused", "reason": "qc_rejected", "evidence": item}
            return screen.matching_outcomes([{"takeID": "a"}], {"rows": {"a": row}},
                                            {"rows": {"a": dict(row, evidence=copy)}})
        self.assertTrue(repeat(other))
        self.assertFalse(repeat(dict(other, stopIndex=2)))
        self.assertFalse(repeat(dict(other, project=dict(other["project"], saved=[]))))
        audio(self.first, 3)
        with self.assertRaises(ValueError):
            evidence.verify(self.wav, "refused", item)
        self.assertFalse(evidence.capture(self.wav, self.error, "refused")["valid"])

    def test_legacy_partial_is_unindexed_and_cannot_supply_a_stop(self):
        self.segment()
        item = evidence.capture(self.wav, {}, "refused")
        self.assertTrue(item["valid"])
        self.assertEqual(item["project"]["source"], "unindexed")
        self.assertIsNone(item["stopIndex"])
        self.assertIsNone(item["project"]["saved"][0]["finishReason"])
        audio(self.first, 3)
        with self.assertRaises(ValueError):
            evidence.verify(self.wav, "refused", item)

    def test_recovery_drift_or_collision_fails_closed(self):
        data = self.recovery()
        for change in ({"index": 1}, {"index": False}, {"audioPath": str(self.wav)}, {"outputWAVDigest": "0" * 64}):
            store.write_json_atomic(self.metadata, dict(data, segments=[dict(data["segments"][0], **change)]))
            self.assertFalse(evidence.capture(self.wav, self.error, "refused")["valid"])
        store.write_json_atomic(self.metadata, data)
        audio(self.folder / "segment_002.wav")
        self.assertFalse(evidence.capture(self.wav, self.error, "refused")["valid"])

    def test_cli_zero_based_and_assembly_one_based(self):
        doc = self.assembly()
        item = evidence.capture(self.wav, doc, "generated")
        self.assertTrue(item["valid"])
        self.assertEqual(item["finishReasons"], ["eos"])
        self.assertEqual(item["project"]["planned"], 1)
        evidence.verify(self.wav, "generated", item)
        doc["result"]["longFormSegments"][0]["index"] = 1
        self.assertFalse(evidence.capture(self.wav, doc, "generated")["valid"])
        audio(self.wav, 4)
        with self.assertRaises(ValueError):
            evidence.verify(self.wav, "generated", item)

    def test_links_and_orphan_final_are_never_accepted(self):
        self.first.symlink_to(self.wav)
        self.assertFalse(evidence.capture(self.wav, self.error, "refused")["valid"])
        other = self.root / "02_segments"
        other.symlink_to(self.folder, target_is_directory=True)
        self.assertFalse(evidence.capture(self.root / "02.wav", self.error, "refused")["valid"])
        def orphan(*_):
            audio(self.root / "arm" / "01.wav")
            return 1, self.error
        attempt = {"case": "test", "seedSet": 40, "repeat": 0, "request": {"seed": 8}}
        with (patch.object(bridge_render, "command", return_value=[]),
              patch.object(bridge_render, "_invoke", side_effect=orphan),
              self.assertRaisesRegex(ValueError, "partial bridge")):
            bridge_render._arm(store.Layout(self.root), self.root / "arm", Path("cli"), [attempt], self.root)
        row = store.read_json(self.root / "arm" / "outcomes.json")[0]
        self.assertEqual(row["outcome"], "failed")
        self.assertEqual(row["evidence"]["cliOutcome"], "refused")
        self.assertTrue(row["evidence"]["finalOutput"])
