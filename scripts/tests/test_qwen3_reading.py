"""Synthetic checks for the optional fixed-history reading diagnostic."""
from __future__ import annotations

from contextlib import redirect_stderr
import io
import json
from pathlib import Path
import sys
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc.store import Layout  # noqa: E402
from qwen3_dense import attention  # noqa: E402
from qwen3_history import EOS, uniforms  # noqa: E402
from qwen3_reading import (  # noqa: E402
    HEADS, Reading, ReadingSample, crossing, detect_progress, draw_interval, draw_trial, influences,
    matched_delays, opportunities, progress, responses, sentence_widths, visits,
)
import qwen3_reference as reference  # noqa: E402


def collect(observer: Reading, matrices: dict[int, np.ndarray]) -> None:
    for layer in sorted({layer for layer, _ in HEADS}):
        observer(layer, matrices[layer])


def matrices_for(r: Reading) -> dict[int, np.ndarray]:
    n = r.first + r.frames + 1
    return {i: np.zeros((16, n, n), np.float32) for i, _ in HEADS}


class ReadingTests(unittest.TestCase):
    def test_draw_trial_binds_all_books_and_selects_only_interior_draws(self):
        history = np.arange(64, dtype=np.int32).reshape(4, 16)
        seed, step = 17, 2
        p = np.zeros(2049)
        p[[32, 33, 34]] = [.25, .5, .25]
        observed = int(np.searchsorted(p.cumsum(), uniforms(seed, step + 1)[step]))
        history[step, 0] = observed
        others = sorted({32, 33, 34} - {observed})
        result = draw_trial(history, seed, step, p, others[::-1])
        self.assertEqual(result, draw_trial(history.astype(">i8"), seed, step, p, others))
        self.assertEqual(result["original"], observed)
        self.assertEqual(result["step"], step)
        self.assertEqual([r["code"] for r in result["alternatives"]], others)
        for entry in result["alternatives"]:
            self.assertNotEqual(entry["key"], seed)
            u = float(uniforms(entry["key"], step + 1)[step])
            interval = draw_interval(p, entry["code"], u)
            self.assertGreater(interval["margin"], interval["mass"] / 4)
        history[-1, -1] += 1
        self.assertNotEqual(draw_trial(history, seed, step, p, others)["controlDigest"], result["controlDigest"])

    def test_draw_trial_rejects_mismatched_history_and_unsupported_alternatives(self):
        history = np.zeros((3, 16), np.int32)
        p = np.zeros(2049)
        p[0] = 1
        with self.assertRaises(ValueError):
            draw_trial(history, 0, 2, p, [True])
        for args in (
            (history, 0, 2, p, []), (history, 0, 2, p, [0]), (history, 0, 2, p, [1]),
            (history, 0, 2, p, [2048]), (history, 0, 2, p, [1, 1]),
            (history, 0, 3, p, [1]), (history, 0, 1, p, [1]), (history + 1, 0, 2, p, [0]),
            (history[:, :15], 0, 2, p, [1]), (history, -1, 2, p, [1]),
        ):
            with self.assertRaises(ValueError):
                draw_trial(*args)

    def test_full_utf8_boundaries_and_leading_space(self):
        a, b = chr(0x3042), chr(0xd55c)
        self.assertEqual(sentence_widths([a + ".", " " + b], [1, 2, 1, 2, 2]), [3, 2])
        for sizes in ([3, 2, 3], [3], [4, 4, 1], [], [4, 0, 4], [True, 3, 4]):
            with self.assertRaises(ValueError):
                sentence_widths([a + ".", " " + b], sizes)

    def test_returns_first_in_sustained_run_and_leaves_gaps(self):
        pos = np.array([0, 2, 3, np.nan, 3, 3, 3, 1.5, np.nan])
        self.assertEqual(crossing(pos, 2), 4)
        self.assertIsNone(crossing(pos[:6], 2))
        self.assertIsNone(crossing(pos, 3.1))
        rows = visits(pos, [2, 2, 1])
        self.assertEqual(rows[0], {"tokens": 2, "frames": 2, "longest": 1, "first": 0, "endExclusive": 8})
        self.assertEqual(rows[1], {"tokens": 2, "frames": 5, "longest": 3, "first": 1, "endExclusive": 7})
        self.assertEqual(rows[2], {"tokens": 1, "frames": 0, "longest": 0, "first": None, "endExclusive": None})
        for x in ([-1], [float("inf")], [5]):
            with self.assertRaises(ValueError):
                visits(np.array(x), [2, 3])

    def test_progress_does_not_credit_skipped_or_interrupted_sentences(self):
        pos = np.array([0., 0., 1., 4., 4., np.nan, 10., 10., 10., 1.])
        result = progress(pos, [3, 4, 4])
        self.assertEqual(result["sentenceEntries"], [0, None, 6])
        self.assertEqual(result["crossings"], {"10": 2, "25": 6, "50": 6, "75": 6, "90": 6})
        self.assertEqual(result["framesAfter90"], 4)
        missing = progress(np.array([9., 10., np.nan, 10.]), [11])
        self.assertIsNone(missing["framesAfter90"])
        self.assertEqual(missing["sentenceEntries"], [None])
        for invalid in (np.array([]), np.array([np.inf]), np.array([10.5])):
            with self.assertRaises(ValueError):
                progress(invalid, [11])

    def test_hold_is_a_confirmed_prefix_signal_and_never_straddles_90(self):
        def assess(x, finished=False):
            return detect_progress(np.array(x, dtype=float), [11], trailing=False, finished=finished)

        early = [2] * 52
        self.assertIsNone(assess(early[:-1])["holdConfirmedAt"]["before90"])
        self.assertEqual(assess(early)["holdConfirmedAt"]["before90"], 51)
        self.assertIsNone(assess(early)["terminal"])
        self.assertEqual(assess(early + list(range(3, 11)))["holdConfirmedAt"]["before90"], 51)
        self.assertEqual(assess([2] * 30 + [9] * 52)["holdConfirmedAt"], {"before90": None, "from90": 81})
        self.assertIsNone(assess([8] * 26 + [9] * 26)["holdConfirmedAt"]["before90"])
        self.assertIsNone(assess([2] * 26 + [4] * 26)["holdConfirmedAt"]["before90"])
        self.assertEqual(assess([2] * 25 + [10, 10] + [2] * 25)["holdConfirmedAt"]["before90"], 51)
        self.assertTrue(assess(early, True)["terminal"]["unreached90"])

    def test_smooth_progress_can_stop_early_without_a_hold(self):
        widths = [10] * 11
        trajectory = np.r_[[np.nan] * 8, np.repeat(np.arange(110), 3)]
        short = trajectory[:8 + 80 * 3]
        live = detect_progress(short, widths, trailing=True, finished=False)
        self.assertIsNone(live["terminal"])
        end = detect_progress(short, widths, trailing=True, finished=True)
        self.assertEqual(end["holdConfirmedAt"], {"before90": None, "from90": None})
        self.assertEqual(end["terminal"], {"unreached90": True, "unvisitedSentences": [8, 9, 10]})
        complete = detect_progress(trajectory, widths, trailing=True, finished=True)
        self.assertEqual(complete["terminal"], {"unreached90": False, "unvisitedSentences": []})

    def test_sparse_or_unfinished_reading_cannot_establish_omissions(self):
        def result(x, trailing=False):
            return detect_progress(np.array(x), [3, 4, 4], trailing=trailing, finished=True)

        sparse = result([1.] * 25 + [np.nan] * 3 + [1.] * 25)
        self.assertIsNone(sparse["terminal"])
        self.assertIsNone(sparse["holdConfirmedAt"]["before90"])
        self.assertIsNone(result([np.nan] * 30)["terminal"])
        self.assertIsNone(result([1.] * 51 + [np.nan])["terminal"])
        jump = [np.nan] * 8 + [1.] * 4 + [10.] * 4
        self.assertEqual(result(jump, True)["terminal"], {"unreached90": False, "unvisitedSentences": [1]})
        self.assertIsNone(result(jump)["terminal"])
        self.assertIsNone(result([np.nan] * 5 + jump, True)["terminal"])

    def test_deadlines_are_matched_and_do_not_use_future_attention_or_stop(self):
        def sample(seed, n=4, key="x", extra=()):
            pos = np.r_[np.repeat(np.arange(11), n), np.asarray(extra, dtype=float)]
            return ReadingSample(key, seed, (11,), False, pos)

        peers = [sample(seed) for seed in (1, 2, 3)]
        slow = sample(0, 12)
        actual = matched_delays(slow, peers)
        self.assertEqual(actual["milestones"]["25"], {"checkedAt": 27, "late": True})
        self.assertEqual(actual, matched_delays(sample(0, 12, extra=[np.nan] * 40), peers))
        self.assertFalse(matched_delays(sample(0), peers)["milestones"]["25"]["late"])
        for size, expected in [(27, {}), (28, {"25": {"checkedAt": 27, "late": True}})]:
            prefix = ReadingSample("x", 0, (11,), False, slow.positions[:size])
            self.assertEqual(matched_delays(prefix, peers)["milestones"], expected)
        slow.positions[25:28] = 3
        self.assertFalse(matched_delays(slow, peers)["milestones"]["25"]["late"])
        slow.positions[25:28] = np.nan
        self.assertNotIn("25", matched_delays(slow, peers)["milestones"])
        self.assertIsNone(matched_delays(slow, peers[:2])["milestones"])
        peers[0].positions[-1] = np.nan
        self.assertIsNone(matched_delays(slow, peers)["milestones"])
        for invalid in (sample(0), sample(1), sample(4, key="other")):
            with self.assertRaises(ValueError):
                matched_delays(slow, [*peers, invalid])
        json.dumps(actual, allow_nan=False)

    def test_draw_interval_uses_the_first_inclusive_cumulative_boundary(self):
        p = np.zeros(2049)
        p[0], p[2], p[-1] = .25, .5, .25
        self.assertTrue(draw_interval(p, 0, .25)["selected"])
        self.assertFalse(draw_interval(p, 1, .25)["selected"])
        self.assertFalse(draw_interval(p, 2, .25)["selected"])
        self.assertEqual(draw_interval(p, 2, .5)["margin"], .25)
        self.assertEqual(draw_interval(p, 2, .875)["margin"], -.125)
        self.assertTrue(draw_interval(p, 2048, .875)["selected"])
        with self.assertRaises(ValueError):
            draw_interval(p * 2, 2, .5)

    def test_mask_discards_self_and_four_prior_keys_and_does_not_renormalize(self):
        r = Reading(9, 9, [1, 2], True)
        m = matrices_for(r)
        for layer, head in HEADS:
            m[layer][head, 9:, 9:12] = [.01, .2, .5]
        collect(r, m)
        np.testing.assert_allclose(r.mass[0], [0] * 5 + [.01, .21, .71, .71], atol=1e-7)
        self.assertEqual(r.winner[0].tolist()[5:], [0, 1, 2, 2])
        # Only the final two audio frames attend to the last token. The stop is excluded.
        self.assertEqual(r.describe(5)["missing"], 5)
        self.assertIsNone(r.describe(5)["late"])

    def test_majority_median_and_sensitivity(self):
        r = Reading(14, 6, [2, 2], False)
        m = matrices_for(r)
        for k, (layer, head) in enumerate(HEADS):
            a = m[layer][head]
            a[14, 9 + k % 4] = .5 if k < 4 else .001
            a[15, 12] = .5 if k < 2 else .001
            a[16:19, 12] = .3 if k < 3 else .001
            a[19, 10] = .5
        collect(r, m)
        five = r.describe(5)
        self.assertEqual((five["missing"], five["half"], five["late"]), (1, 2, 2))
        self.assertEqual([v["frames"] for v in five["visits"]], [2, 3])
        self.assertEqual(r.describe(1)["late"], 1)
        self.assertIsNone(r.describe(9)["late"])
        json.dumps(five, allow_nan=False)

    def test_observation_cannot_modify_attention_product(self):
        rng = np.random.default_rng(99)
        q = rng.normal(size=(7, 16, 4)).astype(np.float32)
        k, v = q[:, ::2], q[:, 1::2]
        saved = attention(q, k, v)
        observed = []

        def see(index, probabilities):
            self.assertFalse(probabilities.flags.writeable)
            self.assertEqual(probabilities.shape, (16, 7, 7))
            np.testing.assert_allclose(probabilities.sum(-1), 1, atol=2e-7)
            self.assertFalse(np.triu(probabilities, k=1).any())
            observed.append(index)

        self.assertEqual(attention(q, k, v, layer=3, observe=see).tobytes(), saved.tobytes())
        self.assertEqual(observed, [3])

    def test_incomplete_duplicate_or_invalid_data_fail(self):
        for args in [(14, 3, [2], False), (9, 2, [1, 2], True), (14, 4, [0, 4], False),
                     (9, 4, [], True), (9, 4, [3], 1)]:
            with self.assertRaises(ValueError):
                Reading(*args)
        r = Reading(12, 3, [2], False)
        m = matrices_for(r)
        with self.assertRaises(ValueError):
            r.describe(5)
        with self.assertRaises(ValueError):
            r(3, m[3][:, 1:])
        r(3, m[3])
        with self.assertRaises(ValueError):
            r(3, m[3])
        m[1][5, 12, 9] = np.nan
        with self.assertRaises(ValueError):
            r(1, m[1])

    def test_earlier_stop_requires_the_same_draw_and_correct_final_eos(self):
        r = Reading(12, 14, [2], False)
        m = matrices_for(r)
        for layer, head in HEADS:
            m[layer][head, 14:, 10] = .9
        collect(r, m)
        scores = np.full((15, 3072), -1000, dtype=np.float32)
        scores[:, 7] = 0
        scores[:2, EOS] = 1000
        scores[2:, EOS] = -11
        scores[-1, EOS] = 1000
        codes = np.full(14, 7, dtype=np.int32)
        row = r.report(scores, codes, 29)
        self.assertLess(row["closestBoundary"]["frame"], 14)
        self.assertLess(row["leastLikelyChoice"]["frame"], 14)
        self.assertTrue(row["leastLikelyChoice"]["selected"])
        self.assertEqual(row["stop"]["final"], 1)
        self.assertEqual(row["stop"]["prior"]["supported"], 12)
        self.assertEqual(row["stop"]["fromLate"]["frames"], 12)
        self.assertEqual(row["stop"]["atLeastSecondEarlier"]["frames"], 2)
        self.assertIsNone(row["stop"]["atLeastSecondEarlier"]["minAt"])
        scores[-1, EOS] = -1000
        with self.assertRaisesRegex(ValueError, "unreproduced stop"):
            r.report(scores, codes, 29)
        scores[8, EOS] = 1000
        scores[-1, EOS] = 1000
        with self.assertRaisesRegex(ValueError, "unreproduced stop"):
            r.report(scores, codes, 29)

    def test_odds_are_conditional_on_the_recorded_prefix(self):
        # A 1/4 EOS probability needs 3x its odds to reach 1/2.
        r = opportunities(np.array([0., .25, .125]), np.array([.99, .5, .8]), 27)
        self.assertEqual((r["maxAt"], r["minAt"], r["supported"]), (28, 29, 2))
        self.assertAlmostEqual(r["minOddsFactor"], 1.75)
        p, u = np.array([.25]), np.array([.5])
        self.assertEqual(opportunities(p, u, 0)["minOddsFactor"], 3.)
        self.assertIsNone(opportunities(p * 0, u, 0)["minOddsFactor"])
        for invalid in (p * 4, p * -1, p * 3, np.array([np.nan]), np.array([.1, .2])):
            with self.assertRaises(ValueError):
                opportunities(invalid, u, 0)

    def test_responses_use_actual_visits_and_keep_gaps_out_of_denominators(self):
        tv = np.array([[.2, .7, .5, .6, .2], [.2, .9, .1, .3, .8], [.3, .2, .5, .4, .1]])
        probe = {"ranges": [[1, 3], [5, 7], [9, 10]], "tv": tv, "saved": None, "resultsSHA256": "sig"}
        pos = np.array([3.5, np.nan, 2, 4, 5])
        out = responses(pos, [4, 4, 3], probe, 3)
        self.assertIsNone(out["saved"])
        a, b, c = out["visits"]
        self.assertEqual([i["frames"] for i in (a, b, c)], [2, 2, 0])
        self.assertAlmostEqual(a["meanTV"], .35)
        self.assertAlmostEqual(a["meanLead"], -.05)
        self.assertEqual((a["strongest"], b["strongest"]), (0, 1))  # Exclude ties.
        self.assertIsNone(c["meanTV"])
        self.assertIsNone(c["strongest"])
        np.testing.assert_allclose(out["splitTV"]["before"], tv[:, :3].mean(axis=1))
        np.testing.assert_allclose(out["splitTV"]["fromLate"], tv[:, 3:].mean(axis=1))
        json.dumps(out, allow_nan=False)
        for widths in [[3, 5, 3], [4, 4]]:
            with self.assertRaisesRegex(ValueError, "boundaries"):
                responses(pos, widths, probe, 3)
        with self.assertRaisesRegex(ValueError, "boundaries"):
            responses(pos[:4], [4, 4, 3], probe, 3)
        one = responses(pos, [6], {**probe, "tv": tv[:1], "ranges": [[1, 5]]}, None)
        self.assertIsNone(one["visits"][0]["strongest"])
        self.assertIsNone(one["visits"][0]["meanLead"])
        self.assertIsNone(one["splitTV"])

    def test_influence_uses_trace_hashes_across_restarted_session_ordinals(self):
        def load(folder):
            keys = ["a", "b"] if folder == "ja" else ["c"]
            bound = {"language": folder, "takes": [{"traceSHA256": k} for k in keys]}
            report = {"resultsSHA256": folder,
                      "rows": [{"saved": True, "sentences": [{"tokensChangedRange": [1, 4]}]} for _ in keys]}
            return {}, bound, report, keys
        with patch("qwen3_reading.multimodal.session_dir", side_effect=lambda _, x: x), \
                patch("qwen3_reading.text_influence.verified_vectors", side_effect=lambda _, x: load(x)):
            table = influences(Layout(), ["ja", "ko"], ["c", "b"])
            self.assertEqual((table["b"]["tv"], table["c"]["language"]), ("b", "ko"))
            for names, keys in [(["ja"], ["c"]), (["ja", "ja"], ["a"]), (["ko"], ["c", "x"]),
                                (["ja", "ko"], ["a"]), (["ja"], ["b", "b"])]:
                with self.assertRaises(ValueError):
                    influences(Layout(), names, keys)
        with patch.object(sys, "argv", ["test", "--session", "sample", "--influence", "ja"]), \
                redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
            reference.main()
        self.assertEqual(ctx.exception.code, 2)

    def test_reading_only_on_dense_replay(self):
        for flags in [[], ["--dense-talker"], ["--replay"], ["--predictor-history"]]:
            with patch.object(sys, "argv", ["test", "--session", "sample", "--reading", *flags]), \
                    redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
                reference.main()
            self.assertEqual(ctx.exception.code, 2)
