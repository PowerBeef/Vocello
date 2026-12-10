"""Per-take decode-loop interval statistics of a profile trace (audit #12, #96, V-2)."""

from __future__ import annotations

import copy
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
if str(ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts"))

from lib import trace_intervals as intervals  # noqa: E402

MS = 1_000_000.0


def loop_intervals(start_ns: float, steps: int, *, drop: int = 0) -> list[intervals.Interval]:
    """`steps` decode steps of the 36 loop intervals plus a Token Read each,
    1 ms apart, minus the last `drop` loop intervals."""
    produced: list[intervals.Interval] = []
    cursor = start_ns
    for _ in range(steps):
        for name, multiplicity in intervals.LOOP_STEP_INTERVALS.items():
            for _ in range(multiplicity):
                produced.append(intervals.Interval(name, cursor, 0.4 * MS))
                cursor += MS
        produced.append(intervals.Interval("Token Read", cursor, 2 * MS))
        cursor += 3 * MS
    if drop:
        loop = [item for item in produced if item.name in intervals.LOOP_STEP_INTERVALS]
        dropped = set(id(item) for item in loop[-drop:])
        produced = [item for item in produced if id(item) not in dropped]
    return produced


class TraceIntervalTests(unittest.TestCase):
    def test_every_step_emits_thirty_six_loop_intervals(self) -> None:
        self.assertEqual(intervals.LOOP_INTERVALS_PER_STEP, 36)
        self.assertNotIn("Token Read", intervals.LOOP_STEP_INTERVALS)
        self.assertIn("Token Read", intervals.INTERVAL_KEYS)

    def test_intervals_are_assigned_by_containment_and_orphans_counted(self) -> None:
        take_one = ("gen-1", 1, "custom/speed/medium/cold#0")
        take_two = ("gen-2", 2, "custom/speed/medium/warm#0")
        correlated = {
            take_one: [
                ("Native Prepare Generation", intervals.Interval("Native Prepare Generation", 0, 50 * MS)),
                ("Native Generation Stream", intervals.Interval("Native Generation Stream", 100 * MS, 400 * MS)),
            ],
            take_two: [
                ("Native Generation Stream", intervals.Interval("Native Generation Stream", 1_000 * MS, 400 * MS)),
            ],
        }
        windows = intervals.take_windows(correlated)
        # From the prepare end to the stream end: the engine opens the loop in
        # between, so a first step just before the stream interval is the
        # take's, and prewarm inside the prepare interval is not.
        self.assertEqual(windows[take_one], (50 * MS, 500 * MS))
        self.assertEqual(windows[take_two], (1_000 * MS, 1_400 * MS))
        engine = [
            intervals.Interval("Talker Forward", 10 * MS, MS),       # prewarm: orphan
            intervals.Interval("Talker Forward", 99 * MS, 2 * MS),   # opened before the stream
            intervals.Interval("Talker Forward", 120 * MS, MS),      # take one
            intervals.Interval("Talker Forward", 499.5 * MS, MS),    # straddles the end: orphan
            intervals.Interval("Talker Forward", 1_100 * MS, MS),    # take two
        ]
        assigned, orphans = intervals.assign_intervals(engine, windows)
        self.assertEqual(orphans, 2)
        self.assertEqual([item.start_ns for item in assigned[take_one]], [99 * MS, 120 * MS])
        self.assertEqual([item.start_ns for item in assigned[take_two]], [1_100 * MS])

    def test_a_take_is_complete_only_with_thirty_six_intervals_per_step(self) -> None:
        tokens = 4
        complete = intervals.take_statistics(
            take_index=1, window=(0, 10_000 * MS),
            intervals=loop_intervals(0, tokens + 1), generated_tokens=tokens,
            end_reason="eos", timings_ms=None,
        )
        self.assertEqual(complete["endReason"], "eos")
        self.assertEqual(complete["loopSteps"], 5)
        self.assertEqual(complete["expectedLoopIntervalCount"], 180)
        self.assertEqual(complete["loopIntervalCount"], 180)
        self.assertTrue(complete["complete"])
        self.assertEqual(complete["intervals"]["tokenRead"]["count"], 5)
        self.assertEqual(complete["intervals"]["codePredictorStep"]["count"], 75)
        # Fifteen 0.4 ms spans per step sum exactly (audit #61): no rounding per span.
        self.assertEqual(complete["intervals"]["codePredictorStep"]["totalMS"], 30.0)

        short = intervals.take_statistics(
            take_index=1, window=(0, 10_000 * MS),
            intervals=loop_intervals(0, tokens + 1, drop=1), generated_tokens=tokens,
            end_reason="eos", timings_ms=None,
        )
        self.assertEqual(short["loopIntervalCount"], 179)
        self.assertFalse(short["complete"])

    def test_a_token_capped_take_ran_exactly_its_tokens(self) -> None:
        # The loop stops at the cap with no EOS step, so a lossless trace of a
        # capped take holds 36 x tokens loop intervals and is complete.
        tokens = 4
        capped = intervals.take_statistics(
            take_index=1, window=(0, 10_000 * MS),
            intervals=loop_intervals(0, tokens), generated_tokens=tokens,
            end_reason="token_cap", timings_ms=None,
        )
        self.assertEqual(capped["endReason"], "token_cap")
        self.assertEqual(capped["loopSteps"], 4)
        self.assertEqual(capped["expectedLoopIntervalCount"], 144)
        self.assertEqual(capped["loopIntervalCount"], 144)
        self.assertTrue(capped["complete"])
        # The same trace read as an EOS take would wrongly look one step short.
        as_eos = intervals.take_statistics(
            take_index=1, window=(0, 10_000 * MS),
            intervals=loop_intervals(0, tokens), generated_tokens=tokens,
            end_reason="eos", timings_ms=None,
        )
        self.assertFalse(as_eos["complete"])
        with self.assertRaises(ValueError):
            intervals.take_statistics(
                take_index=1, window=None, intervals=[], generated_tokens=tokens,
                end_reason="failed", timings_ms=None,
            )
        # The published block validates, and its step count must follow the reason.
        summary = {
            "signpostSummaryVersion": 1,
            "signpostIntervalCount": 160,
            "signpostBeginCount": 0,
            "signpostEndCount": 0,
            "signpostPointCount": 0,
            "orphanIntervalCount": 0,
            "intervalStatistics": {"version": 1, "takes": [capped]},
        }
        intervals.validate_signpost_summary(summary, take_indices=[1], require_complete=True)
        for change in (
            {"loopSteps": tokens + 1},
            {"endReason": "failed"},
            {"endReason": ["token_cap"]},
            {"endReason": "eos"},
        ):
            broken = copy.deepcopy(summary)
            broken["intervalStatistics"]["takes"][0].update(change)
            with self.subTest(change=change), self.assertRaises(ValueError):
                intervals.validate_signpost_summary(broken, take_indices=[1], require_complete=True)

    def test_the_witness_counts_spans_that_drift_from_the_jsonl_totals(self) -> None:
        tokens = 1
        spans = loop_intervals(0, tokens + 1)
        timings = {
            "qwen_talker_forward_total": 1,      # 2 x 0.4 ms = 0.8 ms: within 5 ms
            "qwen_stream_step_token_read_total": 40,  # 2 x 2 ms = 4 ms: drifts 36 ms
            "qwen_stream_decoder_total": 9,      # no Audio Decoder interval: not compared
        }
        statistics = intervals.take_statistics(
            take_index=1, window=(0, 10_000 * MS), intervals=spans,
            generated_tokens=tokens, end_reason="eos", timings_ms=timings,
        )
        self.assertEqual(statistics["witness"]["comparedCount"], 2)
        self.assertEqual(statistics["witness"]["outsideToleranceCount"], 1)
        self.assertEqual(statistics["witness"]["maximumDriftMS"], 36.0)

    def test_the_published_block_validates_and_rejects_drift(self) -> None:
        correlation = ("gen-1", 1, "custom/speed/medium/cold#0")
        takes, orphans = intervals.interval_statistics(
            correlated={
                correlation: [(
                    "Native Generation Stream",
                    intervals.Interval("Native Generation Stream", 0, 10_000 * MS),
                )],
            },
            engine_intervals=loop_intervals(MS, 3),
            expectations={
                correlation: {"generatedTokens": 2, "endReason": "eos", "timingsMS": {}},
            },
        )
        self.assertEqual(orphans, 0)
        summary = {
            "signpostSummaryVersion": 1,
            "signpostIntervalCount": 120,
            "signpostBeginCount": 0,
            "signpostEndCount": 0,
            "signpostPointCount": 3,
            "orphanIntervalCount": orphans,
            "recordedDurationSeconds": 12.5,
            "intervalStatistics": {"version": 1, "takes": takes},
        }
        intervals.validate_signpost_summary(summary, take_indices=[1], require_complete=True)

        def mutated(change) -> dict:
            candidate = copy.deepcopy(summary)
            change(candidate)
            return candidate

        take = lambda value: value["intervalStatistics"]["takes"][0]  # noqa: E731
        for change in (
            lambda value: value.__setitem__("signpostSummaryVersion", 2),
            lambda value: value.__setitem__("orphanIntervalCount", -1),
            lambda value: value.__setitem__("recordedDurationSeconds", 0),
            lambda value: value["intervalStatistics"].__setitem__("takes", []),
            lambda value: take(value).__setitem__("complete", False),
            lambda value: take(value).__setitem__("loopSteps", 9),
            lambda value: take(value).__setitem__("extra", 1),
            lambda value: take(value)["intervals"].__setitem__("unknownInterval", {}),
            lambda value: take(value)["intervals"]["talkerForward"].__setitem__("medianMS", 99.0),
            lambda value: take(value)["witness"].__setitem__("outsideToleranceCount", 99),
        ):
            with self.assertRaises(ValueError):
                intervals.validate_signpost_summary(
                    mutated(change), take_indices=[1], require_complete=True,
                )

        incomplete = mutated(lambda value: take(value).update(
            loopIntervalCount=take(value)["expectedLoopIntervalCount"] - 1, complete=False,
        ))
        with self.assertRaises(ValueError):
            intervals.validate_signpost_summary(incomplete, take_indices=[1], require_complete=True)
        # An iPhone profile records the shortfall instead of being refused.
        intervals.validate_signpost_summary(incomplete, take_indices=[1], require_complete=False)

    def test_only_owned_loop_intervals_are_engine_intervals(self) -> None:
        self.assertTrue(intervals.is_engine_interval("Talker Forward", intervals.QWEN3_SIGNPOST_SUBSYSTEM))
        self.assertTrue(intervals.is_engine_interval("Metal4 Prefill Frame", intervals.QWEN3_SIGNPOST_SUBSYSTEM))
        self.assertTrue(intervals.is_engine_interval("Metal4 Decode Frame", intervals.QWEN3_SIGNPOST_SUBSYSTEM))
        self.assertTrue(intervals.is_engine_interval("Token Read", ""))
        self.assertFalse(intervals.is_engine_interval("Talker Forward", "com.qwenvoice.engine"))
        self.assertFalse(intervals.is_engine_interval("Metal4 Decode Frame", "com.qwenvoice.engine"))
        self.assertFalse(intervals.is_engine_interval("Native Generation Stream", ""))

    def test_metal4_fused_frame_completeness_and_witness(self) -> None:
        tokens = 4
        # EOS take: 1 Metal4 Prefill Frame + 4 Metal4 Decode Frames = 5 steps.
        metal4_spans = [
            intervals.Interval("Metal4 Prefill Frame", 10 * MS, 45.0 * MS),
            intervals.Interval("Metal4 Decode Frame", 60 * MS, 30.0 * MS),
            intervals.Interval("Metal4 Decode Frame", 95 * MS, 30.0 * MS),
            intervals.Interval("Metal4 Decode Frame", 130 * MS, 30.0 * MS),
            intervals.Interval("Metal4 Decode Frame", 165 * MS, 30.0 * MS),
            intervals.Interval("Audio Decoder", 200 * MS, 20.0 * MS),
            intervals.Interval("Audio Decoder", 230 * MS, 22.0 * MS),
        ]
        timings = {
            "metal4_prefill_ms": 45,
            "metal4_decode_ms": 120,
            "metal4_mimi_ms": 42,
            "metal4_total_ms": 207,
        }
        eos_stats = intervals.take_statistics(
            take_index=1, window=(0, 500 * MS), intervals=metal4_spans,
            generated_tokens=tokens, end_reason="eos", timings_ms=timings,
        )
        self.assertEqual(eos_stats["loopSteps"], 5)
        self.assertEqual(eos_stats["expectedLoopIntervalCount"], 5)
        self.assertEqual(eos_stats["loopIntervalCount"], 5)
        self.assertTrue(eos_stats["complete"])
        self.assertEqual(eos_stats["intervals"]["metal4PrefillFrame"]["count"], 1)
        self.assertEqual(eos_stats["intervals"]["metal4DecodeFrame"]["count"], 4)
        self.assertEqual(eos_stats["intervals"]["audioDecoder"]["count"], 2)
        self.assertEqual(eos_stats["witness"]["comparedCount"], 3)
        self.assertEqual(eos_stats["witness"]["outsideToleranceCount"], 0)
        self.assertEqual(eos_stats["witness"]["maximumDriftMS"], 0.0)

        summary = {
            "signpostSummaryVersion": 1,
            "signpostIntervalCount": 9,
            "signpostBeginCount": 0,
            "signpostEndCount": 0,
            "signpostPointCount": 0,
            "orphanIntervalCount": 0,
            "intervalStatistics": {"version": 1, "takes": [eos_stats]},
        }
        intervals.validate_signpost_summary(summary, take_indices=[1], require_complete=True)

        # Dropping 1 fused frame makes it incomplete and fails require_complete=True.
        dropped = intervals.take_statistics(
            take_index=1, window=(0, 500 * MS), intervals=metal4_spans[:-3],
            generated_tokens=tokens, end_reason="eos", timings_ms=timings,
        )
        self.assertEqual(dropped["loopIntervalCount"], 4)
        self.assertEqual(dropped["expectedLoopIntervalCount"], 5)
        self.assertFalse(dropped["complete"])

        # Token-capped Metal 4 take ran exactly `tokens` steps (1 prefill + tokens-1 decode).
        capped = intervals.take_statistics(
            take_index=1, window=(0, 500 * MS),
            intervals=metal4_spans[:4],
            generated_tokens=tokens, end_reason="token_cap", timings_ms=timings,
        )
        self.assertEqual(capped["loopSteps"], 4)
        self.assertEqual(capped["expectedLoopIntervalCount"], 4)
        self.assertTrue(capped["complete"])

        # Empty intervals with Metal 4 timings still fail closed as incomplete with expected = steps.
        empty = intervals.take_statistics(
            take_index=1, window=(0, 500 * MS), intervals=[],
            generated_tokens=tokens, end_reason="eos", timings_ms=timings,
        )
        self.assertEqual(empty["expectedLoopIntervalCount"], 5)
        self.assertEqual(empty["loopIntervalCount"], 0)
        self.assertFalse(empty["complete"])
        empty_summary = copy.deepcopy(summary)
        empty_summary["intervalStatistics"]["takes"] = [empty]
        intervals.validate_signpost_summary(empty_summary, take_indices=[1], require_complete=False)
        with self.assertRaises(ValueError):
            intervals.validate_signpost_summary(empty_summary, take_indices=[1], require_complete=True)

        # Mixing MLX and Metal 4 decode-loop intervals is rejected both at computation and validation.
        with self.assertRaises(ValueError):
            intervals.take_statistics(
                take_index=1, window=(0, 500 * MS),
                intervals=[metal4_spans[0], intervals.Interval("Talker Forward", 20 * MS, 1 * MS)],
                generated_tokens=1, end_reason="eos", timings_ms=timings,
            )
        # Cross-backend mismatch between intervals and timingsMS is rejected.
        with self.assertRaises(ValueError):
            intervals.take_statistics(
                take_index=1, window=(0, 500 * MS),
                intervals=metal4_spans,
                generated_tokens=tokens, end_reason="eos",
                timings_ms={"qwen_talker_forward_total": 100},
            )
        with self.assertRaises(ValueError):
            intervals.take_statistics(
                take_index=1, window=(0, 10_000 * MS),
                intervals=loop_intervals(0, tokens + 1),
                generated_tokens=tokens, end_reason="eos",
                timings_ms=timings,
            )
        # Metal 4 witness reports out-of-tolerance drift when timingsMS diverges from trace spans.
        drifted = intervals.take_statistics(
            take_index=1, window=(0, 500 * MS), intervals=metal4_spans,
            generated_tokens=tokens, end_reason="eos",
            timings_ms={**timings, "metal4_decode_ms": 200},
        )
        self.assertEqual(drifted["witness"]["comparedCount"], 3)
        self.assertEqual(drifted["witness"]["outsideToleranceCount"], 1)
        self.assertEqual(drifted["witness"]["maximumDriftMS"], 80.0)
        # Cross-backend expectedLoopIntervalCount (36x on a Metal 4 take) is rejected.
        wrong_expected = copy.deepcopy(summary)
        wrong_expected["intervalStatistics"]["takes"][0]["expectedLoopIntervalCount"] = 36 * 5
        wrong_expected["intervalStatistics"]["takes"][0]["complete"] = False
        with self.assertRaises(ValueError):
            intervals.validate_signpost_summary(wrong_expected, take_indices=[1], require_complete=False)
        # Corrupt empty-interval summary claiming non-zero loopIntervalCount is rejected.
        corrupt_empty = copy.deepcopy(empty_summary)
        corrupt_empty["intervalStatistics"]["takes"][0].update(loopIntervalCount=5, complete=True)
        with self.assertRaises(ValueError):
            intervals.validate_signpost_summary(corrupt_empty, take_indices=[1], require_complete=True)
        mixed_summary = copy.deepcopy(summary)
        mixed_summary["intervalStatistics"]["takes"][0]["intervals"]["talkerForward"] = {
            "count": 1, "totalMS": 1.0, "medianMS": 1.0, "p95MS": 1.0, "maxMS": 1.0,
        }
        with self.assertRaises(ValueError):
            intervals.validate_signpost_summary(mixed_summary, take_indices=[1], require_complete=True)


if __name__ == "__main__":
    unittest.main()
