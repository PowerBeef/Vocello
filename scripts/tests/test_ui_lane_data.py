#!/usr/bin/env python3
"""Tests for scripts/lib/ui_lane_data.py, the data steps of scripts/ui_test.sh."""

from __future__ import annotations

import contextlib
import hashlib
import io
import json
import sqlite3
import sys
import tempfile
import unittest
import wave
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from lib import ui_lane_data as lane  # noqa: E402


def metadata_values(**overrides: str) -> dict[str, str]:
    values = dict.fromkeys(lane.RUN_METADATA_FIELDS, "")
    values.update(platform="macos", lane="benchmark", run_id="run-1", modes="custom,design",
                  lengths="short,long", warm="3", label="label-1", started_at="2026-10-19T00:00:00Z",
                  status="running")
    values.update(overrides)
    return values


class LaneDataCase(unittest.TestCase):
    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)

    def run_main(self, *arguments: str) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = lane.main(list(arguments))
        return status, out.getvalue(), err.getvalue()


class ArgumentCheckTests(LaneDataCase):
    def test_a_startup_parity_script_is_1_to_2000_non_nul_utf8_characters(self) -> None:
        for data in (b"hello", "é".encode() * 2000):
            lane.check_script_file(data)
        for data, message in ((b"\xff\xfe", "must be UTF-8"), (b"", "1...2000"), (b"  \n", "1...2000"),
                              (b"a\x00b", "1...2000"), (b"x" * 2001, "1...2000")):
            with self.subTest(data=data[:8]), self.assertRaisesRegex(lane.Refusal, message):
                lane.check_script_file(data)

    def test_the_matrix_takes_unique_known_modes_and_lengths_and_a_positive_warm_count(self) -> None:
        lane.check_matrix(" custom , design ", "short,medium,long", "1")
        for modes, lengths, warm, message in (
            ("custom,custom", "short", "1", "--modes"), ("custom,voice", "short", "1", "--modes"),
            ("", "short", "1", "--modes"), ("custom", "short,short", "1", "--lengths"),
            ("custom", "", "1", "--lengths"), ("custom", "short", "0", "at least 1"),
            ("custom", "short", "-x", "must be an integer"),
        ):
            with self.subTest(modes=modes, lengths=lengths, warm=warm), self.assertRaisesRegex(lane.Refusal, message):
                lane.check_matrix(modes, lengths, warm)

    def test_a_refusal_prints_the_runners_error_and_exits_1(self) -> None:
        status, stdout, stderr = self.run_main("matrix", "custom", "short", "-1")
        self.assertEqual((status, stdout, stderr), (1, "", "error: --warm must be at least 1\n"))
        script = self.directory / "script.txt"
        script.write_bytes(b"\xff")
        self.assertEqual(self.run_main("script-file", str(script))[2], "error: --script-file must be UTF-8\n")

    def test_a_wrong_argument_count_is_a_usage_error(self) -> None:
        self.assertEqual(self.run_main("matrix", "custom", "short")[0], 2)
        self.assertEqual(self.run_main("no-such-command")[0], 2)
        self.assertEqual(self.run_main()[0], 2)


