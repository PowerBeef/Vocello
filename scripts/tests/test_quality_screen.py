#!/usr/bin/env python3
from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import random
import struct
import sys
import tempfile
import unittest
from unittest import mock


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts/quality_screen.py"
SPEC = importlib.util.spec_from_file_location("quality_screen", SCRIPT)
assert SPEC and SPEC.loader
screen = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = screen
SPEC.loader.exec_module(screen)

QWEN, WHISPER = screen.ASR_MODELS


def clone_screen() -> dict:
    return screen.load_screen("clone")


def clip(clip_id: str, speaker: str, seconds: float, *, language: str = "english", text: str = "some words",
         clipped: int = 0) -> dict:
    return {"clipID": clip_id, "speaker": speaker, "durationSeconds": seconds, "language": language, "text": text,
            "clippedSamples": clipped, "wavPath": f"wav/{clip_id}.wav", "wavSHA256": "0" * 64, "sampleRate": 24_000}


def row(take_id: str, *, outcome: str = "generated", digest: str = "p", silence: int = 40, flags=()) -> dict:
    if outcome != "generated":
        return {"takeID": take_id, "outcome": outcome, "reason": "qc_rejected"}
    return {"takeID": take_id, "outcome": outcome, "pcmSHA256": digest, "durationSeconds": 4.0,
            "fastQC": {"trailingSilenceMS": silence, "flags": list(flags)}}


def score(similarity: float, qwen: float, whisper: float) -> dict:
    return {"speakerSimilarity": similarity, "errorRate": {QWEN: qwen, WHISPER: whisper}}


def plan_of(voices: int, per_voice: int) -> dict:
    takes = [{"takeID": f"v{voice}--s{index}", "voice": f"v{voice}"} for voice in range(voices) for index in range(per_voice)]
    return {"screen": "clone", "planSHA256": "x", "takes": takes}


def view(plan: dict, rows: dict, scores: dict) -> dict:
    return {"arm": {"environment": {}, "executableSHA256": "e", "commit": "c"},
            "rows": {take["takeID"]: rows.get(take["takeID"], row(take["takeID"])) for take in plan["takes"]},
            "scores": scores}


class ConfigTests(unittest.TestCase):
    def test_every_committed_screen_is_complete_and_a_rule_carries_its_date(self):
        names = list(screen.read_json(screen.CONFIG)["screens"])
        self.assertIn("clone", names)
        for screen_name in names:
            definition = screen.load_screen(screen_name)
            self.assertIn(definition["kind"], ("clone", "long-form", "custom"))
            if definition["kind"] == "custom":
                self.assertTrue(definition["speakers"])
                self.assertGreaterEqual(definition["maximumWords"], 1)
                self.assertGreater(definition["scriptsPerLanguage"], 0)
                for name, rule in definition["rules"].items():
                    self.assertTrue(rule.get("recorded"), f"{name}: a rule is recorded before its takes exist")
                    self.assertIn(rule.get("population", "undetected-language"), screen.POPULATIONS)
                    for metric in rule["guards"]:
                        self.assertIn(metric, screen.METRICS)
                continue
            if definition["kind"] == "long-form":
                self.assertGreaterEqual(definition["sentencesPerProject"], 2)
                for stratum in definition["strata"].values():
                    self.assertTrue(stratum.get("speakers") if stratum["mode"] == "custom" else stratum.get("voiceBriefs"))
                continue
            self.assertEqual(len(definition["referenceSeconds"]), 3)
            self.assertIn("default", definition["crossLanguage"])
            self.assertGreaterEqual(definition.get("sentencesPerTake", 1), 1)
            if definition.get("population"):
                self.assertIn(definition["population"], names, f"{screen_name}: its population is a screen")
            for name, rule in definition["rules"].items():
                self.assertTrue(rule.get("recorded"), f"{name}: a rule is recorded before its takes exist")
                self.assertIn("maximumExtraGrossFailures", rule)
                for metric, guard in rule["guards"].items():
                    self.assertIn(metric, screen.METRICS)
                    self.assertGreaterEqual(guard["margin"], 0)
        with self.assertRaises(screen.ScreenError):
            screen.load_screen("no-such-screen")


