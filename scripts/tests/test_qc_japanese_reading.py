"""Japanese reading control selection, evidence and rejection rules without real audio or models."""
from __future__ import annotations

import copy
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch

import numpy as np

import quality_screen as screen
from qc import japanese_comparison as comparison, japanese_observations as observed
from qc import japanese_panel as panel, japanese_reading, japanese_tempo, store, word_panel_readings
from qc.review_contract import MultimodalError
from qc.speech_cache import identity


def protocol():
    return store.read_json(screen.CONFIG)["diagnostics"]["japanese-reading"]


def fixture():
    files = []
    for i in range(5):
        text = chr(0x3042 + i*2)*12 + "。"
        for j in range(1 if i == 4 else 3):
            files.append([str(i), f"{10*i+j}.wav", text, "", "", "1200", "FEMALE"])
    return files


def entry(key, long=False):
    return {"script": key, "seconds": 8. if long else 3., "words": "dualExact", "kana": "bothExact",
            "errors": {"asrA": 0., "asrB": 0.}, "hint": "expected", "long": long,
            "levels": {k: {"active": 3., "quiet": 5. if long else 0., "longest": 1.} for k in observed.LEVELS}}


def experiment():
    rows = {key: entry(key, key != "a") for key in "abc"}
    rows["a"].update(observed.timing(protocol(), rows["a"], [entry("a"), entry("a")]))
    trace = {"TargetTokens": 8, "PrefillRows": 18, "Prompt": "p", "ReferenceFrames": 0}
    base = {"bindings": {k: {"trace": trace.copy(), "finish": "eos", "pcm": k, "input": k} for k in rows},
            "rows": rows}
    plan = {"knownPCM": {"b": "b", "c": "c"}}
    base["summary"] = groups(base)
    repeat = {"bindings": copy.deepcopy(base["bindings"])}
    noise = copy.deepcopy(base)
    trial = copy.deepcopy(base)
    for k in rows:
        noise["bindings"][k]["pcm"] = "different"
        trial["bindings"][k]["trace"].update(Prompt="q", PrefillRows=9)
        trial["rows"][k]["long"] = False
    trial["summary"] = groups(trial)
    return plan, base, repeat, noise, trial


def groups(arm):
    a, b, c = arm["rows"].values()
    return {"custom": observed.summary([a], 1), "marked": observed.summary([b, c], 2)}


