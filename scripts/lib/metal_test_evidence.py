#!/usr/bin/env python3
"""Bind one Metal run to its inputs and distinguish direct execution from CI receipt coverage."""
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
INSTALLED_PARITY = "AudioSealMetal4Tests/testRealInstalledAudioSealMatchesMLXCPUGoldenAndWindowedParity"
SYNTHETIC_PARITY = "AudioSealMetal4Tests/testSyntheticGeneratorMatchesMLXCPUGoldenAndWindowedParityAndEdgeCases"
NAX_TEST = "MimiCodecMetal4Tests/testApple10NAXMimiKernelsMatchCPUAndTiledReferenceAndResistTF32Drift"
# These need the neural accelerators. A Metal 4 Mac without them still runs the rest.
ACCELERATOR_TESTS = (
    NAX_TEST,
    "ExactKernelTests/testAcceleratorProductsComputeTheProduct",
    "ExactKernelTests/testDecoderProductsComputeTheProduct",
    "ExactKernelTests/testDecoderStepsCarryTheirState",
    "ExactKernelTests/testSpeakerEncoderFollowsTheProductEngine",
    "ExactKernelTests/testSpeechEncoderFollowsTheProductEngine",
    "ExactKernelTests/testTiledProductsMatchTheWholeProduct",
    "ExactKernelTests/testVoiceAnalysisSumsFollowTheirFormulas",
    "ExactKernelTests/testWatermarkFollowsTheProductEngine",
)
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
    pins = jsonio.load_json(root / "config/toolchain.json", reject_duplicate_keys=True)
    native = {key: pins["native"][key]["version"] for key in ("xcode", "swift")}
    return {"packageSHA256": jsonio.sha256_json(sources), "ciToolchain": native,
            "gpuToolchain": pins["metalReceipt"]}


def check_toolchain(binding: dict, *, recording: bool) -> dict:
    """The local GPU pair is never a substitute for the CI compiler."""
    observed = {}
    for key, command, pattern in (("xcode", ["xcodebuild", "-version"], r"^Xcode ([0-9.]+)$"),
                                  ("swift", ["swift", "--version"], r"\bApple Swift version ([0-9.]+)(?: |$)")):
        result = subprocess.run(command, capture_output=True, text=True, check=True, timeout=30)
        versions = re.findall(pattern, result.stdout, re.MULTILINE)
        if len(versions) != 1:
            raise ValueError(f"Cannot verify Metal {key} version")
        observed[key] = versions[0]
    if observed != binding["ciToolchain"] and not (recording and observed == binding["gpuToolchain"]):
        raise ValueError(f"Unapproved Metal toolchain pair: {observed}")
    return observed


def roster() -> tuple[set[str], set[str]]:
    """Required CPU and hardware-dependent tests, independent of the runner's log."""
    policy = jsonio.load_json(ROOT / "config/metal4-synthetic-tests.json", reject_duplicate_keys=True)
    if not isinstance(policy, dict) or set(policy) != {"cpu", "gpu"}:
        raise ValueError("invalid Metal test inventory")
    for names in policy.values():
        if (not isinstance(names, list) or not names
                or not all(isinstance(n, str) and re.fullmatch(r"\w+/test\w+", n) for n in names)
                or len(set(names)) != len(names)):
            raise ValueError("invalid Metal test identifiers")
    cpu, gpu = set(policy["cpu"]), set(policy["gpu"])
    if cpu & gpu or not {*GPU_TESTS, *ACCELERATOR_TESTS, SYNTHETIC_PARITY} <= gpu:
        raise ValueError("invalid Metal test classification")
    return cpu, gpu


def validated_outcomes(summary: dict) -> dict[str, str]:
    if not isinstance(summary, dict) or not valid_test_summary(summary) or summary["counts"]["failed"]:
        raise ValueError("incomplete or failed Metal tests")
    return {f"{row['suite']}/{row['test']}": row["verdict"] for row in summary["tests"]}


def parity_outcomes(outcomes: dict[str, str], *, installed: bool, only: str | None,
                    matching_receipt: bool = False) -> dict[str, str]:
    """Use only rows from this invocation. No lookup of another lane's latest log."""
    def selected(name: str) -> bool:
        return not only or name == only or name.startswith(only + "/")

    if only and any(not selected(name) for name in outcomes):
        raise ValueError("unexpected Metal test outside the requested selection")
    if not installed and any(re.search(r"/test(RealInstalled|Phase0Microbench)", name) for name in outcomes):
        raise ValueError("installed-model tests in a synthetic run")
    result = {}
    for kind, name in (("synthetic", SYNTHETIC_PARITY), ("installed", INSTALLED_PARITY)):
        if not selected(name) or (kind == "installed" and not installed):
            result[kind] = "not-selected"
        elif outcomes.get(name) == "passed":
            result[kind] = "passed"
        elif kind == "synthetic" and matching_receipt and outcomes.get(name) == "skipped":
            result[kind] = "skipped-matching-mac-receipt"
        else:
            raise ValueError(f"{kind} AudioSeal parity {outcomes.get(name, 'missing')}")
    return result


