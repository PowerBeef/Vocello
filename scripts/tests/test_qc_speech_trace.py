"""Bounded test-only decoder evidence. No model execution or external voices."""

from __future__ import annotations

import copy
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import multimodal, speech_trace as trace, store  # noqa: E402


def row(i=0):
    return {"index": i, "finish": "end_of_sequence", "samples": 3840,
            "decodedCounts": [1920, 1920], "frameEnds": [1, 2], "firstPadStep": 2,
            "codes": [[4] * 16, [2] * 16], "eos": [0, 0, 1], "entropy": [1, 1, 0],
            "teacherForced": [{"probability": float(j == 2), "rank": 3 - j,
                               "entropy": int(j != 2)} for j in range(3)],
            "tokenDigest": "a", "prefillDigest": "b", "trailingDigest": "c",
            "promptRows": 5, "targetTokens": 2, "chatTokens": 7,
            "stepZeroLogits": [0, 1], "maxAbsReplayDelta": 0, "rawReplayEqual": True,
            "prefillMS": 10, "decodeMS": 25, "mimiMS": 5}


def wav(path: Path, value=0):
    with wave.open(str(path), "wb") as stream:
        stream.setparams((1, 2, 24000, 0, "NONE", ""))
        stream.writeframes(bytes([value, 0]) * 3840)