class JapaneseTempoTests(unittest.TestCase):
    def test_relative_level_and_duration_survive_gain_and_rate_changes(self):
        track = {"frames": 5, "frameSeconds": .02, "phones": [{"phone": "a", "start": .02, "end": .08}]}
        tracks = {k: track for k in japanese_tempo.TRACKS}
        for rate, gain in ((16000, .01), (24000, .8)):
            sample = np.repeat(np.array([0., 1., .001, 1., 0.]) * gain, rate // 50)
            value = japanese_tempo.signal(sample, rate, tracks)
            if value is None:
                self.fail("missing valid timing observation")
            self.assertEqual(value["relativeActive"], .04)
            self.assertAlmostEqual(value["span"], .06)
            self.assertAlmostEqual(value["outside"], .04)
            for missing in ({}, {"phones": track}, dict(tracks, phonesB=dict(track, truncated=True))):
                self.assertIsNone(japanese_tempo.signal(sample, rate, missing))
            self.assertIsNone(japanese_tempo.signal(sample * 0., rate, tracks))

    def test_pairs_require_both_recordings_and_consistent_denominators(self):
        def timing(n):
            return {"seconds": n, "span": n, "relativeActive": n, "outside": 0., "supportDB": -31}
        bank = {"a": [timing(1), timing(3)], "b": [timing(1), None], "c": [timing(3), timing(2)]}
        items = [("a", timing(1)), ("b", timing(20)), ("c", None)]
        result = japanese_tempo.paired(items, bank)
        self.assertEqual((result["delivered"], result["compared"]), (3, 1))
        for k in ("seconds", "span", "relativeActive"):
            self.assertEqual(result[k]["medianRatio"], .5)
            self.assertEqual(result[k]["shorterThanBoth"], 0)
        with self.assertRaises(MultimodalError):
            japanese_tempo.paired(items*2, bank)
        with self.assertRaises(MultimodalError):
            japanese_tempo.paired(items, dict(bank, b=[timing(1)]))

    def test_temporal_support_requires_both_tracks_and_original_fast_qc(self):
        clip = np.repeat(np.array([0., .4, .02, .3, 0.]), 480)
        track = {"frames": 5, "frameSeconds": .02, "phones": [{"phone": "a", "start": .02, "end": .08}]}
        take = {"takeID": "test", "audioSHA256": "a", "finishReason": "eos", "mode": "custom"}
        qc = {"verdict": "warn", "writtenOutputVerdict": "pass"}
        record = {"evidence": {"finalSHA256": "a"}, "result": {"finishReason": "eos", "audioQC": qc}}
        follow = {"levels": {}, "twoCopies": {"result": "one"}, "repeat": None,
                  "interval": {"score": 1., "active": .04}}
        row = {"seconds": .1, "levels": {}}
        cache = Mock()
        with tempfile.TemporaryDirectory() as tmp, patch.object(word_panel_readings, "_follow", return_value=follow):
            folder = Path(tmp).resolve()
            path = folder / "voices/test.json"
            store.write_json_atomic(path, record)
            store.write_json_atomic(path.parent / "render.json", {"records": {"test": store.sha256_file(path)}})
            args = (cache, take, folder, clip, 24000, row, {})
            cache.read.return_value = {k: track for k in japanese_tempo.TRACKS}
            result = japanese_tempo.overrun(*args)
            self.assertEqual(result["qc"], qc)
            self.assertEqual(result["levels"]["-50"]["activeBoth"], .06)
            self.assertEqual(result["copies"], "one")
            cache.read.return_value = {"phones": track}
            partial = japanese_tempo.overrun(*args)
            self.assertIsNone(partial["levels"])
            self.assertIsNone(partial["interval"])
            self.assertEqual(partial["copies"], "unavailable")
            qc["verdict"] = "pass"
            store.write_json_atomic(path, record)
            with self.assertRaises(MultimodalError):
                japanese_tempo.overrun(*args)

    def test_no_timing_side_effect_on_collection(self):
        for step in ("plan", "collect", "trial"):
            with self.assertRaises(MultimodalError):
                japanese_reading.analyze(store.Layout(), "a", "b", "c", "d", "e", step, relative_time=True)


class JapanesePanelTests(unittest.TestCase):
    def test_frozen_exclusions_grouping_and_order(self):
        rows = fixture()
        rule = dict(protocol(), quotas=[[11, 19, 2]])
        extra = rows[0][2][:-1]
        pairs = panel.choose(rows, {extra}, {"1"}, rule)
        self.assertEqual(pairs, panel.choose(rows[::-1], {extra}, {"1"}, rule))
        self.assertEqual({r["text"] for r in pairs}, {rows[6][2], rows[9][2]})
        self.assertEqual(len({f["id"] for r in pairs for f in r["files"]}), 4)
        with self.assertRaises(MultimodalError):
            panel.choose(rows, {extra}, {"1", "2"}, rule)

    def test_new_draws_are_matched_and_trials_exclude_design_and_enrollment(self):
        rule = protocol()
        readings = panel.choose(fixture(), set(), set(), dict(rule, quotas=[[11, 19, 4]]))
        refs = [{"language": panel.LANG, "profile": p, "brief": str(p)} for p in (0, 1)]
        draws = panel.new_requests(readings, refs, rule)
        self.assertEqual(len(draws), 16)
        self.assertEqual(len({(r["text"], r["seed"]) for r in draws}), 4)
        self.assertEqual({r["cell"] for r in draws}, set(panel.marked.ROUTES))
        plan = {"draws": draws, "rule": rule}
        self.assertEqual(panel.subset(plan, "trial"), panel.subset(plan, "repeat"))
        noise = panel.subset(plan, "noise")
        self.assertTrue(all(r["mode"] == "custom" for r in noise))
        self.assertEqual(len(noise), 4)
        for x, y in zip(panel.subset(plan, "trial"), noise, strict=True):
            self.assertNotEqual(x["seed"], y["seed"])
            self.assertEqual(dict(x, seed=y["seed"]), y)
        with self.assertRaises(MultimodalError):
            panel.new_requests(readings, refs + [dict(refs[0], brief="x")], rule)

    def test_relative_timing_requires_both_limits_and_matched_text(self):
        rule = protocol()
        self.assertFalse(observed.excessive(2, 1, rule))
        self.assertFalse(observed.excessive(6, 4, rule))
        self.assertTrue(observed.excessive(6.01, 4, rule))
        controls = [entry("a"), dict(entry("a"), seconds=4.)]
        x = observed.timing(rule, entry("a", True), controls)
        self.assertTrue(x["long"])
        self.assertFalse(any(x["longActive"].values()))
        self.assertEqual(x["ratio"], 2)
        with self.assertRaises(MultimodalError):
            observed.timing(rule, entry("b"), controls)
        samples = np.repeat([0, .004, 0], 320)
        self.assertEqual(word_panel_readings.level(samples, 16000, -50)["active"], .02)
        with self.assertRaises(MultimodalError):
            word_panel_readings.level(samples, 8000, -50)

    def test_missing_or_wrong_language_cannot_earn_kana(self):
        rows = {"a": {"offset": None}, "b": {"offset": 0}, "c": {"offset": 2}}
        jobs = [["a", "b"]]*4
        with patch.object(observed.bridge_japanese, "_readings", return_value={
                "reader": observed.JAPANESE_READER, "rates": [{"kana": v} for v in (0, None, 0, .1)]}):
            observed.annotate(store.Layout(), rows, jobs)
        self.assertEqual([r["kana"] for r in rows.values()], ["unavailable", "unavailable", "oneExact"])
        with patch.object(observed.bridge_japanese, "_readings", return_value={
                "reader": observed.JAPANESE_READER, "rates": [{"kana": float("nan")}]*4}):
            with self.assertRaises(MultimodalError):
                observed.annotate(store.Layout(), rows, jobs)

    def test_shared_scripts_count_once_and_missing_pairs_do_not_win(self):
        plan = {"material": {"rows": [{"textSHA256": "x"}]}, "knownPCM": {"prior": "y"}}
        recorded = {k: entry("x") for k in ("one", "two")}
        rows = {k: entry("x") for k in ("a", "b", "c", "d", "prior")}
        rows["prior"].update(words="dualSevere", kana="unavailable")
        totals = observed.scripts(plan, recorded, rows)
        self.assertEqual(totals["complete"], 1)
        self.assertEqual(totals["bothRecordedExact"], 1)
        self.assertEqual(totals["allGeneratedKana"], 1)
        self.assertEqual(totals["generatedSevereOnly"], 0)
        rows["c"].update(words="dualSevere", kana="unavailable")
        totals = observed.scripts(plan, recorded, rows)
        self.assertEqual(totals["generatedSevereOnly"], 1)
        self.assertEqual(totals["kanaIncomplete"], 1)
        del rows["d"]
        self.assertEqual(observed.scripts(plan, recorded, rows), {"planned": 1, "incomplete": 1})

    def test_before_the_switch(self):
        plan, base, repeat, noise, _ = experiment()
        self.assertTrue(comparison.controls(plan, base, repeat, noise)["investigate"])
        for key in ("pcm", "input", "finish"):
            for arm in (repeat, noise):
                changed = copy.deepcopy(arm["bindings"]["b"])
                arm["bindings"]["b"][key] = "x"
                self.assertEqual(comparison.controls(plan, base, repeat, noise)["investigate"],
                                 arm is noise and key == "pcm")
                arm["bindings"]["b"] = changed
        plan["knownPCM"]["b"] = "x"
        self.assertIn("priorChanged", comparison.controls(plan, base, repeat, noise)["stop"])

    def test_no_credit_for_a_better_duration_at_the_expense_of_words(self):
        plan, base, repeat, noise, trial = experiment()
        floor = comparison.controls(plan, base, repeat, noise)
        self.assertTrue(comparison.compare(base, trial, floor)["investigateFurther"])
        trial["rows"]["a"].update(words="dualSevere", kana="unavailable", errors={"asrA": .5, "asrB": .5})
        trial["summary"] = groups(trial)
        report = comparison.compare(base, trial, floor)
        self.assertFalse(report["investigateFurther"])
        self.assertEqual(set(report["stop"]), {"custom-" + k for k in ("lostExact", "newSevere", "lostKana", "edits")})
        trial["bindings"]["a"] = {"refused": "limit"}
        self.assertIn("custom-missingOrMismatched", comparison.compare(base, trial, floor)["stop"])

    def test_floor_and_structure_are_independent(self):
        plan, base, repeat, noise, trial = experiment()
        noise["summary"]["marked"]["long"] = 0
        floor = comparison.controls(plan, base, repeat, noise)
        self.assertIn("marked-drift", comparison.compare(base, trial, floor)["stop"])
        trial["bindings"]["b"]["trace"]["PrefillRows"] += 1
        self.assertIn("marked-missingOrMismatched", comparison.compare(base, trial, floor)["stop"])
        self.assertEqual(japanese_reading.TRAILING, {"QWENVOICE_FULL_TEXT_CONDITIONING": "off"})
        self.assertNotEqual(identity(base), identity(trial))
