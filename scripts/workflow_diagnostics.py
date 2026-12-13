#!/usr/bin/env python3
"""Read-only host inventory and offline triage of retained workflow evidence."""
from __future__ import annotations

import hashlib
import importlib.metadata
import importlib.util
import json
import os
import platform
import plistlib
import re
import shutil
import subprocess
import sys
from collections.abc import Mapping
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts") not in sys.path:  # The workflow can load this file by path.
    sys.path.insert(0, str(ROOT / "scripts"))
from lib.ui_lane_data import named_failure_capture  # noqa: E402

TOOLS = {"python3": ["--version"], "git": ["--version"], "xcodegen": ["--version"],
         "rg": ["--version"], "shellcheck": ["--version"], "xcbeautify": ["--version"],
         "swiftlint": ["version"], "node": ["--version"], "npm": ["--version"],
         "ruff": ["--version"], "pyright": ["--version"], "periphery": ["version"],
         "gh": ["--version"], "agy": ["--version"], "codex": ["--version"]}


def _probe(command: list[str]) -> dict:
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=5, check=False)
        lines = (result.stdout + "\n" + result.stderr).strip().splitlines()
        line = next((entry for entry in lines if re.search(r"\d+\.\d+", entry)), lines[0] if lines else None)
        return {"exitCode": result.returncode, "version": line,
                "usageDisplayed": any(re.search(r"(?i)\b(usage|options|commands):", entry) for entry in lines)}
    except (OSError, subprocess.SubprocessError):
        return {"exitCode": None, "version": None, "usageDisplayed": False}


def python_module_inventory(manifest: dict) -> dict:
    modules = {}
    for module, package in (("pytest", "pytest"), ("xdist", "pytest-xdist"), ("numpy", "numpy")):
        available = importlib.util.find_spec(module) is not None
        try:
            version = importlib.metadata.version(package)
        except importlib.metadata.PackageNotFoundError:
            version = None
        pin = manifest.get("native", {}).get(package, {}).get("version")
        modules[module] = {"available": available, "version": version, "pinnedVersion": pin,
                           "matchesPin": version == pin if version and pin else None}
    return modules


def python_dependency_problems(root: Path = ROOT) -> list[str]:
    manifest = json.loads((root / "config/toolchain.json").read_text(encoding="utf-8"))
    problems = []
    for name, entry in python_module_inventory(manifest).items():
        if not entry["available"]:
            problems.append(f"missing {name}")
        elif entry["matchesPin"] is not True:
            problems.append(f"{name} {entry['version'] or 'unknown'} (required {entry['pinnedVersion']})")
    return problems


# The website's browser tests (website/playwright.config.mjs) drive headless Chromium and
# WebKit. `playwright install chromium webkit` leaves one directory per build in the
# browser cache.
PLAYWRIGHT_BROWSERS = ("chromium", "chromium headless shell", "webkit")
PLAYWRIGHT_INSTALL = "npm --prefix website exec playwright install chromium webkit"


def playwright_browser_cache(root: Path = ROOT, environ: Mapping[str, str] | None = None,
                             home: Path | None = None) -> Path:
    """Mirror website/scripts/playwright.mjs before falling back to the platform cache."""
    environ = os.environ if environ is None else environ
    override = environ.get("PLAYWRIGHT_BROWSERS_PATH")
    local = root / "website/node_modules/playwright-core/.local-browsers"
    if override == "0" or (not override and local.is_dir()):
        return local
    if override:
        return Path(override).expanduser()
    home = Path.home() if home is None else home
    if sys.platform == "darwin":
        return home / "Library/Caches/ms-playwright"
    if sys.platform == "win32":
        return Path(environ.get("LOCALAPPDATA") or home / "AppData/Local") / "ms-playwright"
    return Path(environ.get("XDG_CACHE_HOME") or home / ".cache") / "ms-playwright"


def playwright_builds(root: Path, environ: Mapping[str, str]) -> dict[str, str]:
    """Read installed Playwright metadata without invoking npm, launching or downloading."""
    manifest = root / "website/node_modules/playwright-core/browsers.json"
    host = environ.get("PLAYWRIGHT_HOST_PLATFORM_OVERRIDE")
    if not host and sys.platform == "darwin":
        host = "mac" + platform.mac_ver()[0].split(".")[0]
        if platform.machine() == "arm64":
            host += "-arm64"
    builds = {}
    try:
        for entry in json.loads(manifest.read_text(encoding="utf-8"))["browsers"]:
            name = entry["name"].replace("-", " ")
            if name not in PLAYWRIGHT_BROWSERS:
                continue
            override = entry.get("revisionOverrides", {}).get(host)
            revision = override or entry["revision"]
            prefix = entry["name"] + (f"_{host}_special" if override else "")
            if re.fullmatch(r"[a-zA-Z0-9_-]+", prefix) and re.fullmatch(r"[0-9]+", revision):
                builds[name] = prefix.replace("-", "_") + "-" + revision
    except (OSError, ValueError, KeyError, TypeError, AttributeError):
        return {}
    return builds


