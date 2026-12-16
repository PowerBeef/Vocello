"""The product study must keep every outcome and require independent text for identity ranking."""
from collections import Counter
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from qc import store, voice_matrix, voice_measure as m, voice_pairs, voice_plan as plan, voice_render as render
from qc.review_contract import MultimodalError


def population(language="korean"):
    rows = store.read_json(store.Layout().root / "config/audio-qc-script-pool.json")["entries"]
    people = [f"v{n}" for n in range(9)]
    b = {"profiles": ["p0", "p1"], "frames": {"custom": "b{}", "design": "a{}"},
         "traits": {k: (["0", "1"] if k != "accent" else {language: ["0", "1"]}) for k in plan.TRAITS}}
    return plan._requests(language, rows, people, b)


class VoiceMatrixTests(unittest.TestCase):
    def test_pairing_preserves_missing_transcripts_and_distinguishes_word_and_voice_directions(self):
        a = {"outcome": "generated", "pcm": "x", "reference": "ref", "content": "dualExact",
             "anchor": .5, "registerST": 4.}
        b = dict(a, pcm="y", anchor=.6, registerST=1., content="dualEdited")
        anchor = {"outcome": "generated", "registerST": 0.}
        draws = [r for r in population() if r["mode"] == "clone"]
        scores = {r["id"]: a if r["route"] == plan.ROUTES[0] else b for r in draws}
        scores["ref"] = anchor
        scores[draws[1]["id"]] = {"outcome": "missingReference"}
        summary = voice_pairs.comparisons(draws, scores)["transcript"]
        self.assertEqual(summary["planned"], 4)
        self.assertEqual(summary["exact"], {"lost": 3, "unpaired": 1})
        self.assertEqual(summary["differences"]["anchor"]["higher"], 3)
        self.assertEqual(summary["differences"]["anchorExact"]["eligible"], 0)
        self.assertEqual(summary["differences"]["registerDistance"]["eligible"], 0)
        b["content"] = "dualExact"
        exact = voice_pairs.comparisons(draws, scores)["transcript"]["differences"]
        self.assertEqual(exact["registerDistance"]["median"], -3.)
        self.assertEqual(exact["anchorExact"]["median"], .1)
        with self.assertRaises(MultimodalError):
            voice_pairs.comparisons([dict(draws[0], seed=0), *draws[1:]], scores)
        with self.assertRaises(MultimodalError):
            voice_pairs._contrast(a, dict(b, reference="other"), anchor)

    def test_short_study_keeps_the_original_intact_and_separates_its_references(self):
        rows = store.read_json(store.Layout().root / "config/audio-qc-script-pool.json")["entries"]
        draws = [r for language in plan.LANGUAGES for r in population(language)]
        before = plan.identity(draws)
        study = plan._short(draws, rows)
        self.assertEqual(plan.identity(draws), before)
        refs = [r for r in study if r["stage"] == "references"]
        trials = [r for r in study if r["stage"] == "reuse"]
        self.assertEqual([len(refs), len(trials)], [72, 68])
        used = {v for r in draws for v in r["script"]}
        self.assertTrue(used.isdisjoint(v for r in refs for v in r["script"]))
        self.assertEqual({v["refLanguage"] for v in trials if v["language"] == "french"}, set(plan.SHORT))
        primary = {r["id"]: r for r in draws}
        self.assertEqual(sum(v["id"] in primary for v in trials), 48)
        for row in trials:
            if row["id"] in primary:
                self.assertEqual(row, primary[row["id"]])
            other = [r for r in trials if r["pair"] == row["pair"] and r["refLanguage"] == row["refLanguage"]]
            self.assertEqual({r["route"] for r in other}, set(plan.ROUTES))
            self.assertEqual(len({(r["text"], r["seed"]) for r in other}), 1)
        values = {r["id"]: {"outcome": "generated", "seconds": 5., "finishReason": "eos",
                            "content": "dualExact" if r["order"] == 5 else "singleEdited"} for r in refs}
        picks = plan.selections(study, values)
        self.assertEqual(len(picks), 68)
        self.assertEqual(set(picks.values()), {r["id"] for r in refs if r["order"] == 5})
        with self.assertRaises(MultimodalError):
            voice_matrix.analyze(store.Layout(), "unused", "unused", "report", "voices", short=True)

    def test_complete_plan_requires_distinct_reference_and_matched_delivery_words(self):
        draws = [r for language in plan.LANGUAGES for r in population(language)]
        plan._validate(draws)
        cells = {r["cell"]: r for r in draws if r["pair"] == "korean-v0"}
        for key, field, wrong in (("second", "script", cells["neutral"]["script"]),
                                  ("second", "text", cells["neutral"]["text"]),
                                  ("auto", "text", cells["second"]["text"]),
                                  ("instructed", "seed", 0)):
            with self.subTest(key=key, field=field), self.assertRaises(MultimodalError):
                plan._validate([dict(r, **{field: wrong}) if r is cells[key] else r for r in draws])

    def test_only_reference_specific_words_common_to_both_recognizers_trigger_review(self):
        def readings(value):
            return {k: {"text": value} for k in m.ASR}
        ref = {"language": "english", "text": "aa bb cc dd"}
        take = {"text": "bb cc dd"}
        sample = readings(ref["text"])
        def compare(value, original):
            return m._overlap(take, value, 3., ref, original, 4.)
        score = compare(sample, sample)
        self.assertEqual(score, {"width": 3, "assessable": 1, "matches": 1, "result": "review"})
        self.assertNotIn("aa", str(score))
        self.assertEqual(compare(readings(take["text"]), sample)["result"], "noSharedPhrase")
        one = sample | {"asrA": {"text": take["text"]}}
        self.assertEqual(compare(one, sample)["result"], "noSharedPhrase")
        self.assertEqual(compare(sample, one)["result"], m.delivery.UNAVAILABLE)
        self.assertEqual(compare({"asrA": sample["asrA"]}, sample)["result"], m.delivery.UNAVAILABLE)
        self.assertEqual(compare(sample, sample | {"asrA": {"text": "aa bb cc", "truncated": True}})["result"],
                         m.delivery.UNAVAILABLE)
        self.assertEqual(m._overlap(take, sample, 2., ref | {"language": "korean"}, sample, 2.)["width"], 6)

    def test_window_competition_keeps_the_weakest_interval(self):
        bank = {0: [1., 0.], 1: [0., 1.]}
        def rank(rows):
            return m._window_ranks({"windows": rows}, 6., 0, bank, 2)
        rows = [{"start": i, "end": i + 4, "embedding": bank[i % 2]} for i in range(3)]
        result = rank(rows)
        if result is None:
            self.fail("Three valid windows expected")
        self.assertEqual(result["counts"], {"correct": 2, "swapped": 1})
        self.assertEqual(result["weakestMargin"]["start"], 1)
        self.assertIsNone(rank(rows[::-1]))
        self.assertIsNone(rank([dict(rows[0], end=2.)]))
        self.assertIsNone(rank([dict(rows[0], embedding=None)]))

    def test_unknown_or_split_language_is_not_agreement(self):
        items = {k: {"language": "zh"} for k in m.ASR}
        self.assertEqual(m._language(items, "chinese"), "expected")
        self.assertEqual(m._language(items, "french"), "other")
        self.assertEqual(m._language(items | {"asrB": {"language": "ja"}}, "chinese"), "split")
        self.assertEqual(m._language(items | {"asrB": {}}, "chinese"), m.delivery.UNAVAILABLE)

    def test_full_matrix_pairing_balance_and_untouched_splits(self):
        pool = store.read_json(store.Layout().root / "config/audio-qc-script-pool.json")["entries"]
        allowed = {r["id"] for r in pool if r["split"] == "calibration"}
        rows = [row for lang in plan.LANGUAGES for row in population(lang)]
        self.assertEqual(Counter(r["stage"] for r in rows), {"references": 60, "reuse": 80, "voices": 480})
        self.assertEqual(len(set(r["id"] for r in rows)), 620)
        self.assertEqual(len({(r["mode"], r["language"]) for r in rows}), 30)
        self.assertLessEqual({t for r in rows for t in r["script"]}, allowed)
        for lang in plan.LANGUAGES:
            language = [r for r in rows if r["language"] == lang]
            self.assertEqual({r["cross"] for r in language if r["mode"] == "clone"}, {False, True})
            for speaker in {r["speaker"] for r in language if r["mode"] == "custom"}:
                group = [r for r in language if r.get("speaker") == speaker]
                main = [r for r in group if r["cell"] != "second"]
                self.assertEqual(len({r["seed"] for r in group}), 1)
                self.assertEqual(len({r["text"] for r in main}), 1)
                self.assertEqual(len({r["text"] for r in group}), 2)
                self.assertEqual({r["hint"] for r in main}, {lang, "auto"})
            for key in plan.TRAITS:
                paired = [r for r in language if r.get("trait") == key and r["mode"] == "design"]
                self.assertEqual(len({r["brief"] for r in paired}), 2)
                self.assertEqual(len({(r["seed"], r["text"]) for r in paired}), 1)
        self.assertEqual(Counter((r["trait"], r["side"]) for r in rows if r["cell"] == "instructed"),
                         Counter({(key, side): 9 for key in plan.TRAITS for side in range(2)}))

    def test_rank_distinguishes_swap_tie_and_missing_rival(self):
        bank = {0: [1, 0], 1: [0, 1]}
        for values, target, outcome in (([1, 0], 0, "correct"), ([1, 0], 1, "swapped"), ([1, 1], 0, "tie")):
            result = m._rank(values, target, bank, 2)
            if result is None:
                self.fail("Both candidates were supplied")
            self.assertEqual(result["result"], outcome)
        self.assertIsNone(m._rank([1, 0], 0, {0: [1, 0]}, 2))
        self.assertIsNone(m._rank([1, 0], 0, {0: [1, 0], 1: None}, 2))
        self.assertIsNone(m._rank(None, 0, bank, 2))

    def test_shorter_with_missing_words_is_not_a_win(self):
        base = {"content": "dualExact", "seconds": 10, "registerST": 4}
        self.assertIsNone(m._difference(base, {**base, "seconds": 6, "content": "dualEdited"}, "pace"))
        self.assertEqual(m._difference(base, {**base, "seconds": 8}, "pace"), 25)
        self.assertEqual(m._difference(base, {**base, "registerST": 6}, "pitch"), 2)
        self.assertIsNone(m._difference(base, {**base, "registerST": 8}, "accent"))
        self.assertIsNone(m._difference(base, base, "energy"))
        self.assertEqual(m._direction([1, 0, None, 2, -3]), {"planned": 5, "available": 4, "unavailable": 1,
                                                         "positive": 2, "negative": 1, "zero": 1, "median": .5})


    def test_select_first_matched_reference_and_abstain_without_one(self):
        candidates = [{"order": i, "id": str(i), "seconds": 8, "finishReason": "eos",
                       "outcome": "generated", "content": "dualExact"} for i in range(3)]
        candidates[0]["content"] = "singleEdited"
        self.assertEqual(plan.choose(candidates, transcript=True), "1")
        self.assertEqual(plan.choose(candidates[::-1], transcript=False), "1")
        candidates[1]["outcome"] = "refused"
        candidates[2]["finishReason"] = None
        self.assertIsNone(plan.choose(candidates, transcript=True))
        self.assertEqual(plan.choose(candidates, transcript=False), "0")
        with self.assertRaises(MultimodalError):
            plan.choose(candidates[:2], transcript=False)

    def test_no_synthetic_consent_for_foreign_files_or_wrong_profiles(self):
        ref, row = population()[0], population()[3]
        with tempfile.TemporaryDirectory() as d:
            folder = Path(d).resolve()
            fake = folder / (ref["id"] + ".wav")
            fake.write_bytes(b"test")
            take = {"audio": str(fake), "audioSHA256": store.audio_sha256(fake), "mode": "design",
                    "takeID": ref["id"]}
            for route in plan.ROUTES:
                req = {**row, "route": route}
                voice, cmd = render._enroll(ref, take, req, folder)
                self.assertIn("--confirm-consent", cmd)
                self.assertEqual("--audio-only" in cmd, route == plan.ROUTES[0])
                self.assertEqual("--transcript" in cmd, route == plan.ROUTES[1])
                self.assertIn(voice, render._command(req, voice))
            for wrong in ({"mode": "clone"}, {"audio": str(folder / "elsewhere")}, {"audioSHA256": "0" * 64}):
                with self.assertRaises(MultimodalError):
                    render._enroll(ref, {**take, **wrong}, row, folder)
            with self.assertRaises(MultimodalError):
                render._enroll(ref, take, {**row, "profile": 1}, folder)
            with self.assertRaises(MultimodalError):
                render._enroll(ref, take, {**row, "script": ref["script"]}, folder)

    def test_mismatched_route_or_seed_cannot_be_recorded_as_delivered(self):
        request = population()[3]
        result = {"seed": str(request["seed"]), "conditioningMode": request["route"],
                  "generationID": "id", "variant": "speed", "mode": "clone"}
        with patch.object(render.project_evidence, "capture", return_value={"valid": True}), \
                patch.object(render.screen, "pcm_digest", return_value="digest"):
            for change in ({}, {"seed": "0"}, {"conditioningMode": plan.ROUTES[1]}, {"longForm": True}):
                doc = {"ok": True, "result": {**result, **change}}
                actual = render._receipt(request, Path("none"), 0, doc)
                self.assertEqual(actual["outcome"], "failed" if change else "generated")

    def test_incomplete_results_do_not_vanish_or_calibrate(self):
        draws = population()
        scores = {v["id"]: {"outcome": "missingReference" if v["mode"] == "clone" else "refused"}
                  for v in draws}
        report = m.summarize(draws, scores)
        self.assertEqual(report["views"]["clone"]["outcomes"], {"missingReference": 8})
        self.assertEqual(report["views"]["custom"]["outcomes"], {"refused": 37})
        self.assertEqual(report["directions"]["design-pace"]["unavailable"], 1)
        self.assertTrue(report["neverGates"])
        for step, stage in (("plan", "voices"), ("score", None), ("collect", "other")):
            with self.assertRaises(MultimodalError):
                voice_matrix.analyze(store.Layout(), "unused", "unused", step, stage)

    def test_independent_writable_model_cache_and_link_refusal(self):
        import shutil
        from types import SimpleNamespace

        with tempfile.TemporaryDirectory() as d:
            root = Path(d).resolve()
            layout = store.Layout(root)
            folder = root / "installed" / "model"
            folder.mkdir(parents=True)
            weight = folder / "weights"
            weight.write_bytes(b"original")
            (folder / "receipt").write_text("unchanged")
            catalog = {"artifacts": [{"folder": "model", "files": [{"relativePath": "weights",
                        "sha256": store.sha256_file(weight)}]}]}
            def copy(cmd, **options):
                shutil.copytree(*cmd[-2:])
                return SimpleNamespace(returncode=0)
            with (patch.object(render.store, "read_json", return_value=catalog),
                  patch.object(render.subprocess, "run", side_effect=copy) as clone):
                assets = render._copy_assets(layout, folder.parent, root)
                (assets / "model/receipt").write_text("different")
                self.assertEqual((folder / "receipt").read_text(), "unchanged")
                (folder / "redirect").symlink_to(root)
                next_root = root / "new"
                next_root.mkdir()
                with self.assertRaises(MultimodalError):
                    render._copy_assets(layout, folder.parent, next_root)
                clone.assert_called_once()
