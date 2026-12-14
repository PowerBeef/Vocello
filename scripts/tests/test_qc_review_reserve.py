"""The prospective reserve is score-blind, immutable and independent of cache contents beyond text."""
from __future__ import annotations

from collections import Counter
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))

from qc import review_reserve as reserve, store  # noqa: E402


def frame() -> list[dict]:
    # Synthetic tokens avoid a dependency on the installed licensed corpus.
    return [{"language": lang, "sourceLine": i, "text": store.sha256_text(f"{lang}-{i}")[:30]}
            for lang in store.LANGUAGES for i in range(20)]


class TextReserveTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.layout = store.Layout(Path(tmp.name))
        self.spec = reserve.contract(store.Layout())
        self.config = self.layout.config / "review-reserve-v1.json"
        store.write_json_atomic(self.config, self.spec)
        self.path = self.layout.runs / "original" / "takes.json"
        self.save(self.path, "xyzzy")
        self.packet = self.layout.private / "multimodal" / "frozen" / "reserve.json"

    @staticmethod
    def save(path, text, **extra):
        store.write_json_atomic(path, {"schema": store.TAKES_SCHEMA, "takes": [
            {"language": "english", "text": text, **extra}]})

    def test_quotas_assignment_and_fractions_are_order_independent(self):
        candidates = frame()
        before = reserve._draw(self.spec, candidates, set())
        rows, stats = before
        self.assertEqual(before, reserve._draw(self.spec, candidates[::-1], set()))
        self.assertEqual(Counter(row["cohort"] for row in rows), {"challenge": 48, "surveillance": 96})
        self.assertEqual(Counter(r.get("plannedAxis") for r in rows), {None: 96, **dict.fromkeys(reserve.AXES, 12)})
        self.assertEqual(len({r["text"] for r in rows}), 144)
        self.assertEqual(set(stats), set(store.LANGUAGES))
        for row in rows:
            quota = self.spec[row["cohort"]][row["language"]]
            self.assertEqual(row["inclusion"], {"numerator": quota, "denominator": 20})

    def test_overlap_covers_containment_shared_blocks_and_both_members_of_a_collision(self):
        self.assertTrue(reserve._overlap("abcdefghij", "bcd"))
        self.assertTrue(reserve._overlap("abcdefghij", "zbcdefghix"))
        self.assertFalse(reserve._overlap("abcdefghij", "zbcdefghxx"))
        candidates = frame()
        first = candidates[0]
        collision = {"language": "english", "text": first["text"] + "abc"}
        rows, stats = reserve._draw(self.spec, [*candidates, collision], {candidates[1]["text"]})
        self.assertEqual(stats["chinese"]["eligible"], 18)
        self.assertEqual(stats["english"]["eligible"], 20)
        self.assertTrue({first["text"], collision["text"], candidates[1]["text"]}.isdisjoint(r["text"] for r in rows))
        with self.assertRaisesRegex(ValueError, "insufficient"):
            reserve._draw(self.spec, candidates[8:], set())

    def test_source_and_quota_drift_stop_before_selection(self):
        with patch.object(store, "sha256_file", return_value="unbound"):
            with self.assertRaisesRegex(ValueError, "source identity"):
                reserve._frame(self.layout, self.spec)
        with patch.object(reserve.pool, "verified_file", return_value=False):
            with self.assertRaisesRegex(ValueError, "license"):
                reserve._frame(store.Layout(), self.spec)
        self.spec["challenge"]["japanese"] = True
        store.write_json_atomic(self.config, self.spec)
        with self.assertRaisesRegex(ValueError, "quotas"):
            reserve.contract(self.layout)

    def test_uses_targets_and_references_and_rejects_personal_or_unknown_inputs(self):
        self.save(self.path, "X Y Z.", referenceText="Wuv!")
        bridge = self.layout.private / "multimodal" / "bridge" / "bridge.json"
        store.write_json_atomic(bridge, {"attemptsPerArm": [
            {"request": {"language": "english", "text": "Abc."}, "reference": {"transcript": "DEF!"}}]})
        hashes, prior, later = reserve._archive(self.layout, None)
        self.assertEqual((len(hashes), prior, later), (2, {"xyz", "wuv", "abc", "def"}, set()))
        for extra in ({"personal": True}, {"privacy": "Personal"}, {"referencePersonal": True}):
            self.save(self.path, "xyz", **extra)
            with self.assertRaisesRegex(ValueError, "personal"):
                reserve._archive(self.layout, None)
        store.write_json_atomic(self.path, {"schema": "future"})
        with self.assertRaisesRegex(ValueError, "unsupported"):
            reserve._archive(self.layout, None)
        with self.assertRaisesRegex(ValueError, "missing"):
            reserve._archive(store.Layout(self.layout.root / "other"), None)

    def test_private_replay_rechecks_new_exposures_without_replacement(self):
        with patch.object(reserve, "_frame", return_value=({"xyzzy"}, frame())):
            preview = reserve.reserve(self.layout)
            self.assertFalse(self.packet.exists())
            frozen = reserve.reserve(self.layout, "frozen")
            self.assertEqual(frozen["status"], "NOT_ASSESSED")
            self.assertEqual(frozen["knownPoolTexts"], 1)
            self.assertTrue(frozen["neverGates"])
            self.assertEqual(preview["selectionSHA256"], frozen["selectionSHA256"])
            self.assertNotIn("xyzzy", store.canonical_json(frozen))
            self.assertNotIn("rows", frozen)
            packet = store.read_json(self.packet)
            self.assertNotIn("xyzzy", store.canonical_json(packet))
            with self.assertRaisesRegex(ValueError, "already exists"):
                reserve.reserve(self.layout, "frozen")
            later = self.layout.runs / "later" / "takes.json"
            self.save(later, "unrelated")
            self.assertEqual(reserve.reserve(self.layout, verify="frozen")["operation"], "verified")
            self.save(later, "prefix" + packet["rows"][0]["text"])
            with self.assertRaisesRegex(ValueError, "later"):
                reserve.reserve(self.layout, verify="frozen")
            self.assertEqual(store.read_json(self.packet), packet)
            self.save(self.path, "changed")
            with self.assertRaisesRegex(ValueError, "historical"):
                reserve.reserve(self.layout, verify="frozen")

    def test_design_preserves_selection_and_reports_shared_sources(self):
        candidates = [dict(row, length=i + 1, unit="word", textSHA256=store.sha256_text(row["text"]),
                           sourceSHA256=store.sha256_text(row["language"])) for i, row in enumerate(frame())]
        with patch.object(reserve, "_frame", return_value=(set(), candidates)):
            with self.assertRaisesRegex(ValueError, "verified"):
                reserve.reserve(self.layout, "unverified", plan_modes=True)
            reserve.reserve(self.layout, "frozen")
            original = self.packet.read_bytes()
            summary = reserve.reserve(self.layout, verify="frozen", plan_modes=True)["design"]
            self.assertEqual(original, self.packet.read_bytes())
            self.assertEqual(summary["status"], "NOT_ASSESSED")
            self.assertEqual(summary["sourceFilesInBothCohorts"], 10)
            self.assertEqual(summary["modeTotals"]["surveillance"], dict.fromkeys(("custom", "clone", "design"), 32))
            self.assertEqual(summary["modeTotals"]["challenge"], dict.fromkeys(("custom", "clone", "design"), 16))
            for lang in summary["languages"].values():
                counts = lang["modes"]["surveillance"].values()
                self.assertLessEqual(max(counts) - min(counts), 1)
            rows = store.read_json(self.packet)["rows"]
            self.assertEqual(summary, reserve.design(rows[::-1]))
            self.assertNotIn(rows[0]["text"], str(summary))
            rows[0]["textSHA256"] = rows[1]["textSHA256"]
            with self.assertRaisesRegex(ValueError, "cohorts"):
                reserve.design(rows)

    def test_modified_rows_and_path_escapes_are_refused(self):
        with patch.object(reserve, "_frame", return_value=(set(), frame())):
            for name in ("", "../outside"):
                with self.assertRaises(ValueError):
                    reserve.reserve(self.layout, name)
            reserve.reserve(self.layout, "frozen")
            changed = store.read_json(self.packet)
            changed["rows"][0]["text"] = "changed"
            store.write_json_atomic(self.packet, changed)
            with self.assertRaisesRegex(ValueError, "binding"):
                reserve.reserve(self.layout, verify="frozen")
            (self.packet.parent.parent / "other").symlink_to(self.layout.root, target_is_directory=True)
            with self.assertRaisesRegex(ValueError, "storage"):
                reserve.reserve(self.layout, verify="other")
