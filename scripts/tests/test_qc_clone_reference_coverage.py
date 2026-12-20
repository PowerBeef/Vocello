"""No corpus, real speech, inference or text export is needed for this diagnostic."""
from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
from typing import Any
import unittest
from unittest.mock import Mock
import wave

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import clone_reference_coverage as coverage, store  # noqa: E402
from qc.speech_cache import Cache  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class ReferenceCoverageTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cache = Mock(spec=Cache)
        self.cache.layout = store.Layout(Path(temp.name))
        wav = self.cache.layout.root / "build/cache/audio-qc-corpora/test.wav"
        wav.parent.mkdir(parents=True)
        self.samples = b"".join(bytes((n, 0)) * 16_000 for n in (1, 2, 3))
        with wave.open(str(wav), "wb") as stream:
            stream.setparams((1, 2, 16_000, 0, "NONE", "not compressed"))
            stream.writeframes(self.samples)
        self.source = {"source": "mls", "audio": str(wav), "audioSHA256": store.audio_sha256(wav),
                       "language": "english", "transcript": "red green"}

    def assess(self, *, extra="yellow", combined="yellow", missing=False, capped=False):
        def heard(a: str, b: str) -> dict[str, dict[str, Any]]:
            return {"asrA": {"text": a}, "asrB": {"text": b}}

        results = [heard("red green blue", "red green"), heard("red green", "red green"),
                   heard("blue", extra), heard("red green blue", "red green " + combined)]
        if missing:
            del results[2]["asrB"]
        if capped:
            results[0]["asrA"]["truncated"] = True
        self.cache.read.side_effect = results
        return coverage.inspect(self.cache, self.source, split=16_000, end=32_000)

    def test_continuation_survives_disagreement_without_exposing_words(self):
        result = self.assess()
        self.assertTrue(result["neverGates"])
        self.assertTrue(result["possibleExtraSpeech"])
        self.assertFalse(result["continuationsAgree"])
        self.assertEqual(result["originalMatchesCombined"], [True, False])
        self.assertEqual(result["observedUnits"]["continuation"], [1, 1])
        serialized = json.dumps(result, allow_nan=False)
        for token in ("yellow", "blue", "green", "red green", self.source["audio"]):
            self.assertNotIn(token, serialized)
        slices = (self.samples, self.samples[:32000], self.samples[32000:64000], self.samples[:64000])
        self.assertEqual([c.args[0]["audioSHA256"] for c in self.cache.read.call_args_list],
                         [coverage._segment_digest(part) for part in slices])
        self.assertEqual([c.args[1] for c in self.cache.read.call_args_list], [3., 1., 1., 2.])

    def test_both_readings_must_support_their_own_extra_speech(self):
        self.assertFalse(self.assess(combined="orange")["possibleExtraSpeech"])
        self.assertTrue(self.assess(extra="BLUE", combined="blue")["continuationsAgree"])
        self.assertIsNone(self.assess(missing=True)["possibleExtraSpeech"])
        self.assertIsNone(self.assess(capped=True)["possibleExtraSpeech"])
        self.assertIsNone(self.assess(extra="")["possibleExtraSpeech"])

    def test_reject_unbound_inputs_before_cache_lookup(self):
        bad_offsets: list[tuple[int, Any]] = [(0, 1), (True, 2), (2, 2), (2, 48_001), (1, 3.5)]
        for split, end in bad_offsets:
            with self.assertRaises(MultimodalError):
                coverage.inspect(self.cache, self.source, split=split, end=end)
        for change in ({"source": "private"}, {"personal": True}, {"privacy": "personal"},
                       {"audioSHA256": "wrong"}, {"transcript": "..."}, {"language": "unknown"}):
            with self.assertRaises(MultimodalError):
                coverage.inspect(self.cache, dict(self.source, **change), split=16_000, end=32_000)
        self.cache.read.assert_not_called()
