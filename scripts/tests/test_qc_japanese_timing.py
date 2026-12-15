"""Temporal accounting on synthetic tracks, with no model or access to private inputs."""
from pathlib import Path
import sys
import unittest

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import japanese_timing as jt  # noqa: E402


def _track(periods):
    return {"frames": 6, "frameSeconds": .02,
            "phones": [{"phone": "a", "start": a, "end": b} for a, b in periods]}


class JapaneseTimingTests(unittest.TestCase):
    def test_match_actual_builtin_speaker_and_waveforms_across_script_labels(self):
        original = {"language": "japanese", "expectedPCM": "one", "speaker": "a", "voice": "first"}
        control = dict(original, expectedPCM="two", voice="length-control")
        jt._check_speaker([original, control, {"language": "korean"}], {"one", "two"})
        for invalid in ({"speaker": "b"}, {"speaker": ""}, {"expectedPCM": "other"}):
            with self.assertRaises(ValueError):
                jt._check_speaker([original, {**control, **invalid}], {"one", "two"})

    def test_quiet_is_counted_once_and_bins_do_not_straddle_track_edges(self):
        pcm = np.repeat([0., .9, .9, .9, .9, 0.], 480)
        tracks = {"phones": _track([(0, .06)]), "phonesB": _track([(.02, .04), (.08, .12)])}
        db, covered = jt._partition(pcm, tracks)
        self.assertEqual(covered.tolist(), [1, 2, 1, 0, 1, 1])
        budget = jt._budget(db, covered)
        for view in budget.values():
            self.assertEqual(view, {"quiet": .04, "activeNeither": .02, "activeOne": .04, "activeBoth": .02})
        tracks["phones"]["truncated"] = True
        with self.assertRaises(ValueError):
            jt._partition(pcm, tracks)
        with self.assertRaises(ValueError):
            jt._partition(pcm[:-1], tracks)

    def test_alignment_keeps_tied_deletions_and_blank_margins(self):
        track = _track([(.02, .08)])["phones"]
        tied = jt._boundary(["a"], ["a"], track, .12)
        self.assertEqual(tied["cuts"], 2)
        self.assertEqual(tied["interval"], [0., .12])
        self.assertEqual(tied["error"]["first"], {"lower": 0., "upper": 1.})
        separated = jt._boundary(["a"], ["a"], _track([(0., .03), (.09, .12)])["phones"], .12)
        self.assertEqual(separated["interval"], [.03, .09])
        self.assertEqual(separated["cuts"], 1)

    def test_disagreement_keeps_uncertain_frames_and_rejects_misalignment(self):
        tv = np.array([[1., .5, .6, 0.], [0., .7, .8, 1.]])
        db, covered = np.zeros(16), np.ones(16, dtype=int)
        bounds = {"a": {"interval": [.10, .12]}, "b": {"interval": [.20, .22]}}
        parts = jt._timed(db, covered, bounds, tv)
        self.assertEqual([v["seconds"] for v in parts.values()], [.10, .12, .10])
        self.assertEqual([v["fullFrames"] for v in parts.values()], [1, 0, 1])
        self.assertEqual([v["meanTV"] for v in parts.values()], [[1., 0.], None, [0., 1.]])
        with self.assertRaises(ValueError):
            jt._timed(db, covered, bounds, tv[:, :-1])

    def test_separate_renders_do_not_hide_a_missing_or_bad_reading(self):
        rows = [{"case": k, "seconds": 2., "phones": n, "phoneEdits": {"phones": 1, "phonesB": 2},
                 "asr": {"asrA": {"kana": v}, "asrB": {}}} for k, n, v in zip(jt.SPLIT, (3, 4), (.0, 1.), strict=True)]
        speakers = [[1., 0.], [0., 1.]]
        result = jt._split({"phones": 7}, rows, speakers)
        self.assertEqual(result["betweenSimilarity"], 0.)
        self.assertEqual(result["phoneEdits"], {"phones": 2, "phonesB": 4})
        self.assertEqual(result["worstKana"], {"asrA": 1., "asrB": None})
        with self.assertRaises(ValueError):
            jt._split({"phones": 7}, rows[::-1], speakers)
        with self.assertRaises(ValueError):
            jt._split({"phones": 7}, rows, [[1., 0.], [1.]])
        with self.assertRaises(ValueError):
            jt._split({"phones": 6}, rows, speakers)
