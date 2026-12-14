"""Unit tests for the offline report-only multimodal audio QC complement (RF-72)."""

from __future__ import annotations

import copy
import json
import random
import shutil
import sys
import tempfile
import unittest
import wave
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "scripts"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import detectors, multimodal, multimodal_audio, multimodal_workflow, review_bridge, review_panel, review_queue, store  # noqa: E402
from qc.store import Layout  # noqa: E402


def _make_tone(seconds: float, freq: float = 220.0, rate: int = 24000, amp: float = 0.25) -> np.ndarray:
    t = np.arange(int(round(seconds * rate)), dtype=np.float64) / float(rate)
    return amp * np.sin(2.0 * np.pi * freq * t)


def _write_wav(path: Path, samples: np.ndarray, *, rate: int = 24000, channels: int = 1) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    pcm = np.clip(np.rint(samples * 32767.0), -32768, 32767).astype("<i2")
    if channels == 2:
        pcm = np.repeat(pcm[:, None], 2, axis=1).reshape(-1)
    with wave.open(str(path), "wb") as writer:
        writer.setnchannels(channels)
        writer.setsampwidth(2)
        writer.setframerate(rate)
        writer.writeframes(pcm.tobytes())
    return path


class ScoringIdentityIsolationTests(unittest.TestCase):
    def test_multimodal_modules_are_outside_qc_scoring_sources(self) -> None:
        self.assertNotIn("qc/multimodal.py", detectors.SCORING_SOURCES)
        self.assertNotIn("qc/multimodal_audio.py", detectors.SCORING_SOURCES)
        self.assertNotIn("qc/multimodal_workflow.py", detectors.SCORING_SOURCES)
        identity = detectors.scoring_identity(Layout(ROOT))
        self.assertNotIn("config/qc/multimodal-rubric-v2.json", identity["files"])
        self.assertNotIn("scripts/qc/multimodal.py", identity["files"])
        self.assertNotIn("scripts/qc/multimodal_audio.py", identity["files"])
        self.assertNotIn("scripts/qc/multimodal_workflow.py", identity["files"])

    def test_rubric_contract_is_valid_and_never_gating(self) -> None:
        rubric, digest = multimodal.load_rubric(Layout(ROOT))
        self.assertEqual(rubric["schema"], multimodal.RUBRIC_SCHEMA)
        self.assertTrue(rubric["neverGates"])
        self.assertEqual(rubric["status"], "report-only-advisory")
        self.assertEqual(len(digest), 64)
        protocol = store.read_json(ROOT / "config/qc/protocol.json")
        protocol_classes = [item["id"] for item in protocol["classes"]]
        self.assertEqual(rubric["defectClasses"], protocol_classes)