def playwright_browsers(root: Path = ROOT, environ: Mapping[str, str] | None = None,
                        home: Path | None = None) -> dict:
    """Match exact revisions and completed installations when website dependencies are present."""
    environ = os.environ if environ is None else environ
    cache = playwright_browser_cache(root, environ, home)
    builds = playwright_builds(root, environ)
    present = {name: name in builds and (cache / builds[name] / "INSTALLATION_COMPLETE").is_file()
               for name in PLAYWRIGHT_BROWSERS}
    missing = [name for name, found in present.items() if not found]
    local = cache == root / "website/node_modules/playwright-core/.local-browsers"
    return {"cache": os.fspath(cache), "present": present, "missing": missing, "available": not missing,
            "requiredBuilds": builds, "manifestReady": len(builds) == len(PLAYWRIGHT_BROWSERS),
            "installCommand": ("PLAYWRIGHT_BROWSERS_PATH=0 " if local else "") + PLAYWRIGHT_INSTALL,
            "installNote": "a download: it needs the maintainer's word"}


def _probe_json(command: list[str], *, timeout: int = 8) -> dict | None:
    try:
        completed = subprocess.run(command, capture_output=True, text=True, timeout=timeout, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    for stream in (completed.stdout, completed.stderr):
        text = stream.strip()
        if not text:
            continue
        try:
            payload = json.loads(text)
            if isinstance(payload, dict):
                return payload
        except ValueError:
            continue
    return None


def ios_tooling_status(root: Path = ROOT) -> dict:
    """Read-only iOS platform component and Apple Development signing inventory.

    Never downloads, installs, writes Keychain items, or probes a physical phone.
    """
    platform_script = root / "scripts/lib/ios_platform_preflight.py"
    if platform_script.is_file() and shutil.which("xcodebuild"):
        platform = _probe_json([sys.executable, os.fspath(platform_script), "check", "--json"])
        if platform is None:
            platform = {"status": "unavailable", "available": False}
        else:
            platform = {**platform, "available": platform.get("status") == "ready"}
    else:
        platform = {"status": "unavailable", "available": False}

    signing_script = root / "scripts/lib/ios_signing_identity.py"
    if signing_script.is_file() and shutil.which("security"):
        signing = _probe_json([sys.executable, os.fspath(signing_script), "check", "--json"])
        if signing is None:
            signing = {"ready": False, "reason": "unavailable"}
    else:
        signing = {"ready": False, "reason": "unavailable"}

    return {"platformSupport": platform, "signing": signing}


def codex_inventory(root: Path) -> dict:
    directory = root / ".codex"
    path = directory / "hooks.json"
    events = []
    error = None
    if path.is_file():
        try:
            hooks = json.loads(path.read_text(encoding="utf-8"))["hooks"]
            for event, groups in hooks.items():
                if any(item.get("type") == "command" and "scripts/hooks/codex_hook.py" in item["command"]
                       for group in groups for item in group["hooks"]):
                    events.append(event)
        except (OSError, ValueError, TypeError, AttributeError, KeyError) as exc:
            error = type(exc).__name__
    required = {"PreToolUse", "PostToolUse", "SessionStart", "SessionEnd", "SubagentStart", "SubagentStop", "Stop"}
    return {"instructionsPresent": (root / "AGENTS.md").is_file(),
            "projectConfigPresent": (directory / "config.toml").is_file(),
            "skills": sorted(p.parent.name for p in (root / ".agents/skills").glob("*/SKILL.md") if p.is_file()),
            "agentDefinitions": sorted(p.name for p in (directory / "agents").glob("*.toml")),
            "hooksFilePresent": path.is_file(), "hooksError": error, "hookEvents": sorted(events),
            "hooksConfigured": error is None and required.issubset(events)
                               and (root / "scripts/hooks/codex_hook.py").is_file(),
            "hookActivation": "unconfirmed", "mcpAvailability": "session-only"}


def doctor(root: Path = ROOT) -> dict:
    """Inventory only: do not resolve packages, start a device, install, or write."""
    tools = {}
    manifest_path = root / "config/toolchain.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8")) if manifest_path.is_file() else {}
    for tool, flags in TOOLS.items():
        executable = sys.executable if tool == "python3" else shutil.which(tool)
        probe = ({"exitCode": 0, "version": "Python " + ".".join(map(str, sys.version_info[:3]))}
                 if tool == "python3" else _probe([executable, *flags]) if executable
                 else {"exitCode": None, "version": None})
        major_pin = tool in {"node", "npm"}
        section = "website" if major_pin else "npmPins" if tool == "pyright" else "artifactPins"
        pin = manifest.get(section, {}).get("ripgrep" if tool == "rg" else tool, {}).get("version")
        version = re.search(r"(?<![\d.])(\d+\.\d+(?:\.\d+)?)(?![\d.])", probe["version"] or "")
        matches = ((version[1].split(".")[0] if major_pin else version[1]) == pin) if pin and version else None
        tools[tool] = {"available": executable is not None, "path": executable, **probe,
                       "pinnedVersion": pin, "pinPolicy": "major" if major_pin else "exact" if pin else None,
                       "matchesPin": matches}
    xcode = {"available": False, "developerDirectory": None, "version": None}
    if executable := shutil.which("xcode-select"):
        selection = _probe([executable, "-p"])
        developer = selection["version"] if selection["exitCode"] == 0 else None
        if developer:
            xcode["developerDirectory"] = developer
            version_file = Path(developer).parent / "version.plist"
            if version_file.is_file():
                with version_file.open("rb") as stream:
                    xcode["version"] = plistlib.load(stream).get("CFBundleShortVersionString")
                xcode["available"] = True
    xcode["pinnedVersion"] = manifest.get("native", {}).get("xcode", {}).get("version")
    xcode["matchesPin"] = (xcode["version"] == xcode["pinnedVersion"]
                            if xcode["version"] and xcode["pinnedVersion"] else None)
    hooks_path, hooks_error = root / ".agents/hooks.json", None
    hooks_configured = False
    hook_events = ("SessionStart", "PreToolUse", "PostToolUse", "PreInvocation", "PostInvocation", "Stop")
    if hooks_path.is_file():
        try:
            configured = json.loads(hooks_path.read_text(encoding="utf-8"))
            if not isinstance(configured, dict):
                raise ValueError("hooks.json must be a JSON object")
            hooks_configured = any(
                isinstance(spec, dict) and spec.get("enabled", True) is not False
                and any(isinstance(spec.get(event), list) and bool(spec[event]) for event in hook_events)
                for spec in configured.values()
            )
        except (OSError, ValueError, AttributeError) as error:
            hooks_error = type(error).__name__
    plugin_root = root / ".agents/plugins/vocello"
    return {"schemaVersion": 1, "readOnly": True, "tools": tools, "xcode": xcode,
            "ios": ios_tooling_status(root),
            "pythonModules": {name: entry["available"] for name, entry in python_module_inventory(manifest).items()},
            "pythonModuleDetails": python_module_inventory(manifest),
            "pythonSelection": {"executable": sys.executable, "override": os.environ.get("VOCELLO_PYTHON"),
                                "minimumVersion": "3.11", "meetsMinimum": sys.version_info >= (3, 11)},
            "codex": codex_inventory(root),
            "antigravity": {"instructionsPresent": (root / "AGENTS.md").is_file(),
                            "websiteInstructionsPresent": (root / "website/AGENTS.md").is_file(),
                            "pluginPresent": (plugin_root / "plugin.json").is_file(),
                            "skills": sorted(path.parent.name for path in (plugin_root / "skills").glob("*/SKILL.md")),
                            "agentDefinitions": sorted(path.name for path in (plugin_root / "agents").glob("*.md")),
                            "rules": sorted(path.name for path in (plugin_root / "rules").glob("*.md")),
                            "hooksFilePresent": hooks_path.is_file(), "hooksError": hooks_error,
                            "hooksConfigured": hooks_configured, "hookActivation": "unconfirmed",
                            "hookActivationNote": "A fresh Antigravity session must confirm hook activation (SessionStart banner and PreToolUse guards); file presence is insufficient.",
                            "mcpAvailability": "session-only; inspect exposed MCP servers and skills in the active Antigravity session"},
            "websiteBrowsers": playwright_browsers(root),
            "notes": ["No installations, downloads, package resolution, native builds or device probes were performed.",
                      "Optional plugins, MCP servers and helpers never replace repository checks or their native lock."]}


