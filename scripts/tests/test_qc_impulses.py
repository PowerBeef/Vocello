"""Known isolated corruptions against sharp, sustained unvoiced sounds."""
import unittest

import numpy as np

from qc import detectors, impulses


class ImpulseTests(unittest.TestCase):
    def test_detects_separate_spikes_in_a_loud_high_band_without_mutating_audio(self):
        rng = np.random.default_rng(4861)
        noise = rng.normal(size=24003)
        speech = np.diff(noise, n=2)
        speech *= .46 / np.max(np.abs(speech))
        self.assertGreater(np.max(np.abs(np.diff(speech))), .42)
        self.assertEqual(impulses.locate(speech, 24000), [])
        for index in (4800, 12287, 12288, 19121):
            edited = speech.copy()
            edited[index] = -.95 if speech[index] > 0 else .95
            edited[801] = .85
            original = edited.copy()
            events = impulses.locate(edited, 24000)
            self.assertEqual(events, [801, index])
            self.assertTrue(np.array_equal(original, edited))

    def test_handles_silence_voicing_and_short_consonant_bursts(self):
        t = np.arange(24000) / 24000
        signal = np.sin(2 * np.pi * 210 * t) * .2
        signal += .4 * np.sin(2 * np.pi * 8850 * t) * np.exp(-((t - .5) / .003) ** 2)
        for x in (signal, np.zeros_like(t)):
            with self.subTest(peak=np.max(x)):
                self.assertEqual(impulses.locate(x, 24000), [])
                x[12000] = .25
                self.assertEqual(impulses.locate(x, 24000), [12000])

    def test_requires_context_and_rejects_invalid_inputs(self):
        x = np.zeros(121)
        x[60] = -.25
        self.assertEqual(impulses.locate(x, 24000), [60])
        for data, rate in ((x[:120], 24000), (x, 16000), (x[:, None], 24000), (x.astype(int), 24000),
                           (x + np.nan, 24000), (x + 2., 24000)):
            with self.assertRaises(ValueError):
                impulses.locate(data, rate)
        self.assertNotIn("qc/impulses.py", detectors.SCORING_SOURCES)


class ComparisonTests(unittest.TestCase):
    def test_float32_carried_slew_and_unprocessed_steps(self):
        from qc import impulse_controls as study
        raw = np.array([0, .9, .9, .8], dtype=np.float32)
        pcm, peak = study._limit(raw)
        self.assertEqual(peak, 1)
        np.testing.assert_array_equal(pcm * 32768, [0, 13762, 27524, 26214])
        self.assertEqual(study._limit(np.array([0., .1, -.2], dtype=np.float32))[1], 2)
        with self.assertRaises(ValueError):
            study._limit(np.array([1.], dtype=np.float32))

    def test_preexisting_and_erased_events_get_no_credit(self):
        from qc import impulse_controls as study
        x = np.zeros(24000)
        before = study._detect(x, {})
        edited = study._inject(x, 800, .95)
        self.assertFalse(x.any())
        hits = [study._trial(x, edited, old, 800, {}) for old in (before, {"prediction": [920]})]
        hits.append(study._trial(x, x, before, 800, {}))
        counts = study._counts(hits)
        self.assertEqual([counts[k] for k in ("attempts", "overlap", "unchanged", "prediction")], [3, 1, 1, 1])

    def test_comparison_keeps_pairwise_losses_and_unresolved_misses(self):
        from qc import impulse_controls as study
        cases = [(True, False, False), (False, True, False), (False, False, False), (False, False, True)]
        counts = study._counts([{"status": "paired", "hits": {"click": a, "curvature": b, "prediction": c}}
                                for a, b, c in cases])
        self.assertEqual((counts["added"], counts["legacyOnly"], counts["missedByAll"]), (1, 2, 1))

    def test_private_record_is_write_once_and_changed_measurements_block_replay(self):
        from contextlib import nullcontext
        from pathlib import Path
        from tempfile import TemporaryDirectory
        from unittest.mock import patch

        from qc import impulse_controls as study
        from qc import store

        row = {"background": {stage: {"click": [], "curvature": [], "prediction": []}
                              for stage in ("decoder", "limited", "marked", "originalMarked")}, "trials": []}
        with (TemporaryDirectory() as tmp, patch.object(study, "locked", side_effect=lambda *a, **k: nullcontext("test")),
              patch.object(study, "_source"), patch.object(study, "_measure", return_value=row)):
            layout = store.Layout(Path(tmp).resolve())
            result = study.analyze(layout, "source", "output", create=True)
            self.assertTrue(result["neverGates"])
            self.assertEqual(result["heldOut"]["takes"], 8)
            self.assertEqual(study.analyze(layout, "source", "output", create=False), result)
            with self.assertRaises(ValueError):
                study.analyze(layout, "source", "output", create=True)
            row["background"]["limited"]["prediction"].append(6144)
            with self.assertRaises(ValueError):
                study.analyze(layout, "source", "output", create=False)

    def test_local_exchange_excludes_distant_changes_and_keeps_both_sources(self):
        from qc import impulse_controls as study
        base = np.zeros(12000)
        changed = base.copy()
        changed[1800] = .25
        changed[7600] = .8
        snapshot = changed.copy()
        self.assertEqual(study._exchange(base, changed, 1800),
                         {"positions": 1, "roundedOnly": False, "inserted": True, "restored": False})
        self.assertEqual(study._exchange(changed, changed, 1800),
                         {"positions": 0, "roundedOnly": True, "inserted": True, "restored": True})
        self.assertTrue(np.array_equal(snapshot, changed))
        self.assertFalse(base.any())
