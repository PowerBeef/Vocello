"""Require two clear controls and matching synthetic sources. No public sentences in fixtures."""
from __future__ import annotations

from copy import deepcopy
from itertools import product
import unittest
from unittest.mock import Mock

from qc import word_panel as study, word_panel_plan as panel
from qc.review_contract import MultimodalError


def sample():
    rows, sources = [], {"draws": [], "takes": {}, "record": {"measurements": {}}}
    for lang in panel.BUILTIN:
        for i, y, person in product(range(8), range(2), range(8)):
            if lang == "english":
                label = 1+y
            else:
                label = ((0, 2) if i == 0 else (1, 2) if i < 3 else (0, 1))[y]
            rows.append({"text": chr(ord("a")+2*i+y)*4 + ("en" if lang=="english" else "jp"),
                         "language": lang, "speaker": person, "lexical": i, "context": (lang, i),
                         "carrier": i, "label": label})
        for profile, order in product(range(2), range(3)):
            key = f"{lang}-{profile}-{order}"
            sources["draws"].append({"language": lang, "profile": profile, "brief": "fixture",
                                     "id": key, "order": order, "stage": "references"})
            sources["takes"][key] = {"language": lang, "text": "other", "mode": "design", "control": True}
            sources["record"]["measurements"][key] = {"outcome": "generated", "finishReason": "eos",
                                                      "seconds": 2., "content": "dualExact" if order else "dualEdited"}
    return rows, sources


class WordPanelTests(unittest.TestCase):
    def test_pair_direction_and_two_different_competing_labels(self):
        a = {"label": 1, "pair": "p", "context": "x", "estimated": {"eligible": 5, "predicted": 1}, "content": "dualExact"}
        b = {**a, "label": 2}
        self.assertEqual(study._directions([a, b])["same"], 1)
        c = {**b, "estimated": {"eligible": 5, "predicted": 2}}
        self.assertEqual(study._directions([a, c])["intended"], 1)
        self.assertEqual(study._directions([dict(a, estimated=c["estimated"]), b])["reversed"], 1)
        self.assertEqual(study._directions([a, dict(c, estimated=None)])["noDecision"], 1)
        self.assertEqual(study._directions([a, dict(c, content="dualEdited")])["wordUncertain"], 1)
        with self.assertRaises(MultimodalError):
            study._directions([a, a])

    def test_same_speaker_control_tracks_missing_and_mismarked_contrasts(self):
        rows = []
        scores = {}
        for person, y in product(range(5), [1, 2]):
            if person == 0 and y == 1:
                continue
            label = 2 if person == 1 else y
            name = f"{person}-{y}"
            rows.append({"speaker": person, "name": name, "label": label, "text": y, "context": "word"})
            decision = {"predicted": 1 if person == 2 else y, "eligible": 2, "strong": True}
            scores[name] = {"context": "word", "label": label, "estimated": None if person == 3 else decision}
        selected = [{"pair": "k", "context": "word", "label": y, "text": y, "observations": n, "support": correct}
                    for y, n, correct in [(1, 4, 3), (2, 5, 5)]]
        result = study.natural_check(rows, selected, scores)
        self.assertEqual(result["agree"], 8)
        self.assertEqual(result["directions"], {"unpaired": 1, "offTarget": 1, "same": 1, "noDecision": 1, "intended": 1})
        with self.assertRaises(MultimodalError):
            study.natural_check(rows[:-1], selected, scores)

    def test_selection_cannot_use_a_voice_recording_as_a_script_or_anchor(self):
        rows, refs = sample()
        chosen = panel.select(rows, set())
        self.assertEqual(chosen, panel.select(rows[::-1], set()))
        draws, picks, files = panel.requests(chosen, refs)
        self.assertEqual((len(draws), len(files), len(picks)), (132, 4, 64))
        self.assertEqual(set(picks.values()), set(files))
        self.assertTrue(all(k.endswith("-1") for k in files))
        self.assertTrue(all(len({r["seed"] for r in draws if r.get("pair") == key}) == 1
                            for key in {r["pair"] for r in draws if "pair" in r}))
        altered = deepcopy(refs)
        altered["takes"][next(iter(files))]["mode"] = "human"
        with self.assertRaises(MultimodalError):
            panel.requests(chosen, altered)
        with self.assertRaises(MultimodalError):
            panel.select(rows[1:], set())
        with self.assertRaises(MultimodalError):
            panel.select(rows, {panel.review_reserve._compact(rows[0]["text"], rows[0]["language"])})

    def test_collection_has_an_explicit_stage_and_fresh_destination(self):
        for timing, step, stage in (("new", "plan", None), ("t", "collect", None), ("t", "report", "voices")):
            with self.assertRaises(MultimodalError):
                study.analyze(Mock(), "src", "new", "main", "ctrl", "pairs", timing, step, stage)
