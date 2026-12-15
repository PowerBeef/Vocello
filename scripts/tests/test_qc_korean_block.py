"""Korean block diagnostics must preserve output failures even on overlapping batch work."""

from __future__ import annotations

import copy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_block as block, long_form_spans, multimodal, store  # noqa: E402
from qc import korean_content as content, speech_support  # noqa: E402


class AssembledContentTests(unittest.TestCase):
    def test_aborted_run_cannot_supply_cached_evidence_even_if_the_files_exist(self):
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            cache = object.__new__(content.Cache)
            cache.layout = layout
            for assessment in ({}, {"runnerFailures": [{"role": "phones", "reason": "runner-failed"}]}):
                flags = {"errors": [], "assessment": assessment}
                with mock.patch("qc.lanes._load_run", return_value=(flags, {}, {}, True, {})), \
                        self.assertRaises(multimodal.MultimodalError):
                    cache.retained("run", "korean")

    def test_exact_bytes_bound_to_a_content_range_not_an_inserted_pause(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            full, clip = home / "full.wav", home / "part.wav"
            raw = bytes([1, 2, 0, 0, 3, 4, 5, 6, 0, 0])
            with wave.open(str(full), "wb") as writer:
                writer.setparams((1, 2, 24000, 0, "NONE", ""))
                writer.writeframes(raw)
            content._slice(full, 2, 4, clip, create=True)
            content._slice(full, 2, 4, clip, create=False)
            with wave.open(str(clip), "rb") as reader:
                self.assertEqual(reader.readframes(2), raw[4:8])
            with self.assertRaises(FileExistsError):
                content._slice(full, 2, 4, clip, create=True)
            for a, b in ((1, 3), (2, 6), (0, content.MAX_FRAMES + 1), (0, 0)):
                with self.assertRaises(multimodal.MultimodalError):
                    content._slice(full, a, b, clip, create=False)
            clip.unlink()
            clip.symlink_to(full)
            with self.assertRaises(multimodal.MultimodalError):
                content._slice(full, 0, 5, clip, create=False)

    def test_support_requires_both_tracks_and_the_same_terminal_span(self):
        last = {"unmatchedBoth": 16, "units": 18}
        tracks = {"phones": {"tailSeconds": 6.0}, "phonesB": {"tailSeconds": 7.0}}
        regions = {"lastSentence": last, "lastThree": last}
        self.assertEqual(speech_support.ending(tracks, regions), "review")
        self.assertEqual(speech_support.ending({"phones": tracks["phones"]}, regions), "unavailable")
        self.assertEqual(speech_support.ending(tracks, dict(regions, lastThree=None)), "unavailable")
        self.assertEqual(speech_support.ending(tracks, dict(regions, lastThree=dict(last, units=96))), "noTrigger")
        self.assertEqual(content.content_review(dict(regions, lastThree=dict(last, units=96))), "review")
        self.assertEqual(content.content_review({"lastSentence": {"units": 10, "unmatchedBoth": 7}}), "noTrigger")
        self.assertEqual(content.content_review({"lastSentence": {"units": 18, "unmatchedBoth": 8}}), "noTrigger")
        self.assertEqual(content.content_review({"lastSentence": {"units": 16, "unmatchedBoth": 8}}), "review")
        self.assertEqual(content.content_review({"lastSentence": None}), "unavailable")


class SentenceReviewTests(unittest.TestCase):
    def test_report_counts_context_changes_and_never_treats_unavailable_as_agreement(self):
        low = {"units": 16, "unmatchedBoth": 7}
        high = {"units": 16, "unmatchedBoth": 8}
        rows = [{"arm": "noise", "ordinal": 2, "segment": 0, "id": "a",
                 "joined": [high, low, high, low], "isolated": [low, high, high, low]},
                {"arm": "noise", "ordinal": 2, "segment": 1, "id": "b",
                 "joined": [high, low], "isolated": None}]
        result = content._location_summary(rows, 5, paired=True)
        self.assertEqual(result["comparison"], {"both": 1, "onlyJoined": 1, "onlyIsolated": 1,
                                                "neither": 1, "unavailable": 2})
        self.assertEqual([(r["project"], r["section"], r["sentence"]) for r in result["alerts"]],
                         [(3, 1, 1), (3, 1, 2), (3, 1, 3), (3, 2, 1)])
        self.assertIsNone(result["alerts"][-1]["isolated"])
        self.assertEqual([result[k] for k in ("refused", "projects", "sections", "sentences")], [5, 1, 2, 6])
        self.assertTrue(result["neverGates"])
        self.assertEqual(result["independentEvaluation"], "NOT_ASSESSED")
        for changed in ([], [dict(high, units=17), low, high, low]):
            with self.assertRaises(ValueError):
                content._location_summary([dict(rows[0], isolated=changed)], 0, paired=True)

    def test_scan_and_replay_keep_all_sections_and_verify_cached_results(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            layout = store.Layout(folder)
            first, lost, last = "가" * 9, "나" * 10, "다" * 11
            spans = [long_form_spans.Span(first, 0, 9, 1, "a"),
                     long_form_spans.Span(lost + "." + last, 9, 30, 2, "b")]
            phrase = first + "." + spans[1].text
            def take(tag, text):
                path = folder / (tag + ".wav")
                path.write_bytes(tag.encode())
                return {"takeID": tag, "audio": str(path), "audioSHA256": store.audio_sha256(path),
                        "text": text, "seconds": 2.0}
            whole = take("whole", phrase)
            parts = [take(str(i), span.text) for i, span in enumerate(spans)]
            details = {"records": [{"arm": "control", "ordinal": 0, "segment": i, "digest": t["audioSHA256"],
                                   "startFrame": 0, "endFrame": 48000, "id": t["takeID"]}
                                  for i, t in enumerate(parts)]}
            def output(t, duration):
                self.assertEqual(duration, 2)
                return {k: {"text": t["text"].replace(lost, "라" * 10)} for k in ("asrA", "asrB")}
            baseline, sections = content.sentence_alignment(phrase, spans, 2, output(whole, 2))
            self.assertFalse(any(s["unmatchedBoth"] for s in sections[0]))
            self.assertEqual(sections[1][0]["unmatchedBoth"], 10)
            for i, section in enumerate(sections):
                baseline["joint"][f"{i}-lastSentence"] = section[-1]
            projects = [content._Project("control", 0, whole, spans, baseline)]
            def run(step):
                return content._sentences(layout, folder, "commit", step, details, projects, parts, 2)
            with mock.patch.object(content, "Cache") as constructor, \
                    mock.patch.object(content.models, "verify_models", return_value=[{"status": "ok"}]), \
                    mock.patch.object(content.runtime, "run_runner") as runner:
                cache = constructor.return_value
                cache.digests = {"first": "version1"}
                cache.runners = cache.evaluators = {role: {"id": role} for role in ("asrA", "asrB")}
                cache.read.side_effect = output
                runner.return_value = mock.Mock(failed=[], skipped=[], timed_out=False, exit_code=0, ran=2, cached=0)
                scan = run("scan")
                self.assertIsNone(scan["comparison"])
                self.assertEqual(len(scan["alerts"]), 1)
                self.assertFalse(scan["alerts"][0]["last"])
                self.assertEqual(scan["alerts"][0]["section"], 2)
                self.assertFalse((folder / "sentences.json").exists())
                with self.assertRaises(ValueError):
                    run("report")
                baseline["recognizers"]["asrA"]["edits"] += 1
                with self.assertRaises(ValueError):
                    run("score")
                baseline["recognizers"]["asrA"]["edits"] -= 1
                with mock.patch.dict(parts[-1], text=first), self.assertRaises(ValueError):
                    run("score")
                with mock.patch.dict(parts[-1], audio=parts[0]["audio"]), self.assertRaises(ValueError):
                    run("score")
                with mock.patch.dict(parts[-1], takeID=parts[0]["takeID"]), self.assertRaises(ValueError):
                    run("score")
                runner.assert_not_called()
                verified = run("score")
                self.assertEqual(verified["comparison"], {"both": 1, "neither": 2})
                self.assertEqual([call.args[1] for call in runner.call_args_list], [parts, parts])
                self.assertEqual(run("report"), dict(verified, runnerCounts={}))
                self.assertNotIn(first, (folder / "sentences.json").read_text())
                with self.assertRaises(ValueError):
                    run("score")
                cache.digests["first"] = "version2"
                with self.assertRaises(ValueError):
                    run("report")
                self.assertEqual(runner.call_count, 2)


class KoreanBlockTests(unittest.TestCase):
    def setUp(self):
        self.request = {"speaker": "test", "language": "korean"}
        self.span = long_form_spans.Span("ab", 0, 2, 9, "part")
        self.item = {"generationID": "id", "usedStreaming": False, "finishReason": "failed",
                     "notes": {"nativeRuntimeFailureCode": "audio.quality_rejected"},
                     "audioQC": {"writtenOutputVerdict": "fail", "flags": ["dropout: example"],
                                 "durationSeconds": 5.0, "longestSilenceMS": 2500, "longestSilenceStartMS": 1000},
                     "requestReceipt": {"language": "korean", "finalModelLanguage": "korean", "generationID": "id",
                                        "normalizedTargetTextDigest": store.sha256_text("ab"), "streaming": False,
                                        "normalizedTargetTextCharacters": 2, "retryAttempt": 0, "seed": 9,
                                        "speakerID": "test", "conditioningMode": "custom_voice",
                                        "modelIntegrityManifestDigest": "digest", "speechTokenizerDigest": "a",
                                        "modelRuntimeIdentity": {}, "samplingPolicy": {"effectiveSeed": 9}}}

    def test_rejection_requires_an_exact_request_and_failed_terminal(self):
        result = block._terminal(self.item, self.request, self.span, 1, None)
        self.assertEqual(result["categories"], ["dropout"])
        self.assertEqual(result["writtenQC"], "fail")
        self.assertNotIn("example", json.dumps(result))
        for part, key, value in (("requestReceipt", "normalizedTargetTextDigest", "x"),
                                 ("requestReceipt", "retryAttempt", 1), ("requestReceipt", "seed", 8),
                                 ("audioQC", "writtenOutputVerdict", "warn"),
                                 ("audioQC", "longestSilenceStartMS", -1),
                                 ("notes", "nativeRuntimeFailureCode", "other")):
            with self.subTest(key=key), self.assertRaises(multimodal.MultimodalError):
                item = copy.deepcopy(self.item)
                item[part][key] = value
                block._terminal(item, self.request, self.span, 1, None)

    def test_recovered_second_segment_must_link_to_its_own_generation(self):
        self.item["finishReason"] = "eos"
        self.item["audioQC"]["writtenOutputVerdict"] = "warn"
        saved = {"generationID": "ID", "effectiveSeed": "9", "durationSeconds": 5.0, "segmentID": "part"}
        self.assertEqual(block._terminal(self.item, self.request, self.span, 1, saved)["index"], 1)
        for change in ({"generationID": "first"}, {"effectiveSeed": "10"}, {"durationSeconds": 4.8}):
            with self.assertRaises(multimodal.MultimodalError):
                block._terminal(self.item, self.request, self.span, 1, saved | change)
        with self.assertRaises(multimodal.MultimodalError):
            block._terminal(self.item, self.request, self.span, 0, saved)

    def test_duplicate_terminals_and_causes_cannot_be_silently_merged(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            path = root / "data/diagnostics/engine/generations.jsonl"
            path.parent.mkdir(parents=True)
            value = json.dumps(self.item) + "\n"
            path.write_text(value)
            self.assertEqual(set(block._terminals(root)), {9})
            path.write_text(value * 2)
            with self.assertRaises(multimodal.MultimodalError):
                block._terminals(root)
