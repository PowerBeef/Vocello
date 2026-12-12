#!/usr/bin/env python3
"""Verify complete synthetic Metal execution or a matching Mac result on GPU-less CI."""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from lib import jsonio  # noqa: E402
from workflow_diagnostics import valid_test_summary  # noqa: E402

RECEIPT = Path("config/metal4-synthetic-receipt.json")
NAX_TEST = "MimiCodecMetal4Tests/testApple10NAXMimiKernelsMatchCPUAndTiledReferenceAndResistTF32Drift"
# Both functions require a Metal 4 device. The first compiles and inspects
# the actual bundled shaders, the second dispatches the GPU known-answer test.
GPU_TESTS = (
    "VocelloMetal4CoreTests/testMetal4RuntimeCompilesBundledShadersAndHandlesErrors",
    "VocelloMetal4CoreTests/testPhilox4x3210CanonicalKATAndGPUvsCPUBitExact",
)


def inputs(root: Path) -> dict:
    package = root / "Packages/VocelloMetal4Core"
    paths = [package / "Package.swift"]
    for folder in ("Sources", "Tests"):
        files = [path for path in (package / folder).rglob("*") if path.is_file() and not path.name.startswith(".")]
        if not files:
            raise ValueError(f"Metal package has no {folder} inputs")
        paths.extend(files)
    sources = {str(path.relative_to(package)): jsonio.sha256_file(path) for path in paths}
    native = jsonio.load_json(root / "config/toolchain.json")["native"]
    return {"packageSHA256": jsonio.sha256_json(sources), "xcode": native["xcode"]["version"],
            "swift": native["swift"]["version"]}


def check_toolchain(binding: dict) -> None:
    for key, command, label in (("xcode", ["xcodebuild", "-version"], "Xcode"),
                                ("swift", ["swift", "--version"], "Swift version")):
        result = subprocess.run(command, capture_output=True, text=True, check=True, timeout=30)
        versions = re.findall(rf"\b{label} ([0-9.]+)", result.stdout)
        if not versions or versions[0] != binding[key]:
            raise ValueError(f"Metal receipt requires the pinned {key} version")


def validate(summary: dict, binding: dict, *, fallback: dict | None = None) -> tuple[dict, bool]:
    if not isinstance(summary, dict) or not valid_test_summary(summary) or summary["counts"]["failed"]:
        raise ValueError("incomplete or failed Metal tests")
    outcomes = {f"{row['suite']}/{row['test']}": row["verdict"] for row in summary["tests"]}
    if any(name not in outcomes for name in GPU_TESTS):
        raise ValueError("missing required Metal shader or sampling test")
    if any(re.search(r"/test(RealInstalled|Phase0Microbench)", name) for name in outcomes):
        raise ValueError("installed-model tests cannot supply synthetic Metal coverage")
    receipt = {
        "schemaVersion": 1,
        **binding,
        "configuration": "release",
        "deviceFamily": "metal4",
        "selection": "synthetic",
        "testsSHA256": jsonio.sha256_json(sorted(outcomes)),
        "passed": len(outcomes), "failed": 0, "skipped": 0,
    }
    if all(result == "passed" for result in outcomes.values()):
        return receipt, True
    skipped = {name for name, outcome in outcomes.items() if outcome == "skipped"}
    if skipped != {NAX_TEST} and not set(GPU_TESTS).issubset(skipped):
        raise ValueError("partial GPU execution or unexpected test skip")
    # The CI runner still builds the whole suite and executes its CPU tests.
    # No failure, missing test or different package can take this branch.
    if fallback is None or jsonio.canonical_bytes(fallback) != jsonio.canonical_bytes(receipt):
        raise ValueError("Required GPU capabilities unavailable and no matching result. On an Apple10+ Mac run "
                         "scripts/macos_test.sh metal-test --record-receipt and include the updated receipt.")
    return receipt, False


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("fingerprint", "require", "record", "ci"))
    parser.add_argument("--summary", type=Path)
    parser.add_argument("--before")
    args = parser.parse_args()
    try:
        binding = inputs(ROOT)
        digest = jsonio.sha256_json(binding)
        if args.action == "fingerprint":
            print(digest)
            return 0
        if args.before != digest or args.summary is None:
            raise ValueError("Metal inputs changed during testing or summary missing")
        summary = jsonio.load_json(args.summary, reject_duplicate_keys=True)
        receipt_path = ROOT / RECEIPT
        fallback = None
        counts = summary.get("counts") if isinstance(summary, dict) else None
        if args.action == "ci" and isinstance(counts, dict) and counts.get("skipped") and receipt_path.is_file():
            fallback = jsonio.load_json(receipt_path, reject_duplicate_keys=True)
        receipt, executed = validate(summary, binding, fallback=fallback)
        if args.action == "record":
            if os.environ.get("CI"):
                raise ValueError("CI cannot record a local Metal result")
            check_toolchain(binding)
            jsonio.atomic_json(receipt_path, receipt)
            print(f"Updated {RECEIPT} from this full synthetic run.")
        jsonio.atomic_json(args.summary.with_name("metal-execution.json"), {
            "schemaVersion": 1, "execution": "direct" if executed else "matching-mac-receipt",
            "packageSHA256": binding["packageSHA256"], "testsSHA256": receipt["testsSHA256"],
            "runnerCounts": summary["counts"], "receiptSHA256": None if executed else jsonio.sha256_json(receipt),
        })
        if executed:
            print(f"Metal 4 GPU execution verified. All {receipt['passed']} synthetic tests passed here.")
        else:
            print(f"::notice::This runner skipped {summary['counts']['skipped']} hardware tests. "
                  f"Verified a matching Mac receipt for {receipt['passed']} tests.")
        return 0
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
