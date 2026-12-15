"""The saved-section crossover is a paired diagnosis. Keep its ordering and failures."""

from __future__ import annotations

import copy
import hashlib
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_rejoin as rejoin, long_form_spans, project_evidence, store  # noqa: E402


class RejoinTests(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.root = Path(work.name).resolve()
        self.native = self.root / "native"
        self.native.mkdir()

    def test_only_same_ordinal_complete_pairs_on_the_same_build(self):
        def arm(outcomes):
            return {"receipts": {"commit": "a", "executableSHA256": "b"},
                    "projects": [{"ordinal": i, "outcome": o} for i, o in enumerate(outcomes)]}
        data = {"blocks": {"control": arm(["generated", "refused", "generated", "generated"]),
                           "noise": arm(["refused", "generated", "generated", "generated"])}}
        self.assertEqual(rejoin._paired_ordinals(data), [2, 3])
        for change in ({"ordinal": 3}, {"outcome": "failed"}):
            other = copy.deepcopy(data)
            other["blocks"]["control"]["projects"][2].update(change)
            with self.assertRaises(ValueError):
                rejoin._paired_ordinals(other)
        data["blocks"]["noise"]["receipts"]["executableSHA256"] = "c"
        with self.assertRaises(ValueError):
            rejoin._paired_ordinals(data)

    def test_both_native_files_and_exact_orders_are_bound_before_scoring(self):
        expected = {"pairs": [{}], "sourceSHA256": "source"}
        plan = dict(expected, commit="one")
        rows = [{"name": "join-0-" + order, "verdict": "warn"} for order in ("0-0", "1-1", "0-1", "1-0")]
        def write(chosen, bind=True):
            a, b = json.dumps(plan).encode(), json.dumps(chosen).encode()
            (self.root / "rejoin.json").write_bytes(a)
            (self.native / "joins.json").write_bytes(b)
            if bind:
                (self.native / "complete.sha256").write_bytes(hashlib.sha256(a).digest() + hashlib.sha256(b).digest())
        write(rows)
        self.assertEqual(rejoin._load(self.root, expected), (plan, rows))
        for other in (rows[:-1], rows[::-1], rows[:3] + [rows[2]]):
            write(other)
            with self.assertRaises(ValueError):
                rejoin._load(self.root, expected)
        write(rows)
        write([dict(r, verdict="pass") for r in rows], bind=False)
        with self.assertRaises(ValueError):
            rejoin._load(self.root, expected)
        write(rows)
        with self.assertRaises(ValueError):
            rejoin._load(self.root, dict(expected, sourceSHA256="different"))
        plan["commit"] = "two"
        write(rows, bind=False)
        with self.assertRaises(ValueError):
            rejoin._load(self.root, expected)

    @staticmethod
    def _wav(path, samples):
        def chunk(tag, body):
            return tag + struct.pack("<I", len(body)) + body + b"\0" * (len(body) % 2)
        comment = (b"AI-generated audio; generator=Vocello; engine=Qwen3-TTS; model=pro_custom_speed; "
                   b"mode=custom; created=2026-12-14T00:00:00Z; marking=AudioSeal:0x56C0\0")
        path.write_bytes(chunk(b"RIFF", b"WAVE" + chunk(b"fmt ", struct.pack("<HHIIHH", 1, 1, 24000, 48000, 2, 16))
                               + chunk(b"data", samples) + chunk(b"LIST", b"INFO" + chunk(b"ICMT", comment))))

    def test_join_checks_both_sources_and_maps_even_with_a_fresh_output_digest(self):
        def step(index):
            left = 7680 * index
            right = left + 480
            return {"segmentID": str(index), "boundary": ("sentence", "end_of_text")[index],
                    "intendedPauseMilliseconds": (300, 0)[index], "sourceFrameCount": 480,
                    "trimmedLeadingFrames": 0, "trimmedTrailingFrames": 0, "appliedGain": 1,
                    "verifiedNonSpeechFadeInFrames": 0, "verifiedNonSpeechFadeOutFrames": 0,
                    "contentOutputRange": {"lowerBound": left, "upperBound": right},
                    "insertedPauseOutputRange": {"lowerBound": right, "upperBound": (7680, right)[index]}}
        steps = [step(0), step(1)]
        def data(i):
            return bytes((10 + i, 1)) * 480
        def reading(arm):
            raw = {i: self.root / f"part-{arm}-{i}.wav" for i in (0, 1)}
            for j, path in raw.items():
                self._wav(path, data(arm * 2 + j))
            doc = {"plan": {"segments": steps}, "assembly": {"segments": steps}}
            saved = project_evidence.Saved(raw, doc, {"saved": [{"frames": 480}] * 2})
            wav = self.root / f"{arm}.wav"
            self._wav(wav, data(arm * 2) + bytes(2 * 7200) + data(arm * 2 + 1))
            return rejoin.Reading(wav, saved, [], "", {})
        pair = (reading(0), reading(1))
        name = "join-0-0-1"
        output = self.native / (name + ".wav")
        def join(a, b):
            self._wav(output, data(a) + bytes(2 * 7200) + data(b))
            info = {"segmentCount": 2, "segments": steps, "outputDigest": store.audio_sha256(output),
                    "schemaVersion": 1, "algorithmVersion": 3, "outputReadable": True, "sampleRate": 24000,
                    "outputFrameCount": 8160}
            return {"name": name, "assembly": info, "verdict": "warn", "warnings": ["cadence"], "algorithm": 10}
        good = join(0, 3)
        self.assertEqual(rejoin._verify_join(self.root, pair, good, 0, 1)["audio"], str(output))
        for a, b in ((0, 1), (2, 3), (3, 0)):
            with self.assertRaises(ValueError):
                rejoin._verify_join(self.root, pair, join(a, b), 0, 1)
        good = join(0, 3)
        bad = copy.deepcopy(good)
        bad["assembly"]["segments"][1]["segmentID"] = "0"
        with self.assertRaises(ValueError):
            rejoin._verify_join(self.root, pair, bad, 0, 1)
        with self.assertRaises(ValueError):
            rejoin._verify_join(self.root, pair, dict(good, verdict="skip"), 0, 1)
        moved = self.native / "other.wav"
        output.rename(moved)
        output.symlink_to(moved)
        with self.assertRaises(ValueError):
            rejoin._verify_join(self.root, pair, good, 0, 1)

    def test_zero_leading_silence_requires_exact_grid_padding_in_the_previous_pause(self):
        # The second section must start on a 320-frame boundary. Its first
        # sample is audible, so the prior pause needs 320 - (320 + 7200) % 320.
        paths = {i: self.root / f"s-{i}.wav" for i in (0, 1)}
        sound = bytes((1, 4)) * 320
        for path in paths.values():
            self._wav(path, sound)
        joined = self.root / "joined.wav"
        recipe = [{"intendedPauseMilliseconds": 300}, {"intendedPauseMilliseconds": 0}]
        def verify(extra):
            offset = 7520 + extra
            self._wav(joined, sound + bytes((7200 + extra) * 2) + sound)
            steps = [{"trimmedLeadingFrames": 0, "trimmedTrailingFrames": 0, "appliedGain": 1,
                      "verifiedNonSpeechFadeInFrames": 0, "verifiedNonSpeechFadeOutFrames": 0,
                      "contentOutputRange": {"lowerBound": start, "upperBound": start + 320},
                      "insertedPauseOutputRange": {"lowerBound": start + 320, "upperBound": end}}
                     for start, end in ((0, offset), (offset, offset + 320))]
            evidence = {"schemaVersion": 1, "algorithmVersion": 3, "sampleRate": 24000, "outputReadable": True,
                        "outputFrameCount": offset + 320, "segments": steps}
            return long_form_spans.verify_join(paths, recipe, evidence, joined, shipping_grid=True)
        self.assertEqual(verify(160)[0], (320, 7680))
        for shift in (0, 159, 161, 480):
            with self.assertRaises(ValueError):
                verify(shift)

    def test_the_final_sentence_can_be_lost_in_either_section_despite_continued_words(self):
        head, lost, tail = "가" * 36, "나" * 10, "다" * 40
        pieces = [head + "." + lost + "!", tail + "?"]
        spans = [long_form_spans.Span(pieces[0], 0, 46, 1, "x"), long_form_spans.Span(pieces[1], 46, 86, 2, "y")]
        take = {"text": " ".join(pieces), "seconds": 24.0}
        outputs = {"speaker": {"whole": [1.0, 0.0], "windows": [{"embedding": [1.0, 0.0]}] * 2},
                   "asrA": {"language": "korean", "text": head + "라" * 10 + tail},
                   "asrB": {"language": "korean", "text": head + "마" * 10 + tail}}
        result = rejoin._assess(take, spans, outputs)
        self.assertEqual(result["edits"], {"asrA": 10, "asrB": 10})
        left, right = result["sections"]
        self.assertEqual(left["alerts"][0]["sentence"], 2)
        self.assertEqual(left["last"]["unmatchedBoth"], 10)
        self.assertEqual(left["last"]["forcedDeletionBoth"], 0)
        self.assertFalse(right["alerts"])
        self.assertNotIn(head, json.dumps(result, ensure_ascii=False))
        for bad in ({"asrB": {}}, {"asrA": {"text": tail, "truncated": True}}, {"speaker": {}}):
            with self.assertRaises(ValueError):
                rejoin._assess(take, spans, {**outputs, **bad})

    def test_each_section_is_compared_to_its_actual_source_and_failures_are_counted(self):
        def row(a, b, verdict="pass"):
            return {"sections": [{"sentences": 3, "alerts": [{"sentence": n} for n in indices]} for indices in (a, b)],
                    "verdict": verdict, "targetLanguage": {"asrA": True, "asrB": True}}
        # A's first and B's second marked. In the mix, A's moves to sentence 2.
        rows = [row([1], []), row([], [2]), row([2], [2], "fail"), row([], [], "warn")]
        result = rejoin._summary(rows)
        self.assertEqual(result["sameRecording"], {"stillFlagged": 1, "onlyOriginal": 1, "onlyCrossed": 1, "neither": 9})
        self.assertEqual(result["crossed"]["fastQC"], {"fail": 1, "warn": 1})
        self.assertTrue(result["neverGates"])
        self.assertEqual(result["independentEvaluation"], "NOT_ASSESSED")
        with self.assertRaises(ValueError):
            rejoin._summary(rows[:-1])

    def test_broken_last_original_check_prevents_starting_any_runner(self):
        reading = rejoin.Reading(self.root, project_evidence.Saved({}, {}, {}), [], "", {})
        pairs = [(reading, reading)]
        with patch.object(rejoin, "_verify_join", side_effect=[{}, ValueError()]), \
                patch.object(rejoin.runtime, "run_runner") as execute:
            with self.assertRaises(ValueError):
                rejoin._score(store.Layout(), pairs, self.root, {}, [{}] * 4, fill=True)
            execute.assert_not_called()