def _digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def screenshot_inventory(run_directory: Path) -> dict:
    """Plan local review by one-based index. Never emit labels, paths or image contents."""
    directory = run_directory / "screenshots"
    index = directory / "index.json"
    if directory.is_symlink() or index.is_symlink() or not index.is_file():
        raise ValueError("missing or linked screenshots/index.json")
    try:
        if index.stat().st_size > 4 * 1024 * 1024:
            raise ValueError
        data = json.loads(index.read_text(encoding="utf-8"))
        if not isinstance(data, dict) or data.get("schemaVersion") != 1 or not isinstance(data.get("screenshots"), list):
            raise ValueError
    except (OSError, ValueError, RecursionError):
        raise ValueError("unreadable, oversized or unsupported screenshot index") from None

    groups: dict[str, list[int]] = {"failure": [], "named": [], "automatic": [], "unavailable": []}
    seen: set[str] = set()
    for position, item in enumerate(data["screenshots"], start=1):
        name = item.get("file") if isinstance(item, dict) else None
        if (not isinstance(name, str) or not name or "\x00" in name or Path(name).name != name
                or Path(name).suffix.lower() not in {".png", ".jpg", ".jpeg"} or name in seen
                or item.get("source") not in ("named", "automatic") or type(item.get("failure")) is not bool):
            groups["unavailable"].append(position)
            continue
        seen.add(name)
        path = directory / name
        try:
            present = not path.is_symlink() and path.is_file() and path.stat().st_size > 0
        except OSError:
            present = False
        # Older indexes only recorded XCTest's flag. Leave those receipts intact.
        failure = item["failure"] or (item["source"] == "named" and named_failure_capture(item.get("name")))
        group = "failure" if failure else item["source"]
        groups[group if present else "unavailable"].append(position)
    return {"readOnly": True, "indexed": len(data["screenshots"]), "positions": groups}


