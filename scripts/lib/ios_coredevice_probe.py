#!/usr/bin/env python3
"""CoreDevice probe helpers for ios_device_state.sh — devicectl JSON + lockState."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any


def _run_devicectl(args: list[str], timeout: int = 30) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            ["xcrun", "devicectl", *args],
            capture_output=True,
            text=True,
            timeout=timeout,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except FileNotFoundError:
        return 127, "", "xcrun not found"
    except subprocess.TimeoutExpired:
        return 124, "", "devicectl timed out"


def _json_output_path(kind: str) -> Path:
    """A run-unique devicectl output file, so concurrent probes never share one (PA-04)."""
    scratch = os.environ.get("QVOICE_SCRATCH_TRANSIENT")
    directory = Path(scratch) if scratch and Path(scratch).is_absolute() else Path(tempfile.gettempdir())
    directory.mkdir(parents=True, exist_ok=True)
    handle, name = tempfile.mkstemp(prefix=f"devicectl-{kind}-", suffix=".json", dir=directory)
    os.close(handle)
    path = Path(name)
    path.unlink()  # devicectl creates the file; only the unique name is reserved
    return path


def _load_json_output(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as fh:
        return json.load(fh)


def list_devices_json() -> dict[str, Any]:
    tmp = _json_output_path("list")
    code, _, err = _run_devicectl(["list", "devices", "--json-output", str(tmp)])
    if code != 0 or not tmp.is_file():
        tmp.unlink(missing_ok=True)
        return {"error": err.strip() or f"devicectl list failed (exit {code})"}
    try:
        return _load_json_output(tmp)
    finally:
        tmp.unlink(missing_ok=True)


def _devices(data: dict[str, Any]) -> list[dict[str, Any]]:
    # Xcode 27's CoreDevice lists the Simulator runtimes as paired devices too;
    # the lanes drive the physical iPhone only, so a simulated entry never
    # counts, never makes the choice ambiguous and is never selected.
    devices = (data.get("result") or {}).get("devices") or []
    def is_phone(d: dict[str, Any]) -> bool:
        hw = d.get("hardwareProperties") or {}
        return (
            hw.get("reality") == "physical"
            and (hw.get("deviceType") == "iPhone" or str(hw.get("productType", "")).startswith("iPhone"))
            and bool(d.get("identifier"))
        )

    return [d for d in devices if is_phone(d)]


def _reachable(d: dict[str, Any]) -> bool:
    cp = d.get("connectionProperties") or {}
    if cp.get("pairingState") != "paired":
        return False
    if cp.get("tunnelState", "") in ("connected", "available"):
        return True
    # A paired network device may expose Connect to Device while its tunnel is
    # intentionally lazy. devicectl acquires that tunnel on the first operation.
    capabilities = d.get("capabilities") or []
    can_connect = any(
        item.get("featureIdentifier") == "com.apple.coredevice.feature.connectdevice"
        for item in capabilities
        if isinstance(item, dict)
    )
    return can_connect


class AmbiguousDeviceError(RuntimeError):
    """More than one connected phone and no explicit selection."""


def pick_device(data: dict[str, Any], device_id: str | None = None) -> dict[str, Any] | None:
    devs = _devices(data)
    device_id = device_id or os.environ.get("QVOICE_IOS_DEVICE_ID") or None
    if device_id:
        for d in devs:
            if d.get("identifier") == device_id:
                return d
        return None
    # A remembered but unavailable phone must not hide a paired wireless phone.
    cands = [d for d in devs if _reachable(d)]
    if not cands:
        return None
    if len(cands) == 1:
        return cands[0]
    # Several connected phones: never guess. QVOICE_IOS_DEVICE_ID selects one
    # (the same knob scripts/ios_device.sh honours); otherwise report the
    # ambiguity so the operator resolves it instead of the harness.
    raise AmbiguousDeviceError(
        "several paired iPhones are connected; set QVOICE_IOS_DEVICE_ID to the one to use"
    )


def summarize_device(d: dict[str, Any]) -> dict[str, Any]:
    cp = d.get("connectionProperties") or {}
    props = d.get("deviceProperties") or {}
    hw = d.get("hardwareProperties") or {}
    tunnel = cp.get("tunnelState", "")
    pairing = cp.get("pairingState", "")
    reachable = _reachable(d)
    return {
        "identifier": d.get("identifier"),
        "name": props.get("name"),
        "productType": hw.get("productType"),
        "marketingName": hw.get("marketingName"),
        "tunnelState": tunnel,
        "pairingState": pairing,
        "transportType": cp.get("transportType"),
        "availableForDevelopment": reachable,
    }


def query_lock_state(device_id: str) -> dict[str, Any]:
    tmp = _json_output_path("lock")
    code, _, err = _run_devicectl(
        ["device", "info", "lockState", "--device", device_id, "--json-output", str(tmp)]
    )
    if code != 0 or not tmp.is_file():
        tmp.unlink(missing_ok=True)
        return {"state": "unknown", "error": (err or f"exit {code}").strip()}
    try:
        raw = _load_json_output(tmp)
    finally:
        tmp.unlink(missing_ok=True)

    return summarize_lock_state(raw)


def summarize_lock_state(raw: dict[str, Any]) -> dict[str, Any]:
    result = raw.get("result") or raw
    lock = result.get("lockState") or result
    unlocked = lock.get("unlockedSinceBoot")
    passcode = lock.get("passcodeRequired")
    # unlockedSinceBoot survives later Auto-Lock; it is not current lock state.
    # Keep missing/malformed current evidence unknown, never coerce strings.
    current_known = isinstance(passcode, bool)
    return {
        "state": "known" if current_known else "unknown",
        "unlockedSinceBoot": unlocked if isinstance(unlocked, bool) else None,
        "passcodeRequired": passcode if current_known else None,
        "deviceLocked": passcode if current_known else None,
    }


def probe_coredevice(device_id: str | None = None) -> dict[str, Any]:
    data = list_devices_json()
    if "error" in data:
        return {"reachable": False, "error": data["error"]}
    try:
        dev = pick_device(data, device_id)
    except AmbiguousDeviceError as error:
        return {"reachable": False, "error": str(error)}
    if not dev:
        return {"reachable": False, "error": "no matching device"}
    summary = summarize_device(dev)
    out: dict[str, Any] = {"reachable": _reachable(dev), **summary}
    ident = summary.get("identifier")
    if ident and out["reachable"]:
        lock = query_lock_state(str(ident))
        out["lock"] = lock
        # A dormant wireless tunnel advertises a capability, not a live connection.
        # The read-only lock query asks CoreDevice to open it. A failed command is
        # different from a successful reply omitting the current lock field.
        if lock.get("error"):
            out["reachable"] = False
            out["availableForDevelopment"] = False
            out["error"] = "the paired iPhone did not answer the connection check"
    return out


def connection_status(core: dict[str, Any]) -> str:
    """Describe the link without names, identifiers or raw devicectl errors."""
    transport = {"localNetwork": "Wi-Fi (local network)", "wired": "USB"}.get(
        str(core.get("transportType")), "CoreDevice"
    )
    if not core.get("reachable"):
        if "QVOICE_IOS_DEVICE_ID" in str(core.get("error")):
            return "Several iPhones are available. Select one with QVOICE_IOS_DEVICE_ID."
        return f"{transport} unavailable. Unlock the paired iPhone and check the shared network and Xcode pairing."
    locked = (core.get("lock") or {}).get("deviceLocked")
    detail = "locked" if locked is True else "unlocked" if locked is False else "lock state unknown"
    return f"Paired iPhone reachable over {transport}, {detail}."


def automation_blockers(*, verdict: str, coredevice: dict[str, Any]) -> tuple[bool, list[str]]:
    blockers: list[str] = []
    if verdict == "DEVICE_UNREACHABLE":
        blockers.append("device_unreachable")
    return len(blockers) == 0, blockers


def main() -> int:
    try:
        return _main()
    except AmbiguousDeviceError as error:
        print(json.dumps({"reachable": False, "error": str(error)}))
        return 1


def _main() -> int:
    if len(sys.argv) < 2:
        print("usage: ios_coredevice_probe.py status|list|reachable|lock-state|probe [--device ID]", file=sys.stderr)
        return 2

    cmd = sys.argv[1]
    device_id = None
    args = sys.argv[2:]
    if "--device" in args:
        idx = args.index("--device")
        if idx + 1 < len(args):
            device_id = args[idx + 1]

    if cmd == "status":
        core = probe_coredevice(device_id)
        print(connection_status(core))
        return 0 if core.get("reachable") else 14

    if cmd == "resolve":
        # Internal pipe to ios_device.sh. Never echo the selection in lane logs.
        data = list_devices_json()
        if "error" in data:
            print("CoreDevice inventory unavailable", file=sys.stderr)
            return 1
        try:
            dev = pick_device(data, device_id)
        except AmbiguousDeviceError as error:
            print(error, file=sys.stderr)
            return 1
        if not dev or not _reachable(dev):
            print("no paired iPhone found on the local network or USB. "
                  "Unlock the phone, verify Xcode pairing and check QVOICE_IOS_DEVICE_ID.", file=sys.stderr)
            return 1
        print(dev["identifier"])
        return 0

    if cmd == "list":
        data = list_devices_json()
        dev = pick_device(data, device_id)
        if not dev:
            print(json.dumps({"reachable": False, "error": "device not found"}))
            return 1
        print(json.dumps(summarize_device(dev), indent=2))
        return 0

    if cmd == "reachable":
        return 0 if probe_coredevice(device_id).get("reachable") else 1

    if cmd == "lock-state":
        if not device_id:
            data = list_devices_json()
            dev = pick_device(data, None)
            device_id = (dev or {}).get("identifier")
        if not device_id:
            print(json.dumps({"state": "unknown", "error": "no device"}))
            return 1
        print(json.dumps(query_lock_state(str(device_id)), indent=2))
        return 0

    if cmd == "probe":
        print(json.dumps(probe_coredevice(device_id), indent=2))
        return 0

    if cmd == "automation":
        verdict = "READY"
        core: dict[str, Any] = {}
        i = 2
        while i < len(sys.argv):
            if sys.argv[i] == "--verdict" and i + 1 < len(sys.argv):
                verdict = sys.argv[i + 1]
                i += 2
            elif sys.argv[i] == "--core-json" and i + 1 < len(sys.argv):
                core = json.loads(sys.argv[i + 1])
                i += 2
            elif sys.argv[i] == "--device" and i + 1 < len(sys.argv):
                device_id = sys.argv[i + 1]
                i += 2
            else:
                i += 1
        if not core:
            core = probe_coredevice(device_id)
        ready, blockers = automation_blockers(verdict=verdict, coredevice=core)
        print(json.dumps({"readyForAutomation": ready, "blockers": blockers}, indent=2))
        return 0

    print(f"unknown command: {cmd}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
