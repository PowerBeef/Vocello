"""Speech-supported voice checks for a retained Korean section crossover."""

from __future__ import annotations

import copy
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_rejoin, korean_voice as voice, project_evidence, store  # noqa: E402


def source(*bounds) -> voice.Track:
    def track(start, end):
        return {"phone": "x", "start": start, "end": end}
    return 8 * 24_000, {"phones": {"phones": [track(*bounds[0])]},
                        "phonesB": {"phones": [track(*bounds[-1])]}}


def fixture():
    # 8 s of speech, a 1 s inserted pause, 8 s of speech. Only the ten
    # windows that do not touch the pause may inform the two distances.
    assembly = {"outputFrameCount": 17 * 24_000, "segments": [
        {"contentOutputRange": {"lowerBound": start, "upperBound": start + 8 * 24_000}}
        for start in (0, 9 * 24_000)]}
    windows = [{"start": i, "end": i + 4, "embedding": [1., 0.]} for i in range(14)]
    windows[6]["embedding"] = [-1., 0.]
    speaker = {"whole": [1., 0.], "windowSeconds": 4, "hopSeconds": 1, "windows": windows}
    return speaker, assembly, [8 * 24_000] * 2


class VoiceTests(unittest.TestCase):
    def test_keep_join_out_of_the_comparison_and_report_its_extreme(self):
        speaker, assembly, matched = fixture()
        full = source((0., 8.))
        result = voice.compare(speaker, assembly, matched, [full, full])
        self.assertEqual(result["status"], "observed")
        self.assertTrue(result["farthestTouchesPause"])
        self.assertEqual(result["windows"], 14)
        self.assertEqual(result["within"], [5, 5])
        self.assertEqual(result["supported"], [5, 5])
        self.assertEqual(result["offsetSeconds"], [0., 0.])
        for key in ("spread", "acrossPause", "sectionCenters"):
            self.assertAlmostEqual(result[key], 0.)
        self.assertNotIn("embedding", str(result))

    def test_skip_the_quiet_tail_count_both_tracks_and_report_real_offsets(self):
        speaker, assembly, matched = fixture()
        for i in range(2, 5):
            speaker["windows"][i]["embedding"] = [0., 1.]
        result = voice.compare(speaker, assembly, matched, [source((0., 0.6), (1., 1.4)), source((0., 8.))])
        self.assertEqual(result["supported"], [2, 5])
        self.assertEqual(result["offsetSeconds"], [3., 0.])
        self.assertAlmostEqual(result["spread"], 0.)
        self.assertAlmostEqual(result["acrossPause"], 0.)
        # At 10% coverage, the second window qualifies. Remove a 20 ms
        # frame from the second track and it no longer qualifies.
        result = voice.compare(speaker, assembly, matched, [source((0., 0.6), (1., 1.38)), source((0., 8.))])
        self.assertEqual(result["supported"], [1, 5])

    def test_only_matching_audio_counts_after_a_grid_adjustment(self):
        speaker, assembly, matched = fixture()
        # An unmatched leading 320 frames cannot supply the first
        # phoneme bin, even when that would tip a window over the limit.
        matched[1] -= 320
        result = voice.compare(speaker, assembly, matched, [source((0., 8.)), source((0., .4), (5., 8.))])
        self.assertEqual(result["offsetSeconds"], [0., 2.])
        self.assertEqual(result["supported"], [5, 3])
        for idx in range(2):
            tracks = [source((0., 8.)), source((0., 8.))]
            tracks[idx] = source((0., 0.1))
            self.assertEqual(voice.compare(speaker, assembly, matched, tracks)["status"], "unavailable")
        self.assertEqual(voice.compare(speaker, assembly, matched, [None, source((0., 8.))])["status"], "unavailable")

    def test_reject_stale_timebases_incomplete_tracks_and_broken_vectors(self):
        speaker, assembly, matched = fixture()
        full = source((0., 8.))
        for replace in ({"start": 1.1}, {"end": 5.1}, {"embedding": [0., 0.]},
                        {"embedding": [1.]}, {"embedding": [float("nan"), 1.]}):
            with self.subTest(change=replace):
                bad = copy.deepcopy(speaker)
                bad["windows"][1].update(replace)
                with self.assertRaises(ValueError):
                    voice.compare(bad, assembly, matched, [full, full])
        for bad in ({"hopSeconds": 2}, {"windows": speaker["windows"][:-1]}, {"reference": [1., 0.]}):
            with self.assertRaises(ValueError):
                voice.compare({**speaker, **bad}, assembly, matched, [full, full])
        with self.assertRaises(ValueError):
            voice.compare(speaker, assembly, [9 * 24_000, matched[1]], [full, full])

    def test_end_aligned_window_and_last_sample_rounding(self):
        speaker, assembly, matched = fixture()
        # The final step is shorter than the normal 1 s hop. The runner's
        # sample count after 24 to 16 kHz conversion rounds up by a fraction.
        extra = 12_001
        assembly["outputFrameCount"] += extra
        assembly["segments"][1]["contentOutputRange"]["upperBound"] += extra
        speaker["windows"].append({"start": 13.500062, "end": 17.500062, "embedding": [0., 1.]})
        full = source((0., 8.))
        longer = (full[0] + extra, full[1])
        result = voice.compare(speaker, assembly, matched, [full, longer])
        self.assertEqual(result["within"], [5, 6])
        self.assertEqual(result["supported"], [5, 6])
        self.assertAlmostEqual(result["spread"], 1.)
        self.assertGreater(result["sectionCenters"], 0.)
        self.assertAlmostEqual(result["acrossPause"], 0.)

    def test_each_crossover_uses_the_matching_recording_and_original_project_number(self):
        speaker, assembly, matched = fixture()
        records = {(arm, 5, j): source((0., seconds)) for arm, seconds in (("control", 8.), ("noise", 1.))
                   for j in range(2)}
        content = korean_rejoin.korean_content.Sections({}, {}, [], [], records)
        plan = {"pairs": [{"ordinal": 5}]}
        joins = [{"name": str(i), "assembly": assembly, "algorithm": 1, "warnings": [], "verdict": "pass"}
                 for i in range(4)]
        take = {"audio": "unused", "audioSHA256": "held", "seconds": 17., "matchedFrames": matched}
        coverage = {"recognizers": {"A": {"edits": 0}}, "joint": {"0-lastSentence": {}, "1-lastSentence": {}}}
        reading = korean_rejoin.Reading(Path("."), project_evidence.Saved({}, {}, {}), [], "", coverage)
        summary = {"sections": [{"sentences": 1, "alerts": [], "last": {}} for _ in range(2)],
                   "targetLanguage": {"A": True}, "edits": {"A": 0}}
        cache = Mock(digests={}, runners={})
        cache.read.return_value = {"speaker": speaker}
        with patch.object(korean_rejoin, "_verify_join", return_value=take), \
                patch.object(korean_rejoin, "Cache", return_value=cache), \
                patch.object(korean_rejoin, "_assess", return_value=summary), \
                patch.object(korean_rejoin.store, "audio_sha256", return_value="held"), \
                patch.object(korean_rejoin.runtime, "run_runner") as runner:
            # Use the same source checks for the original and the extra report.
            args = (store.Layout(), [(reading, reading)], Path("."), plan, joins)
            original, _, empty = korean_rejoin._score(*args, fill=False)
            replay, _, rows = korean_rejoin._score(*args, fill=False, content=content)
            runner.assert_not_called()
        self.assertEqual(original, replay)
        self.assertFalse(empty)
        self.assertEqual([row["project"] for row in rows], [6] * 4)
        self.assertEqual([row["supported"] for row in rows], [[5, 5], [1, 1], [5, 1], [1, 5]])

    def test_voice_only_replays_a_completed_session(self):
        with patch.object(korean_rejoin.korean_block, "analyze") as load, \
                patch.object(korean_rejoin.runtime, "run_runner") as runner:
            for step in ("prepare", "score"):
                with self.assertRaises(ValueError):
                    korean_rejoin.run(store.Layout(), "pair", "block", step, voice_content="parts")
            load.assert_not_called()
            runner.assert_not_called()
