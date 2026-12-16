"""Local project diagnostics must retain all frames and keep omissions visible."""
from __future__ import annotations

from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import numpy as np

from qc import long_phones as lp, store
from qc.review_contract import MultimodalError


class DurationRejectionTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.layout = store.Layout(Path(tmp.name).resolve())
        self.cache = Mock()
        self.model = {"id": "phones.test", "runner": "qc.runners.wav2vec2_phones"}
        self.cache.evaluators = {"phonesB": self.model}
        self.cache.runners = {"phonesB": {"runnerSHA256": "r", "id": "phones.test"}}
        self.flags = {"assessment": {"runnerFailures": [{"role": "phonesB", "reason": "runner-failed"}],
                                     "execution": "error", "decision": "not-assessed", "coverage": "incomplete"},
                      "models": {"phonesB": {"id": "phones.test", "ran": 2, "failed": 1, "cached": 0,
                                            "timedOut": False, "exitCode": 1}},
                      "modelIdentities": {"phonesB": {"available": True, "results": 2, "runnerSHA256": "r",
                                                     "id": "phones.test"}}, "errors": []}
        self.takes = []
        for i in (0, 1):
            file = self.layout.private / f"{i}.wav"
            file.parent.mkdir(parents=True, exist_ok=True)
            with wave.open(str(file), "wb") as writer:
                writer.setparams((1, 2, lp.RATE, 0, "NONE", ""))
                writer.writeframes(bytes(2 * (120 * lp.RATE + i)))
            digest = store.audio_sha256(file)
            self.takes.append({"audio": str(file), "audioSHA256": digest, "language": "korean",
                               "finishReason": "eos", "mode": "custom", "cell": "long-form"})
            path = store.result_path(self.layout, "phones.test", digest)
            record = {"schema": store.RESULT_SCHEMA, "model": "phones.test", "runnerSHA256": "r",
                      "audioSHA256": digest, "durationSeconds": 120., "variantKey": None}
            if i == 0:
                record["outputs"] = {"frames": 6000, "frameSeconds": .02, "phones": [
                    {"phone": "a", "start": .04, "end": .08}], "posteriors": path.with_suffix(".npz").name}
                path.parent.mkdir(parents=True, exist_ok=True)
                path.with_suffix(".npz").touch()
            else:
                record["error"] = "audio-too-long"
            store.write_json_atomic(path, record)

    def test_one_extra_frame_and_rounded_duration_do_not_change_the_original_error(self):
        before = lp.identity(self.flags)
        self.assertEqual(lp._duration_errors(self.layout, self.cache, self.flags, self.takes), 1)
        self.assertEqual(lp.identity(self.flags), before)
        with self.assertRaises(MultimodalError):
            lp._duration_errors(self.layout, self.cache, self.flags, [self.takes[0]]*2)

    def test_other_failures_stale_or_missing_outputs_and_unexpected_runner_are_blocked(self):
        args = self.layout, self.cache, self.flags, self.takes
        for entry, edit in ((self.model, {"runner": "other"}), (self.model, {"options": {"maxSeconds": 110}}),
                            (self.flags["models"]["phonesB"], {"failed": 2}),
                            (self.flags["models"]["phonesB"], {"timedOut": True}),
                            (self.flags["assessment"], {"decision": "pass"}),
                            (self.flags["assessment"], {"runnerFailures": [{"role": "asrA", "reason": "runner-failed"}]}),
                            (self.flags, {"errors": [{}]})):
            with patch.dict(entry, edit), self.assertRaises(MultimodalError):
                lp._duration_errors(*args)
        path = store.result_path(self.layout, "phones.test", self.takes[1]["audioSHA256"])
        original = store.read_json(path)
        for change in ({"runnerSHA256": "old"}, {"error": "audio-too-short"}, {"durationSeconds": 119.},
                       {"outputs": {}}, {"audioSHA256": self.takes[0]["audioSHA256"]}):
            store.write_json_atomic(path, dict(original, **change))
            with self.assertRaises(MultimodalError):
                lp._duration_errors(*args)
        store.write_json_atomic(path, original)
        store.result_path(self.layout, "phones.test", self.takes[0]["audioSHA256"]).with_suffix(".npz").unlink()
        with self.assertRaises(MultimodalError):
            lp._duration_errors(*args)

    def test_no_diagnostic_without_the_exact_original_run_and_all_three_documents(self):
        run = "korean-projects-test"
        root = self.layout.runs / run
        docs = {}
        for name in ("flags.json", "features.json", "takes.json"):
            path = root / name
            store.write_json_atomic(path, {})
            docs[name] = store.sha256_file(path)
        path = lp.multimodal.session_dir(self.layout, "fixture") / "score.json"
        manifest = {"source": "fixture", "takes": self.takes}
        with (patch.object(lp.review_coverage, "_private_run"), patch.object(store, "load_takes", return_value=manifest),
              patch.object(lp.lanes, "_load_run", return_value=(self.flags, {}, {}, True, {}))):
            with self.assertRaises(MultimodalError):
                lp._sources(self.layout, run, self.cache)
            for wrong in ({"run": "other", "documents": docs}, {"run": run, "documents": {}}):
                store.write_json_atomic(path, wrong)
                with self.assertRaises(MultimodalError):
                    lp._sources(self.layout, run, self.cache)
            store.write_json_atomic(path, {"run": run, "documents": docs})
            self.assertEqual(lp._sources(self.layout, run, self.cache), (self.takes, docs))


