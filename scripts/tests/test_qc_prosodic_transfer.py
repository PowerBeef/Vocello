"""Reference timing, speaker exclusion and clips independent of the unknown label."""
from __future__ import annotations

from itertools import product
import unittest
from unittest.mock import Mock

import numpy as np

from qc import prosodic_controls as pc, prosodic_frames, prosodic_matches as word
from qc import prosodic_queries as queries, prosodic_timing as timing
from qc.review_contract import MultimodalError


def scalar(cost: np.ndarray, left: int, right: int) -> list[float]:
    n, m = cost.shape
    choices = {(0, 0): (0., [(0, 0)])}
    for i, j in product(range(1, n+1), range(1, m+1)):
        cells = [choices[x] for x in ((i-1, j-1), (i-1, j), (i, j-1)) if x in choices]
        value, path = min(cells, key=lambda v: v[0])
        choices[i, j] = (value+float(cost[i-1, j-1]), path+[(i, j)])
    path = choices[n, m][1]
    spans = [[j for i, j in path if i == k] for k in (left, right)]
    return [(min(s)+max(s))*.5 for s in spans]


class WordTimingTests(unittest.TestCase):
    def test_projection_includes_time_stretch_and_all_traceback_directions(self):
        rng = np.random.default_rng(85)
        cost = np.round(rng.random((20, 9, 7)), 1)
        dims = rng.integers([2, 2], [10, 8], (20, 2))
        cuts = np.array([np.sort(rng.integers(0, n+1, 2)) for n, _ in dims])
        expected = [scalar(t[:n, :m], a, b) for t, (n, m), (a, b) in zip(cost, dims, cuts, strict=True)]
        np.testing.assert_array_equal(timing.project(cost, dims, cuts), expected)
        with self.assertRaises(MultimodalError):
            timing.project(cost, dims, cuts+10)

    def test_estimate_ignores_same_speaker_and_missing_audio(self):
        rows = [{"name": str(i), "carrier": "c", "speaker": str(min(i, 2)), "start": .1, "end": .4} for i in range(4)]
        values = {r["name"]: np.random.default_rng(42).normal(size=8000) for r in rows}
        rows[3].update(start=.29, end=.3)
        first = timing.transfer(rows, rows[2:], values)
        self.assertEqual(first["3"]["people"], 2)
        self.assertEqual(first["3"], first["2"])
        self.assertEqual(first["2"]["aligned"]["end"], .4)
        self.assertEqual(timing.transfer(rows, rows[2:], {k: v for k, v in values.items() if k in ("0", "1")}), {})
        self.assertIsNone(timing.spectrum(np.zeros(5600)))
        self.assertIsNone(timing.spectrum(np.ones(96001)))
        summary = timing.compare(first, rows)["aligned"]
        self.assertEqual((summary["measured"], summary["withinMs"]["40"]), (2, 1))
        aggregate = timing.combine([("a", [0., 1.], [0., 1.])]*3 + [("b", [1., 2.], [1., 2.])])
        self.assertEqual(aggregate["aligned"]["start"], .5)

    def test_one_vote_per_other_speaker_and_distinct_english_carrier(self):
        rows = [{"name": str(i), "language": "english", "carrier": str(i), "speaker": i,
                 "context": "word", "label": y} for i in range(5) for y in (1, 2)]
        probe = {"language": "english", "carrier": "1", "speaker": 0, "context": "word"}
        values = [.1, .2, .2, .1, .3, .4, .4, .3, .1, .1]
        scores = word.vote(rows, probe, values)
        self.assertEqual(scores, {"eligible": 3, "votes": [1, 1], "predicted": None, "strong": False})
        self.assertEqual(word.status(probe, scores), "tie")
        result = word.vote(rows, probe, values[:-2]+[.01, .18])
        self.assertEqual(result["predicted"], 1)
        self.assertTrue(result["strong"])
        self.assertEqual(result, word.vote(rows, {**probe, "label": 2}, values[:-2]+[.01, .18]))
        self.assertEqual(word.status({"label": 2}, result), "alternative")
        self.assertEqual(word.status(probe, None), "unavailable")
        self.assertEqual(word.status(probe, word.vote(rows[:6], probe, values[:6])), "insufficient")
        with self.assertRaises(MultimodalError):
            word.vote(rows, probe, [float("nan")]*len(rows))

    def test_cross_distances_match_joint_batch(self):
        rng = np.random.default_rng(52)
        data = [rng.normal(size=(4+i%8, 17)) for i in range(31)]
        expected = np.zeros((len(data), len(data)))
        expected[np.triu_indices(len(data), 1)] = prosodic_frames.distances([(v,)for v in data])[0]
        np.testing.assert_allclose(queries.compare(data[:23], data[23:]), expected[:23, 23:].T, atol=1.e-6)

    def test_requires_verified_abx_first(self):
        for earlier, create, new, collect in ((None, False, "new", True), ("a", True, "new", False),
                                                ("a", False, "a", True), ("a", False, None, True)):
            with self.assertRaises(MultimodalError):
                pc.analyze(Mock(), "source", "parent", "report", abx_session=earlier, measure_abx=create,
                           word_session=new, measure_words=collect)
