"""Synthetic checks for the Mandarin warning comparison. No private inputs."""
import unittest
from unittest.mock import patch

import numpy as np

from qc import detectors, mandarin_controls as study


class MatchingTests(unittest.TestCase):
    def test_disjoint_controls_in_the_same_support_stratum(self):
        x = np.tile(np.sin(np.arange(24) * 2 * np.pi / 3), 400) * .1
        mask = np.ones(len(x), dtype=bool)
        support = np.arange(len(x)) < 4800
        groups = [[1999, 2001], [3000], [5790, 5810]]
        rows = study._match(x, groups, mask, support)
        self.assertEqual([r["center"] for r in rows], [2000, 3000, 5800])
        for row in rows:
            p = row["control"]
            self.assertIsNotNone(p)
            self.assertEqual(support[p], row["dual"])
            self.assertTrue(all(abs(p - i) > 360 for g in groups for i in g))
            self.assertTrue(all(abs(p - r["control"]) >= 480 for r in rows if r is not row))

    def test_no_substitution_when_level_spectrum_or_support_differs(self):
        x = np.full(6000, .05)
        mask = np.zeros(len(x), dtype=bool)
        mask[[1200, 3600]] = True
        both = np.ones(len(x), dtype=bool)
        for other in (.15, np.tile([-.05, .05], 240)):
            x[3360:3840] = other
            self.assertIsNone(study._match(x, [[1200]], mask, both)[0]["control"])
        x[:] = .05
        both[3600] = False
        self.assertIsNone(study._match(x, [[1200]], mask, both)[0]["control"])
        both[:] = True
        self.assertEqual(study._match(x, [[1200]], mask, both)[0]["control"], 3600)
        mask[1200] = False
        self.assertIsNone(study._match(x, [[1200]], mask, both)[0]["control"])

    def test_joint_sibilant_proximity_requires_both_tracks(self):
        phones = {k: {"phones": [{"phone": p, "start": .1, "end": .12}]} for k, p in zip(
            study._ROLES, ["s", "tɕ"], strict=True)}
        mask = study._near_sibilants(phones, 6000)
        self.assertTrue(mask[2400] and mask[3500])
        self.assertFalse(mask[1400] or mask[4000])
        phones["phonesB"]["phones"][0]["phone"] = "t"
        self.assertFalse(study._near_sibilants(phones, 6000).any())

    def test_use_all_corrections_not_just_cluster_midpoint(self):
        events = {"edge": [(880, 881)], "late": [(2021, 2030)]}
        self.assertEqual(study._near(events, [1000, 1900]), ["edge"])
        self.assertEqual(study._near(events, [1450]), [])
        self.assertNotIn("qc/mandarin_controls.py", detectors.SCORING_SOURCES)


class ChallengeTests(unittest.TestCase):
    def test_preexisting_and_edge_clicks_get_no_gap_credit(self):
        x = np.full(2400, .08, dtype=np.float32)
        signals = {"decoder": x, "limited": study.impulse._limit(x)[0]}
        alerts = {"decoder": {"gap": {"original": [(995, 998)]}}, "limited": {"gap": {}}}
        with patch.object(study, "_events", return_value={"extra": [(976, 977)]}):
            result = study._trial(signals, alerts, 1000, "gap", 19, {})
            self.assertEqual(result, {"decoder": "overlap", "limited": "miss"})
        with patch.object(study, "_events", return_value={"extra": [(976, 1024)]}):
            self.assertEqual(study._trial(signals, alerts, 1000, "gap", 19, {})["limited"], "hit")
        self.assertTrue(np.all(x == np.float32(.08)))

    def test_paired_bursts_identical_and_unchanged_gap_visible(self):
        x = np.zeros(2400, dtype=np.float32)
        signals = {"decoder": x, "limited": x.copy()}
        alerts = {s: {"burst": {}, "gap": {}} for s in signals}
        with patch.object(study, "_events", return_value={}) as events:
            for pos in (500, 1600):
                study._trial(signals, alerts, pos, "burst", 25, {})
            np.testing.assert_array_equal(events.call_args_list[0].args[0][493:508],
                                          events.call_args_list[2].args[0][1593:1608])
        self.assertEqual(study._trial(signals, alerts, 500, "gap", 25, {}),
                         {"decoder": "unchanged", "limited": "unchanged"})