class PlanTests(unittest.TestCase):
    def test_a_seed_is_stable_and_belongs_to_one_take_and_seed_set(self):
        definition = clone_screen()
        first = screen.take_seed(definition, 1, "voice--script")
        self.assertEqual(first, screen.take_seed(definition, 1, "voice--script"))
        self.assertNotEqual(first, screen.take_seed(definition, 2, "voice--script"))
        self.assertNotEqual(first, screen.take_seed(definition, 1, "voice--other"))
        self.assertTrue(0 <= first < 1 << 63)

    def test_references_are_one_per_speaker_and_prefer_the_preferred_length(self):
        definition = dict(clone_screen(), referencesPerLanguage=2, languages={"english": ["corpus"]})
        clips = [
            clip("a-short", "a", 6.0), clip("a-long", "a", 12.0), clip("b-short", "b", 7.0),
            clip("c-long", "c", 15.0), clip("d-clipped", "d", 12.0, clipped=3), clip("e-empty", "e", 12.0, text=" "),
            clip("f-too-long", "f", 25.0), clip("g-other", "g", 12.0, language="french"),
        ]
        chosen = screen.select_references(definition, "english", {"corpus": (Path("/corpus"), clips)})
        self.assertEqual(sorted(item["clipID"] for item in chosen), ["a-long", "c-long"])
        self.assertEqual(len({item["speaker"] for item in chosen}), 2)
        # A short clip fills in only when no longer one is left.
        definition["referencesPerLanguage"] = 3
        chosen = screen.select_references(definition, "english", {"corpus": (Path("/corpus"), clips)})
        self.assertEqual(sorted(item["clipID"] for item in chosen), ["a-long", "b-short", "c-long"])
        definition["referencesPerLanguage"] = 4
        with self.assertRaises(screen.ScreenError):
            screen.select_references(definition, "english", {"corpus": (Path("/corpus"), clips)})

    def test_two_plans_that_differ_only_in_seeds_are_the_same_takes(self):
        base = {"screen": "clone", "screenVersion": 1, "voices": [{"voice": "v"}],
                "takes": [{"takeID": "t", "voice": "v", "text": "words", "seed": 1}]}
        reseeded = json.loads(json.dumps(base))
        reseeded["takes"][0]["seed"] = 2
        self.assertFalse(screen.same_takes_other_seeds(base, base))
        self.assertTrue(screen.same_takes_other_seeds(base, reseeded))
        self.assertFalse(screen.same_takes_other_seeds(base, dict(reseeded, variant="quality")))
        reseeded["takes"][0]["text"] = "other words"
        self.assertFalse(screen.same_takes_other_seeds(base, reseeded))

    def test_long_takes_join_sentences_in_hash_order_with_the_language_s_separator(self):
        pool = [{"id": f"{language}-{index}", "language": language, "split": "calibration", "text": f"{language} {index}."}
                for language in ("english", "chinese") for index in range(6)]
        single = {"name": "x", "scriptSplit": "calibration"}
        joined = dict(single, sentencesPerTake=3)
        order = screen.select_scripts(single, pool, "english", "ref", 6)
        scripts = screen.select_scripts(joined, pool, "english", "ref", 2)
        self.assertEqual([script["id"] for script in scripts],
                         ["+".join(entry["id"] for entry in order[:3]), "+".join(entry["id"] for entry in order[3:])])
        self.assertEqual(scripts[0]["text"], " ".join(entry["text"] for entry in order[:3]))
        chinese_order = screen.select_scripts(single, pool, "chinese", "ref", 2)
        chinese = screen.select_scripts(dict(joined, sentencesPerTake=2), pool, "chinese", "ref", 1)[0]
        self.assertEqual(chinese["text"], "".join(entry["text"] for entry in chinese_order),
                         "an unspaced script joins with no separator")
        self.assertEqual(screen.select_scripts(single, pool, "english", "ref", 2), order[:2], "one sentence stays as it was")
        with self.assertRaises(screen.ScreenError):
            screen.select_scripts(joined, pool, "english", "ref", 3)

    def test_an_arm_may_run_the_same_takes_on_another_variant_and_says_so(self):
        plan = {"variant": "speed", "planSHA256": "abc", "takes": [{"takeID": "t"}]}
        self.assertEqual(screen.plan_for_variant(plan, None), (plan, None))
        self.assertEqual(screen.plan_for_variant(plan, "speed"), (plan, None))
        other, recorded = screen.plan_for_variant(plan, "quality")
        self.assertEqual((other["variant"], recorded, other["planSHA256"], other["takes"]),
                         ("quality", "quality", "abc", plan["takes"]))
        self.assertEqual(plan["variant"], "speed", "the plan itself is not changed")

    def test_an_arm_never_runs_a_package_its_contract_does_not_offer(self):
        """RF-59: the shipped contract offers one package per mode; a retired Quality arm would run
        the hybrid with only a CLI warning, so the screen refuses it and points at --stock."""
        screen.require_variant_offered(screen.SHIPPED_CONTRACT, "speed")
        with self.assertRaises(screen.ScreenError) as refused:
            screen.require_variant_offered(screen.SHIPPED_CONTRACT, "quality")
        self.assertIn("--stock", str(refused.exception))
        for variant in ("speed", "quality"):
            screen.require_variant_offered(screen.STOCK_CONTRACT, variant)
        self.assertEqual(screen.RESEARCH_MODELS_ROOT.name, "models")
        self.assertEqual(screen.RESEARCH_MODELS_ROOT.parent.name, "QwenVoice-Research")

    def test_an_unpunctuated_transcript_keeps_the_words_a_recognizer_writes(self):
        cases = {
            "Hello, world! It's fine.": "Hello world It's fine",
            "Mr. Smith's \"well-known\" plan...": "Mr Smith's well-known plan",
            "« Bonjour », dit-il.": "Bonjour dit-il",
            "C'est l'homme \u2014 vraiment ?": "C'est l'homme vraiment",
            "It cost 3.5 dollars, 10% of 1,000.": "It cost 3.5 dollars 10% of 1,000",
            "\u4f60\u597d\uff0c\u4e16\u754c\u3002": "\u4f60\u597d\u4e16\u754c",
            "\u300c\u306a\u3093\u3067\u3082\u306a\u3044\u300d\u3068\u8a00\u3063\u305f\u3002": "\u306a\u3093\u3067\u3082\u306a\u3044\u3068\u8a00\u3063\u305f",
            "\uc548\ub155\ud558\uc138\uc694. \ubc18\uac11\uc2b5\ub2c8\ub2e4!": "\uc548\ub155\ud558\uc138\uc694 \ubc18\uac11\uc2b5\ub2c8\ub2e4",
            "already plain words": "already plain words",
            "": "",
        }
        for text, expected in cases.items():
            self.assertEqual(screen.unpunctuated(text), expected, text)
            self.assertEqual(screen.unpunctuated(expected), expected, "idempotent")
        self.assertEqual(screen.enrolled_transcript("Yes, sir.", "as-given"), "Yes, sir.")
        self.assertEqual(screen.enrolled_transcript("Yes, sir.", "unpunctuated"), "Yes sir")
        with self.assertRaises(screen.ScreenError):
            screen.enrolled_transcript("Yes.", "lowercase")

    def test_a_short_script_passes_every_pool_rule_but_the_length_window(self):
        lines = ["Hello there.", "Hello there.", "lowercase start here.", "What a day!",
                 "This sentence is long enough to pass the window of the pool.", "", "Too many words in this one."]
        candidates = screen.short_sentence_candidates(lines, "english", 4)
        self.assertEqual(candidates, [("cv-english-1", "Hello there."), ("cv-english-4", "What a day!")])

    def test_a_custom_plan_turns_its_speakers_and_asks_for_auto(self):
        definition = {"name": "cs", "version": 1, "kind": "custom", "variant": "speed",
                      "languages": ["english", "french"], "speakers": ["aiden", "serena", "dylan"],
                      "scriptsPerLanguage": 4, "maximumWords": 4, "requestLanguage": "auto"}
        fake = {language: [(f"cv-{language}-{number}", f"{language} {number}.") for number in range(1, 9)]
                for language in ("english", "french")}
        with mock.patch.object(screen, "short_sentences", lambda language, maximum: list(fake[language])):
            plan = screen.build_plan(definition, 1)
            self.assertEqual(plan, screen.build_plan(definition, 1))
            self.assertNotEqual(screen.build_plan(definition, 2)["planSHA256"], plan["planSHA256"])
            with self.assertRaises(screen.ScreenError):
                screen.build_plan(definition, 1, ["german"])
            with self.assertRaises(screen.ScreenError):
                screen.build_plan(dict(definition, scriptsPerLanguage=9), 1)
        self.assertEqual((plan["kind"], len(plan["takes"]), plan["voices"]), ("custom", 8, []))
        english = [take for take in plan["takes"] if take["language"] == "english"]
        self.assertEqual([take["speaker"] for take in english], ["aiden", "serena", "dylan", "aiden"])
        french = [take for take in plan["takes"] if take["language"] == "french"]
        self.assertEqual(french[0]["speaker"], "serena", "each language starts one speaker later")
        for take in plan["takes"]:
            self.assertEqual(take["requestLanguage"], "auto")
            self.assertEqual(take["voice"], take["takeID"])
            self.assertIn((take["scriptID"], take["text"]), fake[take["language"]])

    def test_hash_runs_are_balanced_and_controls_preserve_the_words(self):
        definition = screen.load_screen("hash-merges")
        plan = screen.build_plan(definition, 1)
        controls = screen.build_plan(definition, 2)
        self.assertTrue(screen.same_takes_other_seeds(plan, controls))
        self.assertEqual(len({take["scriptID"] for take in plan["takes"]}), 280)
        self.assertEqual(len({take["seed"] for take in plan["takes"]}), 280)
        entries = {entry["id"]: entry for entry in screen.read_json(screen.SCRIPT_POOL)["entries"]}
        affected = screen.population_takes(plan, {}, {}, "hash-affected")
        for language in definition["languages"]:
            language_takes = [take for take in plan["takes"] if take["language"] == language]
            self.assertEqual([take["hashRunLength"] for take in language_takes], 4 * definition["hashRunLengths"])
            self.assertEqual(sum(take["language"] == language for take in affected), 32)
        for take in plan["takes"]:
            self.assertEqual(take["requestLanguage"], take["language"])
            entry = entries[take["scriptID"]]
            self.assertEqual(entry["split"], "calibration")
            self.assertEqual(take["text"], ("#" * take["hashRunLength"] + " " + entry["text"]).lstrip())
            self.assertEqual(screen.normalized_units(take["text"], take["language"]),
                             screen.normalized_units(entry["text"], take["language"]))
        with self.assertRaises(screen.ScreenError):
            screen.build_plan(definition, 1, ["english", "english"])
        with self.assertRaises(screen.ScreenError):
            screen.build_plan(dict(definition, hashRunLengths=[2, 3]), 1)

    def test_replicated_screen_preserves_all_original_inputs_and_resamples_whole_scripts(self):
        original = screen.load_screen("hash-merges")
        definition = screen.load_screen("hash-merges-replicated")
        rule = definition["rules"]["hash-bpe-replicated"]
        for key in ("maximumExtraGrossFailures", "maximumExtraRefusals", "maximumFloorShareOfMargin", "guards",
                    "requiresSelfTest", "requiresIdenticalControls"):
            self.assertEqual(rule[key], original["rules"]["hash-bpe-parity"][key])
        base, noise = (screen.build_plan(definition, seed) for seed in (1, 2))
        self.assertTrue(screen.same_takes_other_seeds(base, noise))
        self.assertEqual(len({take["seed"] for p in [base, noise] for take in p["takes"]}), 2240)
        for plan in (base, noise):
            self.assertEqual(len({take["takeID"] for take in plan["takes"]}), 1120)
            members = screen.population_takes(plan, {}, {}, "hash-affected")
            self.assertEqual(len(members), 896)
            self.assertEqual(len({take["voice"] for take in members}), 224)
            for index in range(4):
                expected = screen.build_plan(original, 2 * index + plan["seedSet"])
                for actual, take in zip(plan["takes"][280 * index:280 * (index + 1)], expected["takes"], strict=True):
                    self.assertEqual(actual, dict(take, replicate=index + 1, takeID=f"r{index + 1}-{take['takeID']}"))
        for pairs in ([], [[1, 2], [3, 2]], [[1, 2, 3]], [[1, 0]]):
            with self.assertRaises(screen.ScreenError):
                screen.build_plan(dict(definition, seedPairs=pairs), 1)
        with self.assertRaises(screen.ScreenError):
            screen.build_plan(definition, 3)

    def test_replicated_screen_cannot_replace_a_refusal_or_a_recording(self):
        proof = [[1, "generated", "pcm"], [2, "refused", "silence"]]
        digest = screen.sha256_text(json.dumps(proof, separators=(",", ":")))
        config = {"replicateScreen": "original", "pilotOutcomesSHA256": ["different", digest]}
        plan = {"seedSet": 2, "takes": [{"replicate": 1, "takeID": k} for k in ("a", "b")]}
        rows = {"a": {"seed": 1, "outcome": "generated", "pcmSHA256": "pcm"},
                "b": {"seed": 2, "outcome": "refused", "reason": "silence"}}
        screen.require_pilot_outcomes(config, plan, {"rows": rows})
        for name, change in [("a", {"pcmSHA256": "other"}), ("b", {"reason": "other"}), ("b", {"seed": 3}),
                             ("b", {"outcome": "generated", "pcmSHA256": "pcm"})]:
            with self.assertRaises(screen.ScreenError):
                screen.require_pilot_outcomes(config, plan, {"rows": {**rows, name: {**rows[name], **change}}})

    def test_the_undetected_language_population_reads_either_arms_receipt(self):
        plan = {"takes": [{"takeID": name} for name in ("detected", "undetected-a", "undetected-b", "no-evidence")]}
        a = {"rows": {"detected": {"finalModelLanguage": "french", "detectedTargetLanguage": "french"},
                      "undetected-a": {"finalModelLanguage": "english", "detectedTargetLanguage": None},
                      "undetected-b": {"outcome": "refused"},
                      "no-evidence": {"outcome": "refused"}}}
        b = {"rows": {"detected": {"finalModelLanguage": "french", "detectedTargetLanguage": "french"},
                      "undetected-a": {"finalModelLanguage": "auto", "detectedTargetLanguage": None},
                      "undetected-b": {"finalModelLanguage": "auto", "detectedTargetLanguage": None},
                      "no-evidence": {"outcome": "refused"}}}
        self.assertEqual([take["takeID"] for take in screen.population_takes(plan, a, b, "undetected-language")],
                         ["undetected-a", "undetected-b"])
        with self.assertRaises(screen.ScreenError):
            screen.population_takes(plan, a, b, "everything")

    def test_an_arm_records_the_language_its_receipt_sent_and_detected(self):
        with tempfile.TemporaryDirectory() as directory:
            telemetry = Path(directory) / "generations.jsonl"
            telemetry.write_text("\n".join(json.dumps(record) for record in (
                {"generationID": "AAA", "requestReceipt": {"finalModelLanguage": "english"}},
                {"generationID": "BBB", "requestReceipt": {"finalModelLanguage": "french",
                                                           "detectedTargetLanguage": "french"}},
                {"generationID": "CCC", "requestReceipt": {}},
            )) + "\n")
            rows = [{"generationID": "aaa"}, {"generationID": "bbb"}, {"generationID": "ccc"}]
            screen.arm_evidence(telemetry, rows)
        self.assertTrue(screen.undetected_language(rows[0]))
        self.assertEqual((rows[1]["finalModelLanguage"], rows[1]["detectedTargetLanguage"]), ("french", "french"))
        self.assertFalse(screen.undetected_language(rows[1]))
        self.assertFalse(screen.undetected_language(rows[2]), "no language evidence is not an undetected language")

    def test_only_registered_environment_families_reach_an_arm(self):
        self.assertEqual(screen.parse_overrides(["QWENVOICE_X=on", "MLX_Y=2"]), {"QWENVOICE_X": "on", "MLX_Y": "2"})
        for bad in ("PATH=/tmp", "QWENVOICE_X", "=on"):
            with self.assertRaises(screen.ScreenError):
                screen.parse_overrides([bad])


