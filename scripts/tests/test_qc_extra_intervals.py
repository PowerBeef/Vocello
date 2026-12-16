"""Find every equally good cut. A best edit score alone cannot locate an addition."""
import itertools
import unittest
from unittest.mock import Mock, patch

import quality_screen
from qc import extra_intervals as study, repeated_reading as rr
from qc.review_contract import MultimodalError


class IntervalTests(unittest.TestCase):
    def test_exact_cut_bounds_match_exhaustive_removal_with_ties(self):
        words = [list(w) for n in range(1, 5) for w in itertools.product("ab", repeat=n)]
        with patch.object(rr, "MIN_UNITS", 1):
            for a, b in itertools.product(words, repeat=2):
                brute = {(i, j): quality_screen.edit_distance(a, b[:i] + b[j:])
                         for i in range(len(b) + 1) for j in range(i, len(b) + 1)}
                best = min(brute.values())
                pairs = [key for key, value in brute.items() if value == best]
                q = study.cuts(a, b)
                assert q is not None
                self.assertEqual(q["one"], quality_screen.edit_distance(a, b))
                self.assertEqual(q["best"], best)
                for index, name in enumerate(("start", "end")):
                    options = [t[index] for t in pairs]
                    self.assertEqual(q[name], [min(options), max(options)])

    def test_copy_has_clear_gain_and_no_identifiable_side(self):
        expected = list("pati" * 3)
        result = study.cuts(expected, expected * 2)
        assert result is not None
        self.assertEqual([result["best"], result["gain"]], [0, 12])
        self.assertEqual(result["start"], [0, 12])
        self.assertEqual(result["end"], [12, 24])
        self.assertIsNone(study._overlap([{"interior": None}, {"interior": [1, 2]}]))
        self.assertIsNone(study._overlap([{"interior": [2, 3]}, {"interior": [1, 2]}]))

    def test_known_insert_timestamp_uses_the_common_interior(self):
        expected = list("patipatipati")
        extra = list("patibbbbbbpatipati")

        def packet(offset):
            return {"phones": [{"phone": p, "start": j * .1 + offset, "end": j * .1 + .02 + offset}
                               for j, p in enumerate(extra)]}

        first, second = [study._track(expected, packet(shift), 2, "english") for shift in (0., .04)]
        assert first is not None and second is not None
        self.assertEqual(first["position"], [4, 4])
        self.assertEqual(study._overlap([first, second]), [.45, .91])
        self.assertGreater(study._iou([.45, .91], [.4, 1.]), .5)
        self.assertEqual(study._iou([1., 1.4], [.4, 1.]), 0.)
        for bad in (packet(-1.), packet(3.), dict(packet(0.), truncated=True)):
            self.assertIsNone(study._track(expected, bad, 2, "english"))

    def test_missing_short_or_oversized_and_weak_results_are_never_successes(self):
        for expected, heard in (("abc", "abc"), ("a" * 20, ""), ("ab" * 700, "a" * 800)):
            self.assertIsNone(study.cuts(list(expected), list(heard)))
        row = {"score": .25, "interval": [0., .5], "actual": [0., 1.], "remainderFits": True}
        count = study._count([row, dict(row, score=.251), {"excluded": "refused"}], .25)
        self.assertEqual([count[k] for k in ("attempts", "usable", "marked", "localized", "overlap")],
                         [3, 2, 1, 1, 1])
        self.assertEqual(count["omitted"], {"refused": 1})

    def test_no_ambiguous_session_or_creation_options(self):
        for opts in ({"interval_session": "p"}, {"interval_session": "new", "fill": True},
                     {"interval_session": "new", "record_paths": True}, {"fill_intervals": True},
                     {"interval_session": "new", "posterior_session": "newer"}):
            kw: dict = {"fill": False, **opts}
            with self.assertRaises(MultimodalError):
                rr.analyze(Mock(), "src", "abc", "a", "s", "v", "p", **kw)
