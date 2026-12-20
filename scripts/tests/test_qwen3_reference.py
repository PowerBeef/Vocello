"""Model-free checks for the independent Qwen3 numerical diagnostic."""
from __future__ import annotations

from contextlib import nullcontext
from copy import deepcopy
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import qwen3_reference as reference  # noqa: E402
from qc import store  # noqa: E402
from qwen3_dense import Weights, attention, norm, rotary, unpack  # noqa: E402


class DenseCalculationTests(unittest.TestCase):
    def test_affine_columns_and_group_boundaries(self):
        for bits, word, lanes in ((4, 0x76543210, 8), (8, 0x03020100, 4)):
            words = np.full((2, 128 // lanes), word, dtype=np.uint32)
            scales = np.array([[1, 2], [3, 4]], dtype=np.float32)
            offsets = np.array([[8, 4], [0, -5]], dtype=np.float32)
            expected = [[(i % lanes) * scales[r, i // 64] + offsets[r, i // 64] for i in range(128)]
                        for r in range(2)]
            np.testing.assert_array_equal(unpack(words, scales, offsets, bits), expected)
            with self.assertRaises(ValueError):
                unpack(words[:, :-1], scales, offsets, bits)

    def test_bfloat16_rows_respect_the_safetensors_offset(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "model.safetensors"
            header = json.dumps({"talker.a": {"dtype": "BF16", "data_offsets": [4, 12], "shape": [2, 2]}}).encode()
            data = np.array([0, 0, 0x3F80, 0xBF80, 0x4000, 0x3F00], dtype="<u2")
            path.write_bytes(len(header).to_bytes(8, "little") + header + data.tobytes())
            weights = Weights(path)
            np.testing.assert_array_equal(weights.tensor("a", [1, 0]), [[2, .5], [1, -1]])

    def test_attention_is_causal_and_repeats_adjacent_heads(self):
        q = np.zeros((2, 4, 2))
        k = np.zeros((2, 2, 2))
        values = np.arange(8).reshape(2, 2, 2)
        np.testing.assert_array_equal(attention(q, k, values), [
            [0, 1, 0, 1, 2, 3, 2, 3], [2, 3, 2, 3, 4, 5, 4, 5],
        ])
        # Every query now assigns 3x the probability to the second position.
        q[:, :, 0] = 2 ** .5
        k[1, :, 0] = np.log(3)
        np.testing.assert_allclose(attention(q, k, values)[1], [3, 4, 3, 4, 5, 6, 5, 6], atol=1e-6)

    def test_rotary_pairs_halves_and_norm_uses_the_last_axis(self):
        x = np.array([[[1, 2, 0, 0]], [[1, 2, 0, 0]]], dtype=np.float32)
        expected = [np.cos(1), 2 * np.cos(.001), np.sin(1), 2 * np.sin(.001)]
        np.testing.assert_array_equal(rotary(x)[0], x[0])
        np.testing.assert_allclose(rotary(x)[1, 0], expected, atol=1e-6)
        np.testing.assert_allclose(norm(x, np.ones(4)), x / np.sqrt(1.25 + 1e-6), atol=1e-6)


class ReferenceEvidenceTests(unittest.TestCase):
    def setUp(self):
        self.expected = {k: np.zeros(shape) for k, shape in (
            ("prefix", (3, 2048)), ("forced", (1, 2048)), ("pad", (2048,)),
            ("tail", (2, 2048)), ("hidden", (2, 2048)), ("logits", (2, 3072)),
        )}
        self.row = {k: (a.flatten() if k == "prefix" else a).tolist()
                    for k, a in self.expected.items()}
        self.row.update(steps=[0, 1], codes=[list(range(16)), list(range(16))])
        self.expected.update(steps=[0, 1], codes=deepcopy(self.row["codes"]), minResidualGap=.1)

    def test_only_the_numeric_checks_use_precision_specific_tolerances(self):
        for precision in ("fp16", "fp32"):
            self.assertTrue(reference.compare(self.expected, self.row, precision)["passed"])
            for name in ("prefix", "pad"):
                row = deepcopy(self.row)
                row[name][0] += .001
                self.assertFalse(reference.compare(self.expected, row, precision)["passed"])
            row = deepcopy(self.row)
            row["forced"][0][1] = .001
            self.assertFalse(reference.compare(self.expected, row, precision)["passed"])
        self.row["logits"][1][2150] += .03
        result = reference.compare(self.expected, self.row, "fp32")
        self.assertFalse(result["passed"])
        self.assertEqual(result["maxLegalTV"], 0)
        self.assertTrue(reference.compare(self.expected, self.row, "fp16")["passed"])

    def test_rejects_silent_mismatches_and_incomplete_captures(self):
        self.row["codes"][1][9] += 1
        result = reference.compare(self.expected, self.row, "fp16")
        self.assertFalse(result["passed"])
        self.assertEqual(result["firstDifferentBook"], [None, 9])
        for name, value in (("tail", []), ("logits", [0]), ("codes", [0] * 15), ("steps", [0, 2]),
                            ("codes", [[False] * 16] * 2),
                            ("prefix", [float("nan")] * 6144), ("prefix", ["0"] * 6144)):
            with self.assertRaises(ValueError):
                reference.compare(self.expected, {**self.row, name: value}, "fp32")

    def test_conditional_eos_and_forbidden_codebook_entries(self):
        self.expected["steps"] = self.row["steps"] = [0, 5]
        for step, index in [(0, 2150), (1, 2148), (1, 3071)]:
            self.row["logits"][step][index] = 10
        self.assertEqual(reference.compare(self.expected, self.row, "fp16")["maxLegalTV"], 0)
        self.row["logits"][1][2150] = 10
        self.assertGreater(reference.compare(self.expected, self.row, "fp16")["maxLegalTV"], .9)

    def test_optimized_receipt_must_name_the_completed_single_test_at_this_commit(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            suite, test = reference.TEST.split("/")
            build = {"gitRevision": "a", "status": "passed", "configuration": "Release",
                     "optimization": "O", "scheme": "QwenVoice"}
            summary = {"complete": True, "consistent": True,
                       "counts": {"failed": 0, "passed": 1, "skipped": 0, "total": 1},
                       "tests": [{"suite": suite, "test": test, "verdict": "passed"}]}
            (root / "build-receipt.json").write_text(json.dumps(build))
            path = root / "core.test-results.json"
            path.write_text(json.dumps(summary))
            self.assertEqual(reference.native_receipt(root, "a")["run"], root.name)
            with self.assertRaises(ValueError):
                reference.native_receipt(root, "b")
            for change in ({"status": "failed"}, {"configuration": "Debug"}, {"optimization": "Onone"}):
                (root / "build-receipt.json").write_text(json.dumps({**build, **change}))
                with self.assertRaises(ValueError):
                    reference.native_receipt(root, "a")
            (root / "build-receipt.json").write_text(json.dumps(build))
            for change in ({"complete": False}, {"consistent": False}, {"tests": []},
                           {"tests": [{"suite": suite, "test": "other", "verdict": "passed"}]}):
                path.write_text(json.dumps({**summary, **change}))
                with self.assertRaises(ValueError):
                    reference.native_receipt(root, "a")

    def test_direct_and_derived_tokenizers_compare_parsed_content(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            direct = root / "tokenizer.json"
            cached = root / "metal4_tokenizers" / "cache.json"
            folders = {"direct": root, "legacy": root / "legacy"}
            direct.write_text('{"a": true, "b": 1}')
            markers = {"direct": store.sha256_file(direct)}
            with self.assertRaises(ValueError):
                reference.tokenizer_evidence(root, folders, markers)
            store.write_json_atomic(cached, {"b": 1, "a": True})
            self.assertTrue(reference.tokenizer_evidence(root, folders, markers)["fromCatalogInputs"])
            store.write_json_atomic(cached, {"a": 1, "b": 1})
            with self.assertRaises(ValueError):
                reference.tokenizer_evidence(root, folders, markers)


class ReferenceReplayTests(unittest.TestCase):
    def test_shader_mismatch_fails_diagnostic_without_erasing_the_cpu_result(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            layout = store.Layout(root=root)
            folder = layout.private / "qwen3-reference" / "sample"
            (folder / "native").mkdir(parents=True)
            (folder / "models").symlink_to(root, target_is_directory=True)
            plan = {"commit": "1" * 40, "traces": ["a"], "history": [{}],
                    "samplerHistory": True, "directTokenizerSHA256": {}}
            store.write_json_atomic(folder / "plan.json", plan)
            signature = store.sha256_file(folder / "plan.json")
            (folder / "native/complete.sha256").write_bytes(bytes.fromhex(signature))
            with (
                patch.dict(reference.os.environ, {"QVOICE_LEAD_ONLY": "1"}),
                patch.object(reference, "locked", return_value=nullcontext("2" * 40)),
                patch.object(reference, "captured_test", return_value=root),
                patch.object(reference, "native_receipt", return_value={"run": "fixture"}),
                patch.object(reference, "models", return_value=(root, {})),
                patch.object(reference, "fixture_inputs", return_value=(plan, [{}], [{}])),
                patch.object(reference, "tokenizer_evidence", return_value={}),
                patch.object(reference, "CASES", {}),
                patch.object(reference.qwen3_history, "analyze") as analyze,
            ):
                for changed in (0, 1):
                    analyze.return_value = [{"sampler": {"offRecordedDraw": changed},
                                             "paths": [{"offRecordedDraw": 1}], "steps": 4}]
                    report = reference.assess(layout, folder, ["a"], plan, signature, root, {})
                    self.assertIs(analyze.call_args.kwargs["sampler"], True)
                    self.assertEqual(report["passed"], not changed)
                    store.write_json_atomic(folder / "result.json", report)
                    result = reference.replay(layout, "sample", ["a"])
                    self.assertEqual(result["passed"], not changed)
                    self.assertEqual(result["shaderDrawMismatches"], changed)
                    self.assertEqual(result["controlDrawMismatches"], 1)
                analyze.return_value = []
                self.assertFalse(reference.assess(layout, folder, ["a"], plan, signature, root, {})["passed"])

    def test_historical_replay_recomputes_without_native_capture_or_mutation(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            layout = store.Layout(root=root)
            historical, current = "1" * 40, "2" * 40
            folder = layout.private / "qwen3-reference" / "sample"
            folder.mkdir(parents=True)
            (folder / "models").symlink_to(root / "weights", target_is_directory=True)
            artifacts = root / "build/artifacts/macos/tests/mac-core-trial"
            artifacts.mkdir(parents=True)
            (folder / "capture.log").write_text("core-test evidence · mac-core-trial\n")
            suite, test = reference.TEST.split("/")
            store.write_json_atomic(artifacts / "build-receipt.json", {
                "gitRevision": historical, "status": "passed", "configuration": "Release",
                "optimization": "O", "scheme": "QwenVoice"})
            store.write_json_atomic(artifacts / "core.test-results.json", {
                "complete": True, "consistent": True, "counts": {"failed": 0, "passed": 1, "skipped": 0, "total": 1},
                "tests": [{"suite": suite, "test": test, "verdict": "passed"}]})
            store.write_json_atomic(root / reference.CATALOG, {})
            model_dir = root / "weights" / "pro_custom"
            store.write_json_atomic(model_dir / "tokenizer.json", {"a": True})
            folders = {"pro_custom": model_dir}
            plan, _, _ = reference.fixture_inputs(layout, historical, folder, folders, [], prepare=True,
                                                   talker=False, predictor=False, context=False)
            store.write_json_atomic(folder / "plan.json", plan)
            signature = store.sha256_file(folder / "plan.json")
            native = folder / "native"
            native.mkdir()
            (native / "complete.sha256").write_bytes(bytes.fromhex(signature))
            capture = native / "test-fp16.json"
            for precision in ("fp16", "fp32"):
                store.write_json_atomic(native / f"test-{precision}.json", {"case": 1})
            out = folder / "result.json"
            with (
                patch.dict(reference.os.environ, {"QVOICE_LEAD_ONLY": "1"}),
                patch.object(reference, "locked", return_value=nullcontext(current)),
                patch.object(reference, "models", return_value=(root / "weights", folders)),
                patch.object(reference, "CASES", {"test": "pro_custom"}),
                patch.object(reference, "Weights"),
                patch.object(reference, "calculate"),
                patch.object(reference, "compare", return_value={"passed": True}),
                patch.object(reference, "capture", side_effect=AssertionError("unexpected Xcode invocation")),
            ):
                saved = reference.assess(layout, folder, [], plan, signature, artifacts, folders)
                for key in ("predictor", "talkerHistory", "context"):
                    del saved[key]  # Early captures predate optional diagnostics.
                store.write_json_atomic(out, saved)
                original = out.read_bytes()
                result = reference.replay(layout, "sample", [])
                self.assertTrue(result["replayed"] and result["passed"] and result["neverGates"])
                self.assertIsNone(result["shaderDrawMismatches"])
                self.assertEqual((result["captureCommit"], result["replayCommit"]), (historical, current))
                self.assertEqual(result["cases"], 2)
                self.assertNotIn("denseTalker", result)
                with self.assertRaisesRegex(ValueError, "Talker or predictor"):
                    reference.replay(layout, "sample", [], dense_indices=[])
                with self.assertRaisesRegex(ValueError, "predictor capture"):
                    reference.replay(layout, "sample", [], dense_indices=[], feedback="first")
                with self.assertRaisesRegex(ValueError, "dense Talker"):
                    reference.replay(layout, "sample", [], feedback="both")
                self.assertEqual(out.read_bytes(), original)
                changed = deepcopy(saved)
                changed["passed"] = False
                store.write_json_atomic(out, changed)
                with self.assertRaises(ValueError):
                    reference.replay(layout, "sample", [])
                out.write_bytes(original)
                capture.write_text('{"case": 2}')
                with self.assertRaises(ValueError):
                    reference.replay(layout, "sample", [])
                store.write_json_atomic(capture, {"case": 1})
                (native / "complete.sha256").write_bytes(bytes(32))
                with self.assertRaises(ValueError):
                    reference.replay(layout, "sample", [])
                (native / "complete.sha256").write_bytes(bytes.fromhex(signature))
                store.write_json_atomic(root / reference.CATALOG, {"different": True})
                with self.assertRaises(ValueError):
                    reference.replay(layout, "sample", [])
                self.assertEqual(out.read_bytes(), original)

    def test_replay_rejects_wrong_mode_paths_and_missing_ownership(self):
        layout = store.Layout()
        with patch.dict(reference.os.environ, {"QVOICE_LEAD_ONLY": ""}):
            with self.assertRaises(ValueError):
                reference.replay(layout, "sample", [])
        with patch.dict(reference.os.environ, {"QVOICE_LEAD_ONLY": "1"}):
            for name in ("", "../sample", "/tmp/trial", "a" * 65):
                with self.assertRaises(ValueError):
                    reference.replay(layout, name, [])
        for traces, talker, predictor, context in [([], True, False, False), (["a"], False, True, False),
                                                   (["a"], True, False, True), ([], False, False, True)]:
            with self.assertRaises(ValueError):
                reference.fixture_inputs(layout, "1" * 40, Path("."), {}, traces, prepare=False,
                                         talker=talker, predictor=predictor, context=context)
        for talker, predictor in [(False, False), (True, True)]:
            with self.assertRaisesRegex(ValueError, "invalid history mode"):
                reference.fixture_inputs(layout, "1" * 40, Path("."), {}, ["a"], prepare=False,
                                         talker=talker, predictor=predictor, context=False, sampler=True)


class CodecDiagnosticTests(unittest.TestCase):
    def test_trace_binding_rejects_changed_or_missing_copies_and_duplicate_sources(self):
        with tempfile.TemporaryDirectory() as temp:
            layout = store.Layout(root=Path(temp).resolve())
            original = layout.private / "multimodal" / "synthetic"
            folder = layout.private / "qwen3-reference" / "trial"
            (original / "native").mkdir(parents=True)
            folder.mkdir(parents=True)
            rows = []
            for i in range(4):
                src = original / "native" / f"trace-{i}.json"
                store.write_json_atomic(src, {"index": i})
                rows.append({"stats": {"frames": 2}, "index": i,
                             "stages": {}, "traceSHA256": store.sha256_file(src)})
            restored = (original, {"secondary": True}, [], {"rows": rows}, {})
            bind = reference.qwen3_codec.traces
            with patch.object(reference.qwen3_codec.speech_dynamics, "_restore", return_value=restored):
                saved = bind(layout, ["synthetic"], folder, prepare=True)
                self.assertEqual(saved, bind(layout, ["synthetic"], folder, prepare=False))
                for names in (["synthetic", "synthetic"], ["synthetic", "other"]):
                    with self.assertRaises(ValueError):
                        bind(layout, names, folder, prepare=False)
                saved_path = folder / "trace-2.json"
                store.write_json_atomic(saved_path, {"changed": True})
                with self.assertRaises(ValueError):
                    bind(layout, ["synthetic"], folder, prepare=False)
                saved_path.unlink()
                with self.assertRaises(FileNotFoundError):
                    bind(layout, ["synthetic"], folder, prepare=False)

    def test_final_complete_window_is_included(self):
        for size in (4096, 8192):
            for length, count in ((size - 1, 0), (size, 1), (size + 1024, 2)):
                signal = np.full(length, .5)
                self.assertEqual(reference.qwen3_codec.cepstrum(signal, signal, size)["windows"], count)

    def test_empty_quiet_and_bad_signals_never_report_a_peak(self):
        quiet = np.zeros(65536)
        for size in (4096, 8192):
            for wave in (quiet, quiet[:1]):
                self.assertEqual(reference.qwen3_codec.cepstrum(wave, wave, size), {"windows": 0})
            with self.assertRaises(ValueError):
                reference.qwen3_codec.cepstrum(quiet, quiet[:-1], size)
            with self.assertRaises(ValueError):
                reference.qwen3_codec.cepstrum(np.full(200, np.nan), quiet[:200], size)

    def test_locates_adjacent_delays_and_uses_one_window_mask(self):
        rng = np.random.default_rng(4255)
        dry = rng.normal(size=240_000) * .07
        for size in (4096, 8192):
            observed = reference.qwen3_codec.cepstrum(dry, dry, size)
            for delay in (936, 960, 984):
                wet = dry.copy()
                wet[delay:] += .2 * dry[:-delay]
                point = reference.qwen3_codec.cepstrum(wet, dry, size)
                self.assertEqual(point["windows"], observed["windows"])
                self.assertEqual(point["peakSample36to44ms"], delay)
                if delay == 960:
                    self.assertGreater(point["ratio"], 10 * abs(observed["ratio"]))
                self.assertEqual(reference.qwen3_codec.cepstrum(wet, dry * 0, size), {"windows": 0})
