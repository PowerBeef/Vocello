"""Choose texts without scores, keep both requests and check their common seed."""
from collections import Counter, defaultdict
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import regional_panel as panel, regional_reference as ref  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class RegionalPanelTests(unittest.TestCase):
    def setUp(self):
        self.texts, self.paths = [], []
        for lang in ref.VOICES:
            for i, other in enumerate(("abcd", "abcz", "abzz", "azzz", "zzzz", "abcdxyz", "abcdd")):
                self.texts.append({"language": lang, "script": [f"{lang}{i}"], "text": str(i)})
                self.paths.append({"paths": [list("abcd"), list(other)], "scores": [i, -i]})

    def test_only_dictionary_separation_determines_selection(self):
        chosen = panel._select(self.texts, self.paths)
        self.assertEqual(chosen, [k + i for k in (0, 7, 14) for i in (4, 3, 2, 5)])
        for row in self.paths:
            row["scores"].reverse()
        self.assertEqual(panel._select(self.texts, self.paths), chosen)
        self.paths[4]["paths"] = [list("abcd"), list("abcd")]
        again = panel._select(self.texts, self.paths)
        self.assertNotIn(4, again)
        self.assertEqual(again[3], 1)
        for row in self.paths[:5]:
            row["paths"] = [["a"], ["a"]]
        with self.assertRaises(MultimodalError):
            panel._select(self.texts, self.paths)

    def test_every_request_has_a_same_voice_same_seed_counterpart(self):
        book: dict = {"traits": {"accent": {k: ["a", "b"] for k in ref.VOICES}},
                "frames": {"design": "d{}", "custom": "c{}"}}
        chosen = [self.texts[i] for i in panel._select(self.texts, self.paths)]
        draws = panel._draws(book, chosen)
        self.assertEqual(draws, panel._draws(book, chosen))
        self.assertEqual(Counter(r["mode"] for r in draws), {"custom": 48, "design": 24})
        pairs = defaultdict(list)
        for request in draws:
            pairs[request["pair"]].append(request)
        for a, b in pairs.values():
            for field in ("speaker", "seed", "mode", "language", "hint", "script", "text"):
                self.assertEqual(a.get(field), b.get(field))
            self.assertEqual([a["cell"], b["cell"]], ["0", "1"])
            field = "brief" if a["mode"] == "design" else "delivery"
            self.assertNotEqual(a[field], b[field])
        book["traits"]["accent"]["english"] = ["a", "a"]
        with self.assertRaises(MultimodalError):
            panel._draws(book, chosen)
