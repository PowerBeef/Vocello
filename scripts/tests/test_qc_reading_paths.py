"""Complete reading hypotheses must not see the intervention or borrow a missing competitor."""
import unittest
from unittest.mock import Mock

import numpy as np

from qc import reading_paths as rp, regional_likelihood as ctc, repeated_reading as rr
from qc.review_contract import MultimodalError


class ReadingPathTests(unittest.TestCase):
    def setUp(self):
        self.a = list("ab" * 6)
        self.b = list("cd" * 6)

    def test_order_recovery_from_complete_ctc_paths(self):
        paths = rp._paths(self.a, self.b)
        for expected in rp.ORDER:
            # Blanks on either side of every sound leave room for *all* five sequences.
            audio = paths[expected]
            matrix = np.full((len(audio) * 3, 5), .001)
            for i, unit in enumerate(audio):
                matrix[3 * i, 0] = matrix[3 * i + 2, 0] = .996
                matrix[3 * i + 1, " abcd".index(unit)] = .996
            scores = {k: ctc._mass(np.log(matrix), ["", "a", "b", "c", "d"], [0], v)[0] for k, v in paths.items()}
            self.assertEqual(rp._decision({role: scores for role in rr.sounds.ROLES}, rp.ORDER), expected)
        self.assertEqual(rp._paths(self.a, None), {"once": "ab" * 6, "twice": "ab" * 12})

    def test_competing_path_requires_its_own_evidence(self):
        for sequence in (self.a, self.a * 2, self.a * 3, self.b[:-1], []):
            paths = rp._paths(self.a, sequence)
            self.assertTrue(paths["twice"])
            self.assertFalse(paths["preceded"])
        paths = rp._paths([], self.b)
        self.assertFalse(any(paths.values()))
        a = {"once": -3., "twice": -2., "other": -1., "followed": -4., "preceded": -5.}
        b = {**a, "followed": 0.}
        views = {"phones": a, "phonesB": b}
        self.assertEqual(rp._decision(views, rp.BINARY), "twice")
        self.assertEqual(rp._decision(views, rp.ORDER), "split")
        b["followed"] = -1.
        self.assertEqual(rp._decision(views, rp.ORDER), "tie")
        self.assertEqual(rp._decision({**views, "phonesB": {**b, "other": None}}, rp.ORDER), "missing")

    def test_fixed_denominator_and_missing_sides(self):
        summary = rp._classify([{"excluded": "refused"}, {"binary": "missing", "decoded": "both"},
                                  {"binary": "twice", "decoded": "both"}, {"binary": "twice", "decoded": "one"},
                                  {"binary": "twice", "decoded": "unavailable"},
                                  {"binary": "split", "decoded": "both", "order": "followed"}])
        self.assertEqual([summary[k] for k in ("planned", "shared", "decoded", "posterior", "joint")],
                         [6, 3, 2, 2, 1])
        self.assertEqual(summary["orders"], {"followed": 1})
        self.assertEqual(summary["binary"]["twice"], 3)
        for opts in ({"record_paths": True}, {"posterior_session": "a"},
                     {"posterior_session": "other", "fill": True}):
            kw: dict = {"fill": False, **opts}
            with self.assertRaises(MultimodalError):
                rr.analyze(Mock(), "src", "abc", "a", "s", "v", "p", **kw)
