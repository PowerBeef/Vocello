"""Pair exact requests and actual reference sound. Account for unsuccessful attempts first."""
import unittest
from unittest.mock import Mock

from qc import delivery, voice_compare as study, voice_plan
from qc.review_contract import MultimodalError


def sample(arm, *, reference=None, outcome="generated", content="dualExact", pcm="ok"):
    draw = {"language": "english", "mode": "clone" if reference else "custom", "id": "q", "seed": 4,
            "stage": "reuse" if reference else "voices", "pair": "english-aiden"}
    if reference:
        draw.update(route=voice_plan.ROUTES[0], refLanguage="french")
    generated = outcome == "generated"
    data: dict = {k: "x" for k in study.RESOLVED}
    data.update(generationID=arm, referenceAudioDigest=arm if reference else None, modelIntegrityManifestDigest="a")
    measure: dict = {"outcome": outcome}
    if generated:
        measure.update(pcm=pcm, content=content, missing=[], finishReason="eos", seconds=2.25, packing={},
                       languageAgreement="expected", registerST=14.)
    return {"draw": draw, "measure": measure, "ref": "f" if reference else None, "reason": None,
            "refPCM": reference, "input": data if generated else None}


def panel(name, item):
    return {"kind": "main", "receipts": {}, "runners": {"a": "1"}, "plan": {"draws": [item["draw"]]},
            "rows": {"q": item}, "ids": {name}}


class VoiceComparisonTests(unittest.TestCase):
    def test_every_attempt_has_a_cell_refusal_and_missing_never_offset(self):
        a = panel("a", sample("a", reference="x", outcome="refused"))
        b = panel("b", sample("b", reference="x", outcome="missingReference"))
        s = study._compare({"baseline": a}, b)["summary"]
        self.assertEqual(len(s["cells"]), 30)
        self.assertEqual(s["total"]["status"], {"undelivered": 1})
        self.assertEqual(s["cells"]["english-clone"]["outcomes"], {"refused-missingReference": 1})
        self.assertEqual(s["routes"][voice_plan.ROUTES[0]]["exact"], {})
        self.assertEqual(s["cells"]["italian-design"]["attempts"], 0)
        self.assertTrue(s["neverGates"])
        self.assertFalse(s["releaseEvidence"])

    def test_conditioning_and_actual_reference_sound_are_required_for_audio_comparison(self):
        a = sample("a", reference="pcm-a")
        b = sample("b", reference="pcm-b")
        self.assertEqual(study._pair(a, b)["comparison"], "changedReference")
        b["refPCM"] = "pcm-a"
        x = study._counts([study._pair(a, b)], detail=True)
        self.assertEqual([x[k] for k in ("identicalPCM", "changedContainerOnly")], [1, 1])
        b["input"]["finalModelLanguage"] = "auto"
        self.assertEqual(study._pair(a, b)["comparison"], "changedConditioning")
        b["draw"]["seed"] = 99
        with self.assertRaises(MultimodalError):
            study._pair(a, b)

    def test_large_errors_both_ways_and_incomplete_scoring(self):
        a, b = sample("a"), sample("b", content="dualSevere", pcm="different")
        b["measure"].update(seconds=3., packing={"phones": {"fastestRate": 4.}}, registerST=12.)
        missing = sample("c", content=delivery.UNAVAILABLE)
        missing["measure"]["missing"] = ["asrB"]
        edits = [study._pair(a, b), study._pair(b, a), study._pair(missing, a)]
        s = study._counts(edits, detail=True)
        self.assertEqual(s["large"], {"new": 1, "removed": 1, "missing": 1})
        self.assertEqual(s["missingModels"], 1)
        self.assertEqual(s["deltas"]["registerST"], {"shared": 3, "higher": 1, "lower": 1, "maxAbsolute": 2.})
        self.assertEqual(s["deltas"]["phones"]["shared"], 0)
        self.assertEqual(s["deltas"]["seconds"]["maxAbsolute"], .75)
        self.assertEqual(study._counts(edits[:1])["exact"], {"removed": 1})

    def test_rejects_reused_generation_and_changed_runner_or_draw(self):
        a, b = panel("a", sample("a")), panel("b", sample("b"))
        for bad in (dict(b, runners={}), dict(b, ids={"a"}), dict(b, plan={}), dict(b, rows=a["rows"])):
            with self.assertRaises(MultimodalError):
                study._compare({"baseline": a}, bad)
        for args in (("a", "a", None, None), ("a", "b", "s", None), ("a", "b", "s", "b")):
            with self.assertRaises(MultimodalError):
                study.compare(Mock(), "src", "tag", *args, create=True)

    def test_panel_assignment_precedes_the_scores(self):
        r = sample("a", reference="f")["draw"]
        self.assertEqual(study._arm(r), "main")
        self.assertEqual(study._arm(dict(r, refLanguage="korean")), "short")
        self.assertEqual(study._arm(dict(r, pair=study.voice_rotation.PITCH[1])), "pitch")
        self.assertEqual(study._arm({"pair": "a", "id": study.voice_rotation.KOREAN[0]}), "short")