class LongFormTests(unittest.TestCase):
    SCREEN = {"name": "lf", "version": 1, "kind": "long-form", "variant": "speed", "scriptSplit": "calibration",
              "sentencesPerProject": 3, "projectsPerStratum": 2, "variations": ["expressive"],
              "strata": {"custom-english": {"mode": "custom", "language": "english", "speakers": ["aiden", "ryan"]},
                         "design-english": {"mode": "design", "language": "english", "voiceBriefs": ["A calm voice."]}}}

    def test_a_project_is_one_take_of_its_script_and_one_cluster(self):
        plan = screen.build_long_form_plan(self.SCREEN, 1)
        self.assertEqual(len(plan["takes"]), 4)
        first = plan["takes"][0]
        self.assertEqual((first["takeID"], first["variation"]), ("custom-english-01--expressive", "expressive"))
        self.assertEqual(first["voice"], "custom-english-01", "the interval resamples projects")
        self.assertEqual(first["text"].count(" "), sum(entry["text"].count(" ") for entry in screen.read_json(
            screen.SCRIPT_POOL)["entries"] if entry["id"] in first["scriptID"].split("+")) + 2,
                         "three sentences joined by two spaces")
        self.assertEqual(len(first["scriptID"].split("+")), 3)
        self.assertEqual([take["speaker"] for take in plan["takes"][:2]], ["aiden", "ryan"])
        design = [take for take in plan["takes"] if take["mode"] == "design"]
        self.assertTrue(all(take["voiceBrief"] == "A calm voice." and "speaker" not in take for take in design))
        self.assertEqual(plan["kind"], "long-form")
        reseeded = screen.build_long_form_plan(self.SCREEN, 2)
        self.assertTrue(screen.same_takes_other_seeds(plan, reseeded))
        expressive = screen.build_long_form_plan(self.SCREEN, 1, variations=["expressive"])
        self.assertEqual(expressive["planSHA256"], plan["planSHA256"], "the same takes, the same seeds")
        with self.assertRaises(screen.ScreenError):
            screen.build_long_form_plan(self.SCREEN, 1, variations=["consistent"])
        with self.assertRaises(screen.ScreenError):
            screen.build_long_form_plan(self.SCREEN, 1, ["no-such-stratum"])

    def test_a_screen_naming_a_retired_variation_is_refused(self):
        # RF-58: the CLI samples every take as Expressive, so a Consistent take
        # would carry a label it was not generated under.
        for variations in (["expressive", "consistent"], ["balanced"]):
            with self.assertRaises(screen.ScreenError):
                screen.build_long_form_plan(dict(self.SCREEN, variations=variations), 1)
        configured = screen.read_json(screen.ROOT / "config/quality-screens.json")["screens"]["long-form"]
        self.assertEqual((configured["version"], configured["variations"]), (2, ["expressive"]))

    def test_a_project_is_asked_for_as_the_apps_route_long_text(self):
        plan = screen.build_long_form_plan(self.SCREEN, 1)
        custom = screen.long_form_command(Path("/v"), plan, plan["takes"][0], Path("/o.wav"), ["--json"])
        self.assertEqual(custom[custom.index("--long-form") + 1], "always")
        self.assertEqual(custom[custom.index("--speaker") + 1], "aiden")
        self.assertEqual(custom[custom.index("--variation") + 1], "expressive")
        self.assertEqual(custom[custom.index("--language") + 1], "english")
        design = screen.long_form_command(Path("/v"), plan, plan["takes"][-1], Path("/o.wav"), [])
        self.assertIn("--voice-brief", design)
        self.assertNotIn("--speaker", design)

    def test_a_screen_may_ask_for_single_takes_and_earlier_plans_keep_their_digests(self):
        plan = screen.build_long_form_plan(self.SCREEN, 1)
        self.assertNotIn("longForm", plan, "a screen that sets nothing plans as before")
        single = screen.build_long_form_plan(dict(self.SCREEN, longForm="never"), 1)
        self.assertEqual(single["longForm"], "never")
        self.assertNotEqual(single["planSHA256"], plan["planSHA256"])
        self.assertEqual([take["text"] for take in single["takes"]], [take["text"] for take in plan["takes"]])
        command = screen.long_form_command(Path("/v"), single, single["takes"][0], Path("/o.wav"), [])
        self.assertEqual(command[command.index("--long-form") + 1], "never")
        with self.assertRaises(screen.ScreenError):
            screen.build_long_form_plan(dict(self.SCREEN, longForm="auto"), 1)
        configured = screen.read_json(screen.ROOT / "config/quality-screens.json")["screens"]["single"]
        self.assertEqual((configured["kind"], configured["longForm"], configured["variations"]),
                         ("long-form", "never", ["expressive"]))

    def test_unsegmented_project_keeps_written_warning_even_without_flags(self):
        plan = screen.build_long_form_plan(dict(self.SCREEN, longForm="never"), 1)
        plan["takes"] = plan["takes"][:1]
        result = {"audioQC": {"verdict": "pass", "writtenOutputVerdict": "warn", "flags": []}}
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(screen, "verify_arm_end"), \
                mock.patch.object(screen, "invoke", return_value=(0, {"ok": True, "result": result})), \
                mock.patch.object(screen, "pcm_digest", return_value="a" * 64), mock.patch("builtins.print"):
            root = Path(temp)
            (root / "wav").mkdir()
            (root / "wav" / (plan["takes"][0]["takeID"] + ".wav")).touch()
            screen.run_long_form_arm(mock.Mock(arm="trial"), plan, {"environment": {}}, root, Path("cli"), {}, [])
            [take] = screen.read_json(root / "takes.json")["takes"]
            self.assertEqual(take["fastQC"], result["audioQC"])
            self.assertEqual(take["segments"]["count"], 0)

    def test_segments_report_how_they_ended_and_a_runaway_is_a_gross_failure(self):
        summary = screen.segment_summary({"longFormSegments": [
            {"finishReason": "end_of_sequence", "qcWarnings": [], "durationSeconds": 5.0},
            {"finishReason": "maximum_tokens", "qcWarnings": ["dropout:900ms"], "durationSeconds": 9.0}]})
        self.assertEqual(summary, {"count": 2, "finishReasons": {"end_of_sequence": 1, "maximum_tokens": 1},
                                   "warned": 1, "warnings": ["dropout:900ms"], "longestSeconds": 9.0})
        plan = plan_of(voices=2, per_voice=1)
        scores = {take["takeID"]: score(0.7, 0.02, 0.01) for take in plan["takes"]}
        runaway = dict(row("v0--s0"), segments=summary)
        result = screen.summarize(plan, view(plan, {}, scores), view(plan, {"v0--s0": runaway}, scores))
        self.assertEqual(result["grossFailures"], {"a": 0, "b": 1})
        self.assertEqual(screen.take_metrics(runaway, None)["segmentsWarned"], 1)
        for info in ({"finishReason": "max_tokens"}, {"segments": {"finishReasons": {"max_tokens": 1}, "warned": 0}}):
            current = dict(row("v0--s0"), **info)
            result = screen.summarize(plan, view(plan, {}, scores), view(plan, {"v0--s0": current}, scores))
            self.assertEqual(result["grossFailures"], {"a": 0, "b": 1})

    def test_without_a_reference_the_speaker_score_is_the_spread_of_the_take_s_windows(self):
        windows = [{"embedding": [1.0, 0.0]}, {"embedding": [1.0, 1.0]}, {"embedding": [1.0, 0.1]}]
        spread = screen.window_spread({"whole": [1.0, 0.0], "windows": windows})
        self.assertAlmostEqual(spread, 1 - 2 ** -0.5)
        self.assertIsNone(screen.window_spread({"whole": [1.0, 0.0], "windows": windows[:1]}))
        metrics = screen.take_metrics(row("t"), {"errorRate": {QWEN: 0.1, WHISPER: 0.2}, "speakerWindowSpread": spread})
        self.assertAlmostEqual(metrics["speakerWindowSpread"], spread)
        self.assertNotIn("speakerSimilarity", metrics)


class KoreanResetTests(unittest.TestCase):
    def setUp(self):
        self.definition = screen.load_screen("long-form-korean-reset")
        self.original = screen.build_plan(self.definition, 40)
        self.other = screen.build_plan(self.definition, 50)

    def fixture(self, name):
        arm = {"arm": name, "environment": {}, "executableSHA256": "a", "commit": "c",
               "optimization": "-O", "dirtyPaths": 0}
        keys = [v["takeID"] for v in self.original["takes"]]
        rows = {key: dict(row(key, digest="x" if name == "noise" else "a"), segments={"warned": 0},
                          evidence={"project": {"saved": [{"index": 0, "pcmSHA256": "a"}]}}) for key in keys}
        scores = {key: dict(score(0.92, 0.1, 0.11), speakerWindowSpread=0.01) for key in keys}
        return {"arm": arm, "rows": rows, "scores": scores, "runners": {"same": True}}

    def test_two_unchanged_pairs_of_four_scripts_with_original_seeds(self):
        self.assertTrue(screen.same_takes_other_seeds(self.original, self.other))
        original = screen.load_screen("long-form")
        self.assertEqual(len({t["seed"] for t in self.original["takes"] + self.other["takes"]}), 16)
        for block in (self.original, self.other):
            self.assertEqual(len({t["voice"] for t in block["takes"]}), 4)
            self.assertEqual(len({t["takeID"] for t in block["takes"]}), 8)
            for offset in (0, 1):
                planned = screen.build_plan(original, block["seedSet"] + offset, ["custom-korean"])["takes"]
                actual = block["takes"][offset * 4:(offset + 1) * 4]
                self.assertEqual([dict(t, takeID=t["takeID"] + f"--r{offset+1}", replicate=offset+1)
                                  for t in planned], actual)
        with self.assertRaises(screen.ScreenError):
            screen.build_plan(self.definition, 41)
        with self.assertRaises(screen.ScreenError):
            screen.build_plan(self.definition, 40, ["custom-english"])
        self.definition["sourcePlanSHA256"]["40"] = "b" * 64
        with self.assertRaises(screen.ScreenError):
            screen.build_plan(self.definition, 40)

    def test_anchor_and_all_repeated_segments_are_required(self):
        control, repeat = self.fixture("control"), self.fixture("repeat")
        def compare():
            return screen.korean_repeat(self.definition, self.original, control, repeat)
        self.assertIn("original", compare()[0])
        sig = screen.korean_signature(next(iter(control["rows"].values())))
        self.definition["anchorSHA256"] = [sig, sig]
        self.assertEqual(compare(), [])
        last = list(repeat["rows"].values())[-1]
        last["evidence"]["project"]["saved"][0]["pcmSHA256"] = "b"
        self.assertIn("did not repeat", compare()[0])
        repeat["arm"]["commit"] = "d"
        with self.assertRaises(screen.ScreenError):
            compare()

    def test_noise_requires_complete_pair_coverage_and_independent_build_identity_checks(self):
        control, noise = self.fixture("control"), self.fixture("noise")
        def compare():
            return screen.korean_floor(self.definition, self.original, control, self.other, noise)
        self.assertEqual(compare(), [])
        one = next(iter(noise["scores"].values()))
        one["errorRate"][QWEN] = 0.9
        self.assertTrue(any(QWEN in s for s in compare()))
        one["errorRate"][QWEN] = 0.1
        one.pop("speakerWindowSpread")
        self.assertTrue(any("speakerWindowSpread" in s for s in compare()))
        for k in list(noise["rows"])[::4]:
            noise["rows"][k]["outcome"] = "refused"
            del noise["scores"][k]
        self.assertTrue(any("lack a generated pair" in s for s in compare()))
        noise["arm"]["executableSHA256"] = "different"
        with self.assertRaises(screen.ScreenError):
            compare()

    def test_candidate_has_no_unverified_or_adoption_route(self):
        env = self.definition["rules"]["reset"]["candidateEnvironment"]
        for name, overrides in (("control", env), ("candidate", {}), ("candidate", env), ("other", {})):
            with self.assertRaises(screen.ScreenError):
                screen.require_korean_arm(self.definition, self.original, {"arm": name, "environment": overrides},
                                          Path("."), None)
        with tempfile.TemporaryDirectory() as folder:
            screen.write_json(Path(folder) / "plan.json", self.original)
            with self.assertRaisesRegex(screen.ScreenError, "diagnostic only"):
                screen.compare_arms(mock.Mock(run=folder, expect=None, rule="reset"))


class ChannelLayoutTests(unittest.TestCase):
    def test_a_layout_copies_samples_and_never_recomputes_them(self):
        mono = struct.pack("<4h", 1, -2, 32767, -32768)
        self.assertEqual(screen.stereo_frames(mono, "duplicate"),
                         struct.pack("<8h", 1, 1, -2, -2, 32767, 32767, -32768, -32768))
        self.assertEqual(screen.stereo_frames(mono, "left-only"),
                         struct.pack("<8h", 1, 0, -2, 0, 32767, 0, -32768, 0))
        with self.assertRaises(screen.ScreenError):
            screen.stereo_frames(mono, "right-only")
        with self.assertRaises(screen.ScreenError):
            screen.stereo_frames(b"\x01", "duplicate")

    def test_layouts_alternate_so_each_language_has_both(self):
        definition = {"referenceChannels": "alternate-duplicate-left-only"}
        self.assertEqual([screen.layout_for(definition, index) for index in range(1, 5)],
                         ["duplicate", "left-only", "duplicate", "left-only"])
        self.assertIsNone(screen.layout_for({}, 1))

    def test_a_variant_draws_its_populations_references(self):
        self.assertEqual(screen.population({"name": "clone-stereo", "population": "clone"}), "clone")
        self.assertEqual(screen.population({"name": "clone"}), "clone")


