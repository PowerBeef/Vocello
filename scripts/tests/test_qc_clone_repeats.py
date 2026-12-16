"""The same target seed on each recording. No substitution when the recording is unusable."""
from pathlib import Path
import sys
import unittest
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from qc import clone_repeats as experiment, crossed_clone, voice_plan  # noqa: E402
from qc.review_contract import MultimodalError  # noqa: E402


class RepeatRecordingTests(unittest.TestCase):
    def setUp(self):
        self.parent = crossed_clone._draws([{"language": k, "text": str(i)}
                                            for k in crossed_clone.TARGETS for i in range(3)])
        self.parent.extend({"id": f"ref-{i}", "language": "korean", "stage": "references", "profile": i,
                            "text": str(i), "brief": str(i), "seed": 12 + i} for i in (0, 1))
        self.draws = experiment._repeat(self.parent)
        self.refs = {r["id"]: {"outcome": "generated", "finishReason": "eos", "content": "dualExact",
                                "seconds": 4., "languageAgreement": "expected", "pcm": r["id"]}
                     for r in self.draws if r["stage"] == "references"}

    def test_every_source_reading_retains_all_six_original_targets_and_both_routes(self):
        self.assertEqual(self.draws, experiment._repeat(self.parent))
        self.assertEqual(len(self.draws), 156)
        for rep in range(6):
            panel = [r for r in self.draws if r["repetition"] == rep]
            sources = [r for r in panel if r["stage"] == "references"]
            self.assertEqual(len({r["seed"] for r in sources}), 1)
            self.assertEqual([r["text"] for r in sources], ["0", "1"])
            for r in experiment._targets(panel):
                by_id = {t["id"]: t for t in self.parent}
                target = by_id[r["id"].removesuffix(f"-r{rep}")]
                for field in ("language", "seed", "text", "refLanguage", "profile", "route"):
                    self.assertEqual(r[field], target[field])
        with self.assertRaises(MultimodalError):
            experiment._repeat(self.parent[:-1])
        with self.assertRaises(MultimodalError):
            experiment._repeat(self.parent[1:])

    def test_both_routes_blocked_together_without_trying_another_clip(self):
        for change in ({"outcome": "refused"}, {"finishReason": "limit"}, {"seconds": .999},
                       {"seconds": 30.001}, {"content": "singleEdited"}):
            key = next(iter(self.refs))
            wrong = {**self.refs, key: {**self.refs[key], **change}}
            choices = experiment.selections(self.draws, wrong)
            self.assertEqual(len(choices), 144)
            blocked = [row for row in experiment._targets(self.draws) if not choices[row["id"]]]
            self.assertEqual(len(blocked), 12)
            self.assertEqual({(r["profile"], r["repetition"]) for r in blocked}, {(0, 0)})
            self.assertEqual({r["route"] for r in blocked}, set(voice_plan.ROUTES))

    def test_repeated_pcm_and_unavailable_pairs_remain_visible(self):
        keys = list(self.refs)
        self.refs[keys[0]]["pcm"] = keys[1]
        self.refs[keys[2]]["content"] = "dualSevere"
        plan = {"draws": self.draws, "originalPCM": [keys[1]]}
        self.assertEqual(experiment.summarize(plan, self.refs)["new"], 9)
        choices = experiment.selections(self.draws, self.refs)
        scores = self.refs.copy()
        for k, ref in choices.items():
            scores[k] = ({**self.refs[ref], "reference": ref, "rank": None, "overlap": {"result": "noSharedPhrase"},
                          "anchor": .59, "votes": "target/target", "sourceLabel": False}
                         if ref else {"outcome": "missingReference"})
        data = experiment.summarize(plan, scores)
        self.assertEqual(data["byProfile"], {"0": 5, "1": 6})
        self.assertEqual(data["pairs"]["all"]["complete"], 66)
        self.assertEqual(data["pairs"]["0-1"]["complete"], 0)
        self.assertEqual(data["pairs"]["0-1"]["audio"]["attempts"], 6)
        self.assertEqual(data["outcomes"]["outcomes"]["missingReference"], 12)
        scores[next(iter(choices))]["reference"] = keys[1]
        with self.assertRaises(MultimodalError):
            experiment.summarize(plan, scores)

    def test_source_and_target_language_identity(self):
        target = {"language": "italian", "refLanguage": "korean"}
        packet = {"asrA": {"language": "ko"}, "asrB": {"language": "it"}}
        self.assertEqual(crossed_clone.labels_for(target, packet), ["source", "target"])
        self.assertEqual(crossed_clone.labels_for(target, {}), ["missing", "missing"])
        for repeat, step, stage in ((None, "collect", "references"), ("source", "report", None),
                                    ("source", "plan", "reuse"), ("new", "report", "reuse")):
            with self.assertRaises(MultimodalError):
                crossed_clone.analyze(Mock(), "folder", "new", "short", step, repeat_of=repeat, stage=stage)
