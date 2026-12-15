"""Do not bridge a pause or claim a section assessment for an unavailable range."""
import copy
from pathlib import Path
import sys
import unittest
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import korean_content, korean_sections as sections  # noqa: E402


def pair():
    parent = {"voice": "v", "takeID": "project", "mode": "custom", "audioSHA256": "a" * 64,
              "count": 2, "frames": 109}
    records = [{"arm": "control", "ordinal": 0, "segment": i, "id": str(i), "startFrame": start,
                "endFrame": end, "pauseFrames": pause, "digest": str(i) * 64}
               for i, (start, end, pause) in enumerate(((0, 50, 9), (59, 109, 0)))]
    clips = [{"takeID": r["id"], "token": "previous", "audioSHA256": r["digest"], "language": "korean",
              "seed": 10 + i} for i, r in enumerate(records)]
    return records, clips, {("control", 0): parent}


class KoreanSectionTests(unittest.TestCase):
    def test_triage_only_relaxes_pitch_and_speaker_requirements(self):
        layout = sections.store.Layout()
        models = sections.detectors.load_config(layout)["models"]
        manifest = {"takes": [{"token": "a"}]}
        available = {"asrA", "asrB", "phones", "phonesB", "g2p"}
        recorded = {k: {"id": v, "available": k in available, "results": int(k in available),
                        "runnerSHA256": "active"} for k, v in models.items()}
        ok = {"required": True, "inputStatus": "complete", "missingFeatures": [], "decision": "pass"}
        flags = {"modelIdentities": recorded,
                 "takes": [{"token": "a", "assessment": {k: ok for k in sections.MISSING}}]}
        rows = {"a": {"features": {"phones.per": {"value": .15}, "rate.phones_per_second": {"value": 12.}}}}
        with (mock.patch.object(sections, "Cache") as cache,
              mock.patch.object(sections.store, "load_takes", return_value=manifest),
              mock.patch.object(sections.lanes, "_load_run", return_value=(flags, {}, rows, True, {})),
              mock.patch.object(sections.runtime, "runner_identity", return_value="active")):
            cache.return_value.retained.return_value = ({}, manifest["takes"])
            self.assertEqual(sections._score(layout, "sample", manifest, triage=True)[1][0]["phones.per"], .15)
            with self.assertRaises(ValueError):
                sections._score(layout, "sample", manifest, triage=False)
            for key in available:
                with self.subTest(role=key), mock.patch.dict(recorded[key], results=0), self.assertRaises(ValueError):
                    sections._score(layout, "sample", manifest, triage=True)
            with mock.patch.dict(recorded["g2p"], runnerSHA256="old"), self.assertRaises(ValueError):
                sections._score(layout, "sample", manifest, triage=True)

    def test_triage_keeps_the_two_arms_separate_and_counts_sections_once(self):
        entries = [{"arm": arm, "ordinal": 1, "segment": 0, "token": arm} for arm in ("control", "noise")]
        entries.append({"arm": "control", "ordinal": 1, "segment": 1, "unavailable": "overLimit"})
        binding = {"delivered": 2, "refused": 1, "ranges": entries}
        scan = {"analysisSHA256": "a" * 64, "projects": 2, "sections": 3, "refused": 1, "sentences": 9,
                "alerts": [{"arm": "noise", "project": 2, "section": 1, "sentence": i} for i in (1, 2)]}
        good = {"required": True, "decision": "pass", "inputStatus": "complete"}
        row = {k: dict(good) for k in (*sections.MISSING, "content.asr")}
        warning = copy.deepcopy(row)
        warning["content.phoneme"]["decision"] = "warn"
        warning["content.asr"]["inputStatus"] = "partial"
        flags = {"takes": [{"token": "noise", "assessment": warning}, {"token": "control", "assessment": row}]}
        summary = sections._triage(binding, flags, scan)
        self.assertEqual((summary["alerts"], summary["sectionsWithAlerts"]), (2, 1))
        self.assertEqual(summary["bySection"]["alert"]["content.phoneme"], {"warn": 1})
        self.assertEqual(summary["bySection"]["alert"]["content.asr"], {"incomplete": 1})
        self.assertEqual(summary["bySection"]["alert"]["prosody.rate"], {"pass": 1})
        self.assertEqual(summary["bySection"]["other"]["content.phoneme"], {"pass": 1, "overLimit": 1})
        for mismatch in ({"projects": 1}, {"refused": 0}, {"sections": 4},
                         {"alerts": [{"arm": "noise", "project": 2, "section": 2}]}):
            with self.assertRaises(ValueError):
                sections._triage(binding, flags, {**scan, **mismatch})
        warning["content.asr"]["required"] = False
        with self.assertRaises(ValueError):
            sections._triage(binding, flags, scan)

    def test_rebind_slices_without_parent_verdict_or_eos_and_account_for_pause(self):
        records, clips, parents = pair()
        manifest, bound = sections._map(records, clips[::-1], parents, "new")
        self.assertEqual([t["seed"] for t in manifest["takes"]], [10, 11])
        self.assertTrue(all(t["family"] == "project" and t["token"] != "previous" for t in manifest["takes"]))
        self.assertNotIn("finishReason", manifest["takes"][0])
        self.assertEqual(bound[0]["pauseFrames"], 9)
        self.assertEqual(bound[1]["parentSHA256"], "a" * 64)
        for fields in ({"digest": "z" * 64}, {"startFrame": 58}, {"endFrame": 108},
                       {"unavailable": "overLimit"}, {"segment": 2}):
            with self.assertRaises(ValueError):
                sections._map([records[0], {**records[1], **fields}], clips, parents, "new")
        with self.assertRaises(ValueError):
            sections._map(records, clips[:1], parents, "new")

    def test_never_clip_or_silently_omit_an_oversized_section(self):
        records, clips, parents = pair()
        end = records[1]["startFrame"] + korean_content.MAX_FRAMES + 1
        parents["control", 0]["frames"] = end
        records[1].update(endFrame=end, unavailable="overLimit")
        limited, index = sections._map(records, clips[:1], parents, "new")
        self.assertEqual(len(limited["takes"]), 1)
        self.assertEqual(index[1]["unavailable"], "overLimit")
        with self.assertRaises(ValueError):
            sections._map(records, clips, parents, "new")

    def test_require_both_complete_dimensions_but_keep_negative_decisions(self):
        entry = {"required": True, "inputStatus": "complete", "missingFeatures": [], "decision": "fail"}
        flags = {"takes": [{"token": "a", "assessment": {k: dict(entry) for k in sections.MISSING}}]}
        data = {"a": {"features": {"phones.per": {"value": .2}, "rate.phones_per_second": {"value": 15}}}}
        takes = [{"token": "a"}]
        row, = sections._details(flags, data, takes)
        self.assertEqual(row["dimensions"]["content.phoneme"]["decision"], "fail")
        for k in sections.MISSING:
            missing = copy.deepcopy(flags)
            missing["takes"][0]["assessment"][k]["inputStatus"] = "partial"
            with self.assertRaises(ValueError):
                sections._details(missing, data, takes)
        data["a"]["features"]["phones.per"]["value"] = None
        with self.assertRaises(ValueError):
            sections._details(flags, data, takes)