def validate(summary: dict, binding: dict, *, fallback: dict | None = None) -> tuple[dict, bool]:
    outcomes = validated_outcomes(summary)
    if any(name not in outcomes for name in (*GPU_TESTS, SYNTHETIC_PARITY)):
        raise ValueError("missing required Metal shader, sampling or AudioSeal test")
    if any(re.search(r"/test(RealInstalled|Phase0Microbench)", name) for name in outcomes):
        raise ValueError("installed-model tests cannot supply synthetic Metal coverage")
    cpu, gpu = roster()
    if set(outcomes) != cpu | gpu:
        raise ValueError("synthetic Metal test inventory mismatch")
    receipt = {
        "schemaVersion": 2,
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
    if skipped - gpu:
        raise ValueError("unexpected CPU test skip")
    if not skipped <= set(ACCELERATOR_TESTS) and not set(GPU_TESTS).issubset(skipped):
        raise ValueError("partial GPU execution or unexpected test skip")
    # The CI runner still builds the whole suite and executes its CPU tests.
    # No failure, missing test or different package can take this branch.
    for expected in (receipt, dict(receipt, gpuToolchain=binding["ciToolchain"])):
        if fallback is not None and jsonio.canonical_bytes(fallback) == jsonio.canonical_bytes(expected):
            return expected, False
    raise ValueError("Required GPU capabilities unavailable and no matching result. On an Apple10+ Mac run "
                     "scripts/macos_test.sh metal-test --record-receipt and include the updated receipt.")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("fingerprint", "fingerprint-record", "require", "record", "ci", "selected"))
    parser.add_argument("--installed", action="store_true")
    parser.add_argument("--only")
    parser.add_argument("--product-sha256")
    parser.add_argument("--summary", type=Path)
    parser.add_argument("--before")
    args = parser.parse_args()
    try:
        binding = inputs(ROOT)
        if args.action in ("fingerprint-record", "record"):
            if os.environ.get("CI"):
                raise ValueError("CI cannot record a local Metal result")
            observed = check_toolchain(binding, recording=True)
            digest = jsonio.sha256_json([binding, observed])
            binding["gpuToolchain"] = observed
        else:
            digest = jsonio.sha256_json(binding)
        if args.action in ("fingerprint", "fingerprint-record"):
            print(digest)
            return 0
        if args.before != digest or args.summary is None:
            raise ValueError("Metal inputs changed during testing or summary missing")
        if not re.fullmatch(r"[0-9a-f]{64}", args.product_sha256 or ""):
            raise ValueError("missing Metal test product digest")
        summary = jsonio.load_json(args.summary, reject_duplicate_keys=True)
        receipt_path = ROOT / RECEIPT
        fallback = None
        counts = summary.get("counts") if isinstance(summary, dict) else None
        if args.action == "ci" and isinstance(counts, dict) and counts.get("skipped") and receipt_path.is_file():
            fallback = jsonio.load_json(receipt_path, reject_duplicate_keys=True)
        outcomes = validated_outcomes(summary)
        selected = args.action == "selected"
        if selected != bool(args.installed or args.only):
            raise ValueError("installed or filtered Metal results require selected mode")
        if selected:
            cpu, gpu = roster()
            required = {n for n in cpu | gpu if not args.only or n == args.only or n.startswith(args.only + "/")}
            if (not required.issubset(outcomes) or (args.only and "skipped" in outcomes.values())
                    or any(outcomes[n] != "passed" for n in required & cpu)):
                raise ValueError("missing or skipped selected Metal test")
        receipt, executed = ({}, True) if selected else validate(summary, binding, fallback=fallback)
        if args.action == "ci":
            check_toolchain(binding, recording=False)
        parity = parity_outcomes(outcomes, installed=args.installed, only=args.only, matching_receipt=not executed)
        if args.action == "record":
            jsonio.atomic_json(receipt_path, receipt)
            print(f"Updated {RECEIPT} from this full synthetic run.")
        jsonio.atomic_json(args.summary.with_name("metal-execution.json"), {
            "schemaVersion": 2, "runID": args.summary.parent.name,
            "execution": "direct" if executed else "matching-mac-receipt",
            "packageSHA256": binding["packageSHA256"], "testsSHA256": jsonio.sha256_json(sorted(outcomes)),
            "inputsSHA256": digest, "summaryFileSHA256": jsonio.sha256_file(args.summary), "configuration": "release",
            "testProductSHA256": args.product_sha256,
            "installed": args.installed, "selection": args.only or "all", "audioSealParity": parity,
            "runnerCounts": summary["counts"], "receiptSHA256": None if executed else jsonio.sha256_json(receipt),
        })
        print("metal-test:", summary["counts"]["passed"], "passed,", summary["counts"]["failed"], "failed,",
              summary["counts"]["skipped"], "skipped")
        print(f"AudioSeal parity: synthetic {parity['synthetic']}, installed {parity['installed']}")
        if selected:
            return 0
        if executed:
            print(f"Metal 4 GPU execution verified. All {receipt['passed']} synthetic tests passed here.")
        else:
            print(f"::notice::This runner skipped {summary['counts']['skipped']} hardware tests. "
                  f"Verified a matching Mac receipt for {receipt['passed']} tests "
                  f"with Xcode {receipt['gpuToolchain']['xcode']} and Swift {receipt['gpuToolchain']['swift']}.")
        return 0
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
