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
            "sequenceSeconds": 1310, "audioSecondsPerTake": 50, "codesPerTake": 625, "coldRTF": 1.8,
            "warmP95RTF": .96, "warmMaximumRTF": 1.0, "pressureEvents": 2,
            "memoryWarningTakes": 1, "fastQCWarningTakes": 3,
            "perWarmRTF": [i / 50 for i in range(11, 51)],
            "perTakeWorstThermal": ["fair"] + ["nominal"] * 20 + ["serious"] * 20,
            "perTakeEndThermal": ["nominal"] * 41,
        }
        self.takes = [
            {"durationSeconds": seconds, "generationID": "private-id", "metrics": {
                "rtf": .01, "audioSeconds": 50, "decodeWallSeconds": seconds - 1, "ttfcMS": seconds * 20,
                "generatedTokens": 625, "cpuUserSeconds": 1, "cpuSystemSeconds": .25,
                "contextSwitches": 6250, "pageFaults": 12500,
                "markingMS": seconds * 5, "prefillMS": seconds * 10,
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
        self.assertEqual(blocks[0]["meanMarkingMS"], 77.5)
        self.assertEqual(blocks[-1]["meanPrefillMS"], 455)
        self.assertEqual(blocks[0]["meanPeakFootprintMiB"], 315.5)
        self.assertEqual(blocks[-1]["minimumHeadroomMiB"], 5950)
        self.assertEqual(blocks[2]["worstThermalCounts"], {"serious": 10})
        by_peak = result["warmByWorstThermal"]
        self.assertNotIn("fair", by_peak)
        self.assertEqual(by_peak["serious"]["count"], 20)
        self.assertAlmostEqual(by_peak["serious"]["medianRTF"], .81)
        self.assertEqual(by_peak["serious"]["firstWarmIndex"], 21)
        self.assertAlmostEqual(by_peak["serious"]["medianDecodeMSPerGroup"], 39.5 * 1000 / 625)
        self.assertAlmostEqual(blocks[0]["meanDecodeMSPerGroup"], 14.5 * 1000 / 625)
        self.assertAlmostEqual(blocks[0]["meanProcessCPUMSPerGroup"], 2)
        self.assertEqual(blocks[0]["meanContextSwitchesPerGroup"], 10)
        self.assertEqual(blocks[0]["meanPageFaultsPerGroup"], 20)
        self.assertEqual(result["lastVsFirstMeanSeconds"], {"wall": 30, "decode": 30, "outsideDecode": 0})
        budget = result["decodeSensitivity"]
        self.assertAlmostEqual(budget["maximumUniformDecodeTimeMultiplier"], 39 / 47)
        self.assertEqual(budget["atTargetAtCurrentSpeed"], 30)
        self.assertEqual(budget["firstTenWarmP95RTF"], .4)
        self.assertEqual(budget["firstTwentyWarmP95RTF"], .58)
        self.assertFalse(result["eligibleForPromotion"])
        for key in ("coldRTF", "pressureEvents", "fastQCWarningTakes", "memoryWarningTakes", "warmP95RTF"):
            self.assertEqual(result[key], self.summary[key])
        self.assertNotIn("private-id", json.dumps(result))

    def test_decode_limit_reranks_individual_residuals_and_keeps_ties(self) -> None:
        # The three 39s takes cross 40s before the two longer ones with a short decode interval.
        walls = [30] * 35 + [39] * 3 + [39.5] * 2
        durations = [10] * 35 + [20] * 3 + [1] * 2
        result = report.decode_budget(walls, durations, 50)
        limit = result["maximumUniformDecodeTimeMultiplier"]
        self.assertAlmostEqual(limit, 1.05)
        for scale, expected in ((limit, 40), (limit + .01, 37)):
            self.assertEqual(sum(w - d + scale * d <= 40 for w, d in zip(walls, durations)), expected)
        self.assertIsNone(report.decode_budget([45] * 40, [1] * 40, 50)["maximumUniformDecodeTimeMultiplier"])
        self.assertEqual(report.decode_budget([45] * 40, [5] * 40, 50)["maximumUniformDecodeTimeMultiplier"], 0)

    def test_rejects_different_work_or_inconsistent_counters(self) -> None:
        for key, value in (("generatedTokens", 624), ("audioSeconds", 51), ("cpuUserSeconds", -1),
                           ("contextSwitches", True), ("pageFaults", -1), ("decodeWallSeconds", 51)):
            with self.subTest(key=key), patch.dict(self.takes[-1]["metrics"], {key: value}), self.assertRaises(ValueError):
                report.breakdown(self.summary, self.takes)

        del self.takes[-1]["metrics"]["pageFaults"]
        self.takes[3]["metrics"]["cpuSystemSeconds"] = None
        blocks = report.breakdown(self.summary, self.takes)["warmBlocks"]
        self.assertIsNone(blocks[-1]["meanPageFaultsPerGroup"])
        self.assertIsNone(blocks[0]["meanProcessCPUMSPerGroup"])
        self.assertEqual(blocks[1]["meanProcessCPUMSPerGroup"], 2)
        for key, value in (("codesPerTake", 0), ("warmP95RTF", .4), ("warmMaximumRTF", .4)):
            with self.subTest(key=key), patch.dict(self.summary, {key: value}), self.assertRaises(ValueError):
                report.breakdown(self.summary, self.takes)

    def test_rejects_missing_or_mismatched_timing_and_invalid_metrics(self) -> None:
        with self.assertRaises(ValueError):
            report.breakdown(self.summary, self.takes[1:])
        with self.assertRaises(ValueError):
            report.breakdown(self.summary, list(reversed(self.takes)))
        for bad in (True, None, -1, float("nan"), float("inf")):
            with self.subTest(value=bad), self.assertRaises(ValueError):
                self.takes[-1]["metrics"]["decodeWallSeconds"] = bad
                report.breakdown(self.summary, self.takes)

    def test_stage_intervals_must_be_from_the_same_engine_clock(self) -> None:
        row = {"timingsMS": {"metal4_prefill_ms": 25}}
        start = {"layer": "engine", "kind": "boundary", "elapsedNS": 10_000_000}
        end = {**start, "elapsedNS": 12_500_000}
        observed = {"boundaries": {"before_marking": start, "after_marking": end}}
        self.assertEqual(report.stage_times(row, observed, 1), {"prefillMS": 25, "markingMS": 2.5})
        for bad in ({"layer": "app"}, {"elapsedNS": 9}, {"elapsedNS": True}, {"elapsedNS": 2_000_000_000}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                observed["boundaries"]["after_marking"] = {**end, **bad}
                report.stage_times(row, observed, 1)

    def test_adjacent_decode_gaps_subtract_overlap_and_do_not_bridge_other_phases(self) -> None:
        def event(phase, commit, start, end):
            return {"phase": phase, "commitMS": commit, "gpuStartMS": start, "gpuEndMS": end}

        events = [
            event("mimi", 0, 1, 12), event("decode", 2, 3, 8), event("decode", 13, 14, 18),
            event("decode", 16, 17, 19), event("other", 20, 21, 22), event("decode", 23, 24, 30),
        ]
        result = report.submission_gaps(events[::-1])
        self.assertEqual(result["adjacentDecodePairs"], 2)
        self.assertEqual(result["medianGapMS"], 1)
        self.assertEqual(result["meanBeforeCommitMS"], .5)
        self.assertEqual(result["p95GapMS"], 2)
        self.assertEqual(result["byPhaseBeforePair"]["mimi"], {"pairs": 1, "medianGapMS": 2})
        self.assertEqual(result["pairsWithoutHostBoundaries"], 2)
        self.assertEqual(result["uncoveredByBoundary"], {})
        self.assertFalse(result["eligibleForPromotion"])
        for invalid in ([events[0]], events + [event("decode", 42, 40, 41)],
                        events + [event("decode", 34, 35, float("inf"))]):
            with self.assertRaises(ValueError):
                report.submission_gaps(invalid)

    def test_gap_breakdown_handles_inflight_mimi_and_separates_first_chunk(self) -> None:
        def decode(encode, commit, start, end, wake):
            return {"phase": "decode", "encodeStartMS": encode, "commitMS": commit, "gpuStartMS": start,
                    "gpuEndMS": end, "waitEndMS": wake}

        # Work on the earlier command overlaps the first wait and the host handoff.
        sequence = [
            {"phase": "mimi", "commitMS": 0, "gpuStartMS": 1, "gpuEndMS": 13},
            decode(2, 3, 5, 10, 12), decode(14, 16, 18, 20, 21), decode(24, 25, 26, 30, 31),
            {"phase": "mimi", "commitMS": 32, "gpuStartMS": 33, "gpuEndMS": 38},
            decode(39, 40, 41, 44, 46), decode(48, 50, 51, 53, 55),
        ]
        result = report.submission_gaps(sequence[::-1])
        groups = result["uncoveredByBoundary"]
        self.assertEqual(result["pairsWithoutHostBoundaries"], 0)
        self.assertEqual(sum(group["pairs"] for group in groups.values()), 3)
        self.assertEqual(groups["mimiAlreadyFinished"]["totalUncoveredMS"], 7)
        self.assertEqual(groups["decode"]["totalUncoveredMS"], 6)
        outstanding = groups["mimiOutstandingAtDecodeCommit"]
        self.assertEqual(outstanding["totalUncoveredMS"], 5)
        self.assertEqual([entry["total"] for entry in outstanding["partsMS"].values()], [0, 1, 2, 2])
        self.assertEqual(sum(group["totalUncoveredMS"] for group in groups.values()),
                         result["meanGapMS"] * result["adjacentDecodePairs"])
        for field, invalid in (("encodeStartMS", 2.5), ("encodeStartMS", 19), ("encodeStartMS", True),
                               ("waitEndMS", float("nan")), ("waitEndMS", 2.5)):
            parent = sequence[1 if field == "waitEndMS" else 2]
            with self.subTest(field=field), patch.dict(parent, {field: invalid}), self.assertRaises(ValueError):
                report.submission_gaps(sequence)
        del sequence[1]["waitEndMS"]
        result = report.submission_gaps(sequence)
        self.assertEqual(result["pairsWithoutHostBoundaries"], 1)
        self.assertNotIn("mimiOutstandingAtDecodeCommit", result["uncoveredByBoundary"])

    def test_gap_breakdown_accepts_a_frame_encoded_while_the_last_one_runs(self) -> None:
        # The exact engine keeps two frames in flight, so it waits for one after encoding the next.
        def decode(encode, commit, start, end, wake):
            return {"phase": "decode", "encodeStartMS": encode, "commitMS": commit, "gpuStartMS": start,
                    "gpuEndMS": end, "waitEndMS": wake}

        result = report.submission_gaps([decode(0, 1, 2, 10, 10.5), decode(3, 4, 10, 18, 20), decode(19, 21, 22, 30, 31)])
        self.assertEqual(result["pairsWithoutHostBoundaries"], 0)
        groups = result["uncoveredByBoundary"]
        self.assertEqual(groups["other"]["totalUncoveredMS"], 0)
        self.assertEqual([entry["total"] for entry in groups["decode"]["partsMS"].values()], [1, 0, 2, 1])
        self.assertEqual(groups["decode"]["totalUncoveredMS"], 4)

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