class RunMetadataTests(LaneDataCase):
    def test_a_plain_run_records_its_matrix(self) -> None:
        payload = lane.run_metadata(metadata_values(), self.directory)
        self.assertEqual(payload, {
            "platform": "macos", "lane": "benchmark", "runID": "run-1", "modes": ["custom", "design"],
            "lengths": ["short", "long"], "warm": 3, "label": "label-1", "status": "running",
            "startedAt": "2026-10-19T00:00:00Z", "finishedAt": None, "exitCode": None, "schemaVersion": 2,
        })
        finished = lane.run_metadata(metadata_values(status="failed", finished_at="later", exit_code="65"),
                                     self.directory)
        self.assertEqual((finished["finishedAt"], finished["exitCode"]), ("later", 65))

    def test_focused_smoke_scenarios_narrow_the_matrix(self) -> None:
        cases: list[tuple[str, str, str, list[str]]] = [
            ("macos", "design-enrollment", "focused-smoke", ["design"]),
            ("macos", "design-reuse", "focused-smoke", ["design", "clone"]),
            ("macos", "clone-reference", "focused-smoke", ["clone"]),
            ("macos", "line-batch", "focused-smoke", ["custom"]),
            ("macos", "preview-switch", "focused-smoke", ["custom"]),
            ("macos", "saved-voices-states", "focused-smoke", []),
            ("macos", "model-update", "focused-smoke", []),
            ("ios", "background-warmup", "focused-smoke", ["clone", "custom"]),
            ("ios", "long-form", "focused-smoke", ["custom"]),
            ("ios", "record-then-play", "focused-smoke", []),
            ("ios", "studio-layout", "focused-smoke", []),
            ("ios", "update-models", "device-maintenance", []),
        ]
        for platform, scenario, evidence, modes in cases:
            with self.subTest(platform=platform, scenario=scenario):
                payload = lane.run_metadata(metadata_values(platform=platform, lane="smoke", scenario=scenario),
                                            self.directory)
                self.assertEqual((payload["scenario"], payload["evidenceClass"], payload["modes"],
                                  payload["lengths"], payload["warm"]), (scenario, evidence, modes, [], 0))

    def test_a_scenario_only_tags_the_runs_that_define_it(self) -> None:
        exit_run = lane.run_metadata(metadata_values(platform="ios", lane="smoke", scenario="foreground-exit"),
                                     self.directory)
        self.assertEqual((exit_run["scenario"], exit_run["evidenceClass"], exit_run["warm"]),
                         ("foreground-exit", "focused-smoke", 3))
        other = lane.run_metadata(metadata_values(platform="macos", lane="smoke", scenario="anything"),
                                  self.directory)
        self.assertEqual((other["scenario"], other["modes"]), ("anything", ["custom", "design"]))
        benchmark = lane.run_metadata(metadata_values(platform="ios", scenario="long-form"), self.directory)
        self.assertNotIn("scenario", benchmark)

    def test_marketing_and_history_runs_carry_their_evidence_class(self) -> None:
        marketing = lane.run_metadata(metadata_values(lane="marketing", scenario="hero"), self.directory)
        self.assertEqual((marketing["evidenceClass"], marketing["scenario"], marketing["warm"],
                          marketing["lengths"], marketing["modes"]),
                         ("marketing-assets", "hero", 0, [], ["custom", "design"]))
        history = lane.run_metadata(metadata_values(scenario="history-transcript"), self.directory)
        self.assertEqual((history["evidenceClass"], history["modes"]), ("read-only-history-observation", []))

    def test_control_audit_and_resume_fields(self) -> None:
        payload = lane.run_metadata(metadata_values(
            audit_source_id="fp", control_scenario="all", control_resume_take_start="12",
            control_take_limit="40", control_resume="prior-run", control_resume_run_ids="r1,r2"), self.directory)
        self.assertEqual({key: payload[key] for key in (
            "treeFingerprint", "controlAuditScenario", "controlObservationSchemaVersion", "controlEvidenceVersion",
            "controlTakeStart", "controlTakeLimit", "resumedFrom", "resumeRunIDs")},
            {"treeFingerprint": "fp", "controlAuditScenario": "all", "controlObservationSchemaVersion": 2,
             "controlEvidenceVersion": 2, "controlTakeStart": 12, "controlTakeLimit": 40,
             "resumedFrom": "prior-run", "resumeRunIDs": ["r1", "r2"]})

    def test_a_candidate_run_reads_the_identity_beside_run_json(self) -> None:
        values = metadata_values(platform="ios", lane="smoke", candidate_evidence="candidate.json")
        without = lane.run_metadata(values, self.directory)
        self.assertEqual((without["lane"], without["evidenceClass"], without["modes"], without["scenario"]),
                         ("candidate-smoke", "preinstalled-candidate-black-box", [], "navigation"))
        for row in ("modes", "long-form", "record-then-play"):
            focused = lane.run_metadata(values | {"scenario": row}, self.directory)
            self.assertEqual((focused["lane"], focused["scenario"], focused["modes"]),
                             ("candidate-smoke", row, []))
        self.assertNotIn("candidateIdentity", without)
        (self.directory / "candidate-identity.json").write_text(json.dumps({"build": "3.0 (12)"}))
        self.assertEqual(lane.run_metadata(values, self.directory)["candidateIdentity"], {"build": "3.0 (12)"})

    def test_the_command_writes_sorted_json_atomically(self) -> None:
        path = self.directory / "nested" / "run.json"
        values = metadata_values(label="-starts-with-a-dash")
        status, _, _ = self.run_main("run-metadata", str(path), *values.values())
        self.assertEqual(status, 0)
        text = path.read_text()
        self.assertEqual(json.loads(text)["label"], "-starts-with-a-dash")
        self.assertTrue(text.endswith("}\n"))
        self.assertEqual(text, json.dumps(json.loads(text), indent=2, sort_keys=True) + "\n")
        self.assertEqual([entry.name for entry in path.parent.iterdir()], ["run.json"])