class MultimodalAudioTests(unittest.TestCase):
    def test_normalize_stereo_24k_to_mono_16k_and_stitch_timeline(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wav_a = _write_wav(root / "a.wav", _make_tone(1.2, 220.0, rate=24000), rate=24000, channels=2)
            wav_b = _write_wav(root / "b.wav", _make_tone(0.8, 330.0, rate=16000), rate=16000, channels=1)
            sa = multimodal_audio.load_normalized_16k(wav_a)
            sb = multimodal_audio.load_normalized_16k(wav_b)
            self.assertAlmostEqual(sa.size / 16000.0, 1.2, delta=0.01)
            self.assertAlmostEqual(sb.size / 16000.0, 0.8, delta=0.01)

            marker = multimodal_audio.make_marker_tone(rate=16000)
            stitched, timeline = multimodal_audio.stitch_segments([sa, sb], rate=16000, marker=marker)
            out = root / "stitched.wav"
            meta = multimodal_audio.write_wav_pcm16(out, stitched, rate=16000)
            self.assertEqual(meta["sampleRate"], 16000)
            self.assertEqual(meta["channels"], 1)
            self.assertEqual(len(timeline), 2)
            self.assertEqual(timeline[0]["startSeconds"], 0.0)
            self.assertAlmostEqual(timeline[0]["endSeconds"], 1.2, delta=0.01)
            self.assertAlmostEqual(timeline[1]["startSeconds"], 1.2 + marker.size / 16000.0, delta=0.01)

    def test_crop_and_longform_slices_and_transforms(self) -> None:
        rate = 16000
        long_audio = _make_tone(22.0, 200.0, rate=rate)
        crop, start_s, end_s = multimodal_audio.crop_window(long_audio, rate, center_s=0.4, window_s=2.5)
        self.assertEqual(start_s, 0.0)
        self.assertAlmostEqual(end_s, 2.5, delta=0.01)
        self.assertAlmostEqual(crop.size / rate, 2.5, delta=0.01)

        slices = multimodal_audio.build_longform_slices(long_audio, rate=rate)
        self.assertEqual(len(slices), 3)
        for seg in slices:
            self.assertAlmostEqual(seg.size / rate, 6.0, delta=0.01)

        shifted = multimodal_audio.apply_harmless_transform(crop, rate, "lead_silence_200ms")
        self.assertAlmostEqual((shifted.size - crop.size) / rate, 0.2, delta=0.01)
        warped = multimodal_audio.apply_clear_perturbation(crop, rate, "speed_1_4x", seed=1)
        self.assertLess(warped.size, crop.size)


class LocalReviewTests(unittest.TestCase):
    def test_signal_headroom_aliases_and_endpoints(self) -> None:
        impulse = np.zeros(24000)
        impulse[1] = 0.8
        result = multimodal_audio.resample_audio(impulse, 24000)
        self.assertEqual(len(result), 16000)
        self.assertLess(float(np.abs(result[-160:]).max()), 0.001)
        self.assertGreater(float(np.abs(result[:8]).max()), 0.4)
        high = _make_tone(1.0, 10000)
        filtered = multimodal_audio.resample_audio(high, 24000)
        self.assertLess(np.std(filtered[160:-160]), 0.001)
        with tempfile.TemporaryDirectory() as td:
            wav = _write_wav(Path(td) / "source.wav", high)
            self.assertGreater(multimodal_audio.source_signal(wav)["above8kPowerFraction"], 0.99)
        with self.assertRaises(ValueError):
            multimodal_audio.apply_harmless_transform(_make_tone(1.0, amp=0.9), 24000, "gain_plus_3db")

    def test_frame_activity_excludes_edges_and_counts_complete_windows_only(self) -> None:
        active = np.full(240, 0.1)
        def quiet(n):
            return np.zeros(240 * n)
        samples = np.concatenate([quiet(80), active, quiet(34), active, quiet(35), active,
                                  quiet(59), active, quiet(60), active, quiet(80), active[:100]])
        result = multimodal_audio.frame_activity(samples, 24000)
        self.assertEqual(result["aboveFloorSeconds"], 0.05)
        self.assertEqual(result["longestInteriorSeconds"], 0.6)
        self.assertEqual(result["interiorAtLeast350ms"], 3)
        self.assertEqual(result["interiorAtLeast600ms"], 1)
        self.assertIsNone(multimodal_audio.frame_activity(quiet(30), 24000)["interiorAtLeast350ms"])
        self.assertIsNone(multimodal_audio.frame_activity(active[:100], 24000)["aboveFloorSeconds"])
        self.assertEqual(multimodal_audio.frame_activity(np.tile(active, 2), 24000)["interiorAtLeast350ms"], 0)

    def test_scoped_pause_evidence(self) -> None:
        def scope(seconds, level: int | None = -30, phones=None):
            return review_queue.pause_scope({"pause.longest_gap_seconds": {"start": 0, "end": seconds, "value": seconds},
                                             "pause.nonspeech_level_db": {"value": level},
                                             "pause.excerpt_phones": {"value": phones}})
        self.assertEqual(scope(None), "segmentation-unavailable")
        self.assertEqual(scope(0), "no-gap")
        self.assertEqual(scope(0.399), "below-excerpt-minimum")
        self.assertEqual(scope(0.400), "required-excerpt-unavailable")
        self.assertEqual(scope(0.401, phones=0), "measured")
        self.assertEqual(scope(0.401, level=None), "level-unavailable")

    def test_full_edits_and_unavailable_evidence(self) -> None:
        self.assertEqual(review_queue.alignment_summary([], [])["status"], "unassessed")
        result = review_queue.alignment_summary(["a", "2", "c", "d"], ["a", "3"])
        self.assertEqual(result["longestOmission"], 2)
        self.assertEqual(result["substitutions"], 1)
        self.assertFalse(result["numericSequenceMatches"])
        self.assertEqual(result["fullErrorRate"], 0.75)

    def test_random_surveillance_and_budget(self) -> None:
        takes = [{"token": str(i), "audioSHA256": str(i // 2), "mode": "clone"} for i in range(100)]
        flags = {str(i): {"flags": [{"level": "warn" if i % 3 == 0 else "report-only"}]}
                 for i in range(100) if i % 3 != 2}
        def draw(limit):
            return review_queue.select(takes, flags, {}, {}, random.Random(5), limit)
        first, summary = draw(24)
        self.assertEqual(draw(24), (first, summary))
        self.assertEqual(len({r["audioSHA256"] for r in first}), 24)
        self.assertEqual(len(draw(1)[0]), 1)
        self.assertEqual(summary["uniqueAudio"], 50)
        self.assertEqual(sum(d["selected"] for d in summary["draws"] if d["reason"].startswith("random-")
                             and d["reason"] != "random-fill"), 8)
        for draw_info in summary["draws"]:
            self.assertEqual(draw_info["conditionalProbability"], draw_info["selected"] / draw_info["eligible"])
        with self.assertRaises(ValueError):
            draw(0)

    def test_windows_include_tail_and_rare_event(self) -> None:
        events = [{"start": i, "end": i + 0.2, "class": "pronunciation"} for i in range(13)]
        events.append({"start": 5, "end": 5.2, "class": "short-fragment"})
        windows = multimodal._extract_candidate_centers(None, {"events": events}, max_windows=3, duration=13, window_s=2.5)
        self.assertEqual(len(windows), 3)
        self.assertEqual(windows[-1][0], 11.75)
        self.assertIn("short-fragment", {r for _, r in windows})
        self.assertFalse(multimodal._extract_candidate_centers(None, {"events": events}, max_windows=3,
                                                              duration=2.4, window_s=2.5))


    def test_paired_attempts_preserve_refusals_and_missing_rows(self) -> None:
        left = [{"takeID": "a", "outcome": "refused"}, {"takeID": "b", "outcome": "generated"}]
        right = [{"takeID": "b", "outcome": "failed"}, {"takeID": "a", "outcome": "generated"}]
        self.assertEqual(review_bridge.paired_outcomes({"a", "b"}, left, right),
                         {"refused/generated": 1, "generated/failed": 1})
        with self.assertRaises(ValueError):
            review_bridge.paired_outcomes({"a", "b"}, left, right[:1])
        with self.assertRaises(ValueError):
            review_bridge.paired_outcomes({"a", "b"}, left, right + right)

    def test_bridge_rejects_request_drift(self) -> None:
        from unittest.mock import patch

        with patch.object(review_bridge, "requests", return_value=[]):
            with self.assertRaisesRegex(ValueError, "drift"):
                review_bridge.preflight(Layout(ROOT))

    def test_local_panel_separates_controls_and_abstentions(self) -> None:
        items = {k: {"selection": {"reason": r}, "screen": {"asr": signal}}
                 for k, r, signal in (("one", "blind-control", None), ("two", "random-qualified", "split"),
                                      ("three", "local-event", "lower"))}
        answers = [{"one": "acceptable", "two": "objectionable", "three": choice} for choice in review_panel.CHOICES]
        result = review_panel.summarize(items, answers)
        self.assertEqual(result["independentQualification"], "NOT_ASSESSED")
        self.assertEqual(result["strata"]["surveillance"]["eitherHigh"]["counts"], {"tp": 1})
        self.assertEqual(result["strata"]["surveillance"]["bothHigh"]["counts"], {"fn": 1})
        self.assertEqual(result["strata"]["controls"]["bothHigh"]["counts"], {"abstainedAcceptable": 1})
        self.assertEqual(result["strata"]["focused-or-fill"]["ratings"]["unresolved"], 1)
        self.assertEqual(result["strata"]["surveillance"]["additionalReviews"], {"objectionable": 1, "total": 1})
        self.assertIsNone(result["strata"]["controls"]["agreement"]["fleissKappa"])
        self.assertAlmostEqual(result["strata"]["focused-or-fill"]["agreement"]["fleissKappa"], -0.5)
        with self.assertRaises(ValueError):
            review_panel.summarize(items, answers[:2])

    def test_panel_agreement_includes_uncertain_votes_and_unresolved_work(self) -> None:
        items = {k: {"selection": {"reason": "split"}, "screen": {"asr": "split"}} for k in ("a", "b", "c")}
        votes = [{"a": "acceptable", "b": "objectionable", "c": vote} for vote in review_panel.CHOICES]
        report = review_panel.summarize(items, votes)["strata"]["focused-or-fill"]
        self.assertEqual(report["additionalReviews"], {"acceptable": 1, "objectionable": 1, "unresolved": 1, "total": 3})
        self.assertAlmostEqual(report["agreement"]["pairAgreement"], 2 / 3)
        self.assertAlmostEqual(report["agreement"]["fleissKappa"], (54 - 33) / (81 - 33))
        votes[0]["a"] = "other"
        with self.assertRaises(ValueError):
            review_panel.summarize(items, votes)


class PrivacyAndBlindingTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.root = Path(self._tmp.name)
        self.layout = Layout(self.root)
        (self.layout.config).mkdir(parents=True, exist_ok=True)
        shutil.copyfile(ROOT / "config/qc/multimodal-rubric-v2.json", self.layout.config / "multimodal-rubric-v2.json")
        shutil.copyfile(ROOT / "config/qc/protocol.json", self.layout.config / "protocol.json")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_privacy_guard_refuses_external_personal_and_unopted_confirm_audio(self) -> None:
        with tempfile.TemporaryDirectory() as external:
            ext_wav = _write_wav(Path(external) / "user_recording.wav", _make_tone(1.0))
            with self.assertRaises(multimodal.PrivacyBoundaryError):
                multimodal.validate_audio_source(self.layout, ext_wav)

        allowed_wav = _write_wav(self.root / "build/artifacts/sample.wav", _make_tone(1.0))
        self.assertEqual(multimodal.validate_audio_source(self.layout, allowed_wav), allowed_wav.resolve())

        with self.assertRaises(multimodal.PrivacyBoundaryError):
            multimodal.validate_audio_source(self.layout, allowed_wav, take={"privacy": "personal"})

        confirm_wav = _write_wav(self.layout.private / "confirm/confirm-1/1.wav", _make_tone(1.0))
        with self.assertRaises(multimodal.PrivacyBoundaryError):
            multimodal.validate_audio_source(self.layout, confirm_wav, allow_synthetic_confirm_batches=False)
        self.assertEqual(
            multimodal.validate_audio_source(
                self.layout, confirm_wav, take={"mode": "custom"}, allow_synthetic_confirm_batches=True
            ),
            confirm_wav.resolve(),
        )
        with self.assertRaises(multimodal.PrivacyBoundaryError):
            multimodal.validate_audio_source(
                self.layout, confirm_wav, take={"mode": "clone"}, allow_synthetic_confirm_batches=True
            )

    def test_prepare_qc_run_blinds_filenames_and_extracts_local_zooms_and_clone_pair(self) -> None:
        run_id = "test-run-1"
        run_dir = self.layout.runs / run_id
        audio = _write_wav(self.root / "build/artifacts/serena_secret_voice.wav", _make_tone(4.0, 240.0))
        ref = _write_wav(self.root / "build/cache/audio-qc-corpora/mls/ref_speaker_1591.wav", _make_tone(2.5, 180.0))
        store.write_json_atomic(run_dir / "takes.json", {
            "schema": store.TAKES_SCHEMA,
            "takes": [{
                "token": "tok-real-1",
                "takeID": "fr-0101--serena",
                "audio": str(audio),
                "audioSHA256": store.audio_sha256(audio),
                "reference": str(ref),
                "referenceSHA256": store.audio_sha256(ref),
                "language": "french",
                "mode": "clone",
                "text": "Bonjour le monde.",
            }],
        })
        store.write_json_atomic(run_dir / "events.json", {
            "schema": "vocello.qc.events/1",
            "takes": [{
                "token": "tok-real-1",
                "events": [{"class": "phonation-anomaly", "start": 1.8, "end": 2.2}],
            }],
        })
        summary = multimodal.prepare_qc_run(self.layout, run_id, session="s1", seed=42)
        self.assertEqual(summary["takes"], 1)
        self.assertEqual(summary["clonePairs"], 1)
        self.assertEqual(summary["localZooms"], 1)

        packet_text = (self.layout.private / "multimodal/s1/review-packet.json").read_text(encoding="utf-8")
        self.assertNotIn("serena", packet_text)
        self.assertNotIn("1591", packet_text)
        self.assertNotIn("tok-real-1", packet_text)
        packet = json.loads(packet_text)
        # Blind Pass 1 task must never carry the script.
        self.assertNotIn("intendedText", packet["blindTasks"][0])
        self.assertEqual(packet["auditTasks"][0]["intendedText"], "Bonjour le monde.")
        self.assertTrue(packet["auditTasks"][0]["hasReference"])
        review_panel.ballots(self.layout, "s1")
        with self.assertRaises(ValueError):
            review_panel.evaluate(self.layout, "s1")
        for path in (multimodal.session_dir(self.layout, "s1") / "ballots").glob("*.json"):
            doc = store.read_json(path)
            self.assertNotIn("intendedText", path.read_text())
            self.assertNotIn("selection", path.read_text())
            doc["items"][0]["vote"] = "acceptable"
            store.write_json_atomic(path, doc)
        self.assertEqual(review_panel.evaluate(self.layout, "s1")["independentQualification"], "NOT_ASSESSED")
        audio.write_bytes(b"drift")
        with self.assertRaisesRegex(ValueError, "changed source"):
            review_queue.plan(self.layout, run_id, 24, 0)

    def test_fidelity_requires_complete_blind_ballots_and_exact_native_pcm(self) -> None:
        recording = _write_wav(self.root / "build/artifacts/named-source.wav",
                               _make_tone(1.0, 10100), channels=2)
        plain = recording.read_bytes()
        # Synthetic ancillary chunk, absent from the opaque playback copy.
        tail = b"JUNK" + (8).to_bytes(4, "little") + b"metadata"
        original = plain[:4] + (len(plain) + len(tail) - 8).to_bytes(4, "little") + plain[8:] + tail
        recording.write_bytes(original)
        manifest = self.layout.runs / "fixture" / "takes.json"
        store.write_json_atomic(manifest, {"schema": store.TAKES_SCHEMA, "takes": [
            {"token": "opaque-source", "audio": str(recording), "audioSHA256": store.audio_sha256(recording),
             "language": "english", "text": "fixture", "mode": "custom"}]})
        multimodal.prepare_qc_run(self.layout, "fixture", session="study")
        directory = multimodal.session_dir(self.layout, "study")
        key = store.read_json(directory / "private-key.json")
        self.assertEqual(key["sampling"]["listeningSecondsPerPass"], 1.0)
        review_panel.ballots(self.layout, "study")
        folder = directory / "ballots/fidelity"
        blind = directory / "ballots"
        for slot in review_panel.RATERS:
            with self.assertRaises(ValueError):
                review_panel.fidelity(self.layout, "study", prepare=True)
            self.assertFalse(folder.exists())
            path = blind / f"{slot}.json"
            doc = store.read_json(path)
            self.assertNotIn("intendedText", doc["items"][0])
            doc["items"][0]["vote"] = "acceptable"
            store.write_json_atomic(path, doc)
        prepared = review_panel.fidelity(self.layout, "study", prepare=True)
        self.assertEqual(prepared["itemsPerRater"], 1)
        with self.assertRaises(FileExistsError):
            review_panel.fidelity(self.layout, "study", prepare=True)
        self.assertNotIn("fidelity/", (directory / "review-packet.json").read_text())
        for slot in review_panel.RATERS:
            path = folder / f"{slot}.json"
            doc = store.read_json(path)
            row = doc["items"][0]
            self.assertEqual(row["intendedText"], "fixture")
            self.assertNotIn("named-source", path.read_text())
            self.assertNotIn("acceptable", path.read_text())
            self.assertEqual((self.root / row["audio"]).read_bytes(), plain)
            row["vote"] = "faithful" if slot == "a" else "mismatch"
            store.write_json_atomic(path, doc)
        result = review_panel.fidelity(self.layout, "study", prepare=False)
        self.assertEqual(result["dimension"], "script-fidelity")
        self.assertEqual(result["independentQualification"], "NOT_ASSESSED")
        self.assertNotIn("fixture", store.canonical_json(result))
        bucket = next(iter(result["strata"].values()))
        self.assertEqual(bucket["blindByFidelity"], {"acceptable/mismatch": 1})
        self.assertEqual(bucket["ratings"]["mismatch"], 1)
        self.assertEqual(bucket["bothHigh"]["counts"]["abstainedMismatch"], 1)
        self.assertEqual(recording.read_bytes(), original)
        for path, field, value in ((blind / "a.json", "vote", "uncertain"),
                                   (folder / "b.json", "intendedText", "changed"),
                                   (folder / "c.json", "vote", "objectionable")):
            saved = store.read_json(path)
            invalid = copy.deepcopy(saved)
            invalid["items"][0][field] = value
            store.write_json_atomic(path, invalid)
            with self.assertRaises(ValueError):
                review_panel.fidelity(self.layout, "study", prepare=False)
            store.write_json_atomic(path, saved)
        playback = next((folder / "audio").glob("*.wav"))
        playback.write_bytes(original)
        with self.assertRaisesRegex(ValueError, "native playback"):
            review_panel.fidelity(self.layout, "study", prepare=False)
        playback.write_bytes(plain)
        recording.write_bytes(plain)
        with self.assertRaisesRegex(ValueError, "changed fidelity"):
            review_panel.fidelity(self.layout, "study", prepare=False)
        recording.write_bytes(original)
        store.write_json_atomic(manifest, {"takes": []})
        with self.assertRaisesRegex(ValueError, "manifest drift"):
            review_panel.fidelity(self.layout, "study", prepare=False)

    def test_unbound_or_legacy_manifests_do_not_support_fidelity(self) -> None:
        with self.assertRaisesRegex(ValueError, "bound source"):
            review_panel._source_index(self.layout, {"sourceRun": "unbound"})
        with self.assertRaisesRegex(ValueError, "manifest drift"):
            review_panel._source_index(self.layout, {"sourceRun": "..", "runManifests": {"..": "sha"}})

    def test_two_pass_keeps_controls_blind_and_tracks_unresolved_ratings(self) -> None:
        root = self.layout.root / "build/artifacts"
        for name, indexes in (("main", [0]), ("controls", [0, 1, 2])):
            rows = []
            for i in indexes:
                src = _write_wav(root / f"{name}-{i}.wav", _make_tone(0.5, 250 + 30 * i))
                rows.append({"token": f"t{i}", "audio": str(src), "audioSHA256": store.audio_sha256(src),
                             "language": "english", "text": "fixture", "control": name == "controls"})
            store.write_json_atomic(self.layout.runs / name / "takes.json", {"schema": store.TAKES_SCHEMA, "takes": rows})
        multimodal.prepare_qc_run(self.layout, "main", session="mixed", controls_run="controls", limit=3)
        review_panel.ballots(self.layout, "mixed")
        folder = multimodal.session_dir(self.layout, "mixed") / "ballots"
        for phase in ("blind", "fidelity"):
            if phase == "fidelity":
                review_panel.fidelity(self.layout, "mixed", prepare=True)
                folder = folder / "fidelity"
            for path in folder.glob("*.json"):
                doc = store.read_json(path)
                self.assertEqual(len(doc["items"]), 3)
                for row in doc["items"]:
                    self.assertNotIn("control", row)
                    self.assertNotIn("sourceRun", row)
                    row["vote"] = "uncertain" if phase == "blind" else "faithful"
                store.write_json_atomic(path, doc)
        result = review_panel.fidelity(self.layout, "mixed", prepare=False)
        self.assertEqual(result["strata"]["controls"]["blindByFidelity"], {"unresolved/faithful": 2})
        self.assertEqual(result["strata"]["surveillance"]["blindByFidelity"], {"unresolved/faithful": 1})

    def test_prepare_screen_ab_and_dual_order_reconciliation(self) -> None:
        screen = self.root / "build/artifacts/screen-1"
        wav_a = _write_wav(screen / "arms/attn/wav/t1.wav", _make_tone(2.0, 220.0))
        wav_b = _write_wav(screen / "arms/attn-io/wav/t1.wav", _make_tone(2.0, 330.0))
        wav_a2 = _write_wav(screen / "arms/attn/wav/t2.wav", _make_tone(2.0, 250.0))
        wav_b2 = _write_wav(screen / "arms/attn-io/wav/t2.wav", _make_tone(2.0, 390.0))
        store.write_json_atomic(screen / "plan.json", {
            "screen": "hybrid-test",
            "kind": "custom",
            "takes": [
                {"takeID": "t1", "language": "french", "text": "Un test."},
                {"takeID": "t2", "language": "english", "text": "Two tests."},
            ],
        })
        store.write_json_atomic(screen / "arms/attn/takes.json", {
            "takes": [
                {"takeID": "t1", "outcome": "generated", "wav": "wav/t1.wav", "pcmSHA256": store.audio_sha256(wav_a)},
                {"takeID": "t2", "outcome": "generated", "wav": "wav/t2.wav", "pcmSHA256": store.audio_sha256(wav_a2)},
            ],
        })
        store.write_json_atomic(screen / "arms/attn-io/takes.json", {
            "takes": [
                {"takeID": "t1", "outcome": "generated", "wav": "wav/t1.wav", "pcmSHA256": store.audio_sha256(wav_b)},
                {"takeID": "t2", "outcome": "generated", "wav": "wav/t2.wav", "pcmSHA256": store.audio_sha256(wav_b2)},
            ],
        })
        import quality_screen

        plan = store.read_json(screen / "plan.json")
        for row in plan["takes"]:
            row["seed"] = 40
        plan["planSHA256"] = store.sha256_text(json.dumps(plan, sort_keys=True, ensure_ascii=False))
        store.write_json_atomic(screen / "plan.json", plan)
        for name in ("attn", "attn-io"):
            path = screen / "arms" / name / "takes.json"
            doc = store.read_json(path)
            doc["arm"] = name
            for row in doc["takes"]:
                row["seed"] = 40
                row["pcmSHA256"] = quality_screen.pcm_digest(path.parent / row["wav"])
            store.write_json_atomic(path, doc)
        prep = multimodal.prepare_screen_ab(self.layout, screen, "attn", "attn-io", session="ab1", seed=7)
        self.assertEqual(prep["pairs"], 2)
        self.assertEqual(prep["pairwiseTasks"], 4)

        packet_text = (self.layout.private / "multimodal/ab1/review-packet.json").read_text(encoding="utf-8")
        self.assertNotIn("attn-io", packet_text)
        key = store.read_json(self.layout.private / "multimodal/ab1/private-key.json")

        # Pair 1: consistent win for attn-io; Pair 2: order-inconsistent (always picks clip_1 -> position bias).
        pair_ids = sorted(key["pairs"])
        verdicts_rows = []
        for otoken, ometa in key["orders"].items():
            if ometa["pairToken"] == pair_ids[0]:
                winner = "clip_1" if ometa["clip1Arm"] == "attn-io" else "clip_2"
            else:
                winner = "clip_1"  # pure first-position bias
            verdicts_rows.append({
                "taskId": f"pair-{otoken}", "orderToken": otoken, "winner": winner,
                "margin": "clear", "primaryDimension": "pronunciation", "confidence": "high",
            })
        vpath = self.layout.private / "multimodal/ab1/input-verdicts.json"
        _, _, header = multimodal.validated_session(self.layout, "ab1", partial=True)
        store.write_json_atomic(vpath, header | {"pairwise": verdicts_rows})
        report = multimodal.aggregate_session(self.layout, "ab1", vpath)
        summary = report["pairwiseSummary"]
        self.assertEqual(summary["strictWins"], 1)
        self.assertEqual(summary["orderInconsistent"], 1)
        self.assertEqual(summary["armWins"], {"attn-io": 1})
        self.assertAlmostEqual(summary["orderFlipRate"], 0.5)
        self.assertAlmostEqual(summary["positionBias"]["firstShareOfDirectional"], 0.75)

    def _complete(self, session: str) -> None:
        directory = multimodal.session_dir(self.layout, session)
        key = store.read_json(directory / "private-key.json")
        rows = store.read_json(directory / "verdicts.json")
        rubric, sha = multimodal.load_rubric(self.layout)
        packet: dict = dict(schema=multimodal.PACKET_SCHEMA, session=session, kind=key["kind"], rubricSHA256=sha,
                      targetModel=rubric["targetModel"], rubricSchema=multimodal.RUBRIC_SCHEMA, neverGates=True,
                      advisoryOnly=True, blindTasks=[], auditTasks=[], pairwiseTasks=[])
        path = _write_wav(directory / "audio/t.wav", _make_tone(0.1))
        audio = str(path.relative_to(self.root))
        for axis in multimodal.contract.AXES:
            rows.setdefault(axis, [])
        for row in rows["diction"]:
            token = row["opaqueToken"]
            rows["blind"].append({"opaqueToken": token})
            if key["kind"] == "q2-calibration":
                rows["delivery"].append({"opaqueToken": token, "overallUsability": "usable"})
        audits = {}
        for axis in multimodal.contract.AXES:
            schema = rubric["schemas"][axis]
            for row in rows[axis]:
                if axis == "pairwise":
                    token = row["orderToken"]
                    row["taskId"] = "pair-" + token
                    packet["pairwiseTasks"].append(dict(audioPath=audio, orderToken=token, taskId=row["taskId"]))
                else:
                    token = row["opaqueToken"]
                    row["taskId"] = ("blind-" if axis == "blind" else "audit-") + token
                    task = dict(audioPath=audio, opaqueToken=token, taskId=row["taskId"])
                    if axis == "blind":
                        packet["blindTasks"].append(task)
                    else:
                        audits.setdefault(token, dict(task, axes=[]))["axes"].append(axis)
                for name in schema["required"]:
                    spec = schema["properties"][name]
                    row.setdefault(name, spec["enum"][0] if "enum" in spec else
                                   {"integer": 3, "boolean": False, "array": [], "string": "private fixture"}[spec["type"]])
        packet["auditTasks"] = list(audits.values())
        multimodal.seal_packet(self.layout, packet, key)
        _, _, header = multimodal.validated_session(self.layout, session, partial=True)
        store.write_json_atomic(directory / "verdicts.json", header | rows)

    def _fixtures(self) -> None:
        # Build synthetic Q1 and Q2 sessions and verify aggregate-only output.
        q1_dir = multimodal.session_dir(self.layout, "q1-test")
        store.write_json_atomic(q1_dir / "private-key.json", {
            "session": "q1-test", "kind": "q1-controls",
            "truth": {
                "c1": {"o1": {"expected": "tie"}},
                "c2Pairs": {"p1": {"subtype": "clear_perturbation", "expectedWinner": "clean"}},
                "c2Orders": {
                    "o2": {"pairToken": "p1", "orientation": "ab", "clip1Arm": "clean", "clip2Arm": "perturbed:hard_clip"},
                    "o3": {"pairToken": "p1", "orientation": "ba", "clip1Arm": "perturbed:hard_clip", "clip2Arm": "clean"},
                },
                "c3": {"t1": {"corruption": "substituted_words"}},
                "c4": {"c1": {"sameSpeaker": True}, "c2": {"sameSpeaker": False}},
                "c5": {
                    "d1": {"subtype": "brief_mismatch", "shouldMatch": False},
                    "d2": {"subtype": "brief_match", "shouldMatch": True},
                    "d3": {"subtype": "harmless:gain_plus_3db", "shouldMatch": True},
                },
            },
        })
        store.write_json_atomic(q1_dir / "verdicts.json", {
            "schema": multimodal.VERDICTS_SCHEMA, "session": "q1-test",
            "pairwise": [
                {"orderToken": "o1", "winner": "tie", "margin": "none"},
                {"orderToken": "o2", "winner": "clip_1", "margin": "major"},
                {"orderToken": "o3", "winner": "clip_2", "margin": "major"},
            ],
            "diction": [{"opaqueToken": "t1", "contentMatch": "major_mismatch", "overallUsability": "unusable"}],
            "clone": [
                {"opaqueToken": "c1", "sameSpeaker": "yes", "overallUsability": "usable"},
                {"opaqueToken": "c2", "sameSpeaker": "no", "overallUsability": "unusable"},
            ],
            "delivery": [
                {"opaqueToken": "d1", "briefCompliance": "contradicts", "overallUsability": "unusable"},
                {"opaqueToken": "d2", "briefCompliance": "matches", "overallUsability": "usable"},
                {"opaqueToken": "d3", "briefCompliance": "matches", "overallUsability": "usable"},
            ],
        })
        q2_dir = multimodal.session_dir(self.layout, "q2-test")
        store.write_json_atomic(q2_dir / "private-key.json", {
            "session": "q2-test", "kind": "q2-calibration",
            "items": {
                "h1": {"role": "human_control", "language": "french", "humanVerdict": "acceptable"},
                "k1": {"role": "confirm", "language": "french", "humanVerdict": "objectionable"},
                "k2": {"role": "confirm", "language": "english", "humanVerdict": "acceptable"},
                "anchor": {"role": "dev_anchor", "language": "french", "humanVerdict": "objectionable"},
            },
        })
        store.write_json_atomic(q2_dir / "verdicts.json", {
            "schema": multimodal.VERDICTS_SCHEMA, "session": "q2-test",
            "diction": [
                {"opaqueToken": "h1", "overallUsability": "usable"},
                {"opaqueToken": "k1", "overallUsability": "unusable"},
                {"opaqueToken": "k2", "overallUsability": "usable"},
                {"opaqueToken": "anchor", "overallUsability": "usable"},  # excluded from held-out stats!
            ],
        })
        self._complete("q1-test")
        self._complete("q2-test")

    def test_qualification_eval_contains_no_private_text_or_paths(self) -> None:
        self._fixtures()
        out = self.root / "eval.json"
        doc = multimodal.build_qualification_eval(self.layout, q1_session="q1-test", q2_session="q2-test", output_path=out)
        self.assertEqual(doc["axisStatus"], {
            "diction": "abstain_uncalibrated",
            "delivery": "abstain_uncalibrated",
            "clone": "abstain_uncalibrated",
            "pairwise": "abstain_uncalibrated",
        })
        # Verify dev_anchor was excluded (confirmDecisiveTotal == 2, not 3).
        self.assertEqual(doc["q2"]["confirmDecisiveTotal"], 2)
        self.assertEqual(doc["q2"]["strict"]["precision"]["rate"], 1.0)
        self.assertEqual(doc["q2"]["cleanHumanFalseAlarm"]["rate"], 0.0)

        self.assertNotIn("private fixture", out.read_text())
        self.assertFalse(doc["q2"]["confirmPassed"])
        self.assertEqual(multimodal.build_qualification_eval(self.layout, q1_session="q1-test")["scope"], "controls-only")
        with self.assertRaises(ValueError):
            multimodal.build_qualification_eval(self.layout, q1_session="q1-test", model_name="another")

    def test_invalid_verdicts_fail_both_joins(self) -> None:
        self._fixtures()
        directory = multimodal.session_dir(self.layout, "q2-test")
        original = store.read_json(directory / "verdicts.json")
        for case in ("duplicate", "missing", "task", "orphan", "nested", "type", "enum",
                     "session", "kind", "packetSHA256", "rubricSHA256", "model"):
            doc = copy.deepcopy(original)
            rows = doc["diction"]
            if case == "duplicate":
                rows.append(rows[0])
            elif case == "missing":
                rows.pop(0)
            elif case == "task":
                rows[0]["taskId"] = rows[1]["taskId"]
            elif case == "orphan":
                rows[0]["opaqueToken"] = "unknown"
            elif case == "nested":
                doc["blind"][0]["audibleDefects"] = [{"severity": "mild"}]
            elif case == "type":
                rows[0]["falseStartOrStutter"] = 1
            elif case == "enum":
                rows[0]["confidence"] = "maybe"
            else:
                doc[case] = "stale"
            path = directory / "invalid.json"
            store.write_json_atomic(path, doc)
            for fn in (multimodal.aggregate_session, multimodal.evaluate_q2):
                with self.subTest(case=case, fn=fn), self.assertRaises(ValueError):
                    fn(self.layout, "q2-test", path)
        (directory / "audio/t.wav").write_bytes(b"changed")
        with self.assertRaises(ValueError):
            multimodal.evaluate_q2(self.layout, "q2-test")

    def test_control_credit_requires_correct_axis_and_both_orders(self) -> None:
        self._fixtures()
        directory = multimodal.session_dir(self.layout, "q1-test")
        path = directory / "verdicts.json"
        state = store.read_json(path)
        state["diction"][0]["contentMatch"] = "exact"
        state["delivery"][0]["briefCompliance"] = "partial"
        state["delivery"][1]["briefCompliance"] = "partial"
        state["pairwise"][0]["winner"] = "uncertain"
        state["pairwise"][2]["winner"] = "tie"
        store.write_json_atomic(path, state)
        result = multimodal.evaluate_q1(self.layout, "q1-test")
        for name in ("c1IdenticalTie", "c2ClearPerturbationWin", "c3AdversarialMismatch",
                     "c5DeliveryBriefMatch", "c5DeliveryBriefMismatch"):
            self.assertEqual(result[name]["successes"], 0)
        self.assertFalse(result["c5Passed"])
        self.assertEqual(result["orderSummary"]["oneSided"], 1)
        key = store.read_json(directory / "private-key.json")
        orders = key["truth"]["c2Orders"]
        self.assertEqual(multimodal.reconcile_pairwise_orders(orders, {})["summary"]["incompletePairs"], 1)
        answers = {token: {"winner": "uncertain"} for token in orders}
        self.assertEqual(multimodal.reconcile_pairwise_orders(orders, answers)["summary"]["abstentions"], 1)
        orders["o3"]["orientation"] = "ab"
        with self.assertRaises(ValueError):
            multimodal.seal_packet(self.layout, store.read_json(directory / "review-packet.json"), key)

    def test_borderline_and_abstentions_have_distinct_denominators(self) -> None:
        self._fixtures()
        path = multimodal.session_dir(self.layout, "q2-test") / "verdicts.json"
        state = store.read_json(path)
        state["diction"][1]["overallUsability"] = "borderline"
        state["diction"][2]["overallUsability"] = "uncertain"
        store.write_json_atomic(path, state)
        result = multimodal.evaluate_q2(self.layout, "q2-test")
        self.assertEqual(result["strict"]["fn"], 1)
        self.assertEqual(result["broad"]["tp"], 1)
        self.assertEqual(result["strict"]["abstained"], 1)
        self.assertEqual(result["strict"]["tn"], 0)
        self.assertEqual(multimodal._usable_from_judgments(None, state["diction"][0], None,
                                                         {"overallUsability": "unusable"}), "usable")

    def test_workflow_emitter_produces_isolated_read_only_script(self) -> None:
        self._fixtures()
        meta = multimodal_workflow.write_workflow_script(self.layout, "q1-test", concurrency=6)
        wf_path = Path(meta["workflowPath"])
        self.assertTrue(wf_path.is_file())
        source = wf_path.read_text(encoding="utf-8")
        self.assertIn('SESSION = "q1-test"', source)
        self.assertIn("CONCURRENCY = 6", source)
        self.assertIn('type_name="research"', source)
        self.assertNotIn("private-key.json", source)
        self.assertIn("validate_responses(PACKET", source)
        self.assertNotIn('out["taskId"] =', source)
        import ast
        compile(source, "<local-test>", "exec", flags=ast.PyCF_ALLOW_TOP_LEVEL_AWAIT)
        path = multimodal.session_dir(self.layout, "q1-test") / "verdicts.json"
        doc = store.read_json(path)
        doc["clone"].append(doc["clone"][0])
        store.write_json_atomic(path, doc)
        with self.assertRaises(ValueError):
            multimodal_workflow.render_workflow_source(self.layout, "q1-test")
        with self.assertRaises(ValueError):
            multimodal.evaluate_q1(self.layout, "q1-test")
        with self.assertRaises(multimodal.MultimodalError):
            multimodal_workflow.write_workflow_script(self.layout, "q1-test", concurrency=0)


if __name__ == "__main__":
    unittest.main()
