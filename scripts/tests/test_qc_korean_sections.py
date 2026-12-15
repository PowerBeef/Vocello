"""Do not bridge a pause or claim a section assessment for an unavailable range."""
import copy
from pathlib import Path
import sys
import unittest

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
