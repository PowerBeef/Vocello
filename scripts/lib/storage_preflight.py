#!/usr/bin/env python3
"""Fail fast when a governed heavy lane lacks safe working disk space."""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import sys
from typing import Any


GIB = 1024**3


class PreflightError(ValueError):
    pass


def developer_limits(document: dict[str, Any]) -> dict[str, Any]:
    limits = document.get("developerStorage")
    if not isinstance(limits, dict):
        raise PreflightError("missing developerStorage policy")
    minimum = limits.get("minimumFreeGiB", 0)
    preferred = limits.get("preferredFreeGiB", 0)
    replay = limits.get("replayBudgetGiB", 0)
    target = limits.get("privateTargetGiB")
    if (not isinstance(target, list) or len(target) != 2
            or any(type(n) is not int or n <= 0 for n in [minimum, preferred, replay, *target])
            or minimum + replay > preferred or target[0] > target[1]):
        raise PreflightError("invalid developerStorage limits")
    return limits


def load_document(root: Path) -> dict[str, Any]:
    manifest = root / "config" / "build-output-policy.json"
    try:
        document = json.loads(manifest.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise PreflightError(f"cannot read build-output policy: {error}") from error
    if not isinstance(document, dict):
        raise PreflightError("expected a build-output policy object")
    return document


def load_contract(document: dict[str, Any]) -> dict[str, dict[str, Any]]:
    contract = document.get("heavyLanePreflight")
    if not isinstance(contract, dict) or contract.get("schemaVersion") != 1:
        raise PreflightError("heavyLanePreflight must be a schema-v1 object")
    lanes = contract.get("lanes")
    if not isinstance(lanes, dict) or not lanes:
        raise PreflightError("heavyLanePreflight.lanes must be a non-empty object")
    return lanes


def check_lane(
    *, root: Path, lane: str, available_bytes: int | None = None
) -> dict[str, Any]:
    root = root.expanduser().resolve()
    if not root.is_dir():
        raise PreflightError(f"repository root does not exist: {root}")
    document = load_document(root)
    lanes = load_contract(document)
    lane_contract = lanes.get(lane)
    if not isinstance(lane_contract, dict):
        raise PreflightError(f"unknown heavy-lane storage contract: {lane}")
    required = lane_contract.get("requiredFreeBytes")
    cleanup_hint = lane_contract.get("cleanupHint")
    if (
        not isinstance(required, int)
        or isinstance(required, bool)
        or required < GIB
        or not isinstance(cleanup_hint, str)
        or not cleanup_hint.startswith("scripts/clean_build_caches.sh ")
    ):
        raise PreflightError(f"invalid heavy-lane storage contract: {lane}")
    available = shutil.disk_usage(root).free if available_bytes is None else available_bytes
    if not isinstance(available, int) or isinstance(available, bool) or available < 0:
        raise PreflightError("available bytes must be a non-negative integer")
    hosted = (os.environ.get("GITHUB_ACTIONS") == "true"
              and os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted")
    if "developerStorage" in document and not hosted:
        limits = developer_limits(document)
        # Leave room for a warm build or a larger measured lane above the reserve.
        growth = 2 if required <= 10 * GIB else 4
        required = max(required, (limits["minimumFreeGiB"] + growth) * GIB)
    return {
        "schemaVersion": 1,
        "lane": lane,
        "availableBytes": available,
        "requiredBytes": required,
        "ready": available >= required,
        "cleanupHint": cleanup_hint,
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("check", "hint"))
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--lane")
    parser.add_argument("--available-bytes", type=int)
    parser.add_argument("--json", action="store_true")
    args = parser.parse_args()
    try:
        if args.command == "hint":
            limits = developer_limits(load_document(args.root))
            free = shutil.disk_usage(args.root).free
            if free < limits["preferredFreeGiB"] * GIB:
                print(f"==> [storage] {free / GIB:.1f} GiB free. Inspect with scripts/dev.sh storage",
                      file=sys.stderr)
            return 0
        if not args.lane:
            parser.error("--lane is required for check")
        result = check_lane(
            root=args.root, lane=args.lane, available_bytes=args.available_bytes
        )
    except PreflightError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    if args.json or result["ready"]:
        print(json.dumps(result, sort_keys=True))
    if result["ready"]:
        return 0
    print(
        f"error: insufficient free disk space for {result['lane']}: "
        f"{result['availableBytes'] / GIB:.2f} GiB available; "
        f"{result['requiredBytes'] / GIB:.0f} GiB required.\n"
        "Inspect local storage and governed ownership first:\n"
        "  scripts/dev.sh storage\n"
        "  python3 scripts/build_output_policy.py status\n"
        "Then run the bounded suggested cleanup:\n"
        f"  {result['cleanupHint']}",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