class ScreenshotIndexTests(LaneDataCase):
    PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32
    UUID = "970130BD-E9FA-4C74-8EA2-2FED85F38514"

    def write_export(self, attachments: list[dict[str, Any]], files: dict[str, bytes]) -> Path:
        export = self.directory / "attachments"
        export.mkdir()
        for name, data in files.items():
            (export / name).write_bytes(data)
        manifest = [{"testIdentifier": "Suite/testJourney()", "attachments": attachments}]
        (export / "manifest.json").write_text(json.dumps(manifest))
        return export

    def test_images_are_gathered_by_name_in_time_order_and_stubs_are_skipped(self) -> None:
        export = self.write_export(
            [
                {"exportedFileName": "B.png", "suggestedHumanReadableName": f"take-french_0_{self.UUID}.png",
                 "timestamp": 20.0, "isAssociatedWithFailure": False, "deviceId": "secret-udid"},
                {"exportedFileName": "A.png", "suggestedHumanReadableName": f"take-english_0_{self.UUID}.png",
                 "timestamp": 10.0, "isAssociatedWithFailure": False},
                {"exportedFileName": "C", "suggestedHumanReadableName": "Screenshot 2026-10-25 at 01.24.30 p.m.",
                 "timestamp": 30.0, "isAssociatedWithFailure": True},
                {"exportedFileName": "D.png", "suggestedHumanReadableName": "Screenshot 2026-10-25 at 01.25 p.m.",
                 "timestamp": 40.0, "isAssociatedWithFailure": True},
            ],
            {"A.png": self.PNG, "B.png": self.PNG,
             "C": b"Unexpected Error: Finished test run with pending attachment.", "D.png": self.PNG},
        )
        out = self.directory / "screenshots"

        status, stdout, _ = self.run_main("index-screenshots", str(export), str(out))

        self.assertEqual(status, 0)
        self.assertIn("3 screenshot(s) indexed", stdout)
        index = json.loads((out / "index.json").read_text())
        self.assertEqual([shot["file"] for shot in index["screenshots"]],
                         ["001-take-english.png", "002-take-french.png",
                          "003-Screenshot-2026-10-25-at-01.25-p.m.png"])
        self.assertEqual([shot["source"] for shot in index["screenshots"]], ["named", "named", "automatic"])
        self.assertEqual([shot["failure"] for shot in index["screenshots"]], [False, False, True])
        self.assertEqual(index["skippedNonImages"], 1)
        self.assertNotIn("secret-udid", (out / "index.json").read_text())
        for shot in index["screenshots"]:
            self.assertEqual((out / shot["file"]).read_bytes(), self.PNG)

    def test_runner_failure_attachments_do_not_need_an_xctest_failure_flag(self) -> None:
        names = [
            "failure--[VocelloiOSSmokeUITests testWarmup]", "window-at-failure",
            "app-at-failure", "desktop-at-failure", "failure-recovery", "app-at-failure-detail",
            "failure--[demo]",
        ]
        export = self.write_export(
            [{"exportedFileName": f"{i}.png", "timestamp": i, "isAssociatedWithFailure": False,
              "suggestedHumanReadableName": f"{name}_0_{self.UUID}.png"} for i, name in enumerate(names)],
            {f"{i}.png": self.PNG for i in range(len(names))},
        )
        out = self.directory / "screenshots"
        self.assertEqual(lane.index_screenshots(export, out), len(names))
        frames = json.loads((out / "index.json").read_text())["screenshots"]
        self.assertEqual([frame["name"] for frame in frames], names)
        self.assertEqual([frame["failure"] for frame in frames], [True] * 4 + [False] * 3)
        self.assertEqual({frame["source"] for frame in frames}, {"named"})

    def test_an_export_without_a_manifest_writes_an_empty_index(self) -> None:
        export = self.directory / "attachments"
        export.mkdir()
        out = self.directory / "screenshots"
        self.assertEqual(lane.index_screenshots(export, out), 0)
        self.assertEqual(json.loads((out / "index.json").read_text())["screenshots"], [])


