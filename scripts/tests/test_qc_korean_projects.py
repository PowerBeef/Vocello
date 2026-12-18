"""Synthetic Korean long-project evidence and negative controls. No runtimes, speech or device."""
from __future__ import annotations

import copy
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import quality_screen as screen
from qc import korean_challenge as challenge, korean_projects as projects, korean_recurrence as recurrence
from qc import korean_locations, korean_subsets, long_phones, passage_placement, store
from qc.review_contract import MultimodalError


def protocol():
    return store.read_json(screen.CONFIG)["diagnostics"]["korean-passages"]


def material():
    def entry(i):
        text = chr(0xAC00+i)*(20 if i < 40 else 28) + "."
        return {"text": text, "language": "korean", "textSHA256": store.sha256_text(text)}
    return {"rows": [entry(i) for i in range(80)]}


def population():
    plan = projects.build(protocol(), material())
    result = []
    for spec in plan["takes"][:2]:
        result.append({**spec, "family": spec["scriptID"]})
    return plan, result


def placement(negative):
    return {"absent": [0] if negative else [], "found": list(range(int(negative), 10)), "mixed": []}


def sections(n):
    windows, both, fixed, references, votes = [], [], [], [], []
    for project in range(n):
        for part in (0, 1):
            flagged = part == 1
            sha = str((project, part))
            words = [{"units": 20, "unmatchedBoth": 10 if flagged and j == 0 else 0} for j in range(10)]
            windows.append({"ordinal": project, "segment": part, "sha256": sha, "joined": words, "isolated": words})
            fixed.append(placement(flagged))
            references.append(placement(flagged and project == 0))
            for i in range(10):
                alert = flagged and i == 0
                item = {"project": project+1, "section": part+1, "sentence": i+1, "alert": alert}
                both.append({**item, "ending": i == 9, "wav": sha, "both": alert})
                votes.append({**item, "votes": {name: ["keep"]*len(korean_subsets.PRICES)
                                                for name in ("target", "rival")}})
    return {"windows": {"rows": windows}, "omissions": {"rows": both}, "subsets": {"rows": votes},
            "fixed": {"examples": fixed}, "relative": {"examples": references}}


