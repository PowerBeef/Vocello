"""Synthetic segment identity and private cache replay. No retained material required."""

from __future__ import annotations

from copy import deepcopy
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import wave

import numpy as np

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import bridge_segments, long_form_spans as spans, project_evidence, speech_cache, store  # noqa: E402


def plan_for(text: str, seed: int, ranges: list[tuple[int, int]]) -> dict:
    sha = store.sha256_text(text)
    segments = []
    for index, (a, b) in enumerate(ranges, 1):
        span = {"range": {"lowerBound": a, "upperBound": b}, "textDigest": sha}
        boundary = "end_of_text" if index == len(ranges) else "sentence"
        key = spans.digest("long-form-segment-v1", 2, 1, sha, sha, index, a, b, a, b, boundary)
        segment_id = "lfseg_" + key[:24]
        sub = int(spans.digest("long-form-subseed-v1", seed, segment_id)[:16], 16)
        segments.append(dict(index=index, originalRange=span, spokenRange=span, segmentID=segment_id,
                             segmentDigest=key, boundary=boundary, effectiveSubseed=sub, lineage={"revision": 1}))
    digest = spans.digest("long-form-plan-v1", 2, 1, sha, sha, 300, seed, 1, "", "",
                          *[s["segmentID"] for s in segments])
    return dict(schemaVersion=1, lineage={"revision": 1}, tokenEstimatorVersion=1, plannerAlgorithmVersion=2,
                originalTextDigest=sha, spokenTextDigest=sha, planDigest=digest, runtimeTokenLimit=300,
                segments=segments, segmentCount=len(segments))


def write(path, samples):
    with wave.open(str(path), "wb") as output:
        output.setparams((1, 2, 24000, 0, "NONE", ""))
        output.writeframes(np.array(samples, dtype="<i2").tobytes())


