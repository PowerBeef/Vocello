"""The macOS smoke runner times the first join and separately proves an accepted revision.

Exercise scripts/ui_test.sh and scripts/lib/ui_lane_data.py with a synthetic, isolated profile.
"""
from __future__ import annotations

import copy
import hashlib
import json
import unittest
import wave

from shell_stubs import UIFunctionShell, quote, ui_lane_sandbox

FUNCTION = "summarize_long_form_project_if_present"


class LongFormProjectSummaryTests(unittest.TestCase):
    def setUp(self) -> None:
        self.shell = UIFunctionShell(self)
        self.run_dir = self.shell.path / "run with spaces"
        self.profile = self.run_dir / "long-form-profile"
        self.outputs = self.profile / "project-audio/CustomVoice"
        self.outputs.mkdir(parents=True)
        self.snapshot = self.profile / "timed-manifest.json"
        self.updated = self.outputs / "long_form_manifest_test.json"
        self.summary = self.run_dir / "long-form-project-summary.txt"
        self.log = self.run_dir / "xcodebuild.log"
        self.log.write_text("t = 11.00s LONGFORM_WALL_SECONDS=10.5\nLONGFORM_WALL_SECONDS=10.5\n")
        self.original = {
            "schemaVersion": 4, "manifestKind": "long_form_generation",
            "plan": {"segmentCount": 2, "planDigest": "a" * 64},
            "assembly": {"segmentCount": 2, "outputFrameCount": 21 * 24_000, "sampleRate": 24_000,
                         "outputReadable": True},
            "execution": {"segments": [
                {"index": i, "segmentID": f"segment-{i}", "generationID": f"take-{i}",
                 "generated": True, "qcPassed": True, "audioDurationSeconds": 10.5}
                for i in (1, 2)
            ]},
        }
        self.final = copy.deepcopy(self.original)
        self.final["replacements"] = [{"revision": 2, "segmentID": "segment-1", "qcPassed": True}]
        self.final["assembly"]["outputFrameCount"] = 22 * 24_000
        self.final["execution"]["segments"][0].update(generationID="replacement", audioDurationSeconds=11.5)
        self.joins = [self.outputs / f"long_form_joined_{name}.wav" for name in ("first", "second")]
        for audio, manifest in zip(self.joins, (self.original, self.final), strict=True):
            receipt = manifest["assembly"]
            with wave.open(str(audio), "wb") as output:
                output.setparams((1, 2, receipt["sampleRate"], 0, "NONE", ""))
                output.writeframes(bytes(receipt["outputFrameCount"] * 2))
            receipt["outputDigest"] = hashlib.sha256(audio.read_bytes()).hexdigest()
        self.snapshot.write_text(json.dumps(self.original))
        self.updated.write_text(json.dumps(self.final))
        self.telemetry = self.profile / "diagnostics/engine/generations.jsonl"
        self.telemetry.parent.mkdir(parents=True)

    def summarize(self, *, succeeds: bool = True) -> str:
        result = self.shell.run((FUNCTION,), f"{FUNCTION} {quote(self.run_dir)}\n")
        if not succeeds:
            self.assertNotEqual(result.returncode, 0)
            self.assertNotIn("Traceback", result.stderr)
            self.assertFalse(self.summary.exists())
            return result.stderr
        self.assertEqual(result.returncode, 0, result.stderr)
        lines = self.summary.read_text()
        self.assertEqual(result.stdout.splitlines(), ["==> " + line for line in lines.splitlines()])
        return lines

    @staticmethod
    def row(identity: str, end: int) -> dict:
        return {"generationID": identity, "layer": "engine", "outputMetrics": {"durationSeconds": 10.5},
                "summary": {"physFootprintStartMB": 90, "physFootprintEndMB": end, "physFootprintPeakMB": 140}}

    def test_original_join_is_timed_and_memory_follows_generation_ids_even_at_identical_duration(self) -> None:
        # A different take of exactly the same duration and out-of-order batch delivery.
        rows = [self.row("replacement", 130), self.row("take-2", 110), self.row("TAKE-1", 100)]
        self.telemetry.write_text("".join(json.dumps(row) + "\n" for row in rows))
        lines = self.summarize().splitlines()
        self.assertEqual(lines[0], "long-form project: 2 segments, audio 21.0s, "
                                   "wall 10.5s (Generate All to first join), project RTF 0.50")
        self.assertIn("segment  1: audio=  10.5s cumulative=   10.5s start=   90.0 end=  100.0 peak=  140.0",
                      lines[2])
        self.assertIn("segment  2: audio=", lines[3])
        self.assertIn("end=  110.0", lines[3])
        self.assertEqual(lines[-1], "  end-footprint growth first→last: +10.0 MB (+10.00% of first segment end)")
        self.assertFalse((self.run_dir / "diagnostics").exists(), "keep logs in the run profile only")

    def test_replacing_either_wav_with_same_length_audio_invalidates_the_measurement(self) -> None:
        for audio in self.joins:
            with self.subTest(path=audio.name):
                data = audio.read_bytes()
                audio.write_bytes(data[:-2] + b"\x03\x00")
                self.assertIn("joined WAV", self.summarize(succeeds=False))
                audio.write_bytes(data)

    def test_a_missing_join_incorrect_clock_rate_or_truncated_audio_cannot_pass(self) -> None:
        first = self.joins[0]
        data = first.read_bytes()
        first.unlink()
        self.assertIn("joined WAV", self.summarize(succeeds=False))
        first.write_bytes(data)
        for field, changed in (("sampleRate", 48_000), ("outputFrameCount", 505_000)):
            wrong = copy.deepcopy(self.original)
            wrong["assembly"][field] = changed
            self.snapshot.write_text(json.dumps(wrong))
            self.assertIn("joined WAV", self.summarize(succeeds=False))
        # Even a digest over the retained bytes cannot establish a complete PCM data chunk.
        first.write_bytes(data[:-4])
        self.original["assembly"]["outputDigest"] = hashlib.sha256(first.read_bytes()).hexdigest()
        self.snapshot.write_text(json.dumps(self.original))
        self.assertIn("joined WAV", self.summarize(succeeds=False))

    def test_a_redirected_or_unreadable_join_is_not_valid_evidence(self) -> None:
        first = self.joins[0]
        other = first.rename(self.run_dir / "other.wav")
        first.symlink_to(other)
        self.assertIn("regular joined WAV", self.summarize(succeeds=False))
        first.unlink()
        first.write_bytes(b"missing RIFF header")
        self.assertIn("unreadable joined WAV", self.summarize(succeeds=False))
        with wave.open(str(first), "wb") as output:
            output.setparams((2, 2, 24_000, 0, "NONE", ""))
            output.writeframes(bytes(16))
        self.assertIn("mono PCM16", self.summarize(succeeds=False))

    def test_each_revision_can_have_the_same_audio_provided_both_wavs_are_retained(self) -> None:
        self.final["assembly"] = self.original["assembly"]
        self.final["execution"]["segments"][0]["audioDurationSeconds"] = 10.5
        self.updated.write_text(json.dumps(self.final))
        self.joins[1].write_bytes(self.joins[0].read_bytes())
        self.assertIn("project RTF 0.50", self.summarize())

    def test_ambiguous_missing_or_invalid_physical_footprints_are_not_a_trend(self) -> None:
        first, second = self.row("take-1", 100), self.row("take-2", 110)
        incorrect_duration = dict(first, outputMetrics={"durationSeconds": 10.6})
        for rows in ([first], [first, second, first], [dict(first, layer="app"), second],
                     [incorrect_duration, second], [self.row("take-1", 0), second],
                     [dict(first, summary={}), second], [dict(first, summary=None), second]):
            with self.subTest(rows=rows):
                self.telemetry.write_text("".join(json.dumps(row) + "\n" for row in rows))
                text = self.summarize()
                self.assertIn("per-segment memory: unavailable", text)
                self.assertNotIn("growth", text)
                self.assertNotIn("nan", text.lower())

    def test_no_timed_manifest_never_uses_the_newest_join_or_the_debug_root(self) -> None:
        canonical = self.shell.home / "Library/Application Support/QwenVoice-Debug/outputs/CustomVoice"
        canonical.mkdir(parents=True)
        (canonical / "long_form_manifest_stale.json").write_bytes(self.snapshot.read_bytes())
        self.snapshot.unlink()
        self.assertIn("missing", self.summarize(succeeds=False))

    def test_ambiguous_failed_or_mismatched_evidence_refuses_a_summary(self) -> None:
        for key, change in (
                ("assembly", {"outputFrameCount": 0}), ("assembly", {"sampleRate": True}),
                ("assembly", {"outputReadable": False}), ("plan", {"planDigest": "b" * 64}),
                ("plan", {"segmentCount": 1}), ("execution", {"segments": []})):
            with self.subTest(key=key, change=change):
                receipt = copy.deepcopy(self.original)
                receipt[key].update(change)
                self.snapshot.write_text(json.dumps(receipt))
                self.summarize(succeeds=False)
        self.snapshot.write_text(json.dumps(self.original))
        self.updated.write_text(json.dumps(self.original))
        self.assertIn("replacement", self.summarize(succeeds=False))
        self.updated.write_text(json.dumps(self.final))
        (self.outputs / "long_form_manifest_other.json").write_text(json.dumps(self.final))
        self.assertIn("exactly one", self.summarize(succeeds=False))

    def test_missing_and_conflicting_clocks_fail_for_an_expected_long_form_run(self) -> None:
        for log in ("", "LONGFORM_WALL_SECONDS=0", "LONGFORM_WALL_SECONDS=1\nLONGFORM_WALL_SECONDS=2"):
            with self.subTest(log=log):
                self.log.write_text(log)
                self.assertIn("wall time", self.summarize(succeeds=False))

    def test_scaling_requires_a_journey_that_actually_generates_a_long_form_project(self) -> None:
        for scenario, scale, message in [
            ("long-form-recovery", "2", "needs full smoke"), ("line-batch", "4", "needs full smoke"),
            ("long-form", "1", "integer between"), ("long-form", "13", "integer between"),
            ("long-form", "18446744073709551618", "integer between"),
            ("long-form", "2", "QwenVoice.xcodeproj"), ("", "12", "QwenVoice.xcodeproj"),
        ]:
            with self.subTest(scenario=scenario, scale=scale):
                lane = ui_lane_sandbox(self)
                selected = ["--scenario", scenario] if scenario else []
                # The fixture has no Xcode project. Only valid selections reach that check.
                result = lane.run_script("macos", "smoke", *selected, "--long-form-segments", scale)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(message, result.stderr)

    def test_a_different_lane_writes_nothing_and_does_not_need_a_timer(self) -> None:
        other = self.shell.path / "other"
        other.mkdir()
        result = self.shell.run((FUNCTION,), f"{FUNCTION} {quote(other)}\n")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(list(other.iterdir()), [])

    def test_the_model_copy_is_private_and_retired_even_when_termination_fails(self) -> None:
        models = self.shell.home / "installed models"
        folder = "Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn"
        (models / folder).mkdir(parents=True)
        marker = models / folder / "install-metadata.json"
        marker.write_text("original")
        root = self.shell.path / "profile check"
        root.mkdir()
        command = f"""
out={quote(root)}
debug_models_dir() {{ echo {quote(models)}; }}
terminate_macos_app() {{ exit 42; }}
prepare_long_form_profile "$out"
copy="$out/long-form-profile/models/{folder}/install-metadata.json"
test -f "$copy"
test ! -L "$out/long-form-profile/models"
echo changed >"$copy"
if prepare_long_form_profile "$out" 2>/dev/null; then exit 24; fi
cleanup_macos_run
"""
        result = self.shell.run(("prepare_long_form_profile", "retire_long_form_models", "cleanup_macos_run"), command)
        self.assertEqual(result.returncode, 42, result.stderr)
        self.assertFalse((root / "long-form-profile/models").exists())
        self.assertEqual(marker.read_text(), "original")

    def test_design_reuse_has_all_models_and_retires_only_its_copies(self) -> None:
        root = self.shell.path / "reuse check"
        root.mkdir()
        models = self.shell.home / "installed three"
        originals = []
        for mode in ("Base", "CustomVoice", "VoiceDesign"):
            data = models / f"Qwen3-TTS-12Hz-1.7B-{mode}-hybrid-attn"
            data.mkdir(parents=True)
            (data / "receipt").write_text("original")
            originals.append(data / "receipt")
        result = self.shell.run(("prepare_design_reuse_profile", "retire_long_form_models", "cleanup_macos_run"), f"""
out={quote(root)}
debug_models_dir() {{ echo {quote(models)}; }}
terminate_macos_app() {{ return 0; }}
MAC_TAKE_MANIFEST="$out/temporary"
prepare_design_reuse_profile "$out"
for model in "$out"/design-reuse-profile/models/*; do
  basename "$model" >> "$out/staged-models"
  echo updated > "$model/receipt"
done
echo keep > "$out/design-reuse-profile/evidence"
cleanup_macos_run
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertCountEqual((root / "staged-models").read_text().splitlines(), [p.parent.name for p in originals])
        self.assertEqual([v.read_text() for v in originals], ["original"] * 3)
        self.assertFalse((root / "design-reuse-profile/models").exists())
        self.assertTrue((root / "design-reuse-profile/evidence").is_file())

    def test_design_reuse_refuses_cleanup_through_a_redirected_profile(self) -> None:
        out = self.shell.path / "redirect check"
        out.mkdir()
        elsewhere = self.shell.home / "unrelated"
        marker = elsewhere / "models" / "untouched"
        marker.parent.mkdir(parents=True)
        marker.write_text("keep")
        (out / "design-reuse-profile").symlink_to(elsewhere, target_is_directory=True)
        result = self.shell.run(("retire_long_form_models", "cleanup_macos_run"), f"""
out={quote(out)}
terminate_macos_app() {{ return 0; }}
design_reuse_models_dir="$out/design-reuse-profile/models"
MAC_TAKE_MANIFEST="$out/temporary"
cleanup_macos_run
""")
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertEqual(marker.read_text(), "keep")

    def test_the_launch_only_output_directory_cannot_fall_back_to_the_profile_default(self) -> None:
        default = self.profile / "outputs/CustomVoice"
        default.mkdir(parents=True)
        self.updated.rename(default / self.updated.name)
        self.assertIn("exactly one", self.summarize(succeeds=False))

    def test_the_model_copy_rejects_links_inside_the_installed_artifact(self) -> None:
        models = self.shell.home / "installed models"
        folder = models / "Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn"
        (folder / "nested").mkdir(parents=True)
        marker = self.shell.path / "unrelated"
        marker.write_text("original")
        (folder / "nested/metadata.json").symlink_to(marker)
        root = self.shell.path / "profile check"
        root.mkdir()
        result = self.shell.run(("prepare_long_form_profile",), f"""
debug_models_dir() {{ echo {quote(models)}; }}
prepare_long_form_profile {quote(root)}
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("nested links", result.stderr)
        self.assertEqual(list((root / "long-form-profile/models").iterdir()), [])
        self.assertEqual(marker.read_text(), "original")

    def test_retirement_refuses_to_follow_a_redirected_profile(self) -> None:
        untouched = self.shell.path / "unrelated"
        (untouched / "models").mkdir(parents=True)
        marker = untouched / "models/retain-me"
        marker.write_text("original")
        root = self.shell.path / "separate"
        root.mkdir()
        (root / "long-form-profile").symlink_to(untouched, target_is_directory=True)
        result = self.shell.run(("retire_long_form_models",), f"""
out={quote(root)}
long_form_models_dir="$out/long-form-profile/models"
retire_long_form_models
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(marker.read_text(), "original")


if __name__ == "__main__":
    unittest.main()