def valid_test_summary(summary: dict) -> bool:
    """Check the recorded rows, totals and optional runner trailers together."""
    tests, counts = summary.get("tests"), summary.get("counts")
    if (summary.get("complete") is not True or summary.get("consistent") is not True
            or not isinstance(tests, list) or not tests or not isinstance(counts, dict)):
        return False
    if "schemaVersion" in summary and (type(summary["schemaVersion"]) is not int or summary["schemaVersion"] != 1):
        return False
    verdicts = {"passed": 0, "failed": 0, "skipped": 0}
    identities: set[tuple[str, str]] = set()
    swift_count = xctest_skipped = xctest_failed = 0
    for test in tests:
        if not isinstance(test, dict):
            return False
        suite, name, verdict = test.get("suite"), test.get("test"), test.get("verdict")
        if (not isinstance(suite, str) or not suite.strip() or not isinstance(name, str) or not name.strip()
                or not isinstance(verdict, str) or verdict not in verdicts or (suite, name) in identities):
            return False
        identities.add((suite, name))
        verdicts[verdict] += 1
        if suite == "swift-testing":
            swift_count += 1
        else:
            xctest_skipped += verdict == "skipped"
            xctest_failed += verdict == "failed"
    for key, value in {**verdicts, "total": len(tests)}.items():
        if type(counts.get(key)) is not int or counts[key] != value:
            return False
    if "executed" in summary:
        trailer = summary["executed"]
        # XCTest counts assertions, so their total can exceed failed cases.
        if (not isinstance(trailer, dict)
                or any(type(trailer.get(key)) is not int or trailer[key] < 0
                       for key in ("total", "skipped", "failureAssertions"))
                or trailer["total"] != len(tests) - swift_count or trailer["skipped"] != xctest_skipped
                or bool(trailer["failureAssertions"]) != bool(xctest_failed)):
            return False
    if "swiftTesting" in summary or swift_count:
        swift = summary.get("swiftTesting")
        if (not isinstance(swift, dict) or type(swift.get("trailers")) is not int or swift["trailers"] < 1
                or any(type(swift.get(k)) is not int or swift[k] != swift_count for k in ("tests", "total"))):
            return False
    if "expected" in summary:
        expected = summary["expected"]
        if (not isinstance(expected, dict) or expected.get("met") is not True
                or expected.get("missing") != [] or expected.get("skipped") != []
                or type(expected.get("count")) is not int or not 0 < expected["count"] <= len(tests)):
            return False
    # Failed rows take precedence over a nominally successful run. A genuine
    # product failure can still have a structurally complete summary.
    return verdicts["passed"] + verdicts["failed"] > 0


