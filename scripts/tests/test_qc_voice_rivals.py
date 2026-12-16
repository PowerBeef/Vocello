"""Profile self-consistency and crossed references are different questions."""
import unittest

from qc import voice_rivals as study
from qc.review_contract import MultimodalError


class VoiceRivalTests(unittest.TestCase):
    def test_crossed_comparison_rejects_a_shared_favorite(self):
        a, b = [1., 0.], [0., 1.]
        right = study._crossed(a, b, a, b)
        wrong = study._crossed(a, b, b, a)
        tied = study._crossed(a, a, a, b)
        assert right and wrong and tied
        self.assertTrue(right["both"])
        self.assertEqual(right["margin"], 1.)
        self.assertEqual(wrong["result"], "swapped")
        self.assertEqual(tied["result"], "tie")
        self.assertIsNone(study._crossed(a, b, None, b))

    def test_all_ordered_scripts_and_incomplete_gallery_abstains(self):
        refs = {"draws": [{"id": f"{p}{t}", "language": "english", "order": t, "profile": p,
                          "text": str(t), "brief": str(p)} for p in (0, 1) for t in (1, 2)]}
        bank = {r["id"]: {"whole": [r["profile"], 1 - r["profile"]]} for r in refs["draws"]}
        rows = study._profiles(refs, bank)
        self.assertEqual(study._stats(rows)["counts"], {"correct": 4})
        bank.pop("01")
        self.assertEqual(study._stats(study._profiles(refs, bank))["assessed"], 1)
        refs["draws"][0]["text"] = "mixed"
        with self.assertRaises(MultimodalError):
            study._profiles(refs, bank)

    def test_winning_the_assignment_does_not_mean_both_individuals_won(self):
        rank = study._crossed([1., 0.], [.8, .6], [1., 0.], [0., 1.])
        assert rank
        self.assertEqual(rank["result"], "correct")
        self.assertFalse(rank["both"])
        stats = study._assignment([{"rank": rank, "words": "both"}, {}])
        self.assertEqual((stats["planned"], stats["matched"], stats["both"]), (2, 1, 0))

    def test_changed_target_is_never_a_reference_only_comparison(self):
        def panel(seed):
            return {"reuse": {"draws": [{"id": "one", "seed": seed}], "takes": {}}, "references": {"draws": []}}
        with self.assertRaises(MultimodalError):
            study._changed(panel(1), panel(2), {}, {})

    def test_expansion_counts_a_displaced_winner_and_keeps_missing_rows(self):
        trial = {"outcome": "generated", "small": {"result": "correct"},
                 "rank": {"result": "swapped", "margin": -.01}, "exact": True}
        result = study._gallery_report([trial, {"outcome": "missingReference"}])
        self.assertEqual(result["displaced"], 1)
        self.assertEqual(result["planned"], 2)
        self.assertEqual(result["assessed"], 1)
        self.assertEqual(result["bothVoiceAndText"], 0)
