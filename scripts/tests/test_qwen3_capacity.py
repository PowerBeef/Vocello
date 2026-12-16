"""Model-free regression cases for the read-only Qwen3 history report."""
from __future__ import annotations

import base64
from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import hashlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import qwen3_capacity as capacity  # noqa: E402
from qc import speech_dynamics  # noqa: E402


def record(events: str, *, prompt: int = 10, target: int = 3, reference: int = 0, frames: int = 80) -> dict:
    return {
        "mode": "clone" if reference else "custom", "usedStreaming": True,
        "requestReceipt": {"samplingPolicy": {"maximumCodecTokens": 2048}, "streaming": True},
        "notes": {"metal4PrefillRows": str(prompt), "metal4TargetTokens": str(target),
                  "metal4ReferenceFrames": str(reference), "metal4HistoryRows": events},
        "timingsMS": {"qwen_generated_code_count": frames},
    }


class HistoryCapacityTests(unittest.TestCase):
    def test_length_projection_separates_known_from_estimated_demand(self):
        # A long prompt gets the extra 128 Talker rows. A full 512-frame
        # priming snapshot must leave room for at least two output frames.
        item = capacity.plan(385, 8, 512, 97, True)
        self.assertEqual(item["talker"], capacity.Demand(482, 1024, 1024, False))
        self.assertEqual(item["decoder"], capacity.Demand(609, 1024, 1024, False))
        self.assertEqual(capacity.plan(10, 276, 0, 976, True)["decoder"].first, 512)
        self.assertEqual(capacity.plan(10, 276, 0, 976, False)["decoder"].first, 1024)
        self.assertEqual(capacity.plan(10, 276, 0, 1046, False)["talker"].final, 2048)
        self.assertEqual(capacity.plan(10, 6, 7980, 20, True)["decoder"].final, 8000)
        self.assertEqual(capacity.plan(32700, 6, 0, 20, True)["talker"].first, 32768)
        for values in [(True, 3, 0, 80), (0, 3, 0, 80), (10, 0, 0, 80), (10, 8, -1, 80),
                       (10, 8, 0, 2049), (32768, 8, 0, 80), (10, 8, 7981, 20)]:
            with self.subTest(values=values), self.assertRaises(ValueError):
                capacity.plan(*values, streaming=True)

    def test_end_of_sequence_has_no_extra_audio_row_and_miss_counts_both_buffers(self):
        first, longer = (capacity.plan(50, 39, 0, frames, True) for frames in (334, 358))
        result = capacity.summarize([first, longer])
        talker, decoder = result["talker"], result["decoder"]
        self.assertEqual(talker["usedRows"], 384 + 408)
        self.assertEqual(talker["finalCapacityRows"], 1024)
        self.assertEqual(talker["growthTakes"], 0)
        trial = talker["split512At384"]
        self.assertEqual((trial["smallerStarts"], trial["extraGrowthTakes"]), (2, 1))
        self.assertEqual((trial["meanInitialPayloadSavedMiB"], trial["payloadDuringMissMiB"]), (14, 98))
        self.assertEqual(decoder["usedRows"], 334 + 358)
        self.assertEqual(decoder["split512At384"]["extraGrowthTakes"], 0)
        self.assertEqual(decoder["split512At384"]["meanInitialPayloadSavedMiB"], 8)

    def test_growth_including_primed_clone_keeps_full_history_and_ignores_scratch_bytes(self):
        sequence = ("decoder/25/256,decoderNewBytes/25/56745600,primed/72/256,primedBytes/72/56745600,"
                    "talker/108/256,prefillNewBytes/108/11534336,talker/257/512,decoder/260/512,"
                    "talkerDone/318/512,decoderDone/282/512,cacheBytes/1/2,snapshotBytes/0/3,prefixHit/0/1")
        actual = capacity.observed(record(sequence, prompt=108, target=12, reference=72, frames=210))
        self.assertEqual(actual["talker"], capacity.Demand(318, 256, 512, False))
        self.assertEqual(actual["decoder"], capacity.Demand(282, 256, 512, False))
        self.assertEqual(capacity.summarize([actual])["decoder"]["growthTakes"], 1)
        for broken in (sequence.replace("primed/72/256,", ""), sequence.replace("primed/72", "primed/73"),
                       sequence.replace("talker/257/512,", ""), sequence.replace("decoder/260/512", "decoder/254/512"),
                       sequence.replace("decoderDone/282/512", "decoderDone/282/256"),
                       sequence.replace("primed/72/256,", "").replace("talker/108/256,", "talker/108/256,primed/72/256,"),
                       sequence.replace("decoder/260/512,talkerDone/318/512", "talkerDone/318/512,decoder/260/512")):
            with self.assertRaises(ValueError):
                capacity.observed(record(broken, prompt=108, target=12, reference=72, frames=210))

    def test_refuse_truncated_repeated_or_inconsistent_allocator_events(self):
        valid = "talker/10/128,decoder/5/128,talkerDone/90/128,decoderDone/80/128"
        self.assertEqual(capacity.observed(record(valid)), capacity.plan(10, 3, 0, 80, True))
        for invalid in ("", valid[:-1], valid + ",decoderDone/80/128", valid.replace("80/", "79/"),
                        valid.replace("10/128", "10/256"), valid.replace("10/128", "11/128"),
                        valid.replace("decoder/", "restored/"), "decoderNewBytes/5/4," * 29 + valid,
                        "decoder/5/128,talker/10/128,talkerDone/90/128,decoderDone/80/128",
                        "talker/10/128,talkerDone/90/128,decoder/5/128,decoderDone/80/128",
                        "talker/10/128,decoder/5/128,decoderDone/80/128,talkerDone/90/128"):
            with self.subTest(events=invalid), self.assertRaises(ValueError):
                capacity.observed(record(invalid))
        wrong_mode = record(valid)
        wrong_mode["requestReceipt"]["streaming"] = False
        with self.assertRaises(ValueError):
            capacity.observed(wrong_mode)

    def test_batch_requires_a_complete_group_in_plan_order_and_equal_single_outputs(self):
        inputs = [{"mode": "custom", "speaker": "fixture"} for _ in range(4)]
        digest = base64.b64encode(bytes(32)).decode()
        entries = [dict(complete=True, finish="end_of_sequence", frames=n, samples=1920 * n,
                        promptRows=50, codes=digest, decoder=digest, entropy=digest, eos=digest)
                   for n in (120, 160, 334, 200)]
        row: dict = dict(indices=list(range(4)), order=[1, 0, 3, 2], fixtureSHA256=digest,
                         previewMS=1, leadMS=2, totalMS=3, single=entries, batch=deepcopy(entries))
        result = capacity.batch_projection(inputs, [row], bytes(32))
        self.assertEqual(result["currentTalkerMiB"], 224)
        self.assertEqual([r["growthQuartets"] for r in result["alternatives"]], [1, 0])
        self.assertEqual(result["alternatives"][0]["payloadDuringMissMiB"], 336)
        for rows in ([], [row, row], [dict(row, order=[1, 0, 3, 3])], [dict(row, indices=[1, 0, 2, 3])],
                     [dict(row, fixtureSHA256="")], [dict(row, leadMS=4)], [dict(row, totalMS=float("inf"))],
                     [dict(row, previewMS=True)], [dict(row, order=[True, 0, 3, 2])],
                     [dict(row, indices=[False, 1, 2, 3])]):
            with self.assertRaises(ValueError):
                capacity.batch_projection(inputs, rows, bytes(32))
        row["single"][0]["complete"] = 1
        with self.assertRaises(ValueError):
            capacity.batch_projection(inputs, [row], bytes(32))
        row["single"][0]["complete"] = True
        row["batch"][1]["frames"] += 1
        with self.assertRaises(ValueError):
            capacity.batch_projection(inputs, [row], bytes(32))

    def test_trace_verifies_content_and_distinguishes_a_missing_marked_section_from_a_refused_parent(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            (folder / "native").mkdir()
            source = {"commit": "a" * 40, "planSHA256": "b" * 64}
            items = [{"language": "korean", "streaming": False, "parent": "refused"},
                     {"language": "japanese", "streaming": True}]
            rows = []
            for i in range(2):
                raw = json.dumps(dict(index=i, promptRows=50, targetTokens=39, codes=[[]] * 358)).encode()
                (folder / "native" / f"trace-{i}.json").write_bytes(raw)
                rows.append(dict(index=i, traceSHA256=hashlib.sha256(raw).hexdigest(),
                                 stats={"frames": 358}, markedReproduced=True if i == 0 else None))
            with patch.object(speech_dynamics, "_restore", return_value=(folder, source, items, {"rows": rows}, {})):
                out = capacity.from_trace("fixture")
                self.assertFalse(out["projectOutcomesAssessed"])
                self.assertEqual(out["withoutOriginalMarkedSection"], 1)
                self.assertEqual(out["explicitlyRefusedParents"], 1)
                self.assertEqual(out["languages"]["japanese"]["talker"]["split512At384"]["extraGrowthTakes"], 1)
                (folder / "native/trace-0.json").write_bytes(b"{}")
                with self.assertRaises(ValueError):
                    capacity.from_trace("fixture")

    def test_errors_withhold_partial_results_and_private_paths(self):
        for argv in (["screen", "--run", "private-test", "--arm", "../private-name"],
                     ["trace", "--session", "../private-name"],
                     ["batch", "--fixture", "private-test", "--test-run", "../private-name"]):
            out, err = io.StringIO(), io.StringIO()
            with redirect_stderr(err), redirect_stdout(out):
                self.assertEqual(capacity.main(argv), 2)
            self.assertEqual(out.getvalue(), "")
            self.assertNotIn("private", err.getvalue())
