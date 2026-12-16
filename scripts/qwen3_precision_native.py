#!/usr/bin/env python3
"""Test-only uniform Q8 fixture for the existing five symbolic Metal 4 conditioning paths.

Reads verified BF16 parents and an installed-hybrid native control at the same checkpoint.
No speech, cache replacement, registry update, model activation or production receipt.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

import numpy as np

from qc import multimodal, store
from qc.speech_cache import locked
from qwen3_dense import CASES, Weights, calculate, check, softmax
import qwen3_export as transport
from qwen3_packing import encode, expand, recipe
from qwen3_precision import Parent
import qwen3_reference as ref

SCHEMA = "vocello.qwen3.native-precision/1"
WEIGHT = "model.safetensors"
CONFIG = "config.json"
POLICY = "away"


def _directory(layout: store.Layout, name: str) -> Path:
    check(bool(re.fullmatch("[a-z0-9][a-z0-9-]{0,63}", name)), "expected a local reference ID")
    directory = layout.private / "qwen3-reference" / name
    check(directory.resolve() == directory.absolute(), "invalid fixture location")
    return directory


def _pack(parent: Weights, target: Path, modules: set[str]) -> None:
    """Derive all matrices from the original BF16 source. Do not reinterpret hybrid words as signed data."""
    layout, header, size = transport._format(parent.header, {k: 8 for k in sorted(modules)})
    check(not target.is_symlink() and not target.exists(), "refuse to replace a file")
    output = transport._destination(target, header, size)
    check(output.header == layout, "unexpected tensor directory")
    processed = set()
    for key in parent.header:
        if key == "__metadata__":
            continue
        name = key.removesuffix(".weight")
        values = transport.view(parent, key)
        if key.endswith(".weight") and name in modules:
            stride = max(1, 1048576 // values.shape[1])
            for start in range(0, len(values), stride):
                part = slice(start, start + stride)
                block = encode(expand(values[part]), 8, POLICY)
                for data, packed in zip(transport._block(output, name, part), block, strict=True):
                    data[:] = packed
                    check(np.array_equal(data, packed), "write mismatch")
            processed.add(name)
        else:
            transport.view(output, key)[:] = values.transpose(0, 2, 1) if values.ndim == 3 else values
    output.raw.flush()
    check(processed == modules, "unknown matrix requested")


def _files(model: Path) -> dict:
    """The fixture contains no activation metadata, app-specific receipts or marking files."""
    names = {*transport.CONFIG_FILES, WEIGHT, CONFIG}
    check(model.resolve() == model and not any(p.is_symlink() for p in model.rglob("*"))
          and {str(p.relative_to(model)) for p in model.rglob("*") if p.is_file()} == names, "unexpected model files")
    return {f: store.sha256_file(model / f) for f in sorted(names)}


def _materialize(parent: Path, installed: Path, folder: Path) -> None:
    folder.mkdir(mode=0o700, parents=True, exist_ok=False)
    source = Parent(parent / WEIGHT)
    configuration = store.read_json(installed / CONFIG)
    modules = set(recipe(configuration, Weights(installed / WEIGHT).header))
    q8 = {"bits": 8, "group_size": 64, "mode": "affine"}
    settings = store.read_json(parent / CONFIG) | {"quantization": q8, "quantization_config": q8}
    store.write_json_atomic(folder / CONFIG, settings)
    for name in transport.CONFIG_FILES:
        before, after = parent / name, folder / name
        after.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        result = subprocess.run(["/bin/cp", "-c", str(before), str(after)], timeout=60, capture_output=True)
        check(result.returncode == 0 and after.resolve() == after and not after.samefile(before)
              and store.sha256_file(after) == store.sha256_file(before), "companion file mismatch")
    _pack(source, folder / WEIGHT, modules)


def _source(layout: store.Layout, control: Path, export: str, installed: dict, head: str) -> dict:
    path = layout.private / "transport" / multimodal.validate_session_name(export) / "transport.json"
    check(path.resolve() == path and (control / "result.json").resolve() == control / "result.json", "invalid control")
    proof = store.read_json(path)["data"]
    check(proof["mode"] == "export" and proof["policy"] == POLICY and
          proof["parents"] == {k: list(v) for k, v in transport.PARENTS.items()}, "incorrect export")
    for name, root in installed.items():
        hybrid = proof["models"][name]
        archive = path.parent / (name + ".safetensors")
        check(archive.resolve() == archive and store.sha256_file(archive) == hybrid["reconstructed"] ==
              hybrid["installed"] == store.sha256_file(root / WEIGHT), "failed production reconstruction")
    plan = store.read_json(control / "plan.json")
    original = store.read_json(control / "result.json")
    check(plan["commit"] == head and not plan["traces"] and (control / "models").resolve() ==
          installed["pro_custom"].parent, "expected a matching five-case control")
    report = ref.assess(layout, control, [], plan, store.sha256_file(control / "plan.json"),
                        ref.captured_test(layout, control), installed)
    check(report["passed"] and ref.digest(report) == ref.digest(original), "stale native hybrid control")
    return {"source": store.sha256_file(path), "control": ref.digest(report), "tokenizer": report["tokenizer"]}


def _measure(parent: dict, native: dict) -> dict:
    """Direction on the sampling domain before temperature. These percentages cannot predict audible quality."""
    check(parent["steps"] == native["steps"] and len(native["logits"]) == len(parent["steps"]), "mismatched steps")
    distances, changes = [], 0
    for i, step in enumerate(parent["steps"]):
        legal = [*range(2048), 2150] if step >= 2 else list(range(2048))
        a, b = [np.asarray(entry["logits"][i], dtype=float)[legal] for entry in (parent, native)]
        check(bool(np.isfinite(a).all() and np.isfinite(b).all()), "invalid probabilities")
        changes += int(a.argmax() != b.argmax())
        distances.append(.5 * float(np.abs(softmax(a) - softmax(b)).sum()))
    reference = np.asarray(parent["codes"])
    emitted = np.asarray(native["codes"])
    check(reference.shape == emitted.shape == (2, 16), "missing feedback groups")
    return {"topChanges": changes, "observations": len(distances), "legalTV": distances,
            "matchedCodes": (reference == emitted).sum(axis=1).tolist()}


def _summarize(details: dict) -> dict:
    check(set(details) == {f"{case}-{precision}" for case in CASES for precision in ("fp16", "fp32")},
          "missing native comparison")
    rows = {}
    for precision in ("fp16", "fp32"):
        for variant in ("hybrid", "q8"):
            cells = [details[f"{case}-{precision}"][variant] for case in CASES]
            tv = [v for cell in cells for v in cell["legalTV"]]
            check(len(tv) == 20, "incorrect history coverage")
            rows[f"{variant}-{precision}"] = {"topChanges": sum(c["topChanges"] for c in cells), "rows": len(tv),
                                             "meanTV": float(np.mean(tv)), "maxTV": max(tv),
                                             "feedbackMatches": np.sum([v["matchedCodes"] for v in cells], axis=0).tolist()}
    return rows


def _assess(layout: store.Layout, folder: Path, folders: dict, control: Path, parents: dict, plan: dict, signature: str) -> dict:
    native = folder / "native"
    marker = native / "complete.sha256"
    check(marker.resolve() == marker and marker.read_bytes().hex() == signature and
          (folder / "plan.json").resolve() == folder / "plan.json" and
          store.sha256_file(folder / "plan.json") == signature, "fixture identity changed")
    test = ref.native_receipt(ref.captured_test(layout, folder), plan["commit"])
    tokenizer = ref.tokenizer_evidence(native, folders, {})
    check(tokenizer["canonicalSHA256"] == plan["baseline"]["tokenizer"]["canonicalSHA256"],
          "different reference tokenizer")
    cases = {}
    for mid, directory in folders.items():
        check(_files(directory) == plan["models"][mid], "native fixture changed")
        original, converted = Parent(parents[mid] / WEIGHT), Parent(parents[mid] / WEIGHT, POLICY)
        for case in (k for k, value in CASES.items() if value == mid):
            bf16, q8 = calculate(original, case), calculate(converted, case)
            for precision in ("fp32", "fp16"):
                name = f"{case}-{precision}"
                record = native / (name + ".json")
                source = control / "native" / record.name
                check(all(f.resolve() == f and f.stat().st_size < 4_000_000 for f in (record, source)),
                      "invalid native case")
                row = store.read_json(record)
                cases[name] = {"cpuComparison": ref.compare(q8, row, precision), "sha256": store.sha256_file(record),
                               "hybrid": _measure(bf16, store.read_json(source)), "q8": _measure(bf16, row)}
        del original, converted
    return {"schema": SCHEMA, "planSHA256": signature, "native": test, "tokenizer": tokenizer,
            "cases": cases, "summary": _summarize(cases), "passed": all(c["cpuComparison"]["passed"] for c in cases.values()),
            "audioQuality": "NOT_ASSESSED", "neverGates": True}


def run(layout: store.Layout, source: str, export: str, baseline: str, session: str, *, replay: bool) -> dict:
    check(os.environ.get("QVOICE_LEAD_ONLY") == "1", "confirm exclusive host ownership before running")
    folder, control = (_directory(layout, s) for s in (session, baseline))
    document, result = folder / "plan.json", folder / "q8-result.json"
    check(folder != control and not document.is_symlink() and not result.is_symlink() and (replay or not folder.exists()),
          "expected a separate study")
    with locked(layout, operation="qwen3-reference") as head:
        root, installed = ref.models(layout)
        parents = transport.verify(layout, source)
        if replay:
            head = store.read_json(document)["commit"]
        proof = _source(layout, control, export, installed, head)
        fixtures = {mid: folder / "models" / original.name for mid, original in installed.items()}
        if not replay:
            check(shutil.disk_usage(layout.private).free >= 12 * (1024 ** 3), "insufficient room for test weights")
            folder.mkdir(mode=0o700, parents=True, exist_ok=False)
            for mid, directory in fixtures.items():
                _materialize(parents[mid], installed[mid], directory)
                print("verified Q8 fixture", mid, file=sys.stderr, flush=True)
        plan = {"schemaVersion": 1, "experiment": SCHEMA, "commit": head, "traces": [], "numpy": np.__version__,
                "catalogSHA256": store.sha256_file(layout.root / ref.CATALOG), "baseline": proof,
                "policy": POLICY, "models": {k: _files(v) for k, v in fixtures.items()}}
        if not replay:
            store.write_json_atomic(document, plan)
        check(store.read_json(document) == plan, "incompatible Q8 fixture")
        signature = store.sha256_file(document)
    # The repository native test command owns the host lock during capture.
    if not replay:
        ref.capture(layout, folder)
    with locked(layout, operation="qwen3-reference") as current:
        check((replay or current == head) and ref.models(layout) == (root, installed)
              and parents == transport.verify(layout, source)
              and proof == _source(layout, control, export, installed, head), "changed baseline or inputs")
        report = _assess(layout, folder, fixtures, control, parents, plan, signature)
        if replay:
            check(ref.digest(report) == ref.digest(store.read_json(result)), "changed numerical result")
        else:
            store.write_json_atomic(result, report)
    return {k: v for k, v in report.items() if k not in ("cases", "tokenizer")}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("source", "export", "baseline", "session"):
        parser.add_argument("--" + name, required=True)
    parser.add_argument("--replay", action="store_true")
    args = parser.parse_args()
    try:
        result = run(store.Layout(), **vars(args))
        print(json.dumps(result, allow_nan=False))
        return 0 if result["passed"] else 1
    except (OSError, KeyError, IndexError, ValueError, AttributeError, TypeError, ArithmeticError, RuntimeError,
            subprocess.TimeoutExpired):
        print("The isolated Q8 check requires pinned sources, a current control and valid native receipts", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
