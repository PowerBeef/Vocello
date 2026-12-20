#!/usr/bin/env python3
"""Check the five supported Qwen3-TTS conditioning paths against a dense CPU reference.

Run from a clean checkpoint on a quiet Mac with the installed production models.
This writes private synthetic evidence. No playback, remote code or downloads.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import numpy as np

import qwen3_codec
import qwen3_context
import qwen3_full_history
import qwen3_history
import qwen3_reading
from qwen3_dense import CASES, ReferenceFailure, Weights, calculate, check, softmax
from qc import bridge_render, store
from qc.speech_cache import locked

TEST = "Metal4HostIntegrationTests/testMetal4Qwen3ReferenceWithLocalFixture"
CATALOG = Path("Sources/Resources/qwenvoice_production_model_catalog.json")
# SHA-256 of sorted compact JSON. Reviewed Qwen revision links in qwen3-tts-guide.md.
# The local receipt covers the whole hybrid, including both quantization fields.
OFFICIAL = {
    "pro_clone": "093320bd624a13388616f6f81e0645e8d6647ba98ba7180721177fc53e7d1e8f",
    "pro_custom": "de2aa0c6b0de5bda8df417609a8c7fc99cad0b52701dd5a31f8310a3fafbeb4d",
    "pro_design": "fcb425f35982740488253d256181f964d7e3e41411db4772273ba682282f2979",
}
CODEC = "69275ef7b031ae49d77ed335f8a2d45bf28af12d35c89a2bea8e99e969d559f3"
GENERATION = "2926ab41d319d9306885f26aeebdf3127b85f411e6f7e6b590c99ec49a9e6531"


def digest(obj: object) -> str:
    return hashlib.sha256(json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def tokenizer_evidence(native: Path, folders: dict[str, Path], direct: dict[str, str]) -> dict:
    """Supplementary tokenizer.json files do not belong to the model receipt."""
    generated = list((native / "metal4_tokenizers").glob("*.json"))
    check(len(generated) == (0 if len(direct) == len(folders) else 1)
          and all(not p.parent.is_symlink() and not p.is_symlink() and p.is_file() for p in generated),
          "unexpected derived tokenizer files")
    hashes = {k: digest(store.read_json(folders[k] / "tokenizer.json")) for k in direct}
    if generated:
        hashes["derived"] = digest(store.read_json(generated[0]))
    check(len(set(hashes.values())) == 1, "tokenizers differ across the installed models")
    return {"canonicalSHA256": next(iter(hashes.values())), "fromCatalogInputs": bool(generated)}


def models(layout: store.Layout) -> tuple[Path, dict[str, Path]]:
    root = bridge_render.check_models(layout).resolve()
    items = store.read_json(layout.root / CATALOG)["artifacts"]
    check(len(items) == 3 and {d["modelID"] for d in items} == set(OFFICIAL), "unexpected model inventory")
    result = {}
    for item in items:
        model = item["modelID"]
        folder = root / item["folder"]
        config = store.read_json(folder / "config.json")
        base = {k: v for k, v in config.items() if k not in ("quantization", "quantization_config")}
        check(digest(base) == OFFICIAL[model], f"{model} differs from reviewed Qwen configuration")
        check(digest(store.read_json(folder / "speech_tokenizer/config.json")) == CODEC,
              f"{model} differs from reviewed codec")
        check(digest(store.read_json(folder / "generation_config.json")) == GENERATION,
              f"{model} differs from reviewed sampling file")
        result[model] = folder
    return root, result


def compare(expected: dict, row: dict, precision: str) -> dict:
    """Gross numeric drift checks for these fixtures only. No perceptual claim."""
    check(precision in ("fp16", "fp32"), "unknown KV precision")
    check(set(row) == {"prefix", "tail", "pad", "steps", "forced", "hidden", "logits", "codes"}, "incomplete output")
    steps = row["steps"]
    check(steps == expected["steps"] and all(type(i) is int for i in steps), "wrong history positions")
    errors = {}
    for name in ("prefix", "tail", "pad", "forced", "hidden", "logits"):
        a = expected[name]
        b = np.asarray(row[name])
        shape = (a.size,) if name == "prefix" else a.shape
        check(b.dtype.kind in "iuf" and b.shape == shape and bool(np.isfinite(b).all() and np.isfinite(a).all()),
              f"invalid {name} vector")
        delta = np.abs(b.reshape(a.shape) - a)
        errors[name] = float(delta.max())
    codes = row["codes"]
    check(isinstance(codes, list) and len(codes) == 2
          and all(isinstance(f, list) and len(f) == 16 and all(type(i) is int and 0 <= i < 2048 for i in f)
                  for f in codes), "invalid greedy frames")
    # Compare raw softmax on the legal domain. EOS becomes available after
    # two groups. This check deliberately precedes temperature and top-k.
    distances = []
    for i, step in enumerate(steps):
        legal = [*range(2048), 2150] if step >= 2 else list(range(2048))
        a, b = (np.asarray(x["logits"][i], dtype=float)[legal] for x in (expected, row))
        distances.append(float(np.abs(softmax(a) - softmax(b)).sum() / 2))
    variation = max(distances)
    matches = [[x == y for x, y in zip(left, right, strict=True)]
               for left, right in zip(codes, expected["codes"], strict=True)]
    full = precision == "fp32"
    passed = (max(errors[k] for k in ("prefix", "tail", "pad", "forced")) <= 1e-4
              and max(errors["hidden"], errors["logits"]) <= (0.005 if full else 0.1)
              and variation <= (0.001 if full else 0.025) and all(all(frame) for frame in matches))
    return {"rows": len(expected["prefix"]), "steps": steps, "maxAbs": errors, "maxLegalTV": variation,
            "legalTV": distances, "codesEqual": [sum(f) for f in matches],
            "firstDifferentBook": [None if all(f) else f.index(False) for f in matches],
            "minResidualGap": expected["minResidualGap"], "passed": passed}


def native_receipt(folder: Path, head: str, *, selection: str = TEST) -> dict:
    build = store.read_json(folder / "build-receipt.json")
    summary = store.read_json(folder / "core.test-results.json")
    check(build["gitRevision"] == head and build["status"] == "passed" and build["configuration"] == "Release"
          and build["optimization"] == "O" and build["scheme"] == "QwenVoice",
          "wrong or nonoptimized test build")
    check(summary["complete"] is True and summary["consistent"] is True and
          summary["counts"] == {"failed": 0, "passed": 1, "skipped": 0, "total": 1}
          and len(summary["tests"]) == 1, "missing or incomplete native evaluation")
    test = summary["tests"][0]
    check(f"{test['suite']}/{test['test']}" == selection and test["verdict"] == "passed", "wrong test selection")
    return {"run": folder.name, "buildSHA256": store.sha256_file(folder / "build-receipt.json"),
            "summarySHA256": store.sha256_file(folder / "core.test-results.json")}


def capture(layout: store.Layout, folder: Path) -> Path:
    env = {**os.environ, "QWENVOICE_DEBUG": "1", "VOCELLO_TEST_BENCH_FIXTURE": str(folder)}
    log = folder / "capture.log"
    with log.open("xb") as output:
        status = subprocess.run(["scripts/macos_test.sh", "--lead-only", "core-test", "--only", TEST],
                                cwd=layout.root, env=env, stdout=output, stderr=subprocess.STDOUT)
    check(status.returncode == 0, "native capture failed, see private capture.log")
    return captured_test(layout, folder)


def captured_test(layout: store.Layout, folder: Path) -> Path:
    log = folder / "capture.log"
    check(log.resolve() == log, "invalid capture log")
    names = re.findall(r"core-test evidence · (mac-core-[A-Za-z0-9-]+)", log.read_text(errors="replace"))
    check(len(names) == 1, "missing native run ID")
    artifacts = layout.root / "build/artifacts/macos/tests" / names[0]
    check(all((artifacts / name).resolve() == artifacts / name
              for name in ("build-receipt.json", "core.test-results.json")), "invalid receipt path")
    return artifacts


def fixture_inputs(layout: store.Layout, head: str, folder: Path, folders: dict[str, Path], traces: list[str],
                   *, prepare: bool, talker: bool, predictor: bool, context: bool,
                   sampler: bool = False) -> tuple[dict, list, list]:
    check((not predictor or talker) and not (talker and context)
          and (not sampler or (talker and not predictor))
          and (bool(traces) or not (talker or context)), "invalid history mode")
    direct = {m: store.sha256_file(p / "tokenizer.json") for m, p in folders.items() if (p / "tokenizer.json").exists()}
    history = qwen3_codec.traces(layout, traces, folder, prepare=prepare)
    plan: dict = {"schemaVersion": 1, "traces": [row["traceSHA256"] for row in history],
                  "sourcesSHA256": digest(history), "commit": head, "numpy": np.__version__,
                  "catalogSHA256": store.sha256_file(layout.root / CATALOG), "directTokenizerSHA256": direct}
    inputs = []
    if talker:
        plan["history"], inputs = qwen3_history.sources(layout, traces, history)
    if predictor:
        plan["predictorHistory"] = True
    if sampler:
        plan["samplerHistory"] = True
    if context:
        plan["decoderContext"] = True
    return plan, history, inputs


def assess(layout: store.Layout, folder: Path, traces: list[str], plan: dict, signature: str,
           artifacts: Path, folders: dict[str, Path]) -> dict:
    """Use the same checked files and CPU calculations on capture and replay."""
    native = folder / "native"
    check((folder / "plan.json").resolve() == folder / "plan.json"
          and store.sha256_file(folder / "plan.json") == signature
          and (native / "complete.sha256").resolve() == native / "complete.sha256"
          and (native / "complete.sha256").read_bytes().hex() == signature, "fixture identity changed")
    head = plan["commit"]
    check(isinstance(head, str) and bool(re.fullmatch("[0-9a-f]{40}", head)), "invalid source commit")
    proof = native_receipt(artifacts, head)
    talker_history = "history" in plan
    predictor_history = plan.get("predictorHistory") is True
    sampler_history = plan.get("samplerHistory") is True
    decoder_context = plan.get("decoderContext") is True
    verified, history, inputs = fixture_inputs(
        layout, head, folder, folders, traces, prepare=False, talker=talker_history,
        predictor=predictor_history, context=decoder_context, sampler=sampler_history)
    check(digest(plan) == digest(verified), "trace, tokenizer, catalog or environment changed")
    tokenizer = tokenizer_evidence(native, folders, verified["directTokenizerSHA256"])
    trajectory = qwen3_history.analyze(folder, history, inputs, sampler=sampler_history) if talker_history else []
    residuals = qwen3_history.predictor(folder, history) if predictor_history else []
    context = qwen3_context.analyze(native, history) if decoder_context else []
    codec = [] if talker_history or decoder_context else qwen3_codec.analyze(layout, folder, history)
    comparisons = {}
    for model, path in folders.items():
        weights = Weights(path / "model.safetensors")
        for case, owner in CASES.items():
            if owner != model:
                continue
            expected = calculate(weights, case)
            for precision in ("fp32", "fp16"):
                name = f"{case}-{precision}"
                raw = native / (name + ".json")
                check(raw.resolve() == raw and raw.stat().st_size < 4_000_000, "invalid capture path or size")
                result = compare(expected, store.read_json(raw), precision)
                comparisons[name] = {**result, "sha256": store.sha256_file(raw)}
        del weights
    check(len(comparisons) == 2 * len(CASES), "missing reference cases")
    matched = not sampler_history or (bool(trajectory) and all(
        row["sampler"]["offRecordedDraw"] == 0 for row in trajectory))
    return {**plan, "native": proof, "planSHA256": signature, "tokenizer": tokenizer, "cases": comparisons,
            "talkerHistory": trajectory, "predictor": residuals, "codec": codec, "context": context,
            "passed": matched and all(row["passed"] for row in comparisons.values()), "neverGates": True}


def run(layout: store.Layout, session: str, traces: list[str], *, talker_history: bool = False,
        decoder_context: bool = False, predictor_history: bool = False, sampler_history: bool = False) -> dict:
    check(os.environ.get("QVOICE_LEAD_ONLY") == "1", "confirm exclusive host ownership before running")
    check(bool(re.fullmatch("[a-z0-9][a-z0-9-]{0,63}", session)), "use a short lowercase run ID")
    talker_history = talker_history or predictor_history or sampler_history
    check(not (predictor_history and sampler_history), "choose one history check")
    check(not (talker_history or decoder_context) or bool(traces), "history checks require a saved trace session")
    check(not (talker_history and decoder_context), "choose one history check")
    folder = layout.private / "qwen3-reference" / session
    check(folder.resolve() == folder and not folder.exists(), "use a fresh private run ID")
    with locked(layout, operation="qwen3-reference") as head:
        root, folders = models(layout)
        folder.mkdir(parents=True, mode=0o700)
        (folder / "models").symlink_to(root, target_is_directory=True)
        plan, _, _ = fixture_inputs(layout, head, folder, folders, traces, prepare=True, talker=talker_history,
                                    predictor=predictor_history, context=decoder_context, sampler=sampler_history)
        store.write_json_atomic(folder / "plan.json", plan)
        signature = store.sha256_file(folder / "plan.json")
    # The native lane takes its own host lock.
    artifacts = capture(layout, folder)
    with locked(layout, operation="qwen3-reference") as current:
        check(head == current and (folder / "models").resolve() == root and models(layout) == (root, folders),
              "fixture identity changed")
        report = assess(layout, folder, traces, plan, signature, artifacts, folders)
    store.write_json_atomic(folder / "result.json", report)
    return report


def replay(layout: store.Layout, session: str, traces: list[str], *,
           dense_indices: list[int] | None = None, reading: bool = False,
           influence: list[str] | None = None, feedback: str | None = None) -> dict:
    """Rebuild the entire CPU result without invoking Xcode, changing a file or sampling speech."""
    check(os.environ.get("QVOICE_LEAD_ONLY") == "1", "confirm exclusive host ownership before running")
    check(bool(re.fullmatch("[a-z0-9][a-z0-9-]{0,63}", session)), "use a short lowercase run ID")
    folder = layout.private / "qwen3-reference" / session
    check(feedback is None or (dense_indices is not None and feedback in ("first", "all", "both")),
          "feedback requires a dense Talker replay")
    check(not influence or reading, "influence requires reading")
    check(not reading or dense_indices is not None, "reading requires a dense Talker replay")
    with locked(layout, operation="qwen3-reference-replay") as current:
        plan_file, output = folder / "plan.json", folder / "result.json"
        check(all(p.resolve() == p and p.is_file() for p in (plan_file, output)), "invalid retained files")
        signature, original = store.sha256_file(plan_file), store.sha256_file(output)
        plan, saved = store.read_json(plan_file), store.read_json(output)
        check(isinstance(plan, dict) and isinstance(saved, dict), "invalid retained diagnostics")
        check(saved["planSHA256"] == signature and saved["neverGates"] is True, "invalid retained plan")
        check(bool(plan["traces"]) == bool(traces), "repeat the original --trace arguments in order")
        check(feedback is None or plan.get("predictorHistory") is True, "feedback needs a predictor capture")
        probes = None
        if dense_indices is not None:
            check("history" in plan, "dense Talker needs a retained Talker or predictor capture")
            selected = qwen3_full_history.selection(len(plan["traces"]), dense_indices)
            probes = (qwen3_reading.influences(layout, influence, [plan["traces"][i] for i in selected])
                      if influence else None)
        artifacts = captured_test(layout, folder)
        root, folders = models(layout)
        check((folder / "models").resolve() == root, "model directory changed")
        report = assess(layout, folder, traces, plan, signature, artifacts, folders)
        # Initial v1 captures omitted fields for later, unrequested history checks.
        for field in ("talkerHistory", "predictor", "context"):
            saved.setdefault(field, [])
        check(digest(report) == digest(saved) and store.sha256_file(output) == original
              and store.sha256_file(plan_file) == signature, "recalculation disagrees with retained evidence")
        extra = {}
        passed = report["passed"]
        if dense_indices is not None:
            verified, _, requests = fixture_inputs(
                layout, plan["commit"], folder, folders, traces, prepare=False, talker=True,
                predictor=plan.get("predictorHistory") is True, context=False, sampler=plan.get("samplerHistory") is True)
            check(digest(verified) == digest(plan), "changed dense Talker inputs")
            dense = qwen3_full_history.analyze(
                folder, folders["pro_custom"], requests, report["talkerHistory"], dense_indices,
                reading=reading, probes=probes, feedback=feedback, predictor=report["predictor"])
            extra = {"denseTalker": dense, "capturePassed": passed}
            passed = passed and dense["withinTolerance"]
        return {"replayed": True, "neverGates": True, "passed": passed, **extra,
                "captureCommit": report["commit"], "replayCommit": current, "resultSHA256": original,
                "run": report["native"]["run"], "cases": len(report["cases"]), "traces": len(report["traces"]),
                "steps": sum(row["steps"] for row in report["talkerHistory"]),
                "controlDrawMismatches": sum(row["paths"][0]["offRecordedDraw"] for row in report["talkerHistory"]),
                "shaderDrawMismatches": (sum(row["sampler"]["offRecordedDraw"] for row in report["talkerHistory"])
                                         if plan.get("samplerHistory") is True else None),
                "predictorGroups": sum(row["frames"] for row in report["predictor"]),
                "contextGroups": sum(row["frames"] for row in report["context"]),
                "codecGroups": sum(row["frames"] for row in report["codec"])}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--session", required=True, help="run ID under build/private/qc/qwen3-reference")
    parser.add_argument("--trace", action="append", default=[],
                        help="optional saved speech trace session, once per original and four-ending set")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--replay", action="store_true",
                      help="recompute a retained result on the CPU with the original --trace arguments")
    mode.add_argument("--talker-history", action="store_true",
                      help="on --trace inputs, compare both Talker KV precisions instead of replaying the codec")
    mode.add_argument("--predictor-history", action="store_true",
                      help="extend the Talker check to residual prediction with both choices of KV precision")
    mode.add_argument("--sampler-history", action="store_true",
                      help="replay the Metal sampler on each recorded prefix with FP16 KV, keeping the FP64 check")
    mode.add_argument("--decoder-context", action="store_true",
                      help="on --trace inputs, compare decoder context choices with the same FP32 matrices")
    parser.add_argument("--dense-talker", action="store_true",
                        help="with --replay, also compute full CPU logits for the retained Talker histories")
    parser.add_argument("--reading", action="store_true",
                        help="on dense replay, trace target positions and recorded stop opportunities")
    parser.add_argument("--feedback", choices=("first", "all", "both"),
                        help="on dense predictor replay, feed back one or all differing residual groups")
    parser.add_argument("--influence", action="append", default=[],
                        help="with --reading, bind a retained text-influence session, repeat for both languages")
    parser.add_argument("--history-index", action="append", default=[], type=int,
                        help="limit --dense-talker to this zero-based history position, repeatable")
    args = parser.parse_args()
    if args.feedback and not args.dense_talker:
        parser.error("use --replay --dense-talker with --feedback")
    if args.influence and not args.reading:
        parser.error("use --reading with --influence")
    if (args.dense_talker and not args.replay) or ((args.history_index or args.reading) and not args.dense_talker):
        parser.error("use --replay --dense-talker with --history-index or --reading")
    os.umask(0o077)
    try:
        if args.replay:
            report = replay(store.Layout(), args.session, args.trace,
                            dense_indices=args.history_index if args.dense_talker else None, reading=args.reading,
                            influence=args.influence, feedback=args.feedback)
        else:
            report = run(store.Layout(), args.session, args.trace, talker_history=args.talker_history,
                         decoder_context=args.decoder_context, predictor_history=args.predictor_history,
                         sampler_history=args.sampler_history)
    except ReferenceFailure as error:
        print(f"Reference check failed ({error}).", file=sys.stderr)
        return 2
    except (OSError, KeyError, IndexError, AttributeError, TypeError, ValueError, OverflowError, RuntimeError) as error:
        print(f"Reference check failed ({type(error).__name__}). See private evidence.", file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
