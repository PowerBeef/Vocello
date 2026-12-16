"""Same-speaker comparisons preserve the conditioning, denominators and independent anchor."""
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import clone_isolation, clone_modes as modes, speech_support  # noqa: E402
from qc.multimodal import MultimodalError  # noqa: E402


class CloneModeTests(unittest.TestCase):
    def test_requires_matching_replays_and_enrollments(self):
        previous = dict(mode=clone_isolation.TEXT, requestSHA256="q", enrollmentSHA256="e",
                        ordinal=1, seedSet=40, outcome="generated", rates=[0., 1.])
        a = dict(previous, anchorSimilarity=.8, anchorFirst=True, worst=.5)
        b = dict(previous, mode=clone_isolation.AUDIO)
        c = dict(a, enrollmentSHA256="y")
        modes.validate(a, b, c, previous)
        refused = dict(previous, outcome="refused")
        modes.validate(refused, b, c, refused.copy())
        for changed in [dict(b, ordinal=2), dict(b, seedSet=41), dict(b, requestSHA256="other"),
                        dict(b, enrollmentSHA256="other"), a]:
            with self.assertRaises(MultimodalError):
                modes.validate(a, changed, c, previous)
        for other in [refused, dict(previous, rates=[1., 0.]), a, dict(previous, extra=1)]:
            with self.assertRaises(MultimodalError):
                modes.validate(a, b, c, other)
        with self.assertRaises(MultimodalError):
            modes.validate(a, b, a, previous)
        with self.assertRaises(MultimodalError):
            modes.validate(previous, b, c, previous)

    def test_different_references_change_which_window_is_weakest(self):
        data = np.zeros(24000)
        phones = {"frames": 50, "frameSeconds": .02, "phones": [{"start": .55, "end": .90, "phone": "a"}]}
        out = {"speaker": {"whole": [1., 0.], "reference": [1., 0.], "windows": [
            {"start": 0., "end": .5, "embedding": [1., 0.]},
            {"start": .5, "end": 1., "embedding": [0., 1.]}]}, "phones": phones, "phonesB": phones}
        original = speech_support.acoustic(data, 24000, out)["speaker"]
        row = {"outcome": "generated", "id": "a", "speaker": original}
        take = {"audio": "unused", "audioSHA256": "hash", "takeID": "a"}
        cache = Mock()
        cache.read.return_value = out
        with patch.object(modes, "read_wav_mono_float", return_value=(data, 24000)), \
                patch.object(modes.store, "audio_sha256", return_value="hash"):
            result = modes.anchored(cache, row, take, [0., 1.])
            self.assertEqual(result["anchor"], 0.)
            self.assertEqual(result["anchorWorst"], 0.)
            self.assertEqual(result["anchorSupported"], 1.)
            self.assertEqual(original["worstSupported"]["similarity"], 0.)
            self.assertEqual(out["speaker"]["reference"], [1., 0.])
            with self.assertRaises(MultimodalError):
                modes.anchored(cache, dict(row, anchorSimilarity=.5), take, [0., 1.])
            with self.assertRaises(MultimodalError):
                modes.anchored(cache, dict(row, outcome="refused"), take, [0., 1.])

    def test_each_metric_keeps_its_own_pairs(self):
        a = dict(outcome="generated", gross=True, usable=2, bothSource=True,
                 rates=[1., 1.], anchor=.9, anchorWorst=.5, anchorSupported=.8)
        b = dict(a, gross=False, bothSource=False, rates=[.1, .2], anchor=.8,
                 anchorWorst=.4, anchorSupported=.7)
        c = dict(a, usable=1, rates=[None, .1], anchorSupported=None)
        d = dict(outcome="refused", gross=True)
        row = modes.paired([(a, b), (c, b), (d, b)])
        self.assertEqual((row["shared"], row["sharedDual"]), (2, 1))
        self.assertEqual([row[k]["pairs"] for k in ("whole", "weakest", "supported")], [2, 2, 1])
        self.assertEqual((row["before"]["bothHigh"], row["before"]["refused"]), (1, 1))
        self.assertEqual(row["after"]["bothSource"], 0)
        self.assertEqual(row["errorRate"][0]["lower"], 1)
        self.assertEqual(row["whole"]["lower"], 2)
        self.assertEqual(row["sharedDualSupported"], 1)
        self.assertEqual(row["lowerErrorWithoutIncrease"], 1)
        self.assertEqual(row["alsoMaintainWholeAndSupported"], 0)
        audible = dict(b, anchor=.9, anchorSupported=.8)
        self.assertEqual(modes.paired([(a, audible)])["alsoMaintainWholeAndSupported"], 1)
        split = dict(audible, rates=[.1, 1.2])
        self.assertEqual(modes.paired([(a, split)])["lowerErrorWithoutIncrease"], 0)
        self.assertEqual(modes.paired([(a, d)])["supported"]["pairs"], 0)

    def test_french_scope_separates_script_matches_and_same_voice_controls(self):
        def case(v, text, french=True, cross=True):
            return dict(language="french" if french else "english", voice=v, text=text, crossLanguage=cross,
                        referenceLanguage="english" if cross or not french else "french")
        cases = [case(1, "a"), case(2, "b"), case(3, "c"), case(4, "b", cross=False),
                 case(4, "c", cross=False), case(1, "d", french=False, cross=False)]
        rows = [dict(ordinal=i, seedSet=s, french=t["language"] == "french", cross=t["crossLanguage"], limit=True)
                for i, t in enumerate(cases, 1) for s in (40, 41)]
        def read(attempts):
            return modes.populations({"takes": cases}, {"targets": [1, 2]}, {"attempts": attempts})
        groups = read(rows)
        self.assertEqual(groups["sameScript"]["scripts"], 1)
        self.assertEqual(groups["selected"]["limits"], 4)
        self.assertEqual(groups["otherCross"]["planned"], 2)
        self.assertEqual(groups["sameVoiceEnglish"]["voices"], 1)
        for wrong in [rows[:-1], rows[:-1] + [rows[0]], [*rows[:-1], dict(rows[-1], french=True)]]:
            with self.assertRaises(MultimodalError):
                read(wrong)