class DesignReuseSummaryTests(LaneDataCase):
    def setUp(self) -> None:
        super().setUp()
        profile = self.directory / "design-reuse-profile"
        self.design = profile / "takes/VoiceDesign/one.wav"
        self.clone = profile / "takes/Clones/two.wav"
        self.saved = profile / "voices/test.wav"
        self.saved.parent.mkdir(parents=True)
        for i, path in enumerate((self.design, self.clone), start=1):
            path.parent.mkdir(parents=True)
            with wave.open(str(path), "wb") as audio:
                audio.setparams((1, 2, 24000, 0, "NONE", ""))
                audio.writeframes(bytes([i, 0]) * (24001 * i))
        self.saved.write_bytes(self.design.read_bytes())
        self.metadata = {"generatedSourceMode": "design", "schemaVersion": 1, "transcriptSource": "audio_only"}
        self.meta = self.saved.with_suffix(".voice.json")
        self.meta.write_text(json.dumps(self.metadata))
        self.database = profile / "history.sqlite"
        self.receipts = {}
        for mode, path in [("design", self.design), ("clone", self.clone)]:
            request = {"schemaVersion": 3, "conditioningMode": "voice_design"}
            if mode == "clone":
                request.update(conditioningMode="clone_audio_only",
                               referenceAudioDigest=hashlib.sha256(self.saved.read_bytes()).hexdigest())
            self.receipts[mode] = {"request": request, "outputWAVDigest": hashlib.sha256(path.read_bytes()).hexdigest(),
                                   "schemaVersion": 1}
        self.save_history()

    def save_history(self) -> None:
        with contextlib.closing(sqlite3.connect(self.database)) as db, db:
            db.execute("CREATE TABLE IF NOT EXISTS generations(mode, audioPath, completionReceipt)")
            db.execute("DELETE FROM generations")
            db.executemany("INSERT INTO generations VALUES (?, ?, ?)",
                           [(mode, str(path), json.dumps(self.receipts[mode]))
                            for mode, path in [("design", self.design), ("clone", self.clone)]])

    def check_result(self, expected: int) -> None:
        status, out, err = self.run_main("design-reuse-summary", str(self.directory))
        self.assertEqual(status, expected, err)
        self.assertNotIn(str(self.directory), out + err)

    def test_audio_and_transcript_paths_must_agree_with_the_sidecar(self) -> None:
        self.check_result(0)
        evidence = json.loads((self.directory / "design-reuse-summary.json").read_text())
        self.assertEqual((evidence["cloneFrames"], evidence["transcriptSource"]), (48002, "audio_only"))
        self.metadata["transcriptSource"] = "automatic"
        self.meta.write_text(json.dumps(self.metadata))
        self.check_result(1)
        self.saved.with_suffix(".txt").write_bytes(b"  \n")
        self.check_result(1)
        self.saved.with_suffix(".txt").write_bytes(b"\xff")
        self.check_result(1)
        self.saved.with_suffix(".txt").write_bytes(b"x")
        self.check_result(1)
        self.receipts["clone"]["request"].update(conditioningMode="clone_transcript_backed",
                                                  referenceTranscriptDigest=hashlib.sha256(b"y").hexdigest())
        self.save_history()
        self.check_result(1)
        self.receipts["clone"]["request"]["referenceTranscriptDigest"] = hashlib.sha256(b"x").hexdigest()
        self.save_history()
        self.check_result(0)
        self.metadata["generatedSourceMode"] = "custom"
        self.meta.write_text(json.dumps(self.metadata))
        self.check_result(1)

    def test_wrong_reference_duplicate_pcm_and_redirected_paths_fail(self) -> None:
        self.saved.write_bytes(self.clone.read_bytes())
        self.check_result(1)
        self.saved.write_bytes(self.design.read_bytes())
        self.clone.write_bytes(self.clone.read_bytes()[:-2])
        self.check_result(1)
        self.clone.write_bytes(self.design.read_bytes() + b"metadata")
        # Make the Clone receipt match the new file. Only the equal PCM should reject this pair.
        self.receipts["clone"]["outputWAVDigest"] = hashlib.sha256(self.clone.read_bytes()).hexdigest()
        self.save_history()
        self.check_result(1)
        self.clone.unlink()
        self.clone.symlink_to(self.design)
        self.check_result(1)

    def test_redirected_history_and_incorrect_take_path_are_ineligible(self) -> None:
        other = self.database.with_name("other.sqlite")
        self.database.rename(other)
        self.database.symlink_to(other)
        self.check_result(1)
        self.database.unlink()
        other.rename(self.database)
        with contextlib.closing(sqlite3.connect(self.database)) as db, db:
            db.execute("UPDATE generations SET audioPath = ? WHERE mode = 'clone'", (str(self.design),))
        self.check_result(1)

    def test_stale_history_and_wrong_conditioning_cannot_pass_with_independent_wavs(self) -> None:
        self.check_result(0)
        initial = self.database.read_bytes()
        for key, value in (("referenceAudioDigest", "1" * 64), ("conditioningMode", "clone_transcript_backed"),
                           ("referenceTranscriptDigest", "2" * 64)):
            with self.subTest(key=key):
                request = self.receipts["clone"]["request"]
                original = dict(request)
                request[key] = value
                self.save_history()
                self.check_result(1)
                self.receipts["clone"]["request"] = original
        self.receipts["design"]["outputWAVDigest"] = "3" * 64
        self.save_history()
        self.check_result(1)
        self.database.write_bytes(initial)
        self.check_result(0)
        self.assertEqual(self.database.read_bytes(), initial)
        with contextlib.closing(sqlite3.connect(self.database)) as db, db:
            db.execute("INSERT INTO generations SELECT * FROM generations LIMIT 1")
        self.check_result(1)
        self.database.unlink()
        self.check_result(1)
        self.assertFalse(self.database.exists())


class VirtualMicTests(LaneDataCase):
    def test_the_fixture_is_12_seconds_of_mono_16_bit_24khz_speech_like_audio(self) -> None:
        path = self.directory / "mic.wav"
        self.assertEqual(self.run_main("virtual-mic", str(path))[0], 0)
        with wave.open(str(path), "rb") as stream:
            self.assertEqual((stream.getnchannels(), stream.getsampwidth(), stream.getframerate(),
                              stream.getnframes()), (1, 2, 24_000, 288_000))
            frames = stream.readframes(stream.getnframes())
        self.assertEqual(frames, lane.virtual_mic_frames())
        self.assertGreater(len(set(frames)), 200)


if __name__ == "__main__":
    unittest.main()