def _native_codes(text: str, issues: list[str]) -> tuple[dict[str, int], bool]:
    """A later line cannot overwrite a failed or interrupted step."""
    entries: dict[str, list[int]] = {}
    interrupted = False
    for line in text.splitlines():
        key, sep, raw = line.partition("=")
        step = key.strip()
        if step not in {"test_build", "build", "core", "runtime", "metal",
                        "core_summary", "runtime_summary", "metal_summary"}:
            continue
        if not sep or not re.fullmatch(r"-?[0-9]{1,10}", raw.strip()):
            issues.append(f"malformed native exit code: {step}")
            continue
        value = int(raw)
        entries.setdefault(step, []).append(value)
        if value in {130, 143, -2, -15}:
            interrupted = True
    codes = {}
    for step, values in entries.items():
        if len(values) > 1:
            issues.append(f"duplicate native exit code: {step}")
        if len(set(values)) == 1:
            codes[step] = values[0]
    return codes, interrupted


def _metal_binding(root: Path, verdict: str, record: dict | None, summaries: set[str]) -> bool:
    """A new Metal verdict binds one run's product, selection and exact summary files.

    Do not compare a historical run to today's checkout or follow a latest link.
    """
    fields: dict[str, str] = {}
    for line in verdict.splitlines():
        key, sep, value = line.partition("=")
        if key.strip() not in {"installed", "selection", "audioseal_parity", "metal_execution_sha256"}:
            continue
        if not sep or key.strip() in fields:
            return False
        fields[key.strip()] = value.strip()
    # Legacy runs predate the binding and still use the runner codes and totals.
    if not ({"audioseal_parity", "metal_execution_sha256"} & fields.keys()) and (
        record is None or record.get("schemaVersion") == 1
    ):
        return True
    if (not record or record.get("schemaVersion") != 2 or record.get("runID") != root.name
            or "metal.test-results.json" not in summaries or type(record.get("installed")) is not bool):
        return False
    parity = record.get("audioSealParity")
    if not isinstance(parity, dict) or not all(key in parity for key in ("synthetic", "installed")):
        return False
    return (fields.get("metal_execution_sha256") == _digest(root / "metal-execution.json")
            and record.get("summaryFileSHA256") == _digest(root / "metal.test-results.json")
            and fields.get("installed") == ("1" if record["installed"] else "0")
            and fields.get("selection") == record.get("selection")
            and fields.get("audioseal_parity") == f"synthetic {parity['synthetic']}, installed {parity['installed']}")


def _native_completion(codes: dict[str, int], summaries: set[str], issues: list[str]) -> bool:
    if not codes:
        return False
    keys = set(codes)
    if "metal" in keys or "metal_summary" in keys:
        if keys != {"metal", "metal_summary"} or "metal.test-results.json" not in summaries:
            issues.append("incomplete Metal test evidence")
            return False
        return True
    suites = {"core", "runtime"} if "test_build" in keys else {"core"}
    runner = suites | ({"test_build"} if "test_build" in keys else {"build"})
    claims = {f"{step}_summary" for step in suites}
    # Older scripts only retained process codes. Once summaries are claimed,
    # every suite needs both a collection result and matching retained rows.
    if keys == runner and not summaries:
        return True
    if keys != runner | claims or any(f"{step}.test-results.json" not in summaries for step in suites):
        issues.append("incomplete native test evidence")
        return False
    return True