class SpeechTraceTests(unittest.TestCase):
    def test_second_draw_uses_only_deliveries_in_the_registered_order(self):
        first = "65c476c444330a787bd12fd2e004bf0783a2c5403d3eb8d55e64980ed429c969"
        second = "e1b1c8bac4e4abf64c9c53604823ecb221f01ce6b7e3c874c659fc88f8233dcb"
        for draw, digest, delivered, order in [(0, first, {0, 5, 6}, (5,)), (1, second, {2, 3, 4, 7}, (4, 2, 3))]:
            facts = [{"outcome": "generated" if i in delivered else "refused"} for i in range(8)]
            self.assertEqual(trace._ending_requests(draw, digest, facts), order)
            with self.assertRaises(multimodal.MultimodalError):
                trace._ending_requests(1 - draw, digest, facts)
            facts[order[0]]["outcome"] = "refused"
            with self.assertRaises(multimodal.MultimodalError):
                trace._ending_requests(draw, digest, facts)

    def test_ending_draws_cannot_repeat_or_mix_with_other_trace_sources(self):
        layout = store.Layout()
        source = {"control": "one", "secondDraw": "two"}
        with patch.object(trace, "_ending_sections", return_value={}) as endings:
            trace._rebuild(layout, source)
            endings.assert_called_once_with(layout, "one", "two")
            for extra in ({"firstSections": True}, {"secondary": "x"}, {"original": "x"}, {"secondDraw": "one"}):
                with self.assertRaises(multimodal.MultimodalError):
                    trace._rebuild(layout, {**source, **extra})
            with self.assertRaises(multimodal.MultimodalError):
                trace.prepare(layout, "invalid", "one", None, None, first_sections=True, second_draw="two")

    def test_first_section_pair_never_shifts_after_refusals(self):
        december16 = "038bef9e7d69f6fea4000bf18aa832c989363dd5b5d7092f8e3979357f350c35"
        december18 = "e1b1c8bac4e4abf64c9c53604823ecb221f01ce6b7e3c874c659fc88f8233dcb"
        facts = [{"outcome": "refused" if i in (0, 1, 5, 6) else "generated"} for i in range(8)]
        self.assertEqual(trace._first_requests(december18, facts), (4, 7, 2, 3))
        for digest in ("unknown", december16):
            with self.assertRaises(multimodal.MultimodalError):
                trace._first_requests(digest, facts)
        original = facts[:1] + [{"outcome": "generated"}] * 7
        self.assertEqual(trace._first_requests(december16, original), (3, 5, 6, 7))
        with self.assertRaises(multimodal.MultimodalError):
            trace._first_requests(december18, original)

    def test_first_sections_cannot_mix_with_previous_trace_sources(self):
        layout = store.Layout()
        with patch.object(trace, "_first_sections", return_value={}) as first:
            source = {"control": "fixture", "firstSections": True}
            self.assertEqual(trace._rebuild(layout, source), {})
            first.assert_called_once_with(layout, "fixture")
            for extra in ({"secondary": "s"}, {"original": "a"}, {"followup": "b"}, {"firstSections": False}):
                with self.assertRaises(multimodal.MultimodalError):
                    trace._rebuild(layout, {**source, **extra})
            with self.assertRaises(multimodal.MultimodalError):
                trace.prepare(layout, "invalid", "ctl", "a", "b", first_sections=True)

    def test_secondary_requires_separate_complete_sources(self):
        layout = store.Layout()
        for a, b, c in (("a", "b", "s"), ("a", None, None), (None, "b", "s"), (None, None, None)):
            with self.subTest(a=a, b=b, c=c), self.assertRaises(multimodal.MultimodalError):
                trace.prepare(layout, "invalid", "c", a, b, c)
        with patch.object(trace, "_secondary", return_value={}) as secondary:
            trace._rebuild(layout, {"control": "ctl", "secondary": "run"})
            secondary.assert_called_once_with(layout, "ctl", "run")
            with self.assertRaises(multimodal.MultimodalError):
                trace._rebuild(layout, {"control": "ctl", "secondary": "run", "original": "mix"})

    def test_secondary_withholds_all_four_on_any_missing_or_different_original(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            native = folder / "native"
            native.mkdir()
            source = {"planSHA256": "synthetic", "commit": "test", "secondary": "run"}
            specs = []
            for i in range(4):
                store.write_json_atomic(native / f"trace-{i}.json", row(i))
                for stage in ("decoder", "replay", "marked"):
                    wav(native / f"{stage}-{i}.wav", i)
                specs.append({"speaker": "test", "text": "fixture", "longForm": True, "expectedSeconds": 0.16,
                              "seed": i, "cell": "korean-secondary", "parent": "refused" if i == 3 else "generated",
                              "expectedPCM": trace.screen.pcm_digest(native / f"marked-{i}.wav")})
            result, manifest = trace._capture(folder, source, specs)
            self.assertTrue(result["verifiedSaved"])
            self.assertEqual(result["withoutOriginal"], 0)
            self.assertIsNone(result["japanese"])
            self.assertEqual(len(manifest["takes"]), 4)
            endings = {"planSHA256": "synthetic", "commit": "test", "secondDraw": "two"}
            pair = [dict(t, cell="korean-ending") for t in specs]
            self.assertTrue(trace._capture(folder, endings, pair)[0]["verifiedSaved"])
            with self.assertRaises(multimodal.MultimodalError):
                trace._capture(folder, endings, pair[:2])
            pair[0]["expectedPCM"] = "mismatch"
            self.assertFalse(trace._capture(folder, endings, pair)[1])
            fresh = {"planSHA256": "synthetic", "commit": "test", "firstSections": True}
            with self.assertRaises(multimodal.MultimodalError):
                trace._capture(folder, fresh, specs)
            first = [dict(t, cell="korean-first") for t in specs]
            self.assertTrue(trace._capture(folder, fresh, first)[0]["verifiedSaved"])
            first[2]["expectedPCM"] = "changed"
            self.assertFalse(trace._capture(folder, fresh, first)[1])
            with self.assertRaises(multimodal.MultimodalError):
                trace._capture(folder, source, specs[:3])
            wav(native / "marked-3.wav", 5)
            self.assertEqual(trace._capture(folder, source, specs)[1], {})
            specs[3]["expectedPCM"] = None
            with self.assertRaises(multimodal.MultimodalError):
                trace._capture(folder, source, specs)

    def test_teacher_forcing_is_only_a_proxy_until_every_step_matches(self):
        part = {"longForm": True}
        r = row()
        result = trace._stats(r, 0, part)
        self.assertEqual(result["blocks"][0]["leadingCodes"], 2)
        self.assertEqual(result["blocks"][0]["bestRawEOSRank"], 2)
        self.assertEqual(result["finalRawEOSRank"], 1)
        self.assertEqual(result["firstPadSeconds"], 0.16)
        for key in ("entropy", "probability"):
            other = copy.deepcopy(r)
            other["teacherForced"][0][key] += 0.002
            result = trace._stats(other, 0, part)
            self.assertFalse(result["rankAvailable"])
            self.assertIsNone(result["blocks"][0]["bestRawEOSRank"])
            self.assertIsNone(result["finalRawEOSRank"])

    def test_bad_trace_is_not_an_assessment(self):
        for key, value in (("samples", 100), ("entropy", [1, 1]), ("eos", [0, 1, float("nan")]),
                           ("codes", [[0] * 16, [2048] * 16]), ("teacherForced", []),
                           ("decodedCounts", [1, 3839]), ("frameEnds", [2, 2]),
                           ("firstPadStep", None), ("maxAbsReplayDelta", 1), ("finish", "max_tokens")):
            with self.subTest(key=key), self.assertRaises(multimodal.MultimodalError):
                trace._stats(dict(row(), **{key: value}), 0, {"longForm": True})

    def test_reconstructed_source_plan_and_native_completion_digest_are_required(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp))
            folder = multimodal.session_dir(layout, "local")
            (folder / "native").mkdir(parents=True)
            plan = folder / "speech-plan.json"
            store.write_json_atomic(plan, {"takes": []})
            digest = store.sha256_file(plan)
            store.write_json_atomic(folder / "source.json", {"control": "a", "original": "b",
                                                              "followup": "c", "planSHA256": digest})
            complete = folder / "native/complete.sha256"
            with patch.object(trace, "_plan", return_value={"takes": []}) as rebind:
                complete.write_bytes(bytes.fromhex(digest))
                self.assertEqual(trace._load(layout, folder)[1], [])
                complete.write_bytes(bytes(32))
                with self.assertRaises(multimodal.MultimodalError):
                    trace._load(layout, folder)
                complete.write_bytes(bytes.fromhex(digest))
                rebind.return_value = {"takes": [1]}
                with self.assertRaises(multimodal.MultimodalError):
                    trace._load(layout, folder)

    def test_decoder_aliases_stop_and_changed_saved_wav(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            native = folder / "native"
            native.mkdir()
            source = {"planSHA256": "synthetic", "commit": "test"}
            spec = {"speaker": "test", "text": "fixture", "longForm": True, "expectedSeconds": 0.16, "seed": 1,
                    "cell": "korean-original", "expectedPCM": None}
            for i in range(2):
                store.write_json_atomic(native / f"trace-{i}.json", row(i))
                for stage in ("decoder", "replay", "marked"):
                    wav(native / f"{stage}-{i}.wav", int(stage == "marked"))
            marked = native / "marked-0.wav"
            specs = [dict(spec, expectedPCM=trace.screen.pcm_digest(marked)), dict(spec, cell="korean-stopped")]
            with patch.object(trace, "_japanese_groups", return_value={}):
                capture, manifest = trace._capture(folder, source, specs)
                self.assertEqual([t["takeID"] for t in manifest["takes"]],
                                 ["decoder-0", "marked-0", "decoder-1", "marked-1"])
                self.assertIsNone(capture["rows"][1]["markedReproduced"])
                self.assertEqual(capture["reproduced"], 1)
                wav(marked, 2)
                changed, empty = trace._capture(folder, source, specs)
                self.assertFalse(changed["verifiedSaved"])
                self.assertEqual(empty, {})
                self.assertIsNone(changed["japanese"])
                marked.unlink()
                marked.symlink_to(native / "marked-1.wav")
                with self.assertRaises(multimodal.MultimodalError):
                    trace._capture(folder, source, specs)

    def test_japanese_groups_keep_isolated_sentences_out_of_whole_draws(self):
        items = [(case, row()) for case in ("japanese-repeat", "whole", "length-control", "sentence-1", "sentence-2")]
        items[1][1]["codes"][1][2] = 9
        groups = trace._japanese_groups(items)
        self.assertEqual(groups["allWhole"]["n"], 2)
        self.assertEqual(groups["allWhole"]["firstDifferentGroup"], 1)
        self.assertEqual(groups["allWhole"]["distinct"]["stepZeroLogits"], 1)
        self.assertIsNone(groups["sentence-1"]["firstDifferentGroup"])
