"""Synthetic controls for the fresh Japanese challenge. No private readings or model required."""
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import japanese_fresh as driver  # noqa: E402
from qc import japanese_fresh as study  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


def rows(phase):
    return study.requests({"roles": list(study.preference_plan.SPEAKERS[:4]),
                           "readings": [{"text": str(i)} for i in range(12)]},
                          {"name": driver.NAME, "version": 1}, phase)


class JapaneseTests(unittest.TestCase):
    def test_local_alignment_never_clears_an_ambiguous_boundary(self):
        self.assertTrue(study.intact(list("abcde"), list("abde"), list("xbcde")))
        self.assertFalse(study.intact(list("abcde"), list("abde"), list("abde")))
        self.assertIsNone(study.intact(list("abbc"), list("abc"), list("abc")))
        self.assertIsNone(study.intact(list("abc"), list("abc"), list("abc")))
        self.assertIsNone(study.intact(list("abc"), list("ac"), []))

    def test_fixed_panel_separates_rivals_repeats_and_probes(self):
        first, second = rows("challenge"), rows("gallery")
        self.assertEqual((len(first), len(second)), (36, 38))
        self.assertEqual(first, rows("challenge"))
        self.assertEqual({r["index"] for r in first}, {0, 2, 4, 6})
        self.assertEqual({r["index"] for r in second}, {8, 9, 10, 11})
        self.assertEqual(len({r["seed"] for r in first + second}), 68)
        for row in first + second:
            if "repeatOf" in row:
                original = next(r for r in first + second if r["id"] == row["repeatOf"])
                self.assertEqual(row, dict(original, id=row["id"], repeatOf=original["id"]))

    def test_require_concordant_evidence(self):
        self.assertEqual(study.classify(["alternative"]*2, "alternative"), "recurrence")
        self.assertEqual(study.classify(["script"]*2, "script"), "supported")
        for heard, fit in ((["script", "alternative"], "alternative"), (["other"]*2, "script"),
                           (["alternative"]*2, "script"), (["script"]*2, "mixed")):
            self.assertEqual(study.classify(heard, fit), "unresolved")
        self.assertEqual(study.classify(["script"]*2, "unavailable"), "unavailable")

    def test_repeated_generation_requires_equal_pcm_and_different_ids(self):
        draws = [dict(id="b", repeatOf="a")]
        a = dict(pcm="p", result={"generationID": 1}, outcome="generated")
        b = dict(a, result={"generationID": 2})
        self.assertEqual(study.repeats(draws, dict(a=a, b=b)), {"generated": 1})
        for wrong in (a, dict(b, pcm="q"), dict(b, outcome="refused")):
            with self.assertRaises(MultimodalError):
                study.repeats(draws, dict(a=a, b=wrong))

    def test_incomplete_rival_set_cannot_enroll(self):
        draws = [r for r in rows("gallery") if "repeatOf" not in r]
        takes, scores, records, vectors = {}, {}, {}, {}
        for row in draws:
            key = row["id"]
            idx = study.preference_plan.SPEAKERS.index(row["speaker"])
            vectors[key] = [int(i == idx) for i in range(9)]
            takes[key] = {"audioSHA256": key}
            scores[key] = dict(pcm=key, content="dualExact", seconds=3, finishReason="eos",
                               resolvedLanguage="japanese", missing=[])
            records[key] = dict(result={"audioQC": {"verdict": "pass"}})

        def run():
            with patch.object(study.evidence, "vector", side_effect=lambda _, t: vectors[t["audioSHA256"]]):
                return study.gallery(Mock(spec=study.Cache), vectors, draws, takes, scores, records)

        self.assertEqual(sum(v["strict"] for v in run().values()), 9)
        scores[draws[-1]["id"]]["content"] = "singleEdited"
        result = run()
        self.assertEqual(sum(v["strict"] for v in result.values()), 8)
        self.assertEqual(sum(v["eligible"] for v in result.values()), 9)
        del takes[draws[0]["id"]]
        self.assertFalse(any(v["eligible"] for v in run().values()))