class OutcomeTests(unittest.TestCase):
    def test_every_answer_is_an_outcome(self):
        self.assertEqual(screen.outcome_of(0, {"ok": True}), ("generated", None))
        self.assertEqual(
            screen.outcome_of(1, {"ok": False, "error": {"code": "qc_rejected", "detail": {"reason": "audio.quality_rejected.no_speech"}}}),
            ("refused", "audio.quality_rejected.no_speech"))
        self.assertEqual(screen.outcome_of(1, {"error": {"code": "generation_failed"}}), ("failed", "generation_failed"))
        limit = {"code": "generation_failed", "detail": {"reason": "generation.incomplete"}}
        self.assertEqual(screen.outcome_of(1, {"error": limit}), ("refused", "generation.incomplete"))
        self.assertEqual(screen.outcome_of(1, {"error": {**limit, "code": "internal_error"}})[0], "failed")
        self.assertEqual(screen.outcome_of(1, {"error": {**limit, "detail": {"reason": "generation.runtime"}}})[0], "failed")
        # A process that died without a document still counts against its arm.
        self.assertEqual(screen.outcome_of(139, {}), ("failed", "exit 139"))


class EvidenceTests(unittest.TestCase):
    def test_an_arm_is_believed_from_the_engines_rows_not_from_its_environment(self):
        # The CLI reports identifiers in lowercase and the engine's rows in uppercase.
        rows = [{"takeID": "t1", "generationID": "g1"}, {"takeID": "t2", "generationID": "G2"}, {"takeID": "t3"}]
        records = [
            {"generationID": "G1", "requestReceipt": {"normalizedReferenceAudioDigest": "aa"},
             "summary": {"runEnvironment": {"runtimeDebugProvenance": {"activeOverrideKeys": ["QWENVOICE_X"]}}}},
            {"generationID": "G2", "requestReceipt": {"normalizedReferenceAudioDigest": "bb"}, "summary": {}},
            {"generationID": "another-run", "summary": {"runEnvironment": {"runtimeDebugProvenance": {
                "activeOverrideKeys": ["QWENVOICE_OTHER"]}}}},
        ]
        with tempfile.TemporaryDirectory() as temp:
            telemetry = Path(temp) / "generations.jsonl"
            telemetry.write_text("\n".join(json.dumps(record) for record in records) + "\nnot json\n", encoding="utf-8")
            evidence = screen.arm_evidence(telemetry, rows)
            self.assertEqual(evidence["activeOverrideKeys"], ["QWENVOICE_X"])
            self.assertEqual([row.get("referenceAudioDigest") for row in rows], ["aa", "bb", None])
            self.assertEqual(screen.arm_evidence(Path(temp) / "absent.jsonl", rows)["activeOverrideKeys"], [])

    def test_replicated_run_archives_each_private_log_before_the_next_panel(self):
        definition = screen.load_screen("hash-merges-replicated")
        plan = screen.build_plan(definition, 1)
        plan["takes"] = plan["takes"][::280]
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(screen, "pcm_digest", return_value="pcm"), \
                mock.patch.object(screen, "git_value", side_effect=["commit", ""]), mock.patch("builtins.print"):
            root = Path(temp)
            cli = root / "vocello"
            cli.write_bytes(b"fixture")
            log = root / "data/diagnostics/engine/generations.jsonl"
            log.parent.mkdir(parents=True)
            (root / "wav").mkdir()

            def invoke(command, _environment):
                self.assertFalse(log.exists())
                wav = Path(command[command.index("--out") + 1])
                wav.touch()
                log.write_text(json.dumps({"generationID": wav.stem, "requestReceipt": {"finalModelLanguage": "en"}}))
                return 0, {"ok": True, "result": {"generationID": wav.stem}}

            arm = {"optimization": "-O", "commit": "commit", "executableSHA256": screen.sha256_file(cli),
                   "environment": {}}
            with mock.patch.object(screen, "invoke", side_effect=invoke):
                screen.run_custom_arm(mock.Mock(arm="base"), plan, arm, root, cli, {}, [])
            self.assertEqual(len(list(log.parent.glob("*.jsonl"))), 4)
            self.assertEqual([r["finalModelLanguage"] for r in screen.read_json(root / "takes.json")["takes"]],
                             ["en"] * 4)

    def test_custom_evidence_includes_engine_logs_preserved_before_rotation(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            rows = [{"generationID": name} for name in ("a", "b")]
            for name, file in (("a", "generations-panel-1.jsonl"), ("b", "generations.jsonl")):
                (root / file).write_text(json.dumps({
                    "generationID": name, "requestReceipt": {"finalModelLanguage": name},
                    "summary": {"runEnvironment": {"runtimeDebugProvenance": {"activeOverrideKeys": [name]}}},
                }))
            evidence = screen.arm_evidence(root / "generations.jsonl", rows)
            self.assertEqual(evidence["activeOverrideKeys"], ["a", "b"])
            self.assertEqual([item["finalModelLanguage"] for item in rows], ["a", "b"])

    def test_a_key_the_engine_never_read_makes_the_arm_unusable(self):
        overrides = {"QWENVOICE_X": "on", "QWENVOICE_TYPO": "on", "MLX_MAX_OPS_PER_BUFFER": "40"}
        self.assertEqual(screen.unread_overrides(overrides, ["QWENVOICE_X"]), ["QWENVOICE_TYPO"])
        self.assertEqual(screen.unread_overrides({}, []), [])

    def test_pairs_whose_reference_audio_differs_are_counted(self):
        plan = plan_of(voices=2, per_voice=2)
        a_rows = {take["takeID"]: dict(row(take["takeID"]), referenceAudioDigest="same") for take in plan["takes"]}
        b_rows: dict[str, dict[str, object]] = {
            take["takeID"]: dict(row(take["takeID"]), referenceAudioDigest="same") for take in plan["takes"]
        }
        b_rows["v0--s0"]["referenceAudioDigest"] = "other"
        b_rows["v0--s1"]["referenceAudioDigest"] = None
        summary = screen.summarize(plan, view(plan, a_rows, {}), view(plan, b_rows, {}))
        self.assertEqual(summary["referenceAudioDiffers"], 1)


class ErrorRateTests(unittest.TestCase):
    def test_substitutions_deletions_and_insertions_all_count(self):
        reference = "the ferry leaves at seven"
        self.assertEqual(screen.error_rate(reference, "The ferry leaves at seven.", "english"), 0.0)
        self.assertAlmostEqual(screen.error_rate(reference, "the fairy leaves at seven", "english"), 1 / 5)
        self.assertAlmostEqual(screen.error_rate(reference, "the ferry leaves seven", "english"), 1 / 5)
        self.assertAlmostEqual(screen.error_rate(reference, "the ferry leaves at seven sharp", "english"), 1 / 5)
        self.assertEqual(screen.error_rate(reference, "", "english"), 1.0)
        self.assertIsNone(screen.error_rate(" ... ", "anything", "english"))

    def test_unspaced_scripts_are_compared_by_character(self):
        self.assertEqual(screen.error_rate("火车七点出发。", "火车 七点出发", "chinese"), 0.0)
        self.assertAlmostEqual(screen.error_rate("火车七点出发", "火车八点出发", "chinese"), 1 / 6)
        self.assertEqual(screen.error_rate("기차는 일곱 시에", "기차는일곱시에", "korean"), 0.0)
        # Width and case variants are one character.
        self.assertEqual(screen.error_rate("ＡＢＣ １２３", "abc 123", "english"), 0.0)

    def test_late_and_worst_windows_are_scored_against_the_reference(self):
        windows = [{"start": float(start), "embedding": embedding} for start, embedding in
                   ((0, [1.0, 0.0]), (3, [0.0, 1.0]), (6, [1.0, 1.0]), (7, [1.0, 0.0]))]
        values = screen.window_similarities({"reference": [1.0, 0.0], "windows": windows})
        self.assertAlmostEqual(values["speakerSimilarityWorstWindow"], 0.0)
        self.assertAlmostEqual(values["speakerSimilarityLate"], (2 ** -0.5 + 1.0) / 2, msg="windows from 6 s on")
        short = screen.window_similarities({"reference": [1.0, 0.0], "windows": windows[:2]})
        self.assertNotIn("speakerSimilarityLate", short, "a take with no late window has no late value")
        self.assertEqual(screen.window_similarities({"reference": None, "windows": windows}), {})
        metrics = screen.take_metrics(row("t"), dict(score(0.7, 0.1, 0.2), **values))
        self.assertAlmostEqual(metrics["speakerSimilarityLate"], values["speakerSimilarityLate"])

    def test_cosine(self):
        self.assertAlmostEqual(screen.cosine([1.0, 0.0], [2.0, 0.0]), 1.0)
        self.assertAlmostEqual(screen.cosine([1.0, 0.0], [0.0, 3.0]), 0.0)
        self.assertEqual(screen.cosine([0.0, 0.0], [1.0, 1.0]), 0.0)


class CompareTests(unittest.TestCase):
    def test_warnings_count_each_generated_take_once_across_sources(self):
        plan = plan_of(voices=1, per_voice=6)
        rows = {
            "v0--s0": dict(row("v0--s0", flags=["old"]), segments={"warned": 2}),
            "v0--s1": dict(row("v0--s1"), fastQC={"writtenOutputVerdict": "warn"}),
            "v0--s2": dict(row("v0--s2"), fastQC={"verdict": "warn"}),
            "v0--s3": dict(row("v0--s3"), segments={"warned": 3}),
            "v0--s4": dict(row("v0--s4", outcome="refused"), fastQC={"flags": ["rejected"]}),
            "v0--s5": row("v0--s5", flags=["legacy"]),
        }
        a, b = view(plan, {}, {}), view(plan, rows, {})
        self.assertEqual(screen.summarize(plan, a, b)["fastQCWarned"], {"a": 0, "b": 5})
        self.assertEqual(screen.summarize(plan, a, b, plan["takes"][3:])["fastQCWarned"], {"a": 0, "b": 2})

    def test_a_refused_take_counts_against_its_arm_and_leaves_the_pairs(self):
        plan = plan_of(voices=4, per_voice=2)
        scores = {take["takeID"]: score(0.7, 0.02, 0.01) for take in plan["takes"]}
        a = view(plan, {}, scores)
        b = view(plan, {"v0--s0": row("v0--s0", outcome="refused"), "v1--s1": row("v1--s1", outcome="failed")},
                 {key: value for key, value in scores.items() if key not in ("v0--s0", "v1--s1")})
        summary = screen.summarize(plan, a, b)
        self.assertEqual(summary["planned"], 8)
        self.assertEqual(summary["outcomes"]["b"], {"generated": 6, "refused": 1, "failed": 1})
        self.assertEqual(summary["paired"], 6)
        self.assertEqual(summary["grossFailures"], {"a": 0, "b": 2})
        # The survivors look the same; only the failure count tells the arms apart.
        self.assertEqual(summary["metrics"]["speakerSimilarity"]["meanDifference"], 0.0)

    def test_a_take_too_short_to_embed_is_a_gross_failure_not_a_scoring_error(self):
        self.assertTrue(screen.is_measured_outcome({"error": "audio-too-short"}))
        self.assertFalse(screen.is_measured_outcome({"error": "model-missing"}))
        self.assertFalse(screen.is_measured_outcome({"outputs": {}}))
        plan = plan_of(voices=2, per_voice=2)
        scores = {take["takeID"]: score(0.7, 0.02, 0.01) for take in plan["takes"]}
        short = dict(scores, **{"v0--s0": {"speakerSimilarity": None, "tooShortToScore": True,
                                           "errorRate": {QWEN: 0.02, WHISPER: 0.01}}})
        summary = screen.summarize(plan, view(plan, {}, scores), view(plan, {}, short))
        self.assertEqual(summary["grossFailures"], {"a": 0, "b": 1})
        self.assertEqual(summary["metrics"]["speakerSimilarity"]["pairs"], 3, "no similarity is invented for it")

    def test_a_take_that_says_something_else_is_a_gross_failure(self):
        plan = plan_of(voices=2, per_voice=2)
        scores = {take["takeID"]: score(0.7, 0.02, 0.01) for take in plan["takes"]}
        wrong = dict(scores, **{"v0--s0": score(0.7, 0.9, 0.6)})
        one_family = dict(scores, **{"v0--s0": score(0.7, 0.9, 0.05)})
        self.assertEqual(screen.summarize(plan, view(plan, {}, scores), view(plan, {}, wrong))["grossFailures"], {"a": 0, "b": 1})
        # One recognizer mishearing a take is not the take's failure.
        self.assertEqual(screen.summarize(plan, view(plan, {}, scores), view(plan, {}, one_family))["grossFailures"], {"a": 0, "b": 0})

    def test_identity_is_counted_on_pcm_and_the_interval_resamples_references(self):
        plan = plan_of(voices=6, per_voice=3)
        a_scores = {take["takeID"]: score(0.70, 0.02, 0.02) for take in plan["takes"]}
        b_scores = {take["takeID"]: score(0.60, 0.02, 0.02) for take in plan["takes"]}
        b_rows = {take["takeID"]: row(take["takeID"], digest="q") for take in plan["takes"][:5]}
        summary = screen.summarize(plan, view(plan, {}, a_scores), view(plan, b_rows, b_scores))
        self.assertEqual(summary["identicalPCM"], 13)
        measured = summary["metrics"]["speakerSimilarity"]
        self.assertAlmostEqual(measured["meanDifference"], -0.10)
        self.assertAlmostEqual(measured["interval95"][0], -0.10)
        self.assertAlmostEqual(measured["interval95"][1], -0.10)
        low, high = screen.bootstrap_interval({"x": [0.0, 0.2], "y": [0.4], "z": [-0.2, 0.0]}, random.Random(1))
        self.assertLessEqual(low, high)
        self.assertTrue(-0.2 - 1e-9 <= low and high <= 0.4 + 1e-9)


class DurationTests(unittest.TestCase):
    def test_a_decoder_only_change_must_leave_every_length_alone(self):
        plan = plan_of(voices=3, per_voice=2)
        scores = {take["takeID"]: score(0.7, 0.02, 0.01) for take in plan["takes"]}
        longer = dict(row("v0--s0", digest="q"), durationSeconds=4.08)
        changed = screen.summarize(plan, view(plan, {}, scores), view(plan, {"v0--s0": longer}, scores))
        self.assertEqual((changed["paired"], changed["sameDuration"]), (6, 5))
        same = screen.summarize(plan, view(plan, {}, scores), view(plan, {"v0--s0": row("v0--s0", digest="q")}, scores))
        self.assertEqual(same["sameDuration"], 6)
        rule = dict(DecisionTests.RULE, requiresSameDuration=True)
        decided = screen.decide(dict(DecisionTests().summary((-0.01, 0.01), (0.0, 0.0)), paired=6, sameDuration=5), rule)
        self.assertEqual(decided["verdict"], "INCONCLUSIVE")
        self.assertIn("reached the talker", decided["open"][0])
        kept = screen.decide(dict(DecisionTests().summary((-0.01, 0.01), (0.0, 0.0)), paired=6, sameDuration=6), rule)
        self.assertEqual(kept["verdict"], "ADOPT")


class CodeCountTests(unittest.TestCase):
    def test_the_talker_s_code_count_is_read_from_the_engine_row_wherever_it_nests(self):
        record = {"summary": {"timingsMS": {"qwen_generated_code_count": 72}}}
        self.assertEqual(screen.generated_code_count(record), 72)
        self.assertIsNone(screen.generated_code_count({"summary": {}}))
        with tempfile.TemporaryDirectory() as temp:
            telemetry = Path(temp) / "generations.jsonl"
            telemetry.write_text(json.dumps({"generationID": "ABC", "timings": {"qwen_generated_code_count": 40}}) + "\n")
            rows = [{"takeID": "t", "generationID": "abc"}]
            screen.arm_evidence(telemetry, rows)
            self.assertEqual(rows[0]["generatedCodeCount"], 40)

    def test_a_clone_onset_trim_moves_the_length_but_only_the_talker_moves_the_code_count(self):
        plan = plan_of(voices=3, per_voice=2)
        scores = {take["takeID"]: score(0.7, 0.02, 0.01) for take in plan["takes"]}
        a_rows = {take["takeID"]: dict(row(take["takeID"]), generatedCodeCount=50) for take in plan["takes"]}
        trimmed = dict(a_rows, **{"v0--s0": dict(a_rows["v0--s0"], durationSeconds=3.94, digest="q")})
        summary = screen.summarize(plan, view(plan, a_rows, scores), view(plan, trimmed, scores))
        self.assertEqual((summary["sameDuration"], summary["sameCodeCount"]), (5, 6))
        rule = dict(DecisionTests.RULE, requiresSameCodeCount=True)
        decided = screen.decide(dict(DecisionTests().summary((-0.01, 0.01), (0.0, 0.0)), paired=6, sameCodeCount=6), rule)
        self.assertEqual(decided["verdict"], "ADOPT")
        moved = screen.decide(dict(DecisionTests().summary((-0.01, 0.01), (0.0, 0.0)), paired=6, sameCodeCount=5), rule)
        self.assertEqual(moved["verdict"], "INCONCLUSIVE")
        self.assertIn("talker's code count", moved["open"][0])

    def test_a_runaway_transcription_is_read_as_one_edit_per_unit_at_most(self):
        metrics = screen.take_metrics(row("t"), score(0.7, 32.6, 2.6))
        self.assertEqual(metrics["errorRate:" + QWEN], 1.0)
        self.assertEqual(metrics["errorRateBetterFamily"], 1.0)
        self.assertEqual(screen.take_metrics(row("t"), score(0.7, 0.2, 0.3))["errorRateBetterFamily"], 0.2)


class DecisionTests(unittest.TestCase):
    RULE = {"recorded": "2026-01-01", "maximumExtraGrossFailures": 1, "guards": {
        "speakerSimilarity": {"higherIsBetter": True, "margin": 0.02},
        "errorRateBetterFamily": {"higherIsBetter": False, "margin": 0.01}}}

    def summary(self, similarity, error, gross=(0, 0)) -> dict:
        return {"grossFailures": {"a": gross[0], "b": gross[1]}, "metrics": {
            "speakerSimilarity": {"interval95": list(similarity)}, "errorRateBetterFamily": {"interval95": list(error)}}}

    def test_bpe_refusals_block_adoption_even_when_recognizers_improve(self):
        rule = screen.load_screen("hash-merges-replicated")["rules"]["hash-bpe-replicated"]
        metrics = {name: {"pairs": 892, "interval95": [-0.02, -0.01]} for name in rule["guards"]}
        floor = {"paired": 892, "metrics": metrics}
        summary: dict = {"paired": 892, "metrics": metrics, "controlsIdentical": True,
                   "outcomes": {"a": {"refused": 1}, "b": {"refused": 1}},
                   "grossFailures": {"a": 26, "b": 22}}
        self.assertEqual(screen.decide(summary, rule, floor)["verdict"], "ADOPT")
        summary["outcomes"] = {"a": {"refused": 1}, "b": {"refused": 3}}
        result = screen.decide(summary, rule, floor)
        self.assertEqual(result["verdict"], "REJECT")
        self.assertEqual(result["harms"], ["2 more refusals than arm A"])

    def test_adopt_when_nothing_is_worse_beyond_its_margin(self):
        decision = screen.decide(self.summary((-0.01, 0.01), (-0.004, 0.006)), self.RULE)
        self.assertEqual(decision["verdict"], "ADOPT")
        self.assertEqual(screen.decide(self.summary((0.01, 0.05), (-0.02, -0.01), gross=(2, 3)), self.RULE)["verdict"], "ADOPT")

    def test_reject_when_a_metric_is_worse_for_certain_or_takes_are_lost(self):
        worse = screen.decide(self.summary((-0.06, -0.03), (-0.004, 0.006)), self.RULE)
        self.assertEqual(worse["verdict"], "REJECT")
        lost = screen.decide(self.summary((-0.01, 0.01), (-0.004, 0.006), gross=(0, 2)), self.RULE)
        self.assertEqual(lost["verdict"], "REJECT")
        self.assertIn("2 more gross failures", lost["harms"][0])

    def test_inconclusive_when_the_interval_reaches_past_a_margin_or_a_metric_is_missing(self):
        wide = screen.decide(self.summary((-0.04, 0.03), (-0.004, 0.006)), self.RULE)
        self.assertEqual(wide["verdict"], "INCONCLUSIVE")
        missing = self.summary((-0.01, 0.01), (0.0, 0.0))
        del missing["metrics"]["errorRateBetterFamily"]
        self.assertEqual(screen.decide(missing, self.RULE)["verdict"], "INCONCLUSIVE")


class FloorTests(unittest.TestCase):
    RULE = {"maximumFloorShareOfMargin": 0.71, "guards": {
        "speakerSimilarity": {"higherIsBetter": True, "margin": 0.05},
        "errorRateBetterFamily": {"higherIsBetter": False, "margin": 0.04}}}

    def floor(self, similarity, error) -> dict:
        return {"metrics": {"speakerSimilarity": {"interval95": list(similarity)},
                            "errorRateBetterFamily": {"interval95": list(error)}}}

    def test_a_floor_inside_the_share_of_every_margin_lets_the_rule_decide(self):
        self.assertEqual(screen.floor_violations(self.RULE, self.floor((-0.035, 0.005), (0.0, 0.027))), [])
        self.assertEqual(screen.floor_violations({"guards": {}}, None), [], "a rule without the condition needs no floor")

    def test_a_wide_or_missing_floor_makes_the_screen_unable_to_decide(self):
        wide = screen.floor_violations(self.RULE, self.floor((-0.04, 0.0), (0.0, 0.027)))
        self.assertEqual(len(wide), 1)
        self.assertIn("speakerSimilarity", wide[0])
        self.assertEqual(len(screen.floor_violations(self.RULE, None)), 1)
        missing = {"metrics": {"speakerSimilarity": {"interval95": [0.0, 0.0]}}}
        self.assertIn("errorRateBetterFamily", screen.floor_violations(self.RULE, missing)[0])
        summary = {"grossFailures": {"a": 0, "b": 0}, "metrics": {
            "speakerSimilarity": {"interval95": [0.0, 0.01]}, "errorRateBetterFamily": {"interval95": [-0.01, 0.0]}}}
        rule = dict(self.RULE, maximumExtraGrossFailures=4)
        self.assertEqual(screen.decide(summary, rule, self.floor((-0.01, 0.01), (0.0, 0.01)))["verdict"], "ADOPT")
        self.assertEqual(screen.decide(summary, rule, self.floor((-0.04, 0.01), (0.0, 0.01)))["verdict"], "INCONCLUSIVE")
        self.assertEqual(screen.decide(summary, rule, None)["verdict"], "INCONCLUSIVE")


class ExactOutputTests(unittest.TestCase):
    def test_only_the_verified_unpublished_generation_limit_is_a_refusal(self):
        take = {"takeID": "take", "seed": 41}
        plan = {"takes": [take], "mode": "clone"}
        initial = {"outcome": "failed", "reason": "generation.incomplete", "seed": 41}
        receipt = {
            "generationID": "G", "seed": 41, "seedSource": "requested", "samplingPolicy": {"effectiveSeed": 41},
            "modelID": "model", "normalizedTargetTextDigest": "e" * 64, "speechTokenizerDigest": "d" * 64,
            "normalizedReferenceAudioDigest": "f" * 64, "modelIntegrityManifestDigest": "c" * 64,
        }
        notes = {
            "inferenceBackend": "metal4", "deviceClass": "mac", "deviceClassForced": "false",
            "samplingSeed": "41", "samplingSeedSource": "requested", "samplingAlgorithmVersion": "test",
            "nativeRuntimeFailureCode": "generation.incomplete",
        }
        provenance = {"activeOverrideKeys": [screen.parity.SWITCH]}
        terminal = {"requestReceipt": receipt, "mode": "clone", "generationID": "G", "modelID": "model",
                    "notes": notes, "finishReason": "failed",
                    "summary": {"runEnvironment": {"runtimeDebugProvenance": provenance}}}
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            log = root / "data/diagnostics/engine/generations.jsonl"
            log.parent.mkdir(parents=True)

            def check(*events, row=initial):
                log.write_text("".join(json.dumps(item) + "\n" for item in events))
                rows = {"take": row.copy()}
                screen.parity.bind(root, plan, rows)
                return rows["take"]

            refusal = check(terminal)
            self.assertTrue(refusal["boundGenerationLimit"])
            self.assertEqual(refusal["outcome"], "refused")
            self.assertEqual(initial["outcome"], "failed")
            self.assertEqual(refusal, check(terminal, row={**initial, "outcome": "refused"}))
            success = {"outcome": "generated", "boundRequest": refusal["boundRequest"]}
            a, b = {"rows": {"take": success}}, {"rows": {"take": refusal}}
            self.assertEqual(screen.parity.compare([take], a, b, noise=True), {"outcome": 1})
            success["boundRequest"] = "b" * 64
            with self.assertRaises(screen.parity.ParityError):
                screen.parity.compare([take], a, b, noise=True)
            for obj, key, value in [(receipt, "seed", 42), (receipt, "generationID", "X"),
                                    (notes, "nativeRuntimeFailureCode", "generation.failed"), (notes, "samplingSeed", "0"),
                                    (terminal, "outputMetrics", {"atomicallyPublished": True}),
                                    (terminal, "finishReason", "eos"), (provenance, "activeOverrideKeys", [])]:
                with mock.patch.dict(obj, {key: value}), self.assertRaises(screen.parity.ParityError):
                    check(terminal)
            with self.assertRaises(screen.parity.ParityError):
                check(terminal, {**terminal, "generationID": "Other"})
            with self.assertRaises(screen.parity.ParityError):
                check(terminal, row={**initial, "reason": "generation.failed"})
            (root / "wav").mkdir()
            (root / "wav/take.wav").write_bytes(b"unexpected publication")
            with self.assertRaises(screen.parity.ParityError):
                check(terminal)

    def test_endpoint_replication_keeps_pilot_and_guard_intact(self):
        pilot = screen.load_screen("metal4-parity-single")
        original = pilot["rules"]["transparent"]
        definition = screen.load_screen("metal4-parity-single-ends")
        rule = definition["rules"]["transparent"]
        self.assertEqual(rule["maximumFloorShareOfMargin"], original["maximumFloorShareOfMargin"])
        self.assertEqual(rule["guards"]["errorRateBetterFamily"], original["guards"]["errorRateBetterFamily"])
        for metric in screen.ENDPOINT_METRICS:
            self.assertEqual(rule["guards"][metric], original["guards"]["speakerWindowSpread"])
        for seed in (40, 41):
            plan = screen.build_plan(definition, seed)
            self.assertEqual(plan["takes"], screen.build_plan(pilot, seed)["takes"])
            screen.require_parity_plan(definition, plan)
            self.assertTrue(screen.parity.sha(definition["speakerEnds"]["controlSHA256"][str(seed)]))
        floor = {"paired": 144, "metrics": {name: {"pairs": 144, "interval95": [-0.01, 0.01]} for name in rule["guards"]}}
        retained = {"pairs": 142, "interval95": [-0.01, 0.01]}
        floor["metrics"]["speakerWindowSpread"] = retained
        self.assertTrue(screen.floor_violations(original, floor))
        self.assertFalse(screen.floor_violations(rule, floor))
        retained["pairs"] = 141
        self.assertTrue(screen.floor_violations(rule, floor))
        retained.update(pairs=142, interval95=[-0.04, 0.0])
        self.assertTrue(screen.floor_violations(rule, floor))
        retained.update(interval95=[-0.01, 0.01])
        for metric in screen.ENDPOINT_METRICS:
            floor["metrics"][metric]["pairs"] -= 1
            self.assertTrue(screen.floor_violations(rule, floor))
            floor["metrics"][metric]["pairs"] += 1

    def test_pilot_digest_binds_seeds_outcomes_parity_original_scores_and_runners(self):
        plan = {"takes": [{"takeID": "test"}], "seedSet": 40}
        row = {"seed": 17, "outcome": "generated", "parity": {"pcm": "a" * 64}}
        score: dict = {"errorRate": {QWEN: 0, WHISPER: 0.1}}
        view = {"rows": {"test": row}, "scores": {"test": score}, "runners": {"asr": "r"}}
        expected = screen.parity.control_digest(plan, view)
        definition = {"speakerEnds": {"controlSHA256": {"40": expected}}}
        score["speakerCombinedSpread"] = 0.4
        screen.require_endpoint_controls(definition, plan, view, plan, view)
        for obj, key, value in [(row, "seed", 18), (row, "outcome", "refused"), (row["parity"], "pcm", "b" * 64),
                                (score, "speakerWindowSpread", 0.0), (score["errorRate"], QWEN, 0.01),
                                (view["runners"], "asr", "s")]:
            with mock.patch.dict(obj, {key: value}), self.assertRaises(screen.ScreenError):
                screen.require_endpoint_controls(definition, plan, view, plan, view)

    def test_speaker_endpoints_use_real_samples_and_keep_every_original_window(self):
        data = b"\x00\x01" * 24000 + b"\x00\x02" * 24000 + b"\x00\x03" * 24000
        receipt = {"frames": 72000, "pcm": hashlib.sha256(data).hexdigest()}
        start, end = screen.parity.speaker_ends(self.wav(data), receipt)
        self.assertEqual(start[44:], data[:96000])
        self.assertEqual(end[44:], data[-96000:])
        with self.assertRaises(screen.parity.ParityError):
            screen.parity.speaker_ends(self.wav(data[::-1]), receipt)
        with self.assertRaises(screen.parity.ParityError):
            screen.parity.speaker_ends(self.wav(data[:96000]), {"frames": 48000, "pcm": hashlib.sha256(data[:96000]).hexdigest()})
        ends = [[0.0, 1.0], [1.0, 0.0]]
        original = {"windowSeconds": 4, "hopSeconds": 1, "whole": [1.0, 0.0], "windows": [{"embedding": [1.0, 0.0]}]}
        self.assertIsNone(screen.window_spread(original))
        self.assertEqual(screen.endpoint_spreads(original, ends, 72000),
                         {"speakerCombinedSpread": 1, "speakerEndpointSpread": 1})
        with self.assertRaises(screen.ScreenError):
            screen.endpoint_spreads(original, ends, 120000)
        original["windows"].append({"embedding": [-1.0, 0.0]})
        self.assertEqual(screen.endpoint_spreads(original, ends, 120000),
                         {"speakerCombinedSpread": 2, "speakerEndpointSpread": 1})
        for bad in (ends[:1], [[1.0], [1.0]], [ends[0], [float("nan"), 1.0]], [ends[0], [0.0, 0.0]]):
            with self.assertRaises(screen.ScreenError):
                screen.endpoint_spreads(original, bad, 120000)

    def test_endpoint_cache_replay_checks_original_and_each_exact_slice(self):
        from qc import runtime, store

        pcm = b"\x01\x02" * 48000 + b"\x03\x04" * 24000
        data = self.wav(pcm)
        receipt = {"frames": 72000, "pcm": hashlib.sha256(pcm).hexdigest()}
        rows = {"key": {"outcome": "generated", "wav": "source.wav", "parity": receipt}}
        scores = {"key": {}}
        plan = {"planSHA256": "a" * 64, "takes": [{"takeID": "key", "text": "fixture", "language": "english"}]}
        model = {"id": screen.SPEAKER_MODEL, "kind": "speaker"}
        vectors = {}
        for wav, vector in zip([data, *screen.parity.speaker_ends(data, receipt)], [[1, 0], [0, 1], [1, 0]]):
            vectors[hashlib.sha256(wav).hexdigest()] = {"outputs": {"whole": vector, "windows": [{"embedding": vector}],
                                                                   "hopSeconds": 1, "windowSeconds": 4}}

        def read(_, model_id, sha, variant, runner):
            self.assertEqual((model_id, runner), (model["id"], "test"))
            self.assertIsNotNone(variant)
            return vectors.get(sha)

        with tempfile.TemporaryDirectory() as temp, mock.patch.object(store, "read_result", side_effect=read), \
                mock.patch.object(runtime, "run_runner") as run:
            folder = Path(temp)
            (folder / "source.wav").write_bytes(data)
            run.return_value = runtime.RunnerReport(model["id"], "test", {"start": {}, "end": {}})
            args = (folder, plan, rows, scores, model, "test")
            screen.add_endpoint_scores(*args, run=True)
            self.assertEqual(scores["key"]["speakerEndpointSpread"], 1)
            self.assertEqual(len(run.call_args.args[1]), 2)
            self.assertTrue(all("text" not in job for job in run.call_args.args[1]))
            screen.add_endpoint_scores(*args, run=False)
            run.assert_called_once()
            scores["key"]["speakerWindowSpread"] = 0.1
            with self.assertRaises(screen.ScreenError):
                screen.add_endpoint_scores(*args, run=False)
            scores["key"].pop("speakerWindowSpread")
            first, last = sorted((folder / "speaker-ends").glob("*.wav"))
            with mock.patch.dict(vectors, {first.stem: None}), self.assertRaises(screen.ScreenError):
                screen.add_endpoint_scores(*args, run=False)
            first.write_bytes(last.read_bytes())
            with self.assertRaises(screen.ScreenError):
                screen.add_endpoint_scores(*args, run=False)

    def test_full_registered_single_population_and_distinct_seed_sets(self):
        definition = screen.load_screen("metal4-parity-single")
        original = screen.build_plan(screen.load_screen("single"), 40)
        plans = [screen.build_plan(definition, seed) for seed in (40, 41)]
        self.assertEqual(len(plans[0]["takes"]), 144)
        self.assertEqual([take["text"] for take in plans[0]["takes"]], [take["text"] for take in original["takes"]])
        self.assertTrue(screen.same_takes_other_seeds(*plans))
        for plan in plans:
            screen.require_parity_plan(definition, plan)
        with self.assertRaises(screen.ScreenError):
            screen.require_parity_plan(definition, screen.build_plan(definition, 40, ["custom-english"]))
        with self.assertRaises(screen.ScreenError):
            screen.require_parity_plan(definition, screen.build_plan(definition, 42))

    @staticmethod
    def wav(pcm: bytes, *, declared: bool = True) -> bytes:
        def chunk(name, body):
            return name + struct.pack("<I", len(body)) + body + b"\x00" * (len(body) % 2)
        info = b"AI-generated audio; generator=Vocello; engine=Qwen3-TTS; model=test; mode=clone; created=2026-12-13T22:00:00Z"
        if declared:
            info += b"; marking=AudioSeal:0x56C0"
        fmt = struct.pack("<HHIIHH", 1, 1, 24000, 48000, 2, 16)
        return chunk(b"RIFF", b"WAVE" + chunk(b"fmt ", fmt) + chunk(b"data", pcm)
                     + chunk(b"LIST", b"INFO" + chunk(b"ICMT", info + b"\x00")))

    def test_wav_is_bound_to_receipt_format_pcm_and_declaration(self):
        payload = b"\x00\x01"
        def verify(data: bytes, pcm: bytes = payload):
            return screen.parity.verify_wav(data, file_digest=hashlib.sha256(data).hexdigest(),
                                            pcm_digest=hashlib.sha256(pcm).hexdigest(), model="test", mode="clone")
        self.assertEqual(verify(self.wav(payload)), 1)
        for data in (self.wav(payload, declared=False), self.wav(b"ab"), self.wav(payload)[:-1],
                     self.wav(payload).replace(b"model=test", b"model=else")):
            with self.assertRaises(screen.parity.ParityError):
                verify(data)

    def test_only_creation_time_may_change_for_an_exact_score_replay(self):
        wav = self.wav(b"ab")
        self.assertTrue(screen.parity.same_scoring_audio(wav, wav))
        later = wav.replace(b"2026-12-13T22:00:00Z", b"2026-12-14T02:34:56Z")
        self.assertTrue(screen.parity.same_scoring_audio(wav, later))
        for different in [self.wav(b"ac"), later.replace(b"mode=clone", b"mode=other"),
                          later.replace(b"56C0", b"0000"), later.replace(b"Vocello", b"Another")]:
            self.assertFalse(screen.parity.same_scoring_audio(wav, different))
        for bad in (later.replace(b"created=", b"missing="), later.replace(b"02:34:56Z", b"not-a-utc"),
                    later.replace(b"02:34:56Z", b"24:00:00Z"), later.replace(b"12-14T", b"02-31T")):
            with self.assertRaises(screen.parity.ParityError):
                screen.parity.same_scoring_audio(wav, bad)

    def test_parity_rejects_changed_code_with_equal_audio_and_rechecks_its_floor(self):
        definition = screen.load_screen("metal4-parity-clone")
        switch = screen.parity.SWITCH
        context = {"schema": 1, "architecture": "arm64", "chip": "test", "osBuild": "build", "xcode": "test",
                   "screenSHA256": screen.parity.digest(definition)}
        runners = {key: "c" * 64 for key in (*screen.ASR_MODELS, screen.SPEAKER_MODEL)}

        def plan_for(_, seed):
            plan = {"screen": definition["name"], "screenVersion": 1, "mode": "clone", "variant": "speed",
                    "seedSet": seed, "voices": [], "takes": [{"takeID": "one", "voice": "s", "seed": seed}]}
            return dict(plan, planSHA256=screen.sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False)))

        def put(root, name, *, seed=40, build="a", changed=None, missing=None):
            plan = plan_for(definition, seed)
            folder = root / "arms" / name
            screen.write_json(root / "plan.json", plan)
            common = {"arm": name, "planSHA256": plan["planSHA256"]}
            screen.write_json(folder / "arm.json", dict(common, complete=True, environment={switch: "1"},
                              optimization="-O", executableSHA256=build * 64, commit=build * 40, dirtyPaths=0,
                              activeOverrideKeys=[switch], parity=context))
            pcm = struct.pack("<H", seed)
            wav = self.wav(pcm)
            (folder / "wav").mkdir(exist_ok=True)
            (folder / "wav/one.wav").write_bytes(wav)
            generated = dict(row("one", digest=hashlib.sha256(pcm).hexdigest()), seed=seed, wav="wav/one.wav",
                             finishReason="eos", generatedCodeCount=10, generationID=name)
            screen.write_json(folder / "takes.json", {"arm": name, "takes": [generated]})
            screen.write_json(folder / "scores.json", dict(common, runners=runners,
                              takesSHA256=screen.sha256_file(folder / "takes.json"), scores={"one": score(.8, .1, .2)}))
            receipt = {"seed": seed, "seedSource": "requested", "samplingPolicy": {"effectiveSeed": seed},
                       "normalizedTargetTextDigest": "a" * 64, "normalizedReferenceAudioDigest": "b" * 64,
                       "speechTokenizerDigest": "c" * 64, "modelIntegrityManifestDigest": "d" * 64, "modelID": "test"}
            notes = {"metal4Parity": "v1", "samplingSeedAgreement": "matched", "samplingObservedSeed": str(seed),
                     "metal4PrefillRows": "27", "metal4TargetTokens": "2", "metal4ReferenceFrames": "12",
                     "samplingPlannedSeed": str(seed), "samplingAlgorithmVersion": "2", "deviceClass": "fixture",
                     "deviceClassForced": "false", "inferenceBackend": "metal4",
                     "samplingWAVDigest": hashlib.sha256(wav).hexdigest()}
            for key in screen.parity.FIELDS:
                notes[f"metal4{key.title()}SHA256"] = ("e" if key == changed else "f") * 64
            if missing:
                notes.pop(missing, None)
            record = {"generationID": name, "notes": notes, "modelID": "test", "requestReceipt": receipt,
                      "mode": "clone", "finishReason": "eos", "outputMetrics": {"atomicallyPublished": True},
                      "audioQC": {"verdict": "warn", "writtenOutputVerdict": "pass"},
                      "timingsMS": {"qwen_generated_code_count": 10},
                      "summary": {"runEnvironment": {"runtimeDebugProvenance": {"activeOverrideKeys": [switch]}}}}
            log = folder / "data/diagnostics/engine/generations.jsonl"
            log.parent.mkdir(parents=True, exist_ok=True)
            log.write_text(json.dumps(record) + "\n")

        with tempfile.TemporaryDirectory() as temp, mock.patch.object(screen, "build_plan", side_effect=plan_for), \
                mock.patch.object(screen, "scoring_identities", return_value=({}, runners)), \
                mock.patch.object(screen, "BOOTSTRAP_RESAMPLES", 10), mock.patch("builtins.print"):
            first, second = Path(temp) / "first", Path(temp) / "second"
            put(first, "base")
            put(first, "repeat")
            put(second, "noise", seed=41)
            put(first, "candidate", build="b")
            command = ["compare", "--run", str(first), "--a", "base", "--b"]
            self.assertEqual(screen.main([*command, "base", "--expect", "identical"]), 2)
            self.assertEqual(screen.main([*command, "repeat", "--expect", "identical"]), 0)
            self.assertEqual(screen.main([*command, "noise", "--b-run", str(second), "--expect", "noise"]), 0)
            floor = first / "compare-base-vs-noise.json"
            compare = [*command, "candidate", "--rule", "transparent", "--repeat", "repeat",
                       "--floor", str(floor), "--noise-run", str(second)]
            output = first / "compare-base-vs-candidate.json"
            self.assertEqual(screen.main(compare), 0)
            self.assertEqual(screen.read_json(output)["verdict"], "MATCH")
            self.assertEqual(screen.read_json(output)["summary"]["fastQCWarned"], {"a": 1, "b": 1})
            # Long-form runner, segmentation disabled. The retained file has no Fast QC block.
            retained = screen.read_json(first / "arms/base/takes.json")["takes"][0]
            retained.pop("fastQC")
            screen.parity.bind(first / "arms/base", plan_for(definition, 40), {"one": retained})
            self.assertEqual(retained["fastQC"]["verdict"], "warn")
            self.assertNotIn("trailingSilenceMS", retained["fastQC"])
            deliveries: list[dict] = []
            screen.arm_view(first, "base", plan_for(definition, 40), read_scores=False, on_delivery=deliveries.append)
            self.assertEqual([entry["generationID"] for entry in deliveries], ["base"])
            proof = screen.read_json(floor)
            self.assertEqual(proof["summary"]["fastQCWarned"], {"a": 1, "b": 1})
            proof["summary"]["fastQCWarned"] = {"a": 0, "b": 0}
            screen.write_json(floor, proof)
            self.assertEqual(screen.main(compare), 2, "Rebuild stale warning totals from retained evidence")
            self.assertEqual(screen.main([*command, "noise", "--b-run", str(second), "--expect", "noise"]), 0)
            folder = first / "arms" / "candidate"
            fast = [*compare, "--reuse-exact-scores"]
            self.assertEqual(screen.main(fast), 2, "Never hide an existing candidate score file")
            self.assertEqual(screen.main([*command, "repeat", "--expect", "identical", "--reuse-exact-scores"]), 2)
            cached = ({"one": score(.8, .1, .2)}, {}, runners)
            with mock.patch.object(screen, "scoring_inputs", return_value=[]), \
                    mock.patch.object(screen, "cached_scores", return_value=cached) as replay:
                scores_file = folder / "scores.json"
                original = scores_file.read_bytes()
                scores_file.unlink()
                self.assertEqual(screen.main(fast), 0)
                report = screen.read_json(output)
                self.assertEqual(report["verdict"], "MATCH")
                self.assertEqual(report["scoreReuse"], {"sourceArm": "base", "verifiedWAVs": 1,
                                 "allowedDifference": "ICMT.created", "freshEvaluatorRun": False})
                self.assertFalse(scores_file.exists())
                self.assertFalse((folder / "qc-takes.json").exists())
                replay.return_value = ({"one": score(.7, .1, .2)}, {}, runners)
                self.assertEqual(screen.main(fast), 2, "Changed cached results invalidate replay")
                replay.return_value = (cached[0], {}, {"wrong": "identity"})
                self.assertEqual(screen.main(fast), 2)
                replay.return_value = cached
                put(first, "candidate", build="b", changed="codes")
                scores_file.unlink()
                replay.reset_mock()
                self.assertEqual(screen.main(fast), 2, "A changed code group must stop before score replay")
                replay.assert_not_called()
                put(first, "candidate", build="b")
                self.assertEqual(scores_file.read_bytes(), original)
            log = folder / "data/diagnostics/engine/generations.jsonl"
            screen.parity.preserve_records(folder, 48)
            record = log.read_bytes()
            screen.parity.preserve_records(folder, 49)
            self.assertFalse(log.exists())
            self.assertEqual(screen.main(compare), 0)
            log.write_bytes(record)
            self.assertEqual(screen.main(compare), 2)
            with self.assertRaises(screen.parity.ParityError):
                screen.parity.preserve_records(folder, 49)
            log.with_name("generations-panel-48.jsonl").unlink()
            for stage in screen.parity.FIELDS:
                put(first, "candidate", build="b", changed=stage)
                self.assertEqual(screen.main(compare), 1)
                result = screen.read_json(output)
                self.assertEqual((result["verdict"], result["firstDifferences"]), ("REJECT", {stage: 1}))
            put(first, "candidate", build="b", missing="metal4CodesSHA256")
            self.assertEqual(screen.main(compare), 2)
            with self.assertRaises(screen.parity.ParityError):
                screen.arm_view(first, "candidate", plan_for(definition, 40), on_delivery=deliveries.append)
            self.assertEqual(len(deliveries), 1, "Never count an unverified delivery")
            put(first, "candidate", build="b", missing="metal4PrefillRows")
            self.assertEqual(screen.main(compare), 2)
            put(first, "candidate", build="b")
            put(first, "repeat", changed="decoder")
            self.assertEqual(screen.main(compare), 2)
            put(first, "repeat")
            proof = screen.read_json(floor)
            proof["summary"]["metrics"]["speakerSimilarity"]["interval95"] = [-.01, .01]
            screen.write_json(floor, proof)
            self.assertEqual(screen.main(compare), 2)
            noisy = second / "arms/noise/scores.json"
            data = screen.read_json(noisy)
            data["scores"]["one"]["speakerSimilarity"] = 0.1
            screen.write_json(noisy, data)
            self.assertEqual(screen.main([*command, "noise", "--b-run", str(second), "--expect", "noise"]), 1)
            self.assertFalse(screen.read_json(floor)["floorCheck"]["passed"])
            self.assertEqual(screen.main(compare), 1)
            self.assertEqual(screen.read_json(output)["verdict"], "INCONCLUSIVE")
            data["scores"]["one"]["errorRate"].pop(WHISPER)
            screen.write_json(noisy, data)
            self.assertEqual(screen.main(compare), 2)


