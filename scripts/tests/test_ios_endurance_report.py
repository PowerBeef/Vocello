from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ios_endurance_report as report  # noqa: E402


class EnduranceReportTests(unittest.TestCase):
    def setUp(self) -> None:
        # One slow cold take. The peak differs from the state at the end.
        self.summary = {
            "sequenceSeconds": 1310, "audioSecondsPerTake": 50, "coldRTF": 1.8,
            "warmP95RTF": .96, "warmMaximumRTF": 1.0, "pressureEvents": 2,
            "memoryWarningTakes": 1, "fastQCWarningTakes": 3,
            "perWarmRTF": [i / 50 for i in range(11, 51)],
            "perTakeWorstThermal": ["fair"] + ["nominal"] * 20 + ["serious"] * 20,
            "perTakeEndThermal": ["nominal"] * 41,
        }
        self.takes = [
            {"durationSeconds": seconds, "generationID": "private-id", "metrics": {
                "rtf": .01, "audioSeconds": 50, "decodeWallSeconds": seconds - 1, "ttfcMS": seconds * 20,
                "peakPhysicalFootprintMB": seconds + 300, "peakGPUAllocatedMB": 1900,
                "minimumHeadroomMB": 6000 - seconds,
            }}
            for seconds in [90, *range(11, 51)]
        ]

    def test_uses_wall_time_and_excludes_cold_from_blocks_and_worst_state(self) -> None:
        result = report.breakdown(self.summary, self.takes)
        blocks = result["warmBlocks"]
        self.assertEqual([b["firstWarmIndex"] for b in blocks], [1, 11, 21, 31])
        self.assertAlmostEqual(blocks[0]["meanRTF"], .31)
        self.assertAlmostEqual(blocks[-1]["meanRTF"], .91)
        self.assertAlmostEqual(result["lastVsFirstMeanRTFPercent"], 100 * (45.5 / 15.5 - 1))
        self.assertEqual(blocks[-1]["meanDecodeSeconds"], 44.5)
        self.assertEqual(blocks[0]["meanTTFCMS"], 310)
        self.assertEqual(blocks[0]["meanPeakFootprintMiB"], 315.5)
        self.assertEqual(blocks[-1]["minimumHeadroomMiB"], 5950)
        self.assertEqual(blocks[2]["worstThermalCounts"], {"serious": 10})
        by_peak = result["warmByWorstThermal"]
        self.assertNotIn("fair", by_peak)
        self.assertEqual(by_peak["serious"]["count"], 20)
        self.assertAlmostEqual(by_peak["serious"]["medianRTF"], .81)
        self.assertFalse(result["eligibleForPromotion"])
        for key in ("coldRTF", "pressureEvents", "fastQCWarningTakes", "memoryWarningTakes", "warmP95RTF"):
            self.assertEqual(result[key], self.summary[key])
        self.assertNotIn("private-id", json.dumps(result))

    def test_rejects_missing_or_mismatched_timing_and_invalid_metrics(self) -> None:
        with self.assertRaises(ValueError):
            report.breakdown(self.summary, self.takes[1:])
        with self.assertRaises(ValueError):
            report.breakdown(self.summary, list(reversed(self.takes)))
        for bad in (True, None, -1, float("nan"), float("inf")):
            with self.subTest(value=bad), self.assertRaises(ValueError):
                self.takes[-1]["metrics"]["decodeWallSeconds"] = bad
                report.breakdown(self.summary, self.takes)

    def test_rejects_paths_and_links_before_reading_evidence(self) -> None:
        run = "ios-engine-20261214-120000-1234abcd"
        with TemporaryDirectory() as root, patch.object(report, "RUNS", Path(root).resolve()) as runs:
            (runs / run).mkdir()
            (runs / run / "link").symlink_to(runs)
            with patch.object(report.evidence, "load_json") as read:
                for name in (run, "../" + run, str(runs / run)):
                    with self.assertRaises(ValueError):
                        report.replay(name)
                read.assert_not_called()

    def test_no_output_or_private_error_detail_on_incomplete_run(self) -> None:
        out, err = StringIO(), StringIO()
        with patch.object(report, "replay", side_effect=report.evidence.PublicationError("private-id")):
            with redirect_stdout(out), redirect_stderr(err):
                self.assertEqual(report.main(["local-run"]), 2)
        self.assertEqual(out.getvalue(), "")
        self.assertNotIn("private-id", err.getvalue())


if __name__ == "__main__":
    unittest.main()
