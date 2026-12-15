"""Use the exact same 20 ms centers for phone and pitch support."""
from pathlib import Path
import sys
import unittest

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import japanese_pitch as study  # noqa: E402


def _tracks():
    # Even indices would give the opposite answer in several bins.
    return {role: {"hopSeconds": .01, "f0Hz": [v for x in grid for v in (200., x)]}
            for role, grid in zip(study.ROLES, ([100., 110., 200., None, 100., 110.],
                                                [100., 220., None, None, 100., 110.]), strict=True)}


class JapanesePitchTests(unittest.TestCase):
    def test_disjoint_classes_exclude_low_energy_and_any_phone(self):
        levels = np.array([-30., -30., -30., -30., -58., -30.])
        covered = np.array([0, 0, 0, 0, 0, 1])
        result = study._measure(levels, covered, _tracks())
        self.assertEqual(result["-55"], {"agree": .02, "different": .02, "one": .02, "neither": .02})
        self.assertEqual(result["-60"]["agree"], .04)
        self.assertAlmostEqual(sum(result["-60"].values()), .10)

    def test_reject_short_truncated_or_invalid_pitch(self):
        db = np.zeros(60)
        for changes in ({"truncated": True}, {"f0Hz": [100., None]},
                        {"f0Hz": [float("inf")] * 120}, {"hopSeconds": 0.}):
            tracks = _tracks()
            for v in tracks.values():
                v["f0Hz"] *= 10
            tracks["pitchB"].update(changes)
            with self.assertRaises(ValueError):
                study._measure(db, db, tracks)