def triage(run_directory: Path) -> dict:
    """Summarize recorded outcomes; never execute classifiers, rerun, or edit evidence."""
    root = run_directory.resolve()
    if not root.is_dir():
        raise ValueError(f"run directory does not exist: {run_directory}")
    issues: list[str] = []
    evidence: list[str] = []
    failed_steps: list[dict] = []
    failed_tests: list[dict] = []
    missing_steps: list[str] = []

    def read_json(relative: str) -> dict | None:
        path = root / relative
        if not path.exists():
            return None
        if not path.is_file() or not path.resolve().is_relative_to(root) or path.stat().st_size > 4 * 1024 * 1024:
            issues.append(f"unreadable or oversized JSON: {relative}")
            return None
        evidence.append(relative)
        try:
            value = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(value, dict):
                raise ValueError("expected object")
            return value
        except (OSError, ValueError):
            issues.append(f"malformed JSON: {relative}")
            return None

    run = read_json("run.json")
    ledger = read_json("required-steps.json")
    diagnostic = read_json("verdict.json")
    diagnostic_status = None
    if diagnostic:
        # The telemetry-overhead lane has a terminal local verdict rather than
        # UI run metadata/a step ledger. Report it without requalifying timings.
        summary = diagnostic.get("summary")
        diagnostic_id = diagnostic.get("runID")
        candidate = diagnostic.get("status")
        if (diagnostic.get("schemaVersion") != 2
                or not isinstance(diagnostic_id, str) or not diagnostic_id.startswith("telemetry-overhead-")
                or candidate not in ("pass", "fail", "inconclusive")
                or not isinstance(diagnostic.get("completedAt"), str) or not diagnostic["completedAt"]
                or not isinstance(summary, dict) or not isinstance(summary.get("failures"), list)
                or not isinstance(diagnostic.get("inconclusiveReasons"), list)):
            issues.append("unsupported or incomplete diagnostic verdict")
        elif (candidate != "fail" and summary["failures"]
              or candidate == "pass" and diagnostic["inconclusiveReasons"]):
            issues.append("diagnostic verdict contradicts recorded failures or inconclusive reasons")
        else:
            diagnostic_status = candidate
            if candidate == "fail":
                failed_steps.append({"step": "telemetry-overhead", "exitCode": None, "evidence": "verdict.json"})
    ledger_valid = False
    interrupted = False
    if run and ledger is None:
        issues.append("run metadata has no readable required-step ledger")
    if run and (run.get("status") in ("running", None) or not run.get("finishedAt")):
        issues.append("run metadata has no terminal completion")
    if run and (not isinstance(run.get("status"), str) or not isinstance(run.get("finishedAt"), str)):
        issues.append("malformed run completion metadata")
    if run and run.get("status") == "passed" and (run.get("exitCode") != 0 or isinstance(run.get("exitCode"), bool)):
        issues.append("passed run metadata has a nonzero or missing exit code")
    if ledger:
        expected, results = ledger.get("expectedSteps"), ledger.get("results")
        if (not isinstance(expected, list) or not expected or not isinstance(results, dict)
                or any(not isinstance(entry, dict) or not isinstance(entry.get("id"), str)
                       or not isinstance(entry.get("required"), bool) for entry in expected)):
            issues.append("malformed required-step ledger")
        else:
            ledger_valid = True
            required = [entry["id"] for entry in expected if entry["required"]]
            if not required:
                ledger_valid = False
                issues.append("required-step ledger declares no required steps")
            if len(set(entry["id"] for entry in expected)) != len(expected):
                ledger_valid = False
                issues.append("duplicate required-step identifiers")
            for step in required:
                result = results.get(step)
                if not isinstance(result, dict):
                    missing_steps.append(step)
                    continue
                code, state = result.get("exitCode"), result.get("status")
                if not isinstance(code, int) or isinstance(code, bool) or state not in ("passed", "failed"):
                    ledger_valid = False
                    issues.append(f"malformed required-step result: {step}")
                elif code != 0 or state != "passed":
                    failed_steps.append({"step": step, "status": state, "exitCode": code,
                                         "evidence": "required-steps.json"})
                    interrupted |= code in {130, 143, -2, -15}
                if result.get("executionMode") == "managed-subprocess" and not isinstance(result.get("manifest"), str):
                    ledger_valid = False
                    issues.append(f"missing managed-step manifest: {step}")
                if isinstance(relative := result.get("manifest"), str):
                    if Path(relative).is_absolute() or ".." in Path(relative).parts:
                        issues.append(f"unsafe step manifest: {step}")
                        ledger_valid = False
                        continue
                    step_manifest = read_json(relative)
                    if step_manifest is None:
                        ledger_valid = False
                        issues.append(f"missing step manifest: {step}")
                    else:
                        if (claimed := result.get("manifestSHA256")) and _digest(root / relative) != claimed:
                            ledger_valid = False
                            issues.append(f"step manifest digest mismatch: {step}")
                        interrupted |= step_manifest.get("outcome") == "terminated"
    test_files = sorted({*root.glob("*.test-results.json"), *root.glob("test-results.json")})
    valid_summaries: set[str] = set()
    for path in test_files:
        summary = read_json(path.name)
        if summary is None or not valid_test_summary(summary):
            issues.append(f"incomplete or inconsistent test summary: {path.name}")
        else:
            valid_summaries.add(path.name)
        if not summary:
            continue
        tests = summary.get("tests", [])
        if not isinstance(tests, list):
            issues.append(f"malformed test list: {path.name}")
            continue
        for test in tests:
            if isinstance(test, dict) and test.get("verdict") == "failed":
                failed_tests.append({"suite": test.get("suite"), "test": test.get("test"), "evidence": path.name})

    classification = None
    for filename, expected_status in (("xcui-bootstrap-classification.json", "infrastructure_bootstrap_failure"),
                                       ("xcui-external-interruption-classification.json", "infrastructure_external_interruption")):
        record = read_json(filename)
        if not record:
            continue
        bound = record.get("status") == expected_status and (not run or record.get("runID") == run.get("runID"))
        for relative, field in (("xcodebuild.log", "xcodebuildLogSHA256"),
                                ("xcresult-test-summary.json", "xcresultSummarySHA256")):
            path = root / relative
            bound = bound and path.is_file() and path.resolve().is_relative_to(root) and record.get(field) == _digest(path)
        if bound:
            classification = "infrastructure-failure" if "bootstrap" in filename else "external-interruption"
            evidence.extend(["xcodebuild.log", "xcresult-test-summary.json"])
        else:
            issues.append(f"unbound infrastructure classification: {filename}")
    # A lane's UI readiness preflight (optional step `ui-preflight`, audit P1-2) refuses
    # before anything is built or tested: the host or the iPhone was not ready.
    preflight = (ledger.get("results") or {}).get("ui-preflight") if ledger_valid and ledger else None
    if isinstance(preflight, dict) and preflight.get("status") == "failed":
        failed_steps.append({"step": "ui-preflight", "status": "failed", "exitCode": preflight.get("exitCode"),
                             "evidence": "required-steps.json"})
        classification = classification or "infrastructure-failure"

    verdict_text = ""
    verdict_file = root / "verdict.txt"
    if verdict_file.is_file() and verdict_file.resolve().is_relative_to(root):
        evidence.append("verdict.txt")
        with verdict_file.open(encoding="utf-8", errors="replace") as stream:
            verdict_text = stream.read(65536)
        if verdict_file.stat().st_size > 65536:
            issues.append("oversized verdict.txt; only the opening 64 KiB was inspected")
    crash_delta = root / "new-crashes.txt"
    if crash_delta.is_file() and crash_delta.resolve().is_relative_to(root) and crash_delta.stat().st_size:
        evidence.append("new-crashes.txt")
        issues.append("nonempty crash-delta marker requires inspection; it may contain a crash or a collection failure")
    codes, native_interrupted = _native_codes(verdict_text, issues)
    interrupted |= native_interrupted
    if (codes.get("metal") == 0 and codes.get("metal_summary") == 0
            and not _metal_binding(root, verdict_text, read_json("metal-execution.json"), valid_summaries)):
        issues.append("inconsistent Metal execution receipt or summary")
    for step, code in codes.items():
        if code and step in ("core_summary", "runtime_summary"):
            issues.append(f"test summary collection failed: {step} (exit {code})")
        elif code:
            failed_steps.append({"step": step, "exitCode": code, "evidence": "verdict.txt"})
    status = run.get("status") if run else diagnostic_status
    interrupted |= bool(run and run.get("exitCode") in (130, 143, -2, -15))
    restoration = any("restor" in entry["step"] for entry in failed_steps) or any("restor" in step for step in missing_steps)
    native_terminal = _native_completion(codes, valid_summaries, issues)
    recorded_pass = bool((run and status == "passed" and run.get("exitCode") == 0 and run.get("finishedAt"))
                         or (ledger_valid and ledger and ledger.get("status") == "passed" and ledger.get("completedAt"))
                         or (native_terminal and not any(codes.values()))
                         or diagnostic_status == "pass"
                         or re.search(r"^(GATE|RELEASE READINESS): PASS\s*$", verdict_text, re.M))
    if classification and not any("crash" in entry["step"] for entry in failed_steps):
        verdict = classification
    elif interrupted:
        verdict = "interrupted"
    elif restoration:
        verdict = "restoration-gap"
    elif failed_tests or status == "diagnosedFailure":
        verdict = "product-failure"
    elif failed_steps or status == "failed" or (ledger and ledger.get("status") == "failed" and not missing_steps) or re.search(r"^(GATE|RELEASE READINESS): FAIL\s*$", verdict_text, re.M):
        verdict = "failure-unclassified"
    elif diagnostic_status == "inconclusive" or re.search(r"^GATE: INCONCLUSIVE\s*$", verdict_text, re.M):
        verdict = "inconclusive"
    elif recorded_pass and not missing_steps and not issues and (not ledger or ledger_valid and ledger.get("status") == "passed"):
        verdict = "PASS"
    else:
        verdict = "incomplete"
    if not run and not ledger and not verdict_text and not diagnostic:
        issues.append("no runner verdict or required-step ledger; passing tests alone cannot prove run completion")
    artifacts: list[str] = []
    truncated = False
    for directory, children, files in os.walk(root):
        base = Path(directory)
        result_bundles = [name for name in children if name.endswith((".xcresult", ".trace"))]
        artifacts.extend((base / name).relative_to(root).as_posix() for name in result_bundles)
        children[:] = sorted(name for name in children if name not in result_bundles and not name.startswith(".")
                             and len((base / name).relative_to(root).parts) < 4)
        artifacts.extend((base / name).relative_to(root).as_posix() for name in sorted(files)
                         if name.endswith((".json", ".log", ".txt", ".ips", ".crash")))
        if len(artifacts) > 200:
            artifacts = artifacts[:200]
            truncated = True
            break
    return {"schemaVersion": 1, "readOnly": True, "runDirectory": os.fspath(root),
            "runID": run.get("runID") if run else ledger.get("runID") if ledger else diagnostic.get("runID") if diagnostic else None,
            "verdict": verdict, "recordedStatus": status, "failedSteps": failed_steps, "failedTests": failed_tests,
            "missingRequiredSteps": missing_steps, "issues": issues, "evidence": sorted(set(evidence)),
            "artifacts": artifacts, "artifactsTruncated": truncated,
            "qualification": "recorded outcomes only; no benchmark requalification or human listening verdict",
            "nextAction": "Inspect retained evidence. A justified rerun uses a new run identity; no rerun was performed."}


