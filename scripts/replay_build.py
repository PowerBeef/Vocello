#!/usr/bin/env python3
"""Build a reviewed private diagnostic patch without accumulating project copies."""

from __future__ import annotations

import argparse
from contextlib import contextmanager, nullcontext
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Callable, Iterator

from build_output_policy import load_policy
from lib.storage_preflight import GIB, developer_limits
from project_storage import inventory

ROOT = Path(__file__).resolve().parents[1]
STABLE = "1d0cd995cae3d236596630192292f0ad206e1ff6"
LOCKFILE = Path("QwenVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
PACKAGES = Path("build/cache/xcode/source-packages")
OPTIMIZED = Path("build/cache/xcode/macos-optimized")
ENGINES = ("metal", "mlx")
MLX = Path("checkouts/mlx-swift")
MLX_SOURCE = Path("Source/Cmlx/mlx/mlx")


def digest(path: Path) -> str:
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def require(condition: bool, problem: str) -> None:
    if not condition:
        raise ValueError(problem)


def owned(path: Path) -> Path:
    require(path.is_absolute() and path.resolve() == path, "unexpected link or path traversal")
    return path


def git(*args: str, data: bytes | None = None) -> bytes:
    return subprocess.run(["git", *args], cwd=ROOT, input=data,
                          stdout=subprocess.PIPE, check=True).stdout


def project_source(path: Path) -> bool:
    return (path.is_relative_to("Sources") or (path.is_relative_to("Packages") and "Sources" in path.parts)
            ) and path.suffix in {".swift", ".metal"}


def mlx_host_source(path: Path) -> bool:
    """Host C++ only. The kernels are the reference, so none of their sources may change."""
    return (path.is_relative_to(MLX_SOURCE) and path.suffix in {".cpp", ".h"}
            and not {"kernels", "jit"} & set(path.parts))


def patch_paths(patch: bytes, allowed: Callable[[Path], bool] = project_source) -> list[str]:
    """Only existing sources the predicate allows may be edited. Never patch tooling."""
    if not patch:
        return []
    require(not git("apply", "--summary", "-", data=patch), "no moves, mode changes or new files")
    rows = git("apply", "--numstat", "-z", "-", data=patch).decode().split("\0")[:-1]
    paths = [row.split("\t", 2)[2] for row in rows]
    require(bool(paths), "empty patch")
    for name in paths:
        path = Path(name)
        require(path.as_posix() == name and ".." not in path.parts
                and allowed(path), "expected a source-only patch")
    return paths


@contextmanager
def checkout(slot: Path, commit: str, patch: bytes, paths: list[str]) -> Iterator[Path]:
    """Reuse DerivedData at a fixed absolute path. Never clean an interrupted checkout."""
    work = owned(slot / "work")
    cached = owned(slot / "build")
    require(not work.exists(), "interrupted workspace present, inspect before reuse")
    with tempfile.TemporaryDirectory(dir=slot) as temp:
        stage = Path(temp)
        with subprocess.Popen(["git", "archive", commit], cwd=ROOT, stdout=subprocess.PIPE) as proc:
            subprocess.run(["/usr/bin/tar", "-xf", "-", "-C", stage], stdin=proc.stdout, check=True)
            require(proc.wait() == 0, "git archive failed")
        require(not os.path.lexists(stage / "build"), "tracked build directory")
        for name in paths:
            require(owned(stage / name).is_file(), "expected a tracked regular source file")
        if patch:
            git("apply", "--no-index", "--directory=" + str(stage.relative_to(ROOT)), "-", data=patch)
        stage.rename(work)
        if cached.exists():
            cached.rename(work / "build")
        try:
            yield work
        finally:
            # If either rename fails the workspace stays available for inspection.
            if owned(work / "build").exists():
                (work / "build").rename(cached)
            work.rename(stage)


def require_pristine(package: Path) -> None:
    """An interrupted recorder build must never pass its edits to a later replay."""
    state = subprocess.run(["git", "-C", str(owned(package)), "status", "--porcelain", "--ignore-submodules=none"],
                           stdout=subprocess.PIPE, check=True).stdout
    require(not state, "MLX package checkout has local changes, inspect before reuse")


@contextmanager
def patched_package(package: Path, patch: bytes, paths: list[str]) -> Iterator[None]:
    """Edit the slot's private MLX checkout for one build, then restore it byte for byte."""
    require_pristine(package)
    saved = {owned(package / name): (package / name).stat().st_mode & 0o777 for name in paths}
    originals = {path: path.read_bytes() for path in saved}
    try:
        if patch:
            git("apply", "--no-index", "--directory=" + str(package.relative_to(ROOT)), "-", data=patch)
        yield
    finally:
        # New modification times make the next build compile the originals again.
        for path, mode in saved.items():
            path.unlink(missing_ok=True)
            path.write_bytes(originals[path])
            path.chmod(mode)
        require_pristine(package)


def verify_products(work: Path, engine: str, evidence: Path, retain: bool) -> dict[str, str]:
    products = owned(work / OPTIMIZED / "Build/Products/Release")
    cli = products / "vocello"
    require((work / "build/vocello").resolve(strict=True) == cli and os.access(cli, os.X_OK),
            "unexpected CLI product")
    bundle = "VocelloMetal4Shaders.bundle" if engine == "metal" else "mlx-swift_Cmlx.bundle"
    require(any((products / bundle).rglob("*.metallib")), "missing shader library")
    files = [cli, products / "vocello.provenance.json"]
    for folder in products.glob("*.bundle"):
        files.extend(file for file in folder.rglob("*") if file.is_file())
    hashes = {str(p.relative_to(products)): digest(owned(p)) for p in files}
    shutil.copy2(files[1], evidence / "vocello.provenance.json")
    if retain:
        for name, sha in hashes.items():
            dest = evidence / "products" / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(products / name, dest)
            require(digest(dest) == sha, "product copy failed verification")
    return hashes


def cache_size(cache: Path) -> int:
    totals = inventory(cache)["total"]
    return totals["privateBytes"] + totals["unknownBytes"]


def check_budget(cache: Path, floor: int, limit: int, *, finishing: bool = False) -> int:
    used = cache_size(cache)
    require(used <= limit, "replay storage exceeded budget, inspect scripts/dev.sh storage")
    # Leave working room for the next build, charging the occupied bytes only once.
    room = min(3 * GIB, limit - used)
    require(finishing or room >= GIB // 4, "insufficient replay headroom")
    require(shutil.disk_usage(ROOT).free >= floor + (0 if finishing else room),
            "insufficient room for the remaining replay budget and free-space reserve")
    return used


def trim_verified(cache: Path, slot: Path, limit: int) -> None:
    # Keep the warm build unless it crowds out the next replay. Never evict the
    # other slot, CLI, shader bundles, resolution store, logs or failed output.
    if cache_size(cache) <= limit - GIB // 2:
        return
    for name in ("Build/Intermediates.noindex", "CompilationCache.noindex",
                 "ModuleCache.noindex", "SDKExplicitPrecompiledModules"):
        path = owned(slot / OPTIMIZED / name)
        if path.is_dir():
            shutil.rmtree(path)


def build(args: argparse.Namespace) -> None:
    policy = load_policy(ROOT)
    limits = developer_limits(policy.document)
    cache = owned(ROOT / policy.entries_by_id["replay-cache"]["path"])
    private = owned(ROOT / policy.entries_by_id["qc-private"]["path"])
    require(re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,99}", args.study) is not None, "unsafe study ID")
    study = owned(private / args.study)
    evidence = owned(study / (args.engine + "-build"))
    require(not os.path.lexists(study / "evidence.sha256") and not evidence.exists(),
            "sealed study or existing build receipt, use a new ID")
    slot = owned(cache / args.engine)
    ref = "HEAD" if args.engine == "metal" else "v3.2.1^{commit}"
    commit = git("rev-parse", ref).decode().strip()
    require(args.engine == "metal" or commit == STABLE, "3.2.1 tag mismatch")
    pins = git("show", f"{commit}:{LOCKFILE}")
    patch = args.patch.read_bytes() if args.patch else b""
    paths = patch_paths(patch)
    mlx_patch = args.mlx_patch.read_bytes() if args.mlx_patch else b""
    require(args.engine == "mlx" or not mlx_patch, "only the mlx engine has an MLX package")
    mlx_paths = patch_paths(mlx_patch, mlx_host_source)
    warm = owned(slot / PACKAGES).is_dir()
    marker = owned(slot / ".package-sha256")
    require(not os.path.lexists(slot / "work"), "interrupted workspace, inspect before reuse")
    if warm:
        require(marker.read_text() == hashlib.sha256(pins).hexdigest(), "cached pins changed")
    seed = owned(ROOT / args.packages_from) if args.packages_from else ROOT
    if not warm:
        require(seed == ROOT or seed.is_relative_to(private), "expected a retained project snapshot")
        require(owned(seed / LOCKFILE).read_bytes() == pins, "provide --packages-from with matching pins")
    store = owned((slot if warm else seed) / PACKAGES)
    require(owned(store / "checkouts").is_dir() and any((store / "checkouts").iterdir()),
            "missing local package checkouts")
    floor = limits["minimumFreeGiB"] * GIB
    limit = limits["replayBudgetGiB"] * GIB
    plan = {"engine": args.engine, "commit": commit, "warm": warm, "sources": paths,
            "patchSHA256": hashlib.sha256(patch).hexdigest(), "pinsSHA256": hashlib.sha256(pins).hexdigest(),
            "mlxSources": mlx_paths, "mlxPatchSHA256": hashlib.sha256(mlx_patch).hexdigest(),
            "command": "scripts/build.sh cli-optimized", "retainProducts": args.retain_products}
    if args.plan:
        print(json.dumps({**plan, "cacheBytes": check_budget(cache, floor, limit)}, sort_keys=True))
        return
    cache.mkdir(parents=True, exist_ok=True)
    fd = os.open(cache, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        require(all(p.name in ENGINES for p in cache.iterdir()), "unknown replay slot")
        check_budget(cache, floor, limit)
        slot.mkdir(exist_ok=True)
        if warm:
            require(marker.read_text() == plan["pinsSHA256"], "cached pins changed")
        else:
            require(not any(slot.iterdir()), "unexpected files in cold slot")
        evidence.mkdir(parents=True)
        (evidence / "plan.json").write_text(json.dumps(plan, indent=2))
        (evidence / "source.patch").write_bytes(patch)
        (evidence / "mlx-package.patch").write_bytes(mlx_patch)
        with checkout(slot, commit, patch, paths) as work:
            if not warm:
                (work / PACKAGES).parent.mkdir(parents=True)
                subprocess.run(["/bin/cp", "-cR", store, work / PACKAGES], check=True)
                marker.write_text(plan["pinsSHA256"])
            package = patched_package(work / PACKAGES / MLX, mlx_patch, mlx_paths) if args.engine == "mlx" else nullcontext()
            with package, (evidence / "build.log").open("xb") as log:
                subprocess.run(["scripts/build.sh", "cli-optimized"], cwd=work,
                               stdout=log, stderr=subprocess.STDOUT, check=True)
            require((work / LOCKFILE).read_bytes() == pins, "project pins changed")
            products = verify_products(work, args.engine, evidence, args.retain_products)
            (evidence / "products.json").write_text(json.dumps(products, sort_keys=True, indent=2))
            # Drop only successful resolver scratch. Keep incremental intermediates warm.
            scratch = owned(work / policy.entries_by_id["scratch-package-resolution"]["path"])
            if scratch.is_dir():
                shutil.rmtree(scratch)
        trim_verified(cache, slot, limit)
        used = check_budget(cache, floor, limit, finishing=True)
        files = sorted(p for p in evidence.rglob("*") if p.is_file())
        (evidence / "SHA256SUMS").write_text("".join(
            f"{digest(p)}  {p.relative_to(evidence)}\n" for p in files))
        print(f"{args.engine} ready at {slot.relative_to(ROOT)}/build/vocello ({used / GIB:.2f} GiB in use)")
    finally:
        os.close(fd)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", choices=ENGINES)
    parser.add_argument("--study", required=True, help="new private QC study ID")
    parser.add_argument("--patch", type=Path, help="reviewed local changes to existing sources")
    parser.add_argument("--mlx-patch", type=Path, help="reviewed host C++ changes to the private MLX checkout")
    parser.add_argument("--packages-from", type=Path, help="retained source root with matching pins")
    parser.add_argument("--retain-products", action="store_true", help="keep verified CLI and bundles")
    parser.add_argument("--plan", action="store_true", help="inspect inputs and budget without building")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        build(args)
    except (OSError, ValueError, subprocess.SubprocessError) as exc:
        print(f"replay build refused or incomplete: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
