"""Reversible reference and transcript effects with declared exclusions."""
from collections import Counter
from pathlib import Path
import tempfile
import unittest

from qc import crossed_clone as trial, store, voice_plan
from qc.review_contract import MultimodalError


class CrossedCloneTests(unittest.TestCase):
    def test_source_and_transcript_switch_keep_script_seed_and_profile(self):
        texts = [{"language": lang, "text": str(i)} for lang in trial.TARGETS for i in range(3)]
        draws = trial._draws(texts)
        self.assertEqual(trial._draws(texts), draws)
        with self.assertRaises(MultimodalError):
            trial._draws([texts[1], *texts[1:]])
        pairs = {t["pair"] for t in draws}
        self.assertEqual(len(pairs), 24)
        for pair in pairs:
            group = [r for r in draws if r["pair"] == pair]
            self.assertEqual(len({(r["seed"], r["text"], r["profile"], r["hint"]) for r in group}), 1)
            self.assertEqual(Counter(r["refLanguage"] for r in group), {"english": 2, "korean": 2})
            self.assertEqual({r["route"] for r in group}, set(voice_plan.ROUTES))

    def test_texts_exclude_used_reserved_and_noncalibration_items(self):
        examples = [{"text": f"item{j}", "id": str(j), "length": j, "language": "english",
                     "split": "calibration" if j != 8 else "test",
                     "textSHA256": store.sha256_text(f"item{j}")} for j in range(9)]
        banned = {trial.review_reserve._compact("item1", "english")}
        texts = trial._texts("english", examples, {"0"}, banned)
        self.assertEqual([int(t["script"][0]) // 2 for t in texts], [1, 2, 3])
        with self.assertRaises(MultimodalError):
            trial._texts("english", examples, {"0", "2"}, banned)

    def test_digests_keep_route_and_conditioning_bound(self):
        reference = {"text": "a", "audioSHA256": "a" * 64}
        draw = {"text": "b", "language": "italian", "route": voice_plan.ROUTES[0], "seed": 123}
        result = {"targetTextDigest": store.sha256_text("b"), "referenceAudioDigest": "a" * 64,
                  "referenceTranscriptDigest": None, "seed": "123", "finalModelLanguage": "italian",
                  "conditioningMode": draw["route"], "modelIntegrityManifestDigest": "b" * 64}
        trial._validate(draw, reference, result)
        for key in result:
            with self.assertRaises(MultimodalError):
                trial._validate(draw, reference, {**result, key: "x" if key != "modelIntegrityManifestDigest" else None})
        draw["route"] = result["conditioningMode"] = voice_plan.ROUTES[1]
        with self.assertRaises(MultimodalError):
            trial._validate(draw, reference, result)
        result["referenceTranscriptDigest"] = store.sha256_text("a")
        trial._validate(draw, reference, result)
        # Native punctuation normalization applies to the target. Keep the reference literal.
        draw["text"] = reference["text"] = "a’b"
        result["targetTextDigest"] = store.sha256_text("a'b")
        result["referenceTranscriptDigest"] = store.sha256_text("a’b")
        trial._validate(draw, reference, result)
        with self.assertRaises(MultimodalError):
            trial._validate(draw, reference, dict(result, targetTextDigest=store.sha256_text("a’b")))
        with self.assertRaises(MultimodalError):
            trial._validate(draw, reference, dict(result, targetTextDigest=store.sha256_text("ab")))
        with self.assertRaises(MultimodalError):
            trial._validate(draw, reference, dict(result, referenceTranscriptDigest=store.sha256_text("a'b")))

    def test_failed_pair_stays_in_the_denominator(self):
        def row(i, route, exact, score):
            return {"pair": i, "route": voice_plan.ROUTES[route], "anchor": score,
                    "outcome": "generated" if score else "refused", "finishReason": "eos",
                    "sourceLabel": False, "votes": "target/target", "rank": None, "languageAgreement": "expected",
                    "overlap": {"result": "noSharedPhrase"}, "content": "dualExact" if exact else "singleEdited"}

        data = [row(0, 0, True, .61), row(0, 1, False, .73), row(1, 0, False, .72), row(1, 1, True, .61),
                row(2, 0, True, .9), row(2, 1, False, None)]
        tally = trial._summarize(data)
        self.assertEqual((tally["audio"]["attempts"], tally["transcript"]["delivered"]), (3, 2))
        self.assertEqual([tally[k] for k in ("complete", "gained", "lost", "closer")], [2, 1, 1, 1])

    def test_copies_are_private_and_verified_in_both_directions(self):
        with tempfile.TemporaryDirectory() as root:
            directory = Path(root).resolve()
            source = directory / "source.wav"
            source.write_bytes(b"owned")
            row = {"control": True, "mode": "design", "audio": str(source), "audioSHA256": store.audio_sha256(source)}
            dest = directory / "refs"
            saved = trial._copies(dest, {"key": row}, create=True)
            self.assertEqual(saved, trial._copies(dest, {"key": row}, create=False))
            Path(saved["key"]["audio"]).write_bytes(b"edited")
            with self.assertRaises(MultimodalError):
                trial._copies(dest, {"key": row}, create=False)
            with self.assertRaises(MultimodalError):
                trial._copies(directory / "other", {"key": {**row, "mode": "clone"}}, create=True)
            self.assertEqual(source.read_bytes(), b"owned")
