"""Cross-speaker controls and the exact DTW path convention. No model or recording is required."""
import itertools
import unittest
from unittest.mock import Mock

import numpy as np

from qc import prosodic_abx as abx, prosodic_frames as runner, prosodic_controls
from qc.review_contract import MultimodalError


def slow(a):
    cells = {(0, 0): (0., 0)}
    for i in range(1, a.shape[0]+1):
        for j in range(1, a.shape[1]+1):
            best, count = min(cells.get((x, y), (float("inf"), 0))
                              for x, y in ((i-1, j), (i, j-1), (i-1, j-1)))
            cells[i, j] = best + a[i-1, j-1], count+1
    cost, hops = cells[a.shape]
    return cost / hops


def observations():
    return [{"context": "c", "lexical": "w", "speaker": str(i), "label": a,
             "name": str((i, a, b)), "carrier": str((a, b))}
            for i, a, b in itertools.product(range(3), (1, 2), range(2))]


class ABXTests(unittest.TestCase):
    def test_batched_distances_reproduce_variable_length_scalar_paths_and_ties(self):
        lens = [1, 2, 3, 2, 4, 5, 3, 7]
        sizes = np.cumsum([0]+lens)
        rng = np.random.default_rng(187)
        for mode in ("ties", "raw"):
            cost = rng.random((sum(lens), sum(lens)))
            if mode == "ties":
                cost = np.round(cost)
            answer = runner.dtw(cost, lens)
            expected = [slow(cost[sizes[i]:sizes[i+1], sizes[j]:sizes[j+1]])
                        for i, j in itertools.combinations(range(len(lens)), 2)]
            np.testing.assert_allclose(answer, expected)
        with self.assertRaises(ValueError):
            runner.dtw(cost * float("nan"), lens)

    def test_no_input_padding_and_band_shape(self):
        x = np.sin(.03*np.arange(4800))
        a = runner.spectral(x)
        self.assertEqual(a.shape, (14, 40))
        np.testing.assert_allclose(a.mean(axis=1), 0., atol=1.e-12)
        group = [(a,), (a,), (runner.spectral(x[:3000]),)]
        values = runner.distances(group)[0]
        self.assertAlmostEqual(values[0], 0., places=5)
        self.assertEqual(values[1], values[2])

    def test_cue_only_confound_and_distinct_sentences(self):
        rows = observations()
        pairs = list(itertools.combinations(rows, 2))
        labels = [float(a["label"] != b["label"]) for a, b in pairs]
        grid = abx.expand(rows, [labels]*len(runner.METHODS))
        allowed = {r["name"] for r in rows}
        whole, changed = [abx.summarize([(rows, grid)], allowed, other_carriers=v) for v in (False, True)]
        self.assertEqual(whole["speakerPairs"], 6)
        self.assertEqual((whole["anchors"], whole["triples"]), (24, 96))
        self.assertEqual((changed["anchors"], changed["triples"]), (24, 48))
        self.assertEqual(whole["methods"]["phones"]["accuracy"], 1.)
        self.assertEqual(whole["methods"]["carrierOnly"]["accuracy"], .75)
        self.assertEqual(changed["methods"]["carrierOnly"]["accuracy"], .5)
        self.assertEqual(changed["methods"]["phones"]["accuracy"], 1.)
        allowed = {r["name"] for r in rows if r["speaker"] != "2" or r["label"] == 2}
        self.assertEqual(abx.summarize([(rows, grid)], allowed, other_carriers=False)["speakerPairs"], 2)
        with self.assertRaises(MultimodalError):
            abx.expand(rows, [labels[:-1]]*len(runner.METHODS))

    def test_model_lane_requires_completed_acoustics_and_separate_session(self):
        for k, step, measure in ((None, "report", True), ("same", "report", False), ("other", "prepare", True)):
            with self.assertRaises(MultimodalError):
                prosodic_controls.analyze(Mock(), "public", "same", step, abx_session=k, measure_abx=measure)