class LongPhonesTests(unittest.TestCase):
    def setUp(self):
        self.total = lp.RATE * 130 + 51
        self.pauses = ((lp.RATE * 60 + 123, lp.RATE * 60 + 7323), (self.total, self.total))
        self.sections, self.joins = lp.windows(self.total, self.pauses)

    def test_each_frame_owned_once_even_with_valid_convolution_tails(self):
        values = np.arange(self.total // lp.HOP - 1)[:, None]
        def cut(w):
            self.assertLessEqual(w.end - w.start, 120 * lp.RATE)
            self.assertEqual(w.start % lp.GRID, 0)
            return values[w.start // lp.HOP:w.end // lp.HOP - 1]
        self.assertEqual(self.sections[-1].end, self.total)
        self.assertEqual(len(self.joins), 1)
        join = self.joins[0]
        self.assertLess(join.first, self.pauses[0][0])
        self.assertGreater(join.stop, self.pauses[0][1])
        chunks = [(w, cut(w)) for w in self.sections]
        np.testing.assert_array_equal(lp._combine(chunks, self.total, "phonesB"), values)
        for bad in (chunks[:-1], chunks[::-1], chunks * 2, [(self.sections[0], values[:500]), chunks[1]]):
            with self.assertRaises(MultimodalError):
                lp._combine(bad, self.total, "phonesB")

    def test_encoder_frame_counts_include_the_exact_unpadded_tail(self):
        for role, expected in (("phones", 496), ("phonesB", 499)):
            samples = 10 * lp.RATE
            self.assertEqual(lp._frames(role, samples), expected)
            self.assertEqual(lp._frames(role, samples + 119), expected)
            self.assertEqual(lp._frames(role, samples + 120), expected + 1)
            w = lp.Window(0, samples, 0, samples)
            for n in (expected - 1, expected + 1):
                with self.assertRaises(MultimodalError):
                    lp._combine([(w, np.zeros((n, 3)))], samples, role)

    def test_whole_comparator_counts_starts_once_and_rejects_truncated_tracks(self):
        window = lp.Window(0, 8 * lp.RATE, lp.RATE, 7 * lp.RATE)
        output = {"frames": 399, "frameSeconds": .02, "phones": [
            {"start": s, "end": s + .1, "phone": str(s)} for s in (0, 1, 3, 7)]}
        self.assertEqual(lp._owned_phones("phonesB", window, output), ["1", "3"])
        with self.assertRaises(MultimodalError):
            lp._owned_phones("phonesB", window, dict(output, truncated=True))
        with self.assertRaises(MultimodalError):
            lp._owned_phones("phonesB", window, dict(output, frames=398))

    def test_overlap_cannot_duplicate_a_repeated_ctc_symbol(self):
        values = np.tile([0., -4., -4.], (self.total // lp.HOP - 1, 1))
        center = self.sections[0].stop // lp.HOP
        values[center - 2:center + 2, 1] = 1
        vocab = ["<blk>", "a", "b"]
        chunks = [(w, values[w.start // lp.HOP:w.end // lp.HOP]) for w in self.sections]
        scores = lp._combine(chunks, self.total, "phonesB")
        self.assertEqual(lp._decode(scores, vocab), ["a"])
        changed = scores.copy()
        changed[center, 2] = 2
        result = lp._contrast(scores, changed, vocab)
        self.assertEqual((result["differentFrames"], result["edits"]), (1, 2))
        with self.assertRaises(MultimodalError):
            lp._contrast(scores, scores[:-1], vocab)

    def test_over_cap_unsplittable_or_unverified_boundaries_stop_the_study(self):
        for pauses in (((0, 0), self.pauses[1]), ((120 * lp.RATE, 121 * lp.RATE), self.pauses[1]),
                       ((lp.RATE * 60, lp.RATE * 60 + 5), self.pauses[1]), self.pauses[:1],
                       (self.pauses[0], (self.total - 1, self.total - 1))):
            with self.assertRaises(MultimodalError):
                lp.windows(self.total, pauses)

    def test_scoring_only_submits_new_bounded_clips_and_short_controls(self):
        with tempfile.TemporaryDirectory() as home:
            layout = store.Layout(Path(home).resolve())
            session = "safe-project"
            lp.multimodal.multimodal_root(layout).mkdir(parents=True)
            rows = [{"takeID": "long"}, {"takeID": "short"}]
            plans = [{"row": rows[i], "frames": frames, "sections": [(None, {"takeID": str(i)})],
                      "joins": [(None, {"takeID": "j" + str(i)})]} for i, frames in enumerate(
                          (self.total, 120 * lp.RATE))]
            with (patch.object(lp, "locked") as lease, patch.object(lp, "Cache") as cache,
                  patch.object(lp, "_sources", return_value=(rows, {})), patch.object(lp, "_plan", return_value=plans),
                  patch.object(lp.models, "verify_models", return_value=[{"status": "ok"}]),
                  patch.object(lp.store, "model_uses_variant", return_value=False),
                  patch.object(lp.korean_content, "_evaluate", return_value={}) as evaluate,
                  patch.object(lp, "_review", return_value={}), patch.object(lp, "_summary", return_value={}),
                  patch.object(lp, "_terminal", return_value={})):
                lease.return_value.__enter__.return_value = "a" * 40
                cache.return_value.runners = {}
                cache.return_value.digests = {}
                lp.analyze(layout, "run", session, fill=True)
                self.assertEqual([v["takeID"] for v in evaluate.call_args.args[-1]], ["short", "0", "j0", "1", "j1"])
                lp.analyze(layout, "run", session)
                evaluate.assert_called_once()
                cache.return_value.digests = {"changed": "posterior"}
                with self.assertRaises(MultimodalError):
                    lp.analyze(layout, "run", session)
                with self.assertRaises(FileExistsError):
                    lp.analyze(layout, "run", session, fill=True)

    def test_review_order_sees_only_expected_length_and_assembled_duration(self):
        def row(project, seconds, counts):
            return {"ordinal": project - 1, "segment": 0, "start": 20, "end": 20 + int(lp.RATE * seconds),
                    "joined": [{"units": n} for n in counts]}
        rows = [row(3, 2, [6, 2]), row(1, 1, [4]), row(2, 1.5, [5, 6]), row(4, 5, [3])]
        alerts = [{"project": 4, "section": 1}, {"project": 4, "section": 1}]
        for warnings in (alerts, []):
            result = lp.review_order(rows, warnings)
            self.assertTrue(result["neverGates"])
            items = result["sections"]
            self.assertEqual([i["project"] for i in items], [2, 1, 3, 4])
            self.assertEqual(items[-1]["cumulativeSeconds"], 9.5)
            self.assertEqual(items[2]["cumulativeAlerts"], 0)
            self.assertEqual(items[-1]["cumulativeAlerts"], len(warnings))
        for invalid in ([*rows, rows[0]], [row(1, 0, [1])], [row(1, 1, [])]):
            with self.assertRaises(MultimodalError):
                lp.review_order(invalid, [])
        with self.assertRaises(MultimodalError):
            lp.review_order(rows[:2], alerts)

    def test_four_way_intersection_respects_tied_alignments_and_section_offsets(self):
        def path(a, b, start):
            return lp.text_coverage.Alignment(list(a), list(b)), start
        repeated = [path("aab", "ab", 0)] * 4
        partial = lp._intersect(repeated, 2)
        self.assertEqual(partial["minimumDeletionsInEveryReading"], 1)
        self.assertEqual(partial["forcedDeletionAll"], 0)
        self.assertEqual(partial["unmatchedAll"], 0)
        cases = [path("xabcde", "xawe", 1)] * 2 + [path("abcde", "awe", 0)] * 2
        altered = lp._intersect(cases, 5)
        self.assertEqual(altered["unmatchedAll"], 3)
        self.assertEqual(altered["forcedSubstitutionAll"], 0)
        exact = [path("xabcde", "xae", 1), path("abcde", "ae", 0)] * 2
        self.assertEqual(lp._intersect(exact, 5)["longestForcedDeletion"], 3)
        with self.assertRaises(MultimodalError):
            lp._intersect(cases[:2], 5)
        with self.assertRaises(MultimodalError):
            lp._intersect(cases, 6)

    def test_all_sentences_are_scored_without_reinserting_planned_pauses(self):
        with tempfile.TemporaryDirectory() as home:
            root = Path(home).resolve()
            layout = store.Layout(root)
            whole = root / "whole.wav"
            with lp.wave.open(str(whole), "wb") as output:
                output.setparams((1, 2, lp.RATE, 0, "NONE", ""))
                output.writeframes(np.arange(600, dtype="<i2").tobytes())
            spans = [lp.long_form_spans.Span(str(i), i, i + 1, i, str(i)) for i in range(2)]
            plans = [{"row": {"audio": str(whole), "text": "0 1"}, "frames": 600,
                      "pauses": ((201, 309), (600, 600)), "spans": spans}]
            clean = {"units": 10, "unmatchedBoth": 0}
            loss = {"units": 10, "unmatchedBoth": 9}
            content = {"joint": {"lastSentence": loss, "all": loss}}
            record = {"records": [{"support": {"content": content, "terminalReview": "noTrigger"}}]}
            def align(_text, sections, seconds, _models):
                if len(sections) == 2:
                    return content, [[clean], [loss]]
                self.assertEqual(seconds * lp.RATE, [201, 291][sections[0].start])
                return {}, [[loss]]
            with (patch.object(lp, "Cache") as cache,
                  patch.object(lp.models, "verify_models", return_value=[{"status": "ok"}]),
                  patch.object(lp.korean_content, "sentence_alignment", side_effect=align),
                  patch.object(lp, "_concordance", return_value={}),
                  patch.object(lp.korean_content, "_evaluate", return_value={}) as score):
                cache.return_value.runners = cache.return_value.digests = {}
                result = lp._sentences(layout, root, "a" * 40, "score", plans, record)
                self.assertEqual(result["comparison"], {"onlyIsolated": 1, "both": 1})
                self.assertEqual(len(score.call_args.args[-1]), 2)
                self.assertEqual(result, lp._sentences(layout, root, "a" * 40, "report", plans, record))
                score.assert_called_once()
                changed = root / "sections/section-0-1.wav"
                changed.write_bytes(changed.read_bytes()[:-2] + b"\x00\x00")
                with self.assertRaises(MultimodalError):
                    lp._sentences(layout, root, "a" * 40, "report", plans, record)

    def test_content_only_alert_survives_a_quiet_tail_non_trigger(self):
        def item(loss, tail):
            last = {"units": 20, "unmatchedBoth": loss}
            return {"support": {"terminalReview": tail, "content": {"joint": {"lastSentence": last}}}}
        self.assertEqual(lp._terminal([item(15, "noTrigger"), item(2, "noTrigger"), item(10, "review")]),
                         {"review": 2, "withoutTailAlert": 1, "alsoQuietTail": 1, "noTrigger": 1})