class KoreanProjectTests(unittest.TestCase):
    def test_prior_plans_exclude_even_undelivered_pairs_and_freeze_on_replay(self):
        rule = protocol()
        with tempfile.TemporaryDirectory() as tmp:
            layout = store.Layout(Path(tmp).resolve())
            root = projects.multimodal.multimodal_root(layout)
            path = root / "first" / "plan.json"
            path.parent.mkdir(parents=True)
            data = material()
            plan = projects.build(rule, data)
            store.write_json_atomic(path, {"plan": plan})
            pins, blocked = projects._prior_projects(layout, rule, None)
            self.assertEqual(pins, {"first": plan["planSHA256"]})
            self.assertEqual(len(blocked), 80)
            other = root / "later" / "plan.json"
            other.parent.mkdir()
            store.write_json_atomic(other, {"plan": plan})
            self.assertEqual(projects._prior_projects(layout, rule, pins), (pins, blocked))
            self.assertEqual(projects._prior_projects(layout, rule, {}), ({}, set()))
            data["rows"][:2] = reversed(data["rows"][:2])
            store.write_json_atomic(path, {"plan": projects.build(rule, data)})
            with self.assertRaises(MultimodalError):
                projects._prior_projects(layout, rule, pins)

    def test_project_order_seed_independence_and_original_cli(self):
        plan = projects.build(protocol(), material())
        self.assertEqual(plan, projects.build(protocol(), material()))
        attempts = plan["takes"]
        self.assertEqual(len({t["seed"] for t in attempts}), 8)
        self.assertEqual(len({t["scriptID"] for t in attempts}), 4)
        for x, y in zip(attempts[::2], attempts[1::2], strict=True):
            self.assertEqual(x["text"], y["text"])
            self.assertEqual([len(w)-1 for w in x["text"].split()], [20, 28]*10)
            cmd = screen.long_form_command(Path("vocello"), plan, y, Path("test.wav"), [])
            for key, expected in (("--language", "korean"), ("--speaker", "sohee"), ("--long-form", "always"),
                                  ("--mode", "custom"), ("--variation", "expressive"), ("--variant", "speed"),
                                  ("--seed", str(y["seed"]))):
                self.assertEqual(cmd[cmd.index(key)+1], expected)

    def test_mismatched_text_or_bin_is_not_new_evidence(self):
        for change in ("length", "duplicate", "language", "digest", "repeat"):
            rule, data = protocol(), material()
            rows = data["rows"]
            if change == "length":
                rows[0], rows[40] = rows[40], rows[0]
            elif change == "duplicate":
                rows[0] = rows[1]
            elif change == "language":
                rows[0]["language"] = "japanese"
            elif change == "digest":
                rows[0]["text"] += "."
            else:
                rule["seedSets"] = [1, 1]
            with self.subTest(change=change), self.assertRaises(MultimodalError):
                projects.build(rule, data)

    def test_refused_takes_stay_in_attempts_and_forged_receipts_stop(self):
        plan, _ = population()
        pins = {"build": {"commit": "c", "executableSHA256": "e", "shadersSHA256": "s", "dirtyPaths": 0}}
        rows = [{"takeID": t["takeID"], "seed": t["seed"], "outcome": "refused", "exit": 1,
                 "reason": "quality", "evidence": {"reason": "quality", "stopIndex": 0}} for t in plan["takes"]]
        with (tempfile.TemporaryDirectory() as tmp, patch.object(projects.project_evidence, "verify"),
              patch.object(projects.project_evidence, "read_saved")):
            folder = Path(tmp).resolve()
            (folder / "wav").mkdir()
            index = folder / "takes.json"
            store.write_json_atomic(index, {"schemaVersion": screen.SCHEMA_VERSION, "arm": "baseline", "takes": rows})
            receipt = {**pins["build"], "schemaVersion": screen.SCHEMA_VERSION, "arm": "baseline",
                       "complete": True, "planSHA256": plan["planSHA256"], "projectEvidenceSHA256": store.sha256_file(index),
                       "outcomes": {"refused": 8, "generated": 0, "failed": 0},
                       "activeOverrideKeys": [], "environment": {}, "overridesNotRead": []}
            args = (folder, {"plan": plan, "pins": pins})
            store.write_json_atomic(folder / "arm.json", receipt)
            verified, _ = projects._verified_files(*args)
            self.assertEqual(len(verified), 8)
            for field, wrong in (("executableSHA256", "x"), ("complete", False), ("activeOverrideKeys", ["trial"]),
                                 ("projectEvidenceSHA256", "x"), ("planSHA256", "x")):
                store.write_json_atomic(folder / "arm.json", {**receipt, field: wrong})
                with self.subTest(field=field), self.assertRaises(MultimodalError):
                    projects._verified_files(*args)
            store.write_json_atomic(folder / "arm.json", receipt)
            index.write_text(index.read_text() + "\n")
            with self.assertRaises(MultimodalError):
                projects._verified_files(*args)

    def test_score_replay_rejects_document_change_before_any_new_evaluation(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(projects, "Cache"), \
                patch.object(projects.lanes, "run") as score, patch.object(projects.long_phones, "_sources") as read, \
                patch.object(store, "load_takes", return_value={"takes": []}):
            folder = Path(tmp).resolve()
            store.write_json_atomic(folder / "score.json", {"inputs": projects.identity({}), "run": "test",
                                                           "documents": {"flags.json": "before"}})
            read.return_value = [], {"flags.json": "after"}
            with self.assertRaises(MultimodalError):
                projects._score(store.Layout(), folder, {"takes": []}, {}, create=False)
            score.assert_not_called()

    def test_one_alert_twice_is_one_paired_position(self):
        plan, takes = population()
        rows = recurrence.link(plan, takes, sections(2))
        metrics = recurrence.summarize(rows, 80)
        self.assertEqual(metrics["delivered"]["sentences"], 40)
        self.assertEqual(metrics["alerts"]["bothContexts"], 2)
        self.assertEqual(metrics["repeatAlert"], {"both": 1, "one": 0, "neither": 19, "unpairedOrUnavailable": 60})
        self.assertEqual(metrics["repeatJoint"]["one"], 1)
        self.assertEqual(metrics["alerts"]["relative"], {"absent": 1, "found": 1})
        self.assertEqual(metrics["endingAlerts"], 0)
        self.assertTrue(metrics["neverGates"])
        self.assertEqual(metrics["omissionTruth"], "NOT_ASSESSED")
        with self.assertRaises(MultimodalError):
            recurrence.summarize([*rows, rows[0]], 80)

    def test_unpaired_and_missing_phone_tracks_do_not_clear_an_alert(self):
        plan, takes = population()
        rows = recurrence.link(plan, takes[1:], sections(1))
        self.assertTrue(all(r["seedSet"] == 2 for r in rows))
        self.assertEqual(recurrence.summarize(rows, 80)["repeatAlert"]["unpairedOrUnavailable"], 80)
        parents = sections(2)
        parents["relative"]["examples"][1] = None
        result = recurrence.summarize(recurrence.link(plan, takes, parents), 80)
        self.assertEqual(result["repeatAlert"]["both"], 1)
        # The missing track affects the whole ten-sentence section, including unflagged positions.
        self.assertEqual(result["repeatAbsence"]["unpairedOrUnavailable"], 70)
        self.assertEqual(result["repeatJoint"]["neither"], 10)

    def test_alignment_and_evidence_cannot_be_reassigned(self):
        plan, takes = population()
        for mismatched in (takes[::-1], [*takes[:1]]*2, [dict(takes[0], seed=1), takes[1]],
                           [dict(takes[0], text=""), takes[1]]):
            with self.assertRaises(MultimodalError):
                recurrence.link(plan, mismatched, sections(2))
        for group, field, value in (("windows", "segment", 1), ("subsets", "alert", True),
                                    ("omissions", "sentence", 2), ("omissions", "wav", "x")):
            data = sections(2)
            data[group]["rows"][0][field] = value
            with self.subTest(group=group, field=field), self.assertRaises(MultimodalError):
                recurrence.link(plan, takes, data)


class KoreanLocationTests(unittest.TestCase):
    def setUp(self):
        plan, takes = population()
        self.rows = recurrence.link(plan, takes, sections(2))
        self.facts: list[dict] = [{"outcome": "refused"}] + [
            {"script": t["scriptID"], "replicate": t["replicate"], "outcome": "generated",
             "segments": [{"index": 0, "writtenQC": "pass"}, {"index": 1, "writtenQC": "warn"}]} for t in takes]
        self.takes = [dict(t, token=str(i)) for i, t in enumerate(takes)]
        self.scores = [{"token": "0", "flags": [{"detector": "content.asr", "level": "report-only"}]},
                       {"token": "1", "flags": [{"detector": "content.asr", "level": "warn"}]}]
        for r in self.rows:
            if 8 <= r["position"] <= 10:
                r.update(alert=True, joined=True, isolated=True, relative="absent", targetVote="omit")

    def inspect(self):
        return korean_locations.inspect(self.rows, self.facts, self.takes, self.scores)

    def test_adjacent_alerts_across_a_seam_are_two_runs_and_never_override_qc(self):
        result = self.inspect()
        self.assertEqual(result["all"]["runs"], 4)
        self.assertEqual(result["all"]["alertsInEndingRuns"], 4)
        self.assertEqual(result["byWrittenQC"]["pass"]["alerts"], 4)
        self.assertEqual(result["whole"]["content.asr"], {"warnOrFail": 1, "alsoAlerted": 1, "alertedWithoutWarning": 1})
        self.assertEqual(result["paired"]["repeatedOverlap"], [
            {"deliveries": [1, 2], "startSentence": 9, "endSentence": 10, "atSectionEnd": True},
            {"deliveries": [1, 2], "startSentence": 11, "endSentence": 11, "atSectionEnd": False}])
        self.assertTrue(result["neverGates"])
        self.assertEqual(result["omissionTruth"], "NOT_ASSESSED")

    def test_all_comparisons_required_and_changed_boundaries_do_not_count(self):
        for field, change in (("relative", "mixed"), ("targetVote", "missing"), ("isolated", False)):
            with patch.dict(self.rows[29], {field: change}):
                self.assertEqual(self.inspect()["paired"]["repeatedOverlap"][0]["endSentence"], 9)
        self.rows[29].update(last=False)
        self.rows[30].update(last=True, segment=0)
        paired = self.inspect()["paired"]
        self.assertEqual(paired["pairedPositions"], 0)
        self.assertEqual(paired["repeatedOverlap"], [])

    def test_selection_maps_requests_and_counts_uncovered_suffix_alerts(self):
        self.rows[10].update(alert=False, joined=False, isolated=False)
        self.rows[30].update(joined=False)  # An isolated suffix alert alone blocks selection.
        selection = self.inspect()["selection"]
        self.assertEqual(selection["refusedRequests"], [0])
        self.assertEqual(selection["selectedRequests"], [1])
        self.assertEqual(selection["oneSeed"], 1)
        self.assertEqual(selection["covered"]["joined"], 2)
        self.assertEqual(selection["covered"]["overlap"], 2)
        self.assertEqual(selection["missed"]["alertedSections"], 2)
        self.assertEqual(selection["missed"]["joinedAfterFirst"], 0)
        self.rows[30].update(joined=True, isolated=False)
        selection = self.inspect()["selection"]
        self.assertEqual(selection["selectedRequests"], [1])
        self.assertEqual(selection["missed"]["joinedAfterFirst"], 1)

    def test_review_both_sections_and_single_final_sentence_even_when_selection_abstains(self):
        self.rows[19].update(alert=True, joined=True, isolated=True, relative="absent", targetVote="omit")
        original = copy.deepcopy(self.rows)
        report = self.inspect()
        review = report["omissionReview"]
        self.assertEqual(report["selection"]["selectedRequests"], [])
        self.assertEqual(review["sectionsChecked"], 4)
        self.assertEqual(review["refusedRequests"], [0])
        self.assertEqual([(r["requestIndex"], r["section"], r["startSentence"], r["endSentence"],
                           r["atSectionEnd"]) for r in review["runs"]],
                         [(1, 1, 9, 10, True), (1, 2, 11, 11, False), (1, 2, 20, 20, True),
                          (2, 1, 9, 10, True), (2, 2, 11, 11, False)])
        self.assertTrue(all(r["signal"] == "overlap" for r in review["runs"]))
        self.assertEqual(review["runs"][0]["writtenQC"], "pass")
        self.assertEqual(review["runs"][2]["writtenQC"], "warn")
        self.assertTrue(review["neverGates"])
        self.assertEqual(review["omissionTruth"], "NOT_ASSESSED")
        self.assertEqual(self.rows, original)

    def test_review_retains_split_and_missing_evidence_without_extending_consensus(self):
        self.rows[8].update(isolated=False)
        self.rows[10].update(relative="unavailable", targetVote="missing")
        self.rows[11].update(relative="absent", targetVote="omit")
        self.rows[12].update(relative="unavailable")
        review = self.inspect()["omissionReview"]
        self.assertEqual(review["incompletePhonePositions"], 2)
        self.assertEqual([(r["signal"], r["startSentence"], r["endSentence"]) for r in review["runs"][:4]],
                         [("wordAlert", 9, 9), ("overlap", 10, 10), ("wordAlert", 11, 11), ("phonesOnly", 12, 12)])
        self.assertEqual(review["runs"][2]["evidence"][0]["relative"], "unavailable")
        self.rows[8].update(alert=False)
        with self.assertRaises(MultimodalError):
            self.inspect()

    def test_no_signal_is_not_proof_of_coverage(self):
        for row in self.rows:
            row.update(joined=False, isolated=False, alert=False, targetVote="keep")
        review = self.inspect()["omissionReview"]
        self.assertEqual(review["runs"], [])
        self.assertEqual(review["omissionTruth"], "NOT_ASSESSED")
        self.assertEqual(review["refusedRequests"], [0])

    def test_selection_requires_adjacent_agreement_and_matching_boundaries_to_repeat(self):
        for index in (10, 30):
            self.rows[index].update(alert=False, joined=False, isolated=False)
        self.assertEqual(self.inspect()["selection"]["bothSeeds"], 1)
        self.rows[8].update(isolated=False)
        self.rows[6].update(alert=True, joined=True, isolated=True)
        self.assertEqual(self.inspect()["selection"]["selectedRequests"], [2])
        self.rows[29].update(last=False)
        self.rows[30].update(last=True, segment=0)
        selection = self.inspect()["selection"]
        self.assertEqual(selection["unpairedDeliveries"], 2)
        self.assertEqual(selection["oneSeed"], 0)
        self.facts[2]["segments"].append({"index": 2, "writtenQC": "pass"})
        self.rows[38].update(last=True)
        self.rows[39].update(segment=2)
        selection = self.inspect()["selection"]
        self.assertEqual(selection["unsupportedRequests"], [2])
        self.assertEqual(selection["selectedRequests"], [])

    def test_mixed_receipts_and_position_gaps_stop_the_report(self):
        for record, change in ((self.scores[0], {"token": "1"}), (self.rows[3], {"position": 4}),
                               (self.rows[0], {"last": True}), (self.facts[1], {"script": "other"})):
            with patch.dict(record, change), self.assertRaises(MultimodalError):
                self.inspect()


class KoreanChallengeTests(unittest.TestCase):
    def test_inserting_known_text_in_either_context_preserves_original(self):
        base, extra = list("abcd"), list("12345678")
        original = copy.deepcopy([base, extra])
        for i in (0, 2, 4):
            expected = base[:i] + extra + base[i:]
            absent, paths = challenge.compare(base, i, extra, [base, base])
            self.assertEqual(absent, "review")
            retained, matching = challenge.compare(base, i, extra, [expected, base])
            self.assertEqual(retained, "noTrigger")
            self.assertEqual(long_phones._intersect(paths + matching, len(extra))["unmatchedAll"], 0)
            self.assertEqual(long_phones._intersect(paths * 2, len(extra))["unmatchedAll"], len(extra))
        self.assertEqual([base, extra], original)

    def test_all_optimal_paths_and_minimum_mismatch(self):
        for n, lost, verdict in ((7, 7, "noTrigger"), (8, 8, "review"), (16, 8, "review"), (17, 8, "noTrigger")):
            extra = list("abcdefghijklmnopq")[:n]
            heard = extra[lost:] + ["z"]
            self.assertEqual(challenge.compare(["z"], 0, extra, [heard]*2)[0], verdict)
        repeated = list("abcdeabcde")
        self.assertEqual(challenge.compare(repeated, 0, repeated, [repeated]*2)[0], "noTrigger")
        for observed in ([], [[], repeated], [repeated], [repeated]*3):
            with self.assertRaises(MultimodalError):
                challenge.compare(repeated, 0, repeated, observed)

    def test_track_agreement_includes_disagreement_and_absence(self):
        tracks: list[dict | None] = [placement(True) for _ in range(4)]
        self.assertEqual(recurrence.placement(passage_placement.agree(tracks), 0), "absent")
        tracks[-1] = placement(False)
        self.assertEqual(recurrence.placement(passage_placement.agree(tracks), 0), "mixed")
        tracks[-1] = None
        self.assertEqual(recurrence.placement(passage_placement.agree(tracks), 0), "unavailable")
        with self.assertRaises(MultimodalError):
            recurrence.placement({"absent": [0], "found": [0], "mixed": []}, 0)