class ArmTests(unittest.TestCase):
    def test_identity_rejects_swapped_and_changed_refusals_and_operational_failures(self):
        plan = plan_of(3, 1)
        a = view(plan, {"v0--s0": row("v0--s0", outcome="refused")}, {})
        b = view(plan, {"v1--s0": row("v1--s0", outcome="refused")}, {})
        self.assertFalse(screen.matching_outcomes(plan["takes"], a, b))
        self.assertTrue(screen.matching_outcomes(plan["takes"], a, a))
        b = json.loads(json.dumps(a))
        b["rows"]["v0--s0"]["reason"] = "different"
        self.assertFalse(screen.matching_outcomes(plan["takes"], a, b))
        a["rows"]["v0--s0"]["outcome"] = "failed"
        self.assertFalse(screen.matching_outcomes(plan["takes"], a, a))

    def test_screen_host_requires_a_live_lease_and_releases_on_exception(self):
        with mock.patch.object(screen.subprocess, "Popen") as popen:
            lease = popen.return_value.__enter__.return_value
            lease.stdout.readline.return_value = ""
            with self.assertRaisesRegex(screen.ScreenError, "preflight"):
                with screen.screen_host("run"):
                    self.fail("no lease")
            lease.stdout.readline.return_value = "ready"
            lease.poll.return_value = 1
            with self.assertRaisesRegex(screen.ScreenError, "lost native lock"):
                with screen.screen_host("score"):
                    pass
            lease.poll.return_value = None
            with self.assertRaisesRegex(ValueError, "test failure"):
                with screen.screen_host("cache-only"):
                    raise ValueError("test failure")
            self.assertEqual(popen.return_value.__exit__.call_count, 3)

    def test_optimized_receipt_belongs_to_this_clean_build(self):
        binary = Path("build/vocello").resolve()
        arm = {"commit": "abc", "dirtyPaths": 0, "executableSHA256": "digest"}
        receipt = {"producer": "scripts/build.sh cli-optimized", "optimization": "-O", "gitRevision": "abc",
                   "executable": binary}
        with mock.patch("lib.build_provenance.load_build_provenance", return_value=receipt) as read:
            screen.require_screen_build(binary, arm)
            self.assertEqual(arm["optimization"], "-O")
            self.assertEqual(read.call_args.kwargs["executed_sha256"], "digest")
            for change in ({"gitRevision": "other"}, {"optimization": "-Onone"}, {"executable": Path("other")}):
                read.return_value = dict(receipt, **change)
                with self.assertRaises(screen.ScreenError):
                    screen.require_screen_build(binary, arm)
            read.return_value = receipt
            with self.assertRaises(screen.ScreenError):
                screen.require_screen_build(binary, dict(arm, dirtyPaths=1))

    def test_optimized_arm_rechecks_binary_and_checkout_before_completing(self):
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(screen, "git_value") as git:
            binary = Path(temp) / "vocello"
            binary.write_bytes(b"before")
            arm = dict(commit="same", optimization="-O", executableSHA256=screen.sha256_file(binary))
            git.side_effect = ["same", ""]
            screen.verify_arm_end(arm, binary)
            for source in (["changed"], ["same", "dirty"], ["same", ""]):
                git.side_effect = source
                if source == ["same", ""]:
                    binary.write_bytes(b"after")
                with self.assertRaises(screen.ScreenError):
                    screen.verify_arm_end(arm, binary)

    def test_check_arm_membership_seed_and_scores(self):
        with tempfile.TemporaryDirectory() as temp:
            run = Path(temp)
            plan = {"planSHA256": "x", "takes": [{"takeID": "a", "seed": 8}]}
            arm = run / "arms/base"
            screen.write_json(arm / "arm.json", {"arm": "base", "planSHA256": "x", "complete": True})
            good = dict(row("a"), seed=8)
            for bad in ([], [good, good], [dict(good, seed=9)], [dict(good, takeID="other")],
                        [dict(good, pcmSHA256="")], [dict(good, outcome="other")]):
                screen.write_json(arm / "takes.json", {"arm": "base", "takes": bad})
                with self.assertRaises(screen.ScreenError):
                    screen.arm_view(run, "base", plan)
            screen.write_json(arm / "takes.json", {"arm": "base", "takes": [good]})
            proof = {"arm": "base", "planSHA256": "x", "runners": {"asr": "identity"},
                     "takesSHA256": screen.sha256_file(arm / "takes.json"), "scores": {"a": score(1, 0, 0)}}
            for bad_proof in (dict(proof, scores={}), dict(proof, takesSHA256="stale"), dict(proof, runners={})):
                screen.write_json(arm / "scores.json", bad_proof)
                with self.assertRaises(screen.ScreenError):
                    screen.arm_view(run, "base", plan)
            screen.write_json(arm / "scores.json", proof)
            self.assertEqual(screen.arm_view(run, "base", plan)["scores"], proof["scores"])

    def test_hash_screen_requires_a_real_floor_repeat_and_unchanged_controls(self):
        definition = screen.load_screen("hash-merges")
        with tempfile.TemporaryDirectory() as temp, mock.patch.object(screen, "BOOTSTRAP_RESAMPLES", 20), \
                mock.patch("builtins.print"):
            root = Path(temp)
            primary, alternate = root / "seed1", root / "seed2"

            def put(run, name, *, seed=1, build="original", altered=False, touch_controls=False):
                plan = screen.build_plan(definition, seed)
                arm = run / "arms" / name
                screen.write_json(run / "plan.json", plan)
                screen.write_json(arm / "arm.json", {"arm": name, "planSHA256": plan["planSHA256"], "complete": True,
                                                      "dirtyPaths": 0, "optimization": "-O", "environment": {},
                                                      "executableSHA256": build, "commit": build})
                takes = [dict(row(take["takeID"], digest="q" if touch_controls or (altered and take["hashRunLength"] > 1)
                                  else "p"), seed=take["seed"]) for take in plan["takes"]]
                screen.write_json(arm / "takes.json", {"arm": name, "takes": takes})
                screen.write_json(arm / "scores.json", {
                    "arm": name, "planSHA256": plan["planSHA256"], "runners": {"asr": "identity"},
                    "takesSHA256": screen.sha256_file(arm / "takes.json"),
                    "scores": {take["takeID"]: score(1, 0, 0) for take in takes}})

            put(primary, "base")
            put(primary, "repeat")
            put(alternate, "noise", seed=2, build="different")
            put(primary, "changed", build="candidate", altered=True)
            first = ["compare", "--run", str(primary), "--a", "base", "--b"]
            noise = [*first, "noise", "--expect", "noise"]
            self.assertEqual(screen.main(noise), 2)
            noise += ["--b-run", str(alternate)]
            self.assertEqual(screen.main(noise), 2)
            put(alternate, "noise", seed=2)
            self.assertEqual(screen.main(noise), 0)
            floor = primary / "compare-base-vs-noise.json"
            proof = screen.read_json(floor)
            self.assertEqual(proof["summary"]["planned"], 224)
            compare = [*first, "changed", "--rule", "hash-bpe-parity", "--floor", str(floor)]
            self.assertEqual(screen.main(compare), 2)
            compare += ["--repeat", "repeat"]
            self.assertEqual(screen.main(compare), 0)
            screen.write_json(floor, dict(proof, planSHA256="other"))
            self.assertEqual(screen.main(compare), 2)
            screen.write_json(floor, proof)
            put(primary, "changed", build="candidate", touch_controls=True)
            self.assertEqual(screen.main(compare), 1)
            self.assertEqual(screen.read_json(primary / "compare-base-vs-changed.json")["verdict"], "REJECT")
            put(primary, "repeat", altered=True)
            self.assertEqual(screen.main(compare), 2)
            screen.write_json(primary / "plan.json", dict(screen.read_json(primary / "plan.json"), seedSet=5))
            with self.assertRaises(screen.ScreenError):
                screen.checked_plan(primary / "plan.json")

    def test_an_arm_of_another_plan_or_an_unfinished_one_is_refused(self):
        with tempfile.TemporaryDirectory() as temp:
            run = Path(temp)
            for name, arm in (("done", {"planSHA256": "x", "complete": True}),
                              ("partial", {"planSHA256": "x"}), ("other", {"planSHA256": "y", "complete": True})):
                screen.write_json(run / "arms" / name / "arm.json", dict(arm, arm=name))
                screen.write_json(run / "arms" / name / "takes.json", {"arm": name, "takes": []})
            self.assertEqual(screen.arm_view(run, "done", {"planSHA256": "x", "takes": []})["rows"], {})
            for name in ("partial", "other"):
                with self.assertRaises(screen.ScreenError):
                    screen.arm_view(run, name, {"planSHA256": "x"})


if __name__ == "__main__":
    unittest.main()
