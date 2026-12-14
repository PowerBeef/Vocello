"""The development bridge never installs anything or promotes a partial arm."""
from __future__ import annotations

from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_render as bridge, review_queue, store  # noqa: E402


class BridgeTests(unittest.TestCase):
    def test_rejects_changed_package_before_expansion(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            release = root / "build/artifacts/quality-promotion/v3.2.1/release"
            release.mkdir(parents=True)
            (release / "Vocello-macos26-cli.pkg").write_bytes(b"changed")
            with patch.object(bridge, "_check") as check, self.assertRaisesRegex(ValueError, "unexpected stable"):
                bridge.binaries(store.Layout(root), {"artifacts": {"stablePackage": "0" * 64}}, root)
            check.assert_not_called()

    def test_seed_and_routing(self):
        request = {"mode": "custom", "speaker": "test", "language": "english", "text": "1", "seed": 42,
                   "variation": "expressive", "voice": "test"}
        row = {"request": request, "variant": "speed", "route": "never"}
        def args(item):
            return bridge.command(Path("vocello"), item, Path("output.wav"), ["--no-input"])
        single = args(row)
        self.assertEqual(single[single.index("--long-form") + 1], "never")
        long = args(dict(row, route=None))
        self.assertEqual(long[long.index("--long-form") + 1], "always")
        cloned = args(dict(row, reference={}))
        self.assertIn("--confirm-consent", cloned)
        self.assertNotIn("--language", cloned)
        for argv in (single, long, cloned):
            self.assertEqual(argv[argv.index("--seed") + 1], "42")

    def test_preserves_refusal_and_stops_on_failure(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            path = root / "stable"
            attempts = [{"case": "test", "seedSet": 40, "repeat": i, "request": {"seed": 8}} for i in range(3)]
            with (patch.object(bridge.screen, "load_screen"), patch.object(bridge.screen, "build_plan", return_value={"voices": []}),
                  patch.object(bridge, "command", return_value=[]),
                  patch.object(bridge, "_invoke", side_effect=[(1, {"error": {"code": "qc_rejected"}}), (124, {})]),
                  self.assertRaisesRegex(ValueError, "partial bridge")):
                bridge._arm(store.Layout(root), path, root / "cli", attempts, root / "models")
            self.assertEqual([r["outcome"] for r in store.read_json(path / "outcomes.json")], ["refused", "failed"])

    def test_short_gap_never_reclassifies_detections_or_missing_evidence(self):
        def feature(length):
            return {"features": {"pause.longest_gap_seconds": {"value": length, "start": 0, "end": length},
                                  "pause.nonspeech_level_db": {"value": -40}}}
        def flag(decision, qualified):
            return {"assessment": {"pause.anomalous": {"decision": decision, "inputStatus": "partial",
                    "missingFeatures": ["pause.excerpt_phones"], "required": True, "qualification": qualified}}}
        flags = {str(i): flag("warn" if i == 1 else "not-assessed", "uncalibrated" if i == 2 else "qualified")
                 for i in range(4)}
        features = {k: feature(0.399 if k != "3" else 0.4) for k in flags}
        result = review_queue.coverage(flags, features)
        self.assertEqual(result["partialPauseEvidence"],
                         {"shortGapOnly": 1, "preserveDetection": 1, "unqualified": 1, "otherMissing": 1})
        self.assertEqual(result["requiredDecisions"]["missing"], 4)
        self.assertEqual(review_queue.pause_scope(feature(float("nan"))["features"]), "segmentation-unavailable")
        self.assertEqual(review_queue.pause_scope(feature(True)["features"]), "segmentation-unavailable")