class BindingTests(unittest.TestCase):
    def setUp(self):
        self.script = "가나. 다라!"
        self.plan = plan_for(self.script, 4, [(0, 7), (8, 15)])
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.wav = self.root / "take.wav"

    def test_plan_ranges_bind_utf8_content_digest_and_seed(self):
        def bind(plan, seed=4):
            snapshot = {"source": "assembly", "planDigest": plan["planDigest"]}
            saved = project_evidence.Saved({}, {"plan": plan}, snapshot)
            return spans.bind(plan, self.script, "korean", seed, saved)
        result = bind(self.plan)
        self.assertEqual([(s.start, s.end) for s in result], [(0, 2), (2, 4)])
        self.assertEqual(result[0].text, "가나.")
        self.assertNotEqual(result[0].seed, result[1].seed)
        with self.assertRaises(ValueError):
            bind(self.plan, 5)
        for ranges in ([(0, 7), (5, 15)], [(0, 3), (8, 15)], [(0, 5), (8, 15)], [(0, 7), (8, 14)]):
            with self.assertRaises(ValueError):
                bind(plan_for(self.script, 4, ranges))
        for field, value in (("effectiveSubseed", 0), ("segmentID", "x"), ("segmentDigest", "0" * 64),
                             ("boundary", "other"), ("index", 0)):
            bad = deepcopy(self.plan)
            bad["segments"][1][field] = value
            with self.assertRaises(ValueError):
                bind(bad)

    def test_recovery_recomputes_plan_and_subseed_with_its_own_base(self):
        other = plan_for(self.script, 10, [(0, 7), (8, 15)])
        first = other["segments"][0]
        row = {"index": 0, "segmentID": first["segmentID"], "effectiveSeed": str(first["effectiveSubseed"])}
        saved = project_evidence.Saved({0: self.wav}, {"segments": [row]},
                                       {"planDigest": other["planDigest"], "source": "recovery"})
        bound = spans.bind(self.plan, self.script, "korean", 10, saved)
        self.assertEqual(str(bound[0].seed), row["effectiveSeed"])
        row["effectiveSeed"] = str(self.plan["segments"][0]["effectiveSubseed"])
        with self.assertRaises(ValueError):
            spans.bind(self.plan, self.script, "korean", 10, saved)

    def test_gain_fades_trims_and_pause_samples_all_checked(self):
        raw = self.root / "part.wav"
        write(raw, [20] * 12)
        audio = [20, 40, 40, 40, 40, 40, 40, 40, 40, 20] + [0] * 24
        write(self.wav, audio)
        step = dict(trimmedLeadingFrames=1, trimmedTrailingFrames=1, verifiedNonSpeechFadeInFrames=2,
                    verifiedNonSpeechFadeOutFrames=2, appliedGain=2, contentOutputRange={"lowerBound": 0, "upperBound": 10},
                    insertedPauseOutputRange={"lowerBound": 10, "upperBound": 34})
        assembly = dict(schemaVersion=1, algorithmVersion=3, sampleRate=24000, outputReadable=True,
                        outputFrameCount=34, segments=[step])
        doc = {"assembly": assembly, "plan": {"segments": [{"intendedPauseMilliseconds": 1}]}}
        saved = project_evidence.Saved({0: raw}, doc, {})
        self.assertEqual(spans.verify_assembly(saved, self.wav), ((10, 34),))
        for index in (0, 5, 9, 12):
            altered = list(audio)
            altered[index] += 1
            write(self.wav, altered)
            with self.assertRaises(ValueError):
                spans.verify_assembly(saved, self.wav)

    def test_v4_continuity_checks_both_pause_edges_and_direct_joins_on_written_samples(self):
        paths = {i: self.root / f"part-{i}.wav" for i in range(2)}

        def step(start, end, pause_end):
            return dict(trimmedLeadingFrames=0, trimmedTrailingFrames=0, verifiedNonSpeechFadeInFrames=0,
                        verifiedNonSpeechFadeOutFrames=0, appliedGain=1,
                        contentOutputRange={"lowerBound": start, "upperBound": end},
                        insertedPauseOutputRange={"lowerBound": end, "upperBound": pause_end})

        for entry, leave, pause, expected in ((-15000, 1250, 1, 15000), (-1250, 15000, 1, 15000),
                                              (-4096, 1000, 1, 4096), (-4096, 1000, 0, 5096)):
            with self.subTest(entry=entry, leave=leave, pause=pause):
                write(paths[0], [20000, entry])
                write(paths[1], [leave, -20000])
                start = 2 + pause * 24
                write(self.wav, [20000, entry] + [0] * (start - 2) + [leave, -20000])
                plan = [{"intendedPauseMilliseconds": ms} for ms in (pause, 0)]
                evidence: dict = dict(schemaVersion=1, algorithmVersion=4, sampleRate=24000, outputReadable=True,
                                      outputFrameCount=start + 2, maximumSegmentBoundaryJump=expected,
                                      segments=[step(0, 2, start), step(start, start + 2, start + 2)])
                if expected > 4096:
                    evidence["advisoryWarnings"] = [f"boundary_jump:{expected}"]
                self.assertEqual(spans.verify_join(paths, plan, evidence, self.wav),
                                 ((2, start), (start + 2, start + 2)))
                for change in ({"maximumSegmentBoundaryJump": 0}, {"maximumSegmentBoundaryJump": float(expected)},
                               {"advisoryWarnings": None if expected > 4096 else ["boundary_jump:4096"]},
                               {"algorithmVersion": 5}):
                    with self.assertRaises(ValueError):
                        spans.verify_join(paths, plan, {**evidence, **change}, self.wav)

    def test_cache_does_not_borrow_stale_or_different_duration_outputs(self):
        layout = store.Layout(self.root)
        cache = object.__new__(speech_cache.Cache)
        cache.layout = layout
        cache.evaluators = {"asrA": {"id": "test", "kind": "asr"}}
        cache.runners = {"asrA": {"runnerSHA256": "0" * 64}}
        cache.digests = {}
        take = {"audioSHA256": "a" * 64}
        path = store.result_path(layout, "test", take["audioSHA256"])
        item = dict(schema=store.RESULT_SCHEMA, model="test", runnerSHA256="0" * 64,
                    audioSHA256=take["audioSHA256"], durationSeconds=2, outputs={"text": "a"})
        store.write_json_atomic(path, item)
        self.assertIn("asrA", cache.read(take, 2, roles=("asrA",)))
        self.assertFalse(cache.read(take, 3, roles=("asrA",)))
        for field in ("runnerSHA256", "audioSHA256", "variantKey", "model", "schema"):
            store.write_json_atomic(path, dict(item, **{field: "different"}))
            self.assertFalse(cache.read(take, 2, roles=("asrA",)))
        with self.assertRaises(ValueError):
            cache.retained("../outside", "test")

    def test_replay_receipt_is_write_once_and_rechecks_cached_analysis(self):
        layout = store.Layout(self.root)
        def git(*args):
            return "abc" if args[0] == "rev-parse" else ""
        with (patch.object(speech_cache.screen, "git_value", side_effect=git),
              patch.object(speech_cache.screen, "screen_host"), patch.object(speech_cache.runtime, "run_lock"),
              patch.object(bridge_segments, "_analyze", return_value={"n": 5}) as replay):
            result = bridge_segments.analyze(layout, "fixture", "run", record=True)
            self.assertEqual(bridge_segments.analyze(layout, "fixture", "run"), result)
            with self.assertRaises(ValueError):
                bridge_segments.analyze(layout, "fixture", "run", record=True)
            replay.return_value = {"n": 4}
            with self.assertRaises(ValueError):
                bridge_segments.analyze(layout, "fixture", "run")
