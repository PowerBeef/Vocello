#!/usr/bin/env python3
"""A release's build number is greater than the previous release tag's (RF-23).

Sparkle offers an update only when the feed's `sparkle:version` (CFBundleVersion, which is
project.yml's CURRENT_PROJECT_VERSION) is newer than the installed copy's, so a release whose
build number did not move would never reach installed copies; App Store Connect refuses a
reused build number too. `check --tag <tag>` compares the checked-out project.yml with
project.yml at the previous `v*` tag in version order (a prerelease sorts before its release,
`v1.2` equals `v1.2.0`) and fails unless the build number is strictly greater.

The comparison does not depend on Sparkle: v2.4.0 (build 23) shipped without it and 3.0.0
(build 24) must still be greater. With no earlier `v*` tag there is nothing to compare and the
check passes, saying so. An earlier tag whose project.yml cannot be read fails the check
instead of being skipped. Build numbers are one to three period-separated integers, compared
numerically.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import subprocess
import sys

from release_evidence import project_version_from_text

ROOT = Path(__file__).resolve().parent.parent
TAG = re.compile(r"v([0-9]+)\.([0-9]+)(?:\.([0-9]+))?(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?")
BUILD = re.compile(r"[0-9]+(?:\.[0-9]+){0,2}")

# A tag's precedence: (major, minor, patch, release-after-prerelease, prerelease identifiers).
TagKey = tuple[int, int, int, int, tuple[tuple[int, int, str], ...]]


def tag_key(tag: str) -> TagKey | None:
    """Semantic-version precedence of a `v*` tag, or None when it is not a version tag."""
    match = TAG.fullmatch(tag)
    if match is None:
        return None
    major, minor, patch, prerelease = match.groups()
    identifiers: tuple[tuple[int, int, str], ...] = ()
    if prerelease is not None:
        # Numeric identifiers sort numerically and before alphanumeric ones.
        identifiers = tuple((0, int(part), "") if part.isdigit() else (1, 0, part) for part in prerelease.split("."))
    return (int(major), int(minor), int(patch or 0), 0 if prerelease is not None else 1, identifiers)


def previous_tag(tags: list[str], current: str) -> str | None:
    """The highest version tag strictly below `current`; ties and non-version tags are ignored.

    A Mac release skips iPhone TestFlight candidates (`-ios.<n>`) for its own `(major, minor, patch)`
    series (so a Mac release at its same-version candidate's build still passes), while still
    preserving earlier versions' `-ios.<n>` tags when no matching Mac tag exists."""
    current_key = tag_key(current)
    if current_key is None:
        raise ValueError(f"release tag {current!r} is not a vMAJOR.MINOR[.PATCH][-PRERELEASE] tag")
    skip_same_version_ios = "-ios" not in current.lower()
    earlier = []
    for tag in tags:
        key = tag_key(tag)
        if key is None or key >= current_key:
            continue
        if skip_same_version_ios and "-ios" in tag.lower() and key[:3] == current_key[:3]:
            continue
        earlier.append((key, tag))
    return max(earlier)[1] if earlier else None


def previous_comparison_tags(tags: list[str], current: str) -> list[str]:
    """The previous version tag, plus the latest `-ios` candidate in that same prior version series.

    SemVer sorts `vX.Y.Z-ios.N` before `vX.Y.Z`, yet an iOS release candidate for `vX.Y.Z` may be
    cut after `vX.Y.Z` with a higher build number (for example `v3.2.0-ios.4` build 34 after
    `v3.2.0` build 32). Including the latest `-ios` tag of the previous version series guarantees
    the next version (`v3.2.1` or `v3.2.1-ios.1`) stays strictly above every shipped build of that
    prior series without reaching back to older version lines."""
    previous = previous_tag(tags, current)
    if previous is None:
        return []
    result = [previous]
    previous_key = tag_key(previous)
    current_key = tag_key(current)
    if previous_key is not None and current_key is not None and "-ios" not in previous.lower():
        same_prior_series_ios = [
            (key, tag)
            for tag in tags
            if "-ios" in tag.lower()
            and (key := tag_key(tag)) is not None
            and key < current_key
            and key[:3] == previous_key[:3]
        ]
        if same_prior_series_ios:
            result.append(max(same_prior_series_ios)[1])
    return result


def build_number(value: str, label: str) -> tuple[int, int, int]:
    if not BUILD.fullmatch(value):
        raise ValueError(f"{label} CURRENT_PROJECT_VERSION {value!r} is not one to three period-separated integers")
    parts = [int(part) for part in value.split(".")] + [0, 0]
    return parts[0], parts[1], parts[2]


def _git(root: Path, *arguments: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", str(root), *arguments], capture_output=True, text=True, check=False)


def check(root: Path, tag: str) -> str:
    """Why `tag`'s build number may be released; raises ValueError when it may not."""
    if tag_key(tag) is None:
        raise ValueError(f"release tag {tag!r} is not a vMAJOR.MINOR[.PATCH][-PRERELEASE] tag")
    _, current = project_version_from_text((root / "project.yml").read_text(encoding="utf-8"))
    current_number = build_number(current, f"{tag}'s")
    listing = _git(root, "tag", "--list", "v*")
    if listing.returncode != 0:
        raise ValueError(f"cannot list the v* tags: {listing.stderr.strip()}")
    comparison_tags = previous_comparison_tags(listing.stdout.split(), tag)
    if not comparison_tags:
        return f"no v* tag precedes {tag}: build {current} is the first and needs no comparison"
    highest_tag = ""
    highest_raw = ""
    highest_number: tuple[int, int, int] | None = None
    for prior in comparison_tags:
        shown = _git(root, "show", f"refs/tags/{prior}^{{commit}}:project.yml")
        if shown.returncode != 0:
            raise ValueError(f"cannot read project.yml at the previous release tag {prior}: {shown.stderr.strip()}")
        _, earlier = project_version_from_text(shown.stdout)
        earlier_number = build_number(earlier, f"{prior}'s")
        if highest_number is None or earlier_number > highest_number:
            highest_number = earlier_number
            highest_raw = earlier
            highest_tag = prior
    assert highest_number is not None
    if current_number <= highest_number:
        raise ValueError(
            f"{tag} declares build {current}, which is not greater than {highest_tag}'s build {highest_raw}: "
            "raise CURRENT_PROJECT_VERSION in project.yml, or installed copies are never offered this update"
        )
    return f"{tag} build {current} is greater than {highest_tag}'s build {highest_raw}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    check_parser = commands.add_parser("check", help="fail unless the build number exceeds the previous tag's")
    check_parser.add_argument("--tag", required=True, help="the release tag being built (v<MARKETING_VERSION>...)")
    check_parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args(argv)
    try:
        print(check(args.root, args.tag))
    except (OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
