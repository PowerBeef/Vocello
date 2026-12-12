#!/usr/bin/env python3
"""Supply-chain contract: immutable action pins, Dependabot coverage, pinned tool versions.

Every `uses:` in every workflow must reference a full 40-hex commit SHA that matches
`config/toolchain.json`; Dependabot must watch the three ecosystems the repository
consumes; the website keeps its deterministic npm scripts; and `--installed <group>`
checks that the tools on this host report the pinned version components: `2.46.0` is
exact, while a major-only pin such as the website's Node `24` accepts any 24.x.

Sparkle's `sign_update` (`artifactPins.sparkle`) signs what the app's Sparkle framework
verifies, so it moves with the `sparkle` package pin in the app's Package.resolved: the two
versions must match, and the artifact URL must name that release's tarball.

`--sync-actions` copies the workflows' action SHAs and their `# vX.Y.Z` comments into
`config/toolchain.json`. Use --propose-actions to print a coordinated review patch
from stable upstream releases. This mode never edits the checkout.
"""

from __future__ import annotations

import argparse
import difflib
import json
import re
import sys
import urllib.request
from typing import Any
import subprocess
from pathlib import Path


ACTION = re.compile(
    r"^\s*(?:-\s+)?uses:\s*([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)(?:/[A-Za-z0-9_./-]+)?@([^\s#]+)",
    re.MULTILINE,
)
# The same references with their trailing version comment (`@<sha> # v7.0.1`).
ACTION_WITH_VERSION = re.compile(ACTION.pattern + r"(?:[ \t]+#[ \t]*(\S+))?", re.MULTILINE)
PACKAGE_RESOLVED = Path("QwenVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
CI_PYTHON_REQUIREMENTS = Path("config/ci-python-requirements.txt")
CI_PYTHON_PACKAGES = ("numpy", "pytest", "pytest-xdist")
PIP_REQUIREMENT_SPEC = re.compile(r"^([A-Za-z0-9_.-]+)==([^\s;#\\]+)(?:\s*;\s*([^\\#]+?))?$")
PIP_HASH_TOKEN = re.compile(r"^--hash=sha256:([0-9a-f]{64})$")
SYNC_HINT = (
    "run `python3 scripts/supply_chain_contract.py --sync-actions` and commit "
    "config/toolchain.json in the same change"
)


def _tool_output(command: list[str]) -> str:
    try:
        return subprocess.check_output(command, stderr=subprocess.STDOUT, text=True)
    except (OSError, subprocess.CalledProcessError) as error:
        raise ValueError(f"could not execute {' '.join(command)}: {error}") from error


def _resolved_package_version(root: Path, identity: str) -> tuple[str | None, str | None]:
    """The exact version Package.resolved pins for `identity`, or (None, error)."""
    path = root / PACKAGE_RESOLVED
    if not path.is_file():
        return None, None
    try:
        resolved = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        return None, f"{PACKAGE_RESOLVED}: {error}"
    pins = resolved.get("pins") if isinstance(resolved, dict) else None
    if not isinstance(pins, list):
        return None, f"{PACKAGE_RESOLVED}: no pins array"
    for pin in pins:
        if isinstance(pin, dict) and pin.get("identity") == identity:
            state = pin.get("state")
            version = state.get("version") if isinstance(state, dict) else None
            if not isinstance(version, str) or not version:
                return None, f"{PACKAGE_RESOLVED}: the {identity} pin has no exact version"
            return version, None
    return None, None


def sparkle_pin_errors(root: Path, manifest: dict) -> list[str]:
    """`artifactPins.sparkle` (sign_update) and the app's `sparkle` package pin move together."""
    artifact = manifest.get("artifactPins", {}).get("sparkle")
    package_version, error = _resolved_package_version(root, "sparkle")
    if error:
        return [error]
    if artifact is None and package_version is None:
        return []
    if artifact is None:
        return [f"{PACKAGE_RESOLVED} pins sparkle {package_version} but config/toolchain.json has no "
                "artifactPins.sparkle to sign its updates"]
    version = artifact.get("version")
    if package_version is None:
        return [f"config/toolchain.json artifactPins.sparkle ({version}) has no sparkle pin in {PACKAGE_RESOLVED}"]
    errors = []
    if version != package_version:
        errors.append(
            f"config/toolchain.json artifactPins.sparkle is {version} but {PACKAGE_RESOLVED} pins sparkle "
            f"{package_version}; sign_update moves with the framework that verifies its signatures"
        )
    url = artifact.get("url")
    if not isinstance(url, str) or not url.endswith(f"/{version}/Sparkle-{version}.tar.xz"):
        errors.append(f"config/toolchain.json artifactPins.sparkle url does not name the Sparkle-{version} tarball")
    return errors


def _parse_hashed_requirements(path: Path) -> tuple[dict[str, str], list[str]]:
    """Parse a `--require-hashes` requirements file into ({normalized_pkg: version}, errors)."""
    try:
        raw_lines = path.read_text(encoding="utf-8").splitlines()
    except OSError as error:
        return {}, [f"{CI_PYTHON_REQUIREMENTS}: {error}"]
    joined: list[tuple[int, str]] = []
    buffer = ""
    start_line = 0
    for index, raw in enumerate(raw_lines, 1):
        stripped = raw.strip()
        if not buffer:
            if not stripped or stripped.startswith("#"):
                continue
            start_line = index
        if stripped.endswith("\\"):
            buffer += stripped[:-1].rstrip() + " "
        else:
            buffer += stripped
            joined.append((start_line, buffer.strip()))
            buffer = ""
    if buffer:
        return {}, [f"{CI_PYTHON_REQUIREMENTS}:{start_line}: trailing line continuation"]

    pinned: dict[str, str] = {}
    errors: list[str] = []
    for line_no, entry in joined:
        head, *rest = entry.split("--hash=")
        spec_text = head.strip()
        match = PIP_REQUIREMENT_SPEC.fullmatch(spec_text)
        if not match:
            errors.append(
                f"{CI_PYTHON_REQUIREMENTS}:{line_no}: expected exact 'name==version' pin, got {spec_text!r}"
            )
            continue
        package = match.group(1).lower().replace("_", "-")
        version = match.group(2)
        if package in pinned:
            errors.append(f"{CI_PYTHON_REQUIREMENTS}:{line_no}: duplicate requirement for {package}")
            continue
        if not rest:
            errors.append(f"{CI_PYTHON_REQUIREMENTS}:{line_no}: {package}=={version} has no --hash=sha256 entry")
            continue
        seen_hashes: set[str] = set()
        for chunk in rest:
            token = "--hash=" + chunk.strip()
            hash_match = PIP_HASH_TOKEN.fullmatch(token)
            if not hash_match:
                errors.append(
                    f"{CI_PYTHON_REQUIREMENTS}:{line_no}: {package}=={version} carries invalid hash token {token!r}"
                )
                continue
            digest = hash_match.group(1)
            if digest in seen_hashes:
                errors.append(f"{CI_PYTHON_REQUIREMENTS}:{line_no}: duplicate sha256 hash on {package}=={version}")
            seen_hashes.add(digest)
        pinned[package] = version
    return pinned, errors


def _github_yaml_files(root: Path) -> list[Path]:
    """Every workflow and local composite-action YAML file under .github/."""
    files: list[Path] = []
    workflows_dir = root / ".github/workflows"
    if workflows_dir.is_dir():
        files.extend(sorted(workflows_dir.glob("*.yml")))
    actions_dir = root / ".github/actions"
    if actions_dir.is_dir():
        files.extend(sorted(actions_dir.rglob("*.yml")))
    return files


def python_requirements_errors(root: Path, manifest: dict) -> list[str]:
    """CI and signing runners install Python packages only with --require-hashes."""
    native = manifest.get("native", {}) if isinstance(manifest.get("native"), dict) else {}
    expected = {
        pkg: str(native[pkg].get("version") or "")
        for pkg in CI_PYTHON_PACKAGES
        if isinstance(native.get(pkg), dict)
    }
    req_path = root / CI_PYTHON_REQUIREMENTS
    ci_yaml_files = _github_yaml_files(root)
    pip_sites: list[tuple[Path, int, str]] = []
    for yaml_path in ci_yaml_files:
        for line_no, raw in enumerate(yaml_path.read_text(encoding="utf-8").splitlines(), 1):
            stripped = raw.strip()
            if stripped.startswith("#"):
                continue
            if "pip install" in stripped:
                pip_sites.append((yaml_path, line_no, stripped))
    if not req_path.exists() and not expected and not pip_sites:
        return []
    errors: list[str] = []
    if not req_path.is_file():
        errors.append(f"missing hashed requirements file {CI_PYTHON_REQUIREMENTS}")
        pinned: dict[str, str] = {}
    else:
        pinned, parse_errors = _parse_hashed_requirements(req_path)
        errors.extend(parse_errors)
        if not pinned and not parse_errors:
            errors.append(f"{CI_PYTHON_REQUIREMENTS}: contains no pinned requirements")
    for pkg, version in sorted(expected.items()):
        actual = pinned.get(pkg)
        if actual is None:
            errors.append(f"{CI_PYTHON_REQUIREMENTS}: missing direct pin for {pkg}=={version}")
        elif actual != version:
            errors.append(
                f"{CI_PYTHON_REQUIREMENTS}: {pkg} is {actual} but config/toolchain.json native.{pkg} pins {version}"
            )
    for yaml_path, line_no, command in pip_sites:
        rel = yaml_path.relative_to(root)
        if "--require-hashes" not in command or f"-r {CI_PYTHON_REQUIREMENTS.as_posix()}" not in command:
            errors.append(
                f"{rel}:{line_no}: pip install must use --require-hashes -r {CI_PYTHON_REQUIREMENTS.as_posix()}"
            )
    return errors


def pyright_lock_errors(root: Path, manifest: dict) -> list[str]:
    directory = root / "config/pyright"
    if not directory.exists() and "npmPins" not in manifest:
        return []
    try:
        version = manifest["npmPins"]["pyright"]["version"]
        package = json.loads((directory / "package.json").read_text(encoding="utf-8"))
        lock = json.loads((directory / "package-lock.json").read_text(encoding="utf-8"))
        entries = lock["packages"]
        if (not re.fullmatch(r"\d+\.\d+\.\d+", version) or package["dependencies"] != {"pyright": version}
                or entries[""]["dependencies"] != package["dependencies"]
                or entries["node_modules/pyright"]["version"] != version or lock["lockfileVersion"] != 3):
            return ["config/pyright: package and lock must match npmPins.pyright exactly"]
        for name, item in entries.items():
            if name and not re.fullmatch(r"sha512-[A-Za-z0-9+/]{86}==", item.get("integrity", "")):
                return [f"config/pyright: {name} needs SHA-512 integrity"]
    except (OSError, KeyError, TypeError, ValueError, AttributeError):
        return ["config/pyright: missing or invalid tool pin or npm lock"]
    return []


def validate(root: Path, installed: str | None = None) -> list[str]:
    errors: list[str] = []
    manifest_path = root / "config/toolchain.json"
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        return [f"config/toolchain.json: {error}"]
    if manifest.get("schemaVersion") != 1:
        errors.append("config/toolchain.json: unsupported schemaVersion")

    configured_actions = manifest.get("actions", {})
    workflows = _github_yaml_files(root)
    used_actions: set[str] = set()
    for workflow in workflows:
        text = workflow.read_text(encoding="utf-8")
        for repository, reference in ACTION.findall(text):
            used_actions.add(repository)
            if not re.fullmatch(r"[0-9a-f]{40}", reference):
                errors.append(
                    f"{workflow.relative_to(root)}: action is not pinned to a full SHA: {repository}@{reference}"
                )
                continue
            configured = configured_actions.get(repository)
            if not configured:
                errors.append(
                    f"{workflow.relative_to(root)}: action is absent from config/toolchain.json: "
                    f"{repository} ({SYNC_HINT})"
                )
            elif configured.get("sha") != reference:
                errors.append(
                    f"{workflow.relative_to(root)}: {repository} SHA differs from config/toolchain.json ({SYNC_HINT})"
                )
    for repository in sorted(set(configured_actions) - used_actions):
        errors.append(f"config/toolchain.json: configured action is unused: {repository}")
    errors.extend(sparkle_pin_errors(root, manifest))
    errors.extend(python_requirements_errors(root, manifest))
    errors.extend(pyright_lock_errors(root, manifest))

    dependabot_path = root / ".github/dependabot.yml"
    dependabot = dependabot_path.read_text(encoding="utf-8") if dependabot_path.is_file() else ""
    for ecosystem in ("github-actions", "npm", "swift"):
        if f'package-ecosystem: "{ecosystem}"' not in dependabot:
            errors.append(f"Dependabot does not cover {ecosystem}")
    swift = dependabot.partition('package-ecosystem: "swift"')[2].partition("package-ecosystem:")[0]
    for package in ("VocelloQwen3Core", "VocelloMetal4Core"):
        if not re.search(rf'^[ \t]+(?:directory:|-) "/Packages/{package}"$', swift, re.MULTILINE):
            errors.append(f"Dependabot must watch the owned Swift package /Packages/{package}")

    package_path = root / "website/package.json"
    if package_path.is_file():
        package = json.loads(package_path.read_text(encoding="utf-8"))
        scripts = package.get("scripts", {})
        for command in ("lint", "test", "build", "check"):
            if not scripts.get(command):
                errors.append(f"website/package.json is missing the deterministic {command} script")

    if installed:
        if installed == "codeql":
            codeql_entries = manifest.get("codeql", {})
            if not isinstance(codeql_entries, dict) or "xcode" not in codeql_entries or "swift" not in codeql_entries:
                errors.append("config/toolchain.json: missing codeql.xcode or codeql.swift entry")
                group_specs: list[tuple[str, dict]] = []
            else:
                shared_native = {
                    name: spec
                    for name, spec in manifest.get("native", {}).items()
                    if name not in ("xcode", "swift")
                }
                group_specs = [("codeql", {**shared_native, **codeql_entries})]
        else:
            groups = ("native", "release", "website") if installed == "all" else (installed,)
            group_specs = [(group, manifest.get(group, {})) for group in groups]
        for group, entries in group_specs:
            for name, spec in entries.items():
                command = spec.get("versionCommand")
                expected = spec.get("version")
                if not isinstance(command, list) or not expected:
                    errors.append(f"config/toolchain.json: invalid {group}.{name} entry")
                    continue
                try:
                    output = _tool_output(command)
                except ValueError as error:
                    errors.append(str(error))
                    continue
                if not re.search(rf"(?<![0-9.]){re.escape(str(expected))}(?![0-9])", output):
                    first = output.splitlines()[0] if output.splitlines() else "<empty>"
                    errors.append(f"{name}: expected {expected}, observed {first}")
    return errors


def sync_actions(root: Path) -> tuple[list[str], list[str]]:
    """Point config/toolchain.json's actions at the SHAs and version comments the workflows use.

    Returns (changes, errors) and writes the manifest only when there are changes and no
    errors. Entries no workflow uses stay for `validate` to report, never deleted silently.
    """
    manifest_path = root / "config/toolchain.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    actions = manifest.setdefault("actions", {})
    pins: dict[str, set[tuple[str, str]]] = {}
    errors: list[str] = []
    workflows = _github_yaml_files(root)
    for workflow in workflows:
        for repository, reference, version in ACTION_WITH_VERSION.findall(workflow.read_text(encoding="utf-8")):
            if not re.fullmatch(r"[0-9a-f]{40}", reference):
                errors.append(f"{workflow.relative_to(root)}: {repository}@{reference} is not a full SHA; pin it first")
                continue
            pins.setdefault(repository, set()).add((reference, version))
    changes: list[str] = []
    for repository in sorted(pins):
        shas = {sha for sha, _ in pins[repository]}
        versions = {version for _, version in pins[repository] if version}
        if len(shas) != 1 or len(versions) > 1:
            errors.append(
                f"workflows pin {repository} inconsistently (SHAs {sorted(shas)}, versions {sorted(versions)}); "
                "align them first"
            )
            continue
        sha = shas.pop()
        current = actions.get(repository, {})
        version = versions.pop() if versions else current.get("version")
        if not version:
            errors.append(f"{repository}@{sha} carries no `# <version>` comment and the manifest has no version")
            continue
        if current.get("sha") != sha or current.get("version") != version:
            changes.append(f"{repository}: {current.get('version', '(new)')} -> {version} ({sha})")
            actions[repository] = {**current, "version": version, "sha": sha}
    if changes and not errors:
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return changes, errors


def _public_github(path: str) -> Any:
    request = urllib.request.Request("https://api.github.com/repos/" + path,
                                     headers={"Accept": "application/vnd.github+json"})
    with urllib.request.urlopen(request, timeout=20) as response:
        return json.load(response)


def _version_parts(tag: str) -> tuple[int, ...]:
    return tuple(map(int, tag.removeprefix("v").split(".")))


def action_proposal(root: Path) -> str:
    """Generate a single diff in memory. No checkout writes, tag moves or automatic downgrades."""
    manifest_path = root / "config/toolchain.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    updates: dict[str, tuple[str, str]] = {}
    for repo, pin in sorted(manifest["actions"].items()):
        if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
            raise ValueError("invalid action repository")
        # CodeQL publishes bundles alongside multiple action majors, so /latest
        # can identify a bundle or an older maintenance line.
        releases = _public_github(f"{repo}/releases?per_page=100")
        stable = [row["tag_name"] for row in releases if not row["draft"] and not row["prerelease"]
                  and re.fullmatch(r"v\d+\.\d+\.\d+", row["tag_name"])]
        if not stable:
            raise ValueError(f"{repo}: no stable action release found")
        tag = max(stable, key=_version_parts)
        if _version_parts(tag) <= _version_parts(pin["version"]):
            continue
        sha = _public_github(f"{repo}/commits/{tag}")["sha"]
        if not re.fullmatch(r"[0-9a-f]{40}", sha):
            raise ValueError(f"{repo}: expected a full release SHA")
        updates[repo] = (tag, sha)

    def replace(match: re.Match[str]) -> str:
        repo, previous, version = match.groups()
        if repo not in updates:
            return match[0]
        pin = manifest["actions"][repo]
        if previous != pin["sha"] or version != pin["version"]:
            raise ValueError(f"{repo}: inconsistent version comment or SHA")
        tag, sha = updates[repo]
        return match[0][:match.start(2) - match.start()] + f"{sha} # {tag}"

    patch: list[str] = []

    def append_diff(path: Path, before: str, after: str) -> None:
        name = path.relative_to(root).as_posix()
        for line in difflib.unified_diff(before.splitlines(True), after.splitlines(True), "a/" + name, "b/" + name):
            patch.append(line if line.endswith("\n") else line + "\n\\ No newline at end of file\n")

    if updates:
        for path in _github_yaml_files(root):
            before = path.read_text(encoding="utf-8")
            append_diff(path, before, ACTION_WITH_VERSION.sub(replace, before))
        for repo, (tag, sha) in updates.items():
            manifest["actions"][repo].update(version=tag, sha=sha)
        append_diff(manifest_path, manifest_path.read_text(encoding="utf-8"), json.dumps(manifest, indent=2) + "\n")
    return "".join(patch)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--installed", choices=("native", "codeql", "release", "website", "all"))
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument("--propose-actions", action="store_true", help="print a read-only stable release patch")
    actions.add_argument(
        "--sync-actions", action="store_true",
        help="copy the workflows' action SHAs and version comments into config/toolchain.json, then validate",
    )
    args = parser.parse_args()
    if args.sync_actions:
        changes, errors = sync_actions(args.root.resolve())
        for error in errors:
            print(f"error: {error}")
        if errors:
            return 1
        for change in changes:
            print(f"synced {change}")
        if not changes:
            print("config/toolchain.json already matches the workflows' action pins")
    errors = validate(args.root.resolve(), args.installed)
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr if args.propose_actions else sys.stdout)
        return 1
    if args.propose_actions:
        try:
            sys.stdout.write(action_proposal(args.root.resolve()))
        except (OSError, KeyError, TypeError, ValueError) as error:
            print(f"action proposal failed: {error}", file=sys.stderr)
            return 1
        return 0
    print("Supply-chain contract: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