def print_report(report: dict) -> None:
    if "verdict" in report:
        print(f"Verdict: {report['verdict']}")
        print(f"Run: {report['runDirectory']}")
        for entry in report["failedSteps"]:
            print(f"  failed step: {entry['step']} (exit {entry.get('exitCode')}); {entry['evidence']}")
        for entry in report["failedTests"]:
            print(f"  failed test: {entry.get('suite')}/{entry.get('test')}; {entry['evidence']}")
        for step in report["missingRequiredSteps"]:
            print(f"  missing required step: {step}")
        for issue in report["issues"]:
            print(f"  evidence gap: {issue}")
        print(f"Evidence: {', '.join(report['evidence']) or 'none'}")
        print(report["nextAction"])
    else:
        for name, tool in report["tools"].items():
            drift = f" (pin: {tool['pinnedVersion']}; differs)" if tool["matchesPin"] is False else ""
            print(f"{name}: {tool['version'] or ('present; version probe failed' if tool['available'] else 'missing')}{drift}")
        xcode_drift = f" (CI pin: {report['xcode']['pinnedVersion']}; differs)" if report["xcode"]["matchesPin"] is False else ""
        print(f"Xcode: {report['xcode']['version'] or 'not detected'}{xcode_drift}")
        ios_info = report.get("ios") or {}
        platform_info = ios_info.get("platformSupport") or {}
        signing_info = ios_info.get("signing") or {}
        platform_label = (
            f"ready ({platform_info.get('sdk', {}).get('canonicalName') or 'iphoneos'})"
            if platform_info.get("available")
            else str(platform_info.get("status") or "unavailable")
        )
        signing_label = "ready" if signing_info.get("ready") else str(signing_info.get("reason") or "unavailable")
        print(f"iOS platform support: {platform_label}; signing: {signing_label}")
        print(f"Selected Python: {report['pythonSelection']['executable']}")
        for name, entry in report["pythonModuleDetails"].items():
            detail = entry["version"] or ("present; version unknown" if entry["available"] else "missing")
            pin = f" (pin: {entry['pinnedVersion']})" if entry["pinnedVersion"] else ""
            print(f"Python {name}: {detail}{pin}")
        browsers = report["websiteBrowsers"]
        if not browsers["manifestReady"]:
            print("Playwright browsers: unavailable revision manifest. Check website dependencies first.")
        elif browsers["available"]:
            print(f"Playwright browsers: {', '.join(browsers['present'])} present (npm --prefix website run check)")
        else:
            required = ', '.join(browsers['requiredBuilds'][name] for name in browsers['missing'])
            print(f"Playwright browsers: missing {', '.join(browsers['missing'])} ({required}) in {browsers['cache']}; "
                  f"npm --prefix website run check cannot run its browser tests. Install: "
                  f"{browsers['installCommand']} ({browsers['installNote']})")
        codex = report["codex"]
        print(f"Codex hooks: {'configured' if codex['hooksConfigured'] else 'incomplete'}; activation unconfirmed")
        print(f"Codex project skills: {len(codex['skills'])}; agent profiles: {len(codex['agentDefinitions'])}")
        print(f"Antigravity hooks: {'configured' if report['antigravity']['hooksConfigured'] else 'missing'}; activation unconfirmed")
        print(report["antigravity"]["hookActivationNote"])
        print(f"MCP availability: {codex['mcpAvailability']} (inspect live tools in the current client)")
        for note in report["notes"]:
            print(note)
