#!/usr/bin/env python3
"""Measure regular files in this checkout without following links or crossing volumes."""

from __future__ import annotations

import argparse
import ctypes
import json
import os
from pathlib import Path
import shutil
import stat
import struct
import sys
from typing import Any

from lib.storage_preflight import GIB, developer_limits, load_document

ROOT = Path(__file__).resolve().parents[1]
GROUPS = ("build/cache/replay", "build/cache", "build/private/qc/archives",
          "build/private/qc", "build/artifacts", "build/scratch", "build")
FIELDS = ("files", "allocatedBytes", "privateBytes", "sharedBytes", "unknownBytes")


def private_reader():
    if sys.platform != "darwin":
        return lambda path: None
    # Darwin attr.h: ATTR_CMN_RETURNED_ATTRS, ATTR_CMNEXT_PRIVATESIZE.
    # The result is a length, a 20-byte attribute_set_t, then the 64-bit size.
    api = ctypes.CDLL(None).getattrlist
    api.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
                    ctypes.c_size_t, ctypes.c_ulong]
    api.restype = ctypes.c_int
    attrs = struct.pack("=HH5I", 5, 0, 0x80000000, 0, 0, 0, 8)
    buf = ctypes.create_string_buffer(32)

    def read(path: str) -> int | None:
        # FSOPT_ATTR_CMN_EXTENDED | FSOPT_NOFOLLOW
        if api(os.fsencode(path), attrs, buf, len(buf), 0x21) != 0:
            return None
        if struct.unpack_from("=I", buf)[0] != len(buf) or struct.unpack_from("=I", buf, 20)[0] != 8:
            return None
        return struct.unpack_from("=Q", buf, 24)[0]

    return read


def inventory(root: Path) -> dict[str, Any]:
    reader = private_reader()
    seen: set[int] = set()
    groups: dict[str, dict[str, int]] = {}

    def visit(folder: str, group: str, depth: int) -> None:
        with os.scandir(folder) as entries:
            for entry in entries:
                info = entry.stat(follow_symlinks=False)
                if info.st_dev != device:
                    continue
                if stat.S_ISDIR(info.st_mode):
                    child = group
                    if depth < 4:
                        rel = os.path.relpath(entry.path, root)
                        if rel in GROUPS:
                            child = rel
                    visit(entry.path, child, depth + 1)
                    continue
                if not stat.S_ISREG(info.st_mode):
                    continue
                if info.st_nlink > 1:
                    if info.st_ino in seen:
                        continue
                    seen.add(info.st_ino)
                size = info.st_blocks * 512
                own = reader(entry.path) if size else 0
                if group not in groups:
                    groups[group] = dict.fromkeys(FIELDS, 0)
                row = groups[group]
                row["files"] += 1
                row["allocatedBytes"] += size
                if own is None or own > size:
                    row["unknownBytes"] += size
                else:
                    row["privateBytes"] += own
                    row["sharedBytes"] += size - own

    if root.is_symlink():
        raise ValueError("refusing to measure a symbolic link")
    if root.exists():
        device = root.stat().st_dev
        visit(str(root), "other", 0)
    total = {k: sum(row[k] for row in groups.values()) for k in FIELDS}
    return {"groups": groups, "total": total}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    try:
        limits = developer_limits(load_document(ROOT))
        report = inventory(ROOT)
    except (OSError, ValueError) as exc:
        print(f"storage inventory incomplete: {exc}", file=sys.stderr)
        return 2
    free = shutil.disk_usage(ROOT).free
    state = ("below reserve" if free < limits["minimumFreeGiB"] * GIB else
             "below preferred" if free < limits["preferredFreeGiB"] * GIB else "ready")
    report.update(freeBytes=free, state=state, policy=limits)
    if args.json:
        print(json.dumps(report, sort_keys=True))
        return 0
    print(f"Free {free / GIB:.2f} GiB ({state}). Reserve {limits['minimumFreeGiB']} GiB, "
          f"preferred {limits['preferredFreeGiB']} GiB.")
    print(f"{'Checkout (GiB)':<30}  allocated   private    shared   unknown")
    for group, row in sorted(report["groups"].items()) + [("total", report["total"])]:
        print(f"{group:<30} " + "".join(f"{row[k] / GIB:10.2f}" for k in FIELDS[1:]))
    low, high = limits["privateTargetGiB"]
    print(f"Private target {low}–{high} GiB. Combined replay budget {limits['replayBudgetGiB']} GiB.")
    print("Shared blocks can appear several times. These figures do not predict deletion savings.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
