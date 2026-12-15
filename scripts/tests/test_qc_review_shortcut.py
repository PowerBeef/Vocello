"""Review prioritization is advisory, even with no misses on the discovery inputs."""

from pathlib import Path
import sys
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import review_shortcut as shortcut  # noqa: E402


class ReviewShortcutTests(unittest.TestCase):
    def observed(self, left, right, *, slow=False, high=True, cap=False):
        outcomes = {"segments": {"warned": int(slow), "warnings": ["speaking_rate_slow"] if slow else []}}
        outputs = {"asrA": {"language": left, "truncated": cap}, "asrB": {"language": right}}
        a, b = shortcut.screen.ASR_MODELS
        scores = {"errorRate": {a: 0.5, b: 0.6 if high else 0.2}}
        return shortcut._observation({"language": "french"}, outcomes, outputs, scores)

    def test_language_disagreement_versus_missing_and_slow(self):
        self.assertTrue(self.observed("english", "german")["review"])
        self.assertFalse(self.observed("french", "english")["review"])
        for missing in (None, "", " ", "unknown"):
            row = self.observed("english", missing)
            self.assertTrue(row["missing"])
            self.assertFalse(row["review"])
            self.assertTrue(self.observed("english", missing, slow=True)["review"])

    def test_exclude_overlap_keep_failures_count_texts_and_caps_separately(self):
        g = shortcut._group("One, two", "english")
        self.assertEqual(g, shortcut._group(" ONE two.", "english"))
        self.assertNotEqual(g, shortcut._group("One, two", "french"))
        high = dict(self.observed("french", "french"), group="new", outcome="generated")
        rows = [high, dict(high, truncated=True), dict(high, group=g),
                dict(self.observed("english", "german", high=False), group="next", outcome="generated"),
                {"group": "new", "outcome": "refused"}, {"group": g, "outcome": "failed"}]
        v = shortcut.summarize(rows, {g})
        self.assertEqual(v["planned"], 6)
        self.assertEqual(v["excludedOverlap"], 2)
        self.assertEqual(v["remainingOutcomes"], {"generated": 3, "refused": 1})
        self.assertEqual(v["outcomes"]["failed"], 1)
        self.assertEqual(v["selected"], 1)
        self.assertEqual(v["caught"], 0)
        self.assertEqual(v["oneHigh"], 1)
        self.assertEqual(v["missed"], 2)
        self.assertEqual(v["missesWithoutTruncation"], 1)
        self.assertEqual(v["textsWithMiss"], 1)
