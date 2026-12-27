#!/usr/bin/env python3
"""Vendor the MLX Metal kernel headers that shipped Vocello 3.2.1 ran.

The engine compiles these headers ahead of time so that native Metal 4 rounds as
3.2.1 did. They are copied byte for byte from the pinned mlx-swift checkout and
are never edited here. `--check` proves that without the checkout.

  scripts/vendor_mlx_kernels.py --check
  scripts/vendor_mlx_kernels.py --source PATH/TO/mlx-swift   # rewrite the copy
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
UPSTREAM = Path("Packages/VocelloMetal4Core/Sources/VocelloMetal4Core/ExactKernels/Upstream")
MANIFEST = "MANIFEST.json"
LICENSE = "LICENSE"
REVISION = "19601207"
GENERATED = Path("Source/Cmlx/mlx-generated/metal")
MLX_LICENSE = Path("Source/Cmlx/mlx/LICENSE")
# Entry points used by ExactKernels/Base and ExactKernels/Accelerator. Their
# relative includes are followed, so this list names only what we include.
ENTRY_POINTS = (
    "arg_reduce.metal",
    "fft.h",
    "gemv.h",
    "layer_norm.metal",
    "quantized.h",
    "quantized_nax.h",
    "quantized_utils.h",
    "reduce.h",
    "reduce_utils.h",
    "rms_norm.metal",
    "rope.metal",
    "scan.h",
    "sdpa_vector.h",
    "searchsorted.h",
    "softmax.h",
    "sort.h",
    "steel/attn/kernels/steel_attention.h",
    "steel/attn/kernels/steel_attention_nax.h",
    "steel/conv/conv.h",
    "steel/conv/kernels/steel_conv.h",
    "steel/gemm/gemm.h",
    "steel/gemm/gemm_nax.h",
    "steel/gemm/kernels/steel_gemm_fused.h",
    "steel/gemm/kernels/steel_gemm_fused_nax.h",
    "steel/gemm/kernels/steel_gemm_splitk.h",
    "steel/gemm/kernels/steel_gemm_splitk_nax.h",
    "unary_ops.h",
    "utils.h",
)
INCLUDE = re.compile(r'^\s*#include\s+"([^"]+)"', re.MULTILINE)


def digest(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def closure(base: Path) -> list[Path]:
    """Every file reached from the entry points, relative to `base`."""
    base = base.resolve()
    seen: set[Path] = set()
    pending = [base / name for name in ENTRY_POINTS]
    while pending:
        path = pending.pop().resolve()
        relative = path.relative_to(base)
        if relative in seen:
            continue
        seen.add(relative)
        pending += [path.parent / name for name in INCLUDE.findall(path.read_text(encoding="utf-8"))]
    return sorted(seen)


def check(root: Path = ROOT) -> list[str]:
    folder = root / UPSTREAM
    try:
        manifest = json.loads((folder / MANIFEST).read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        return [f"{UPSTREAM / MANIFEST} is unreadable: {type(error).__name__}"]
    recorded = manifest.get("files", {})
    present = {
        path.relative_to(folder).as_posix()
        for path in folder.rglob("*")
        if path.is_file() and path.name not in {MANIFEST, ".DS_Store"}
    }
    problems = [f"{name} is not in the manifest" for name in sorted(present - recorded.keys())]
    for name, expected in sorted(recorded.items()):
        if name not in present:
            problems.append(f"{name} is missing")
        elif digest(folder / name) != expected:
            problems.append(f"{name} was edited; upstream kernels stay byte for byte")
    if not problems:
        needed = {path.as_posix() for path in closure(folder)} | {LICENSE}
        problems += [f"{name} is no longer included by any kernel" for name in sorted(present - needed)]
    return problems


def vendor(source: Path) -> int:
    revision = subprocess.run(
        ["git", "-C", str(source), "rev-parse", "HEAD"], check=True, capture_output=True, text=True
    ).stdout.strip()
    if not revision.startswith(REVISION):
        print(f"error: expected mlx-swift {REVISION}, found {revision[:8]}", file=sys.stderr)
        return 1
    generated = source / GENERATED
    folder = ROOT / UPSTREAM
    if folder.exists():
        shutil.rmtree(folder)
    files: dict[str, str] = {}
    for relative in closure(generated):
        target = folder / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(generated / relative, target)
        files[relative.as_posix()] = digest(target)
    shutil.copyfile(source / MLX_LICENSE, folder / LICENSE)
    files[LICENSE] = digest(folder / LICENSE)
    manifest = {
        "schemaVersion": 1,
        "project": "MLX",
        "license": "MIT",
        "source": "https://github.com/ml-explore/mlx-swift",
        "revision": revision,
        "path": GENERATED.as_posix(),
        "files": dict(sorted(files.items())),
    }
    (folder / MANIFEST).write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"vendored {len(files)} files from mlx-swift {revision[:8]}")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--check", action="store_true", help="verify the copy against its manifest")
    action.add_argument("--source", type=Path, help="mlx-swift checkout to copy from")
    options = parser.parse_args(argv)
    if options.source is not None:
        return vendor(options.source)
    problems = check()
    for problem in problems:
        print(f"error: {problem}", file=sys.stderr)
    if not problems:
        print("upstream MLX kernels match their manifest")
    return 1 if problems else 0


if __name__ == "__main__":
    raise SystemExit(main())
