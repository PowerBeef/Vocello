"""A failed exact transcript is still visible when natural speech shows the same reading."""
from unittest import TestCase
from unittest.mock import Mock

import numpy as np

from qc import word_panel as panel, word_panel_readings as reader
from qc.review_contract import MultimodalError


def record(speaker: int, label: int = 1, signature: str | None = "pair") -> dict:
    return {"pair": "one", "language": "japanese", "signature": signature, "label": label, "speaker": speaker,
            "recordedLabel": label, "content": "dualSevere", "cell": "natural"}


class NaturalReadingTests(TestCase):
    def test_support_excludes_self_on_both_sides_and_never_combines_halves(self):
        q = record(0)
        bank = [q, record(0, 2), record(1), record(1), record(1, 2),
                record(2, signature="left"), record(3, signature="right"),
                dict(record(4), language="english"), dict(record(5), pair="other")]
        self.assertEqual(reader.support(q, bank), "neither")
        self.assertEqual(reader.support(record(1, signature=None), bank), "unavailable")
        self.assertEqual(reader.support(q, bank + [record(4)]), "targetOnly")
        self.assertEqual(reader.support(q, bank + [record(4, 2)]), "rivalOnly")
        self.assertEqual(reader.support(q, bank + [record(4, 2), record(4)]), "both")
        self.assertEqual(reader.support(record(6, 2), bank), "both")

    def test_preserves_severe_results_refusals_and_recorded_label_disagreements(self):
        bank = {i: record(i) for i in range(4)}
        bank[1]["recordedLabel"] = 2
        observations = {"a": dict(record(9), cell="custom")}
        view = reader.summarize(bank, observations, [observations["a"]]*2)
        self.assertTrue(view["neverGates"])
        self.assertEqual((view["natural"], view["attempts"], view["delivered"]), (4, 2, 1))
        lang = view["languages"]["japanese"]
        self.assertEqual(lang["asMarked"]["audio"], 3)
        self.assertEqual(lang["natural"]["content"], {"dualSevere": 4})
        self.assertEqual(lang["paths"]["custom"]["attempts"], 2)
        self.assertEqual(lang["generated"]["severe"], {"targetOnly": 1})
        self.assertEqual(observations["a"]["content"], "dualSevere")

    def test_voice_recordings_and_passed_text_are_not_valid_public_controls(self):
        rows = [dict(record(i), text="fixture", context="x", name=str(i), audioSHA256=str(i)) for i in range(8)]
        files = [dict(takeID=r["name"], control=True, mode="human", language=r["language"], audioSHA256=r["audioSHA256"])
                 for r in rows]
        tested = [dict(rows[0], cell="custom", observations=8, support=8)]
        self.assertEqual(len(reader.select(rows, files, tested)), 8)
        for bad in (dict(mode="design"), dict(text="fixture"), dict(reference="x"), dict(control=False), dict(audioSHA256="y")):
            with self.assertRaises(MultimodalError):
                reader.select(rows, [dict(files[0], **bad), *files[1:]], tested)

    def test_energy_keeps_outer_quiet_and_drops_partial_frames(self):
        a = np.repeat([0., 0., .004, .004, 0., .02, 0.], 480)
        level = reader.level(np.r_[a, np.ones(300)], 24000, -50)
        self.assertEqual(level, {"active": .06, "quiet": .08, "longest": .04,
                                 "first": .04, "last": .12, "gap": [0., .04]})
        self.assertEqual(reader.level(a, 24000, -40)["active"], .02)
        self.assertIsNone(reader.level(np.zeros(480), 24000, -50)["last"])
        with self.assertRaises(MultimodalError):
            reader.level(np.full(1000, np.nan), 24000, -50)

    def test_optional_asr_requires_a_finished_independent_session(self):
        for step, dest, measure in (("plan", "x", False), ("report", None, True), ("report", "prior", True)):
            with self.assertRaises(MultimodalError):
                panel.analyze(Mock(), "src", "panel", "voice", "pub", "prior", "clock", step, None,
                              text_session=dest, recognize=measure)
