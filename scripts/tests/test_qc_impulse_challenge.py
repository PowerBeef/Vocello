"""No model or recording required for the independent transient controls."""
import unittest
from unittest.mock import patch

import numpy as np

from qc import impulse_challenge as study


def _track(phone, start, end):
    return {"frames": 50, "frameSeconds": .02, "phones": [{"phone": phone, "start": start, "end": end}]}


class TransientTests(unittest.TestCase):
    def test_no_substitution_for_missing_intervals_or_short_overlap(self):
        x = np.zeros(24000)
        x[12000] = .9  # Outside the shared region.
        x[13200] = .2
        rows = {"phones": _track("ʃ", .4, .6), "phonesB": _track("tʃ", .52, .58)}
        self.assertEqual(study._sites(x, rows), {"sibilant": 13200})
        for other in (_track("k", .52, .58), _track("s", .599, .68), _track("s", .7, .78)):
            rows["phonesB"] = other
            self.assertEqual(study._sites(x, rows), {})
        rows = {"phones": _track("tʰ", .4, .6), "phonesB": _track("p", .52, .58)}
        self.assertEqual(study._sites(x, rows), {"stop": 13200})
        rows["phones"]["truncated"] = True
        with self.assertRaises(ValueError):
            study._sites(x, rows)

    def test_known_bounds_amplitudes_and_no_source_change(self):
        x = np.full(24000, .1)
        for key, width in study._WIDTHS.items():
            with self.subTest(key=key):
                y, start, end = study._edit(x, 500, key)
                self.assertEqual(end - start, width)
                np.testing.assert_array_equal(np.flatnonzero(y != x), np.arange(start, end))
                np.testing.assert_array_equal(y, study._edit(x, 500, key)[0])
                self.assertEqual(float(np.max(np.abs(y[start:end]))),
                                 0 if key.startswith("gap") else .95 if key == "strong" else .25)
                self.assertTrue(np.all(x == .1))

    def test_no_credit_for_preexisting_hit_or_silent_gap(self):
        x = np.ones(24000) * .1
        with patch.object(study.controls, "_detect", return_value={"prediction": [1179, 819]}) as detect:
            self.assertEqual(study._trial(x, 1000, "gap120", {"click": [820]}, {})["status"], "overlap")
            self.assertEqual(study._trial(x * 0, 1000, "gap120", {}, {})["status"], "unchanged")
            detect.assert_not_called()
            self.assertTrue(study._trial(x, 1000, "gap120", {}, {})["hits"]["prediction"])
            self.assertFalse(study._trial(x, 1000, "gap48", {}, {})["hits"]["prediction"])

    def test_empty_classes_remain_visible(self):
        r = study._summary([{"sites": {}, "samples": 24000, "trials": [],
                             "background": {"click": [], "curvature": [], "prediction": [259]}}])
        self.assertEqual(r["missingSites"], {"stop": 1, "sibilant": 1})
        self.assertEqual(r["byEdit"]["bipolar"]["paired"], 0)
        self.assertEqual(r["background"]["prediction"], 1)
