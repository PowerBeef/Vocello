#!/usr/bin/env python3
"""Create and validate source-bound quality evidence for public promotion."""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import fnmatch
import hashlib
import json
import math
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from typing import Any

import benchmark_history
from lib import jsonio  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
CONTRACT_PATH = Path("config/quality-promotion-contract.json")
SCHEMA_VERSION = 2
CONTRACT_SCHEMA_VERSION = 3
MODEL_CONTRACT_PATH = Path("Sources/Resources/qwenvoice_contract.json")
DIGEST_RE = re.compile(r"[0-9a-f]{64}")
COMMIT_RE = re.compile(r"[0-9a-f]{40}")
TAG_RE = re.compile(r"v\d+\.\d+\.\d+(?:[-+][0-9A-Za-z.-]+)?")


class PromotionError(ValueError):
    pass


def canonical_bytes(value: Any) -> bytes:
    return jsonio.canonical_bytes(value, ascii=False, newline=True, allow_nan=True)


def digest_value(value: Any) -> str:
    return hashlib.sha256(canonical_bytes(value)).hexdigest()


file_digest = jsonio.sha256_file


def read_json(path: Path) -> dict[str, Any]:
    return jsonio.load_json(path, error=PromotionError)


atomic_json = jsonio.atomic_json


def load_contract(root: Path = ROOT) -> dict[str, Any]:
    return read_json(root / CONTRACT_PATH)


def model_applicability(contract: dict[str, Any], root: Path) -> dict[str, dict[str, bool]]:
    """Validate eligibility against the source contract; no operator-authored waiver."""
    binding = contract.get("modelApplicabilitySource")
    if not isinstance(binding, dict) or set(binding) != {"path", "sha256"}:
        raise PromotionError("model applicability source binding is missing")
    if binding["path"] != MODEL_CONTRACT_PATH.as_posix():
        raise PromotionError("model applicability must use the production model contract")
    path = root / MODEL_CONTRACT_PATH
    if not path.is_file() or binding["sha256"] != file_digest(path):
        raise PromotionError("model applicability source digest differs")
    models = read_json(path).get("models")
    if not isinstance(models, list) or len(models) != 3 or {
        model.get("mode") for model in models if isinstance(model, dict)
    } != {"custom", "design", "clone"}:
        raise PromotionError("model applicability requires all three production modes")
    result: dict[str, dict[str, bool]] = {}
    for kind in ("speed", "quality"):
        eligible: dict[str, list[bool]] = {"ios": [], "macos": []}
        for model in models:
            variants = model.get("variants")
            if not isinstance(variants, list) or any(not isinstance(v, dict) for v in variants):
                raise PromotionError("model applicability variants are malformed")
            selected = [v for v in variants if v.get("kind") == kind]
            if kind == "quality" and not selected:
                # RF-59: one model per mode, so no Quality package: the capability applies nowhere.
                eligible["ios"].append(False)
                eligible["macos"].append(False)
                continue
            if len(selected) != 1:
                raise PromotionError(f"model applicability requires one {kind} variant per mode")
            variant = selected[0]
            platforms = variant.get("platforms")
            if (not isinstance(platforms, list) or not platforms
                    or any(not isinstance(p, str) or p not in {"iOS", "macOS"} for p in platforms)
                    or len(set(platforms)) != len(platforms)
                    or type(variant.get("iosDownloadEligible")) is not bool
                    or variant["iosDownloadEligible"] != ("iOS" in platforms)):
                raise PromotionError("model applicability platform eligibility disagrees")
            eligible["ios"].append("iOS" in platforms)
            eligible["macos"].append("macOS" in platforms)
        if any(any(values) != all(values) for values in eligible.values()):
            raise PromotionError("partial mode applicability requires an explicit coverage migration")
        result[f"{kind}-generation"] = {p: all(values) for p, values in eligible.items()}
    return result


def validate_contract(contract: dict[str, Any], *, root: Path = ROOT) -> None:
    version = contract.get("schemaVersion")
    if type(version) is not int or version not in {2, CONTRACT_SCHEMA_VERSION}:
        raise PromotionError("quality promotion contract schemaVersion must be 2 or 3")
    applicability = model_applicability(contract, root) if version == 3 else {}
    if version == 2 and "modelApplicabilitySource" in contract:
        raise PromotionError("historical contract cannot add applicability waivers")
    if contract.get("publicPromotionPolicy") != "source-bound-quality-evidence":
        raise PromotionError("public promotion policy must remain source-bound-quality-evidence")
    age = contract.get("maxEvidenceAgeSeconds")
    if not isinstance(age, int) or age <= 0:
        raise PromotionError("maxEvidenceAgeSeconds must be positive")
    warnings = contract.get("allowedWarnings")
    if not isinstance(warnings, list) or len(warnings) != len(set(warnings)) or any(
        not isinstance(item, str) or not item for item in warnings
    ):
        raise PromotionError("allowedWarnings must be a unique string array")
    families = contract.get("allowedWarningFamilies", {})
    if not isinstance(families, dict) or any(
        not isinstance(prefix, str) or not prefix or not isinstance(reason, str) or not reason.strip()
        for prefix, reason in families.items()
    ):
        raise PromotionError("allowedWarningFamilies must map each warning prefix to its recorded reason")
    # One warning has one name: a family may not cover a listed warning or another family.
    names = [*warnings, *families]
    if any(other != prefix and other.startswith(prefix) for prefix in families for other in names):
        raise PromotionError("allowedWarningFamilies must not overlap a listed warning or another family")
    definitions = contract.get("evidence")
    if not isinstance(definitions, dict) or not definitions:
        raise PromotionError("quality promotion evidence definitions are missing")
    for identity, definition in definitions.items():
        if not isinstance(identity, str) or not re.fullmatch(r"[a-z][a-z0-9-]+", identity):
            raise PromotionError(f"invalid quality evidence id: {identity!r}")
        if not isinstance(definition, dict) or definition.get("platform") not in {"macos", "ios"}:
            raise PromotionError(f"{identity} has no supported platform")
        evidence_type = definition.get("type")
        if evidence_type == "benchmark-record":
            if definition.get("kind") not in benchmark_history.V2_KINDS:
                raise PromotionError(f"{identity} has an unsupported benchmark kind")
            if definition.get("matrixScope") not in benchmark_history.MATRIX_SCOPES:
                raise PromotionError(f"{identity} has an unsupported matrix scope")
            classifications = definition.get("classifications")
            if not isinstance(classifications, list) or not classifications or set(classifications) - benchmark_history.CLASSIFICATIONS:
                raise PromotionError(f"{identity} has invalid classifications")
            coverage = definition.get("requiredTakeCoverage", {})
            if not isinstance(coverage, dict) or set(coverage) - {
                "modes", "variants", "cellPatterns", "metricKeys"
            }:
                raise PromotionError(f"{identity} has invalid requiredTakeCoverage")
            for field, values in coverage.items():
                if (
                    not isinstance(values, list)
                    or not values
                    or len(values) != len(set(values))
                    or any(not isinstance(value, str) or not value for value in values)
                ):
                    raise PromotionError(f"{identity}.{field} must be a non-empty unique string array")
        elif evidence_type == "managed-command":
            command = definition.get("command")
            if not isinstance(command, list) or not command or any(not isinstance(item, str) or not item for item in command):
                raise PromotionError(f"{identity} has an invalid managed command")
        else:
            raise PromotionError(f"{identity} has unsupported type {evidence_type!r}")
    minimum = contract.get("platformMinimumEvidence")
    if not isinstance(minimum, dict) or set(minimum) != {"macos", "ios"}:
        raise PromotionError("platformMinimumEvidence must define macos and ios")
    for platform, identities in minimum.items():
        if not isinstance(identities, list) or not identities:
            raise PromotionError(f"{platform} promotion minimum is empty")
        for identity in identities:
            if identity not in definitions or definitions[identity].get("platform") != platform:
                raise PromotionError(f"{platform} promotion minimum references invalid evidence {identity}")
    capabilities = contract.get("capabilities")
    if not isinstance(capabilities, dict) or not capabilities:
        raise PromotionError("quality promotion capabilities are missing")
    if set(applicability) - capabilities.keys():
        raise PromotionError("model generation capabilities cannot be omitted")
    for capability, definition in capabilities.items():
        if not isinstance(capability, str) or re.fullmatch(r"[a-z][a-z0-9-]+", capability) is None:
            raise PromotionError(f"invalid promotion capability id: {capability!r}")
        keys = {"evidenceByPlatform", "unsupportedDimensions"}
        if capability in applicability:
            keys.add("platformApplicability")
        elif version == 3 and isinstance(definition, dict) and "notApplicable" in definition:
            keys.add("notApplicable")
        if not isinstance(definition, dict) or set(definition) != keys:
            raise PromotionError(f"{capability} capability definition is malformed")
        if capability in applicability:
            declared = definition["platformApplicability"]
            if (not isinstance(declared, dict) or set(declared) != {"macos", "ios"}
                    or any(type(value) is not bool for value in declared.values())
                    or declared != applicability[capability]):
                raise PromotionError(f"{capability} platform applicability disagrees with source")
        # A capability the model catalog does not decide can be declared not applicable on one
        # platform by a recorded decision; that platform then needs no evidence and the manifest
        # reports the capability unsupported there, never passed.
        not_applicable = definition.get("notApplicable", {})
        if "notApplicable" in keys and (
            not isinstance(not_applicable, dict) or len(not_applicable) != 1
            or not set(not_applicable) <= {"macos", "ios"}
            or any(not isinstance(reason, str) or not reason.strip() for reason in not_applicable.values())
        ):
            raise PromotionError(f"{capability} notApplicable must give one platform a recorded reason")
        by_platform = definition["evidenceByPlatform"]
        if not isinstance(by_platform, dict) or set(by_platform) != {"macos", "ios"}:
            raise PromotionError(f"{capability} must map evidence for macos and ios")
        for platform, identities in by_platform.items():
            applies = applicability.get(capability, {}).get(platform, platform not in not_applicable)
            if (not isinstance(identities, list)
                    or any(not isinstance(identity, str) for identity in identities)
                    or bool(identities) != applies or len(identities) != len(set(identities))):
                raise PromotionError(f"{capability}.{platform} evidence is invalid")
            for identity in identities:
                if identity not in definitions or definitions[identity].get("platform") != platform:
                    raise PromotionError(f"{capability}.{platform} references invalid evidence {identity}")
            if capability in applicability and applies:
                kind = capability.removesuffix("-generation")
                if not any(
                    set(definitions[i].get("requiredTakeCoverage", {}).get("variants", [])) == {kind}
                    and set(definitions[i].get("requiredTakeCoverage", {}).get("modes", []))
                    == {"custom", "design", "clone"}
                    for i in identities
                ):
                    raise PromotionError(f"{capability}.{platform} lacks source-applicable tier/mode coverage")
        unsupported = definition["unsupportedDimensions"]
        if (
            not isinstance(unsupported, list)
            or len(unsupported) != len(set(unsupported))
            or any(not isinstance(value, str) or not value for value in unsupported)
        ):
            raise PromotionError(f"{capability}.unsupportedDimensions is invalid")
    privacy = contract.get("privacy")
    if not isinstance(privacy, dict) or privacy.get("deviceIdentity") != "canonical-hardware-profile-only":
        raise PromotionError("quality promotion privacy policy is invalid")
    forbidden = privacy.get("forbiddenKeys")
    if not isinstance(forbidden, list) or not forbidden:
        raise PromotionError("quality promotion privacy forbiddenKeys are missing")
    routing = contract.get("promotionRouting")
    if routing is None:
        if version != 2:
            raise PromotionError("quality promotion contract v3 requires promotionRouting")
        return
    classes = routing.get("classes") if isinstance(routing, dict) else None
    if not isinstance(classes, list) or not classes:
        raise PromotionError("promotionRouting.classes must be a non-empty list")
    seen: set[str] = set()
    for item in classes:
        identity = item.get("id") if isinstance(item, dict) else None
        if not isinstance(identity, str) or not identity or identity in seen:
            raise PromotionError("promotionRouting class ids must be unique non-empty strings")
        seen.add(identity)
        for field in ("include", "exclude"):
            patterns = item.get(field, [])
            if not isinstance(patterns, list) or (field == "include" and not patterns) or any(
                not isinstance(pattern, str) or not pattern for pattern in patterns
            ):
                raise PromotionError(f"promotionRouting class {identity}.{field} must list non-empty globs")
        unknown = sorted(set(item.get("requiredEvidence", [])) - definitions.keys())
        if unknown:
            raise PromotionError(f"promotionRouting class {identity} references undefined evidence: " + ", ".join(unknown))
        unknown_capabilities = sorted(set(item.get("capabilities", [])) - capabilities.keys())
        if unknown_capabilities:
            raise PromotionError(
                f"promotionRouting class {identity} references undefined capabilities: " + ", ".join(unknown_capabilities)
            )
    if version == CONTRACT_SCHEMA_VERSION:
        validate_routing_coverage(classes, routing.get("unrouted"), root)


# Every tracked product file either routes to a class or is named as deliberately
# unrouted, with the reason: a new product area cannot silently add no evidence.
ROUTED_ROOTS = ("Sources", "Packages/VocelloQwen3Core/Sources", "project.yml")


def validate_routing_coverage(classes: list[dict[str, Any]], unrouted: Any, root: Path) -> None:
    if not isinstance(unrouted, list) or not unrouted:
        raise PromotionError("promotionRouting.unrouted must list the product paths no class covers")
    patterns: list[str] = []
    for entry in unrouted:
        paths = entry.get("paths") if isinstance(entry, dict) else None
        if (not isinstance(paths, list) or not paths or any(not isinstance(item, str) or not item for item in paths)
                or not isinstance(entry.get("reason"), str) or not entry["reason"].strip()):
            raise PromotionError("promotionRouting.unrouted entries need non-empty paths and a reason")
        patterns.extend(paths)
    listed = subprocess.run(["git", "ls-files", "--", *ROUTED_ROOTS], cwd=root, text=True,
                            capture_output=True, check=False)
    if listed.returncode != 0:
        raise PromotionError("cannot list the tracked product files")
    files = [line for line in listed.stdout.splitlines() if line]
    if not files:
        return
    uncovered = [path for path in files if not any(_class_matches(path, item) for item in classes)
                 and not any(_matches(path, pattern) for pattern in patterns)]
    if uncovered:
        raise PromotionError("product paths route to no promotion class and are not listed as unrouted: "
                             + ", ".join(uncovered[:10]) + (" ..." if len(uncovered) > 10 else ""))
    dead = [pattern for pattern in patterns if not any(_matches(path, pattern) for path in files)]
    if dead:
        raise PromotionError("promotionRouting.unrouted names paths that match no tracked file: " + ", ".join(dead))


def git(root: Path, *arguments: str) -> str:
    completed = subprocess.run(["git", *arguments], cwd=root, text=True, capture_output=True, check=False)
    if completed.returncode != 0:
        raise PromotionError(completed.stderr.strip() or f"git {' '.join(arguments)} failed")
    return completed.stdout.strip()


def resolve_commit(root: Path, value: str) -> str:
    commit = git(root, "rev-parse", f"{value}^{{commit}}")
    if COMMIT_RE.fullmatch(commit) is None:
        raise PromotionError(f"cannot resolve commit {value!r}")
    return commit


def parse_time(value: Any, label: str) -> datetime:
    if not isinstance(value, str):
        raise PromotionError(f"{label} is missing")
    try:
        result = datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise PromotionError(f"{label} is invalid") from error
    if result.tzinfo is None:
        raise PromotionError(f"{label} requires a time zone")
    return result


def privacy_scan(value: Any, contract: dict[str, Any], path: str = "manifest") -> None:
    forbidden = {str(item).casefold() for item in contract["privacy"]["forbiddenKeys"]}
    if isinstance(value, dict):
        for key, child in value.items():
            if str(key).casefold() in forbidden:
                raise PromotionError(f"quality promotion manifest contains forbidden key at {path}.{key}")
            privacy_scan(child, contract, f"{path}.{key}")
    elif isinstance(value, list):
        for index, child in enumerate(value):
            privacy_scan(child, contract, f"{path}[{index}]")
    elif isinstance(value, str) and (
        re.search(r"(?:^|\s)/Users/[^/\s]+/", value)
        or re.search(r"(?:^|\s)/home/[^/\s]+/", value)
        or "file:///" in value
    ):
        raise PromotionError(f"quality promotion manifest contains an absolute user path at {path}")


def release_identity(path: Path, platform: str, tag: str, root: Path) -> tuple[dict[str, Any], str]:
    if TAG_RE.fullmatch(tag) is None:
        raise PromotionError("promotion tag is invalid")
    evidence = read_json(path)
    release = evidence.get("release")
    source = evidence.get("sourceIdentity")
    if evidence.get("schemaVersion") != 2 or not isinstance(release, dict) or not isinstance(source, dict):
        raise PromotionError("release evidence is malformed")
    if release.get("tag") != tag or release.get("platform") != platform:
        raise PromotionError("release evidence belongs to another tag or platform")
    commit = release.get("commitSHA")
    if not isinstance(commit, str) or COMMIT_RE.fullmatch(commit) is None:
        raise PromotionError("release evidence commit is invalid")
    if resolve_commit(root, tag) != commit:
        raise PromotionError("release evidence is not bound to the tag commit")
    if source.get("gitCommit") != commit or source.get("treeDirty") is not False:
        raise PromotionError("release source identity is dirty or cross-source")
    identity_digest = source.get("identityDigest")
    if not isinstance(identity_digest, str) or DIGEST_RE.fullmatch(identity_digest) is None:
        raise PromotionError("release source identity digest is invalid")
    return evidence, commit


# What built the release, against what built each evidence record. A record measured with another
# Xcode proves a different binary than the one being promoted (audit B1, 2026-11-15: the release
# built with the pinned Xcode, every acceptance record with a newer local one).
# record field -> (release-metadata.txt key, what the error calls it)
RELEASE_TOOLCHAIN_FIELDS = {
    "xcodeVersion": ("xcode_version", "Xcode"),
    "xcodeBuild": ("xcode_build", "Xcode build"),
    "swiftVersion": ("swift_version", "Swift"),
}
# A difference the maintainer accepts is never silent (decision of 2026-11-15: the release keeps
# its pinned Xcode, and the Mac that measures runs a macOS that Xcode does not support). `create
# --accept-toolchain-difference "REASON"` writes it into the manifest: what built the release, what
# each record was built with, and why. `validate` accepts exactly the differences written there.
TOOLCHAIN_DIFFERENCE_FIELDS = {"release", "evidence", "reason"}
MAX_TOOLCHAIN_DIFFERENCE_REASON = 400


def toolchain_difference_reason(value: Any) -> str:
    if (
        not isinstance(value, str) or not value.strip() or value != value.strip()
        or "\n" in value or len(value) > MAX_TOOLCHAIN_DIFFERENCE_REASON
    ):
        raise PromotionError(
            "the accepted toolchain difference needs a reason: one line of at most "
            f"{MAX_TOOLCHAIN_DIFFERENCE_REASON} characters"
        )
    return value


def release_toolchain(
    evidence: dict[str, Any], evidence_path: Path, declared_path: Path | None = None,
) -> dict[str, str]:
    """The toolchain that built the release, by record field; empty when nothing states it.

    The macOS release evidence binds `release-metadata.txt` by digest (kind `metadata`), and
    scripts/release.sh writes the Xcode version there: the file is read beside the evidence and
    must match the recorded digest. Evidence without a metadata file (the iPhone's) states no
    toolchain; `--release-toolchain` then supplies a JSON object with the same record fields.
    Whatever is stated is compared; when both sources state a field they must agree."""
    toolchain: dict[str, str] = {}
    entries = [item for item in evidence.get("artifacts") or []
               if isinstance(item, dict) and item.get("kind") == "metadata"]
    if len(entries) > 1:
        raise PromotionError("release evidence lists more than one metadata file")
    if entries:
        name = entries[0].get("name")
        directory = evidence_path.parent.resolve()
        path = (directory / name).resolve() if isinstance(name, str) and name else None
        if path is None or path.parent != directory or not path.is_file():
            raise PromotionError("release metadata named by the release evidence is missing beside it")
        if file_digest(path) != entries[0].get("sha256"):
            raise PromotionError("release metadata differs from the digest in the release evidence")
        values: dict[str, str] = {}
        for line in path.read_text(encoding="utf-8").splitlines():
            key, separator, value = line.partition("=")
            if separator:
                values.setdefault(key.strip(), value.strip())
        for field, (key, _label) in RELEASE_TOOLCHAIN_FIELDS.items():
            if values.get(key):
                toolchain[field] = values[key]
        if "xcodeVersion" not in toolchain:
            raise PromotionError("release metadata names no xcode_version")
    if declared_path is not None:
        declared = read_json(declared_path)
        unknown = sorted(set(declared) - set(RELEASE_TOOLCHAIN_FIELDS))
        if unknown or not all(isinstance(value, str) and value for value in declared.values()) \
                or "xcodeVersion" not in declared:
            raise PromotionError(
                "--release-toolchain must be a JSON object with xcodeVersion and optionally "
                "xcodeBuild and swiftVersion, each a non-empty string"
            )
        for field, value in declared.items():
            if toolchain.get(field, value) != value:
                raise PromotionError(
                    f"--release-toolchain states {RELEASE_TOOLCHAIN_FIELDS[field][1]} {value!r} but the "
                    f"release metadata states {toolchain[field]!r}"
                )
            toolchain[field] = value
    return toolchain


PUBLIC_FACTS_PATH = "config/public-product-facts.json"


def facts_stable_tag(root: Path, commit: str) -> str | None:
    """The tag `stableMacRelease` names in the public facts as committed at `commit`, if any."""
    try:
        facts = json.loads(git(root, "show", f"{commit}:{PUBLIC_FACTS_PATH}"))
    except (PromotionError, json.JSONDecodeError):
        return None
    release = facts.get("stableMacRelease") if isinstance(facts, dict) else None
    tag = release.get("tag") if isinstance(release, dict) else None
    return tag if isinstance(tag, str) and TAG_RE.fullmatch(tag) is not None else None


def previous_public_release(root: Path, commit: str, candidate_tag: str | None = None) -> tuple[str, str]:
    """The previous public macOS release, as the candidate's own public facts name it: its tag
    and commit. Every lane a candidate must prove is derived from the paths changed since it, so
    the base cannot be a nearer commit the manifest author picks.

    The facts flip to the new release before its tag (the tag's CI holds the README and the
    website to them), so a candidate's facts usually name the candidate itself. The previous
    release is then the last one the facts named before that: the file's own history decides."""
    tag = facts_stable_tag(root, commit)
    if tag is None:
        raise PromotionError(f"{PUBLIC_FACTS_PATH} names no previous public macOS release tag at the candidate")
    if candidate_tag is not None and tag == candidate_tag:
        history = git(root, "log", "--format=%H", commit, "--", PUBLIC_FACTS_PATH).splitlines()
        earlier = (facts_stable_tag(root, older) for older in history)
        tag = next((value for value in earlier if value is not None and value != candidate_tag), None)
        if tag is None:
            raise PromotionError(
                f"{PUBLIC_FACTS_PATH} names the candidate {candidate_tag} as the public macOS release "
                "and its history names no release before it"
            )
    return tag, resolve_commit(root, f"refs/tags/{tag}")


def require_public_base(
    root: Path, platform: str, base_commit: str, commit: str, candidate_tag: str | None = None
) -> None:
    # iOS has no public App Store release yet (the facts name only a TestFlight beta), so its
    # base stays the manifest author's choice until the facts name a previous public iOS release.
    if platform != "macos":
        return
    tag, expected = previous_public_release(root, commit, candidate_tag)
    if base_commit != expected:
        raise PromotionError(f"promotion base must be the previous public macOS release {tag} ({expected[:12]})")


def changed_paths(root: Path, base: str, commit: str) -> tuple[str, list[str]]:
    base_commit = resolve_commit(root, base)
    ancestor = subprocess.run(
        ["git", "merge-base", "--is-ancestor", base_commit, commit], cwd=root, check=False,
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if ancestor.returncode != 0 or base_commit == commit:
        raise PromotionError("promotion base must be a distinct ancestor of the candidate")
    paths = git(root, "diff", "--name-only", f"{base_commit}..{commit}").splitlines()
    return base_commit, sorted(set(filter(None, paths)))


def _matches(path: str, pattern: str) -> bool:
    return fnmatch.fnmatchcase(path, pattern) or (
        pattern.endswith("/**") and (path == pattern[:-3] or path.startswith(pattern[:-2]))
    )


def _class_matches(path: str, item: dict[str, Any]) -> bool:
    return any(_matches(path, pattern) for pattern in item["include"]) and not any(
        _matches(path, pattern) for pattern in item.get("exclude", [])
    )


def classify_paths(contract: dict[str, Any], paths: list[str]) -> dict[str, Any]:
    """Route changed paths through the contract's own promotionRouting classes.

    The result names the classes hit, the extra evidence lanes they require and
    the capabilities whose coverage the manifest must state. A path that
    matches no class adds nothing: the platform minimum always applies.
    """
    normalized: list[str] = []
    for raw in sorted(set(paths)):
        path = raw.replace("\\", "/")
        while path.startswith("./"):
            path = path[2:]
        normalized.append(path.lstrip("/"))
    classes = (contract.get("promotionRouting") or {}).get("classes") or []
    matched = {item["id"]: item for item in classes if any(_class_matches(path, item) for path in normalized)}
    return {
        "changedPaths": normalized,
        "changedPathsDigest": digest_value(normalized),
        "classes": sorted(matched),
        "promotionRequiredEvidence": sorted({ref for item in matched.values() for ref in item.get("requiredEvidence", [])}),
        "promotionCapabilities": sorted({cap for item in matched.values() for cap in item.get("capabilities", [])}),
    }


def required_evidence(
    contract: dict[str, Any], impact_result: dict[str, Any], platform: str
) -> list[str]:
    definitions = contract["evidence"]
    identities = set(contract["platformMinimumEvidence"][platform])
    identities.update(impact_result.get("promotionRequiredEvidence") or [])
    for capability in impact_result.get("promotionCapabilities") or []:
        identities.update(contract["capabilities"][capability]["evidenceByPlatform"][platform])
    return sorted(identity for identity in identities if definitions.get(identity, {}).get("platform") == platform)


def capability_coverage(
    contract: dict[str, Any], impact_result: dict[str, Any], platform: str
) -> tuple[dict[str, Any], list[str]]:
    result: dict[str, Any] = {}
    unsupported: set[str] = set()
    for capability in sorted(impact_result.get("promotionCapabilities") or []):
        definition = contract["capabilities"][capability]
        dimensions = sorted(definition["unsupportedDimensions"])
        unsupported.update(f"{capability}:{dimension}" for dimension in dimensions)
        result[capability] = {
            "requiredEvidence": sorted(definition["evidenceByPlatform"][platform]),
            "unsupportedDimensions": dimensions,
        }
        if "platformApplicability" in definition:
            applies = definition["platformApplicability"][platform]
            result[capability]["platformApplicability"] = {
                "status": "applicable" if applies else "unsupported",
                "reason": "catalog-eligible" if applies else "no-catalog-eligible-variant",
                "sourceSHA256": contract["modelApplicabilitySource"]["sha256"],
            }
            if not applies:
                unsupported.add(f"{capability}:platform-{platform}")
        elif platform in definition.get("notApplicable", {}):
            result[capability]["platformApplicability"] = {
                "status": "unsupported",
                "reason": "declared-not-applicable",
                "decision": definition["notApplicable"][platform],
            }
            unsupported.add(f"{capability}:platform-{platform}")
    return result, sorted(unsupported)


def validate_take_coverage(identity: str, record: dict[str, Any], definition: dict[str, Any]) -> None:
    coverage = definition.get("requiredTakeCoverage") or {}
    if not coverage:
        return
    # Both manifest creation and replay validate the full record first. An
    # exploratory refusal is retained as evidence, never a measured take.
    takes = record.get("takes")
    if not isinstance(takes, list) or not all(isinstance(take, dict) for take in takes):
        raise PromotionError(f"{identity} has malformed take coverage")
    eligible = [
        take for take in takes
        if take.get("status", "passed") in ("passed", "passedWithWarnings")
        and take.get("finishReason", "completed") in ("completed", "success")
        and take.get("layerCompleteness", "complete") == "complete"
    ]
    variants = coverage.get("variants") or []
    missing = [v for v in variants if not any(take.get("variant") == v for take in eligible)]
    if missing:
        raise PromotionError(f"{identity} lacks required variants: {', '.join(missing)}")

    modes = coverage.get("modes") or []
    patterns = coverage.get("cellPatterns") or []
    metric_keys = coverage.get("metricKeys") or []
    for variant in variants or [None]:
        matching = [t for t in eligible if variant is None or t.get("variant") == variant]
        missing_modes = [m for m in modes if not any(t.get("mode") == m for t in matching)]
        if missing_modes:
            raise PromotionError(f"{identity} lacks required modes: {', '.join(missing_modes)}")
        if modes:
            matching = [t for t in matching if t.get("mode") in modes]
        for pattern in patterns or [None]:
            cells = [t for t in matching if pattern is None or (
                isinstance(t.get("cell"), str) and fnmatch.fnmatchcase(t["cell"], pattern)
            )]
            if not cells:
                raise PromotionError(f"{identity} lacks required cell coverage: {pattern or '*'}")
            # The delivery lane schedules one take per selected cell. If the
            # matrix repeats a measured cell, every repetition must be bound.
            for take in cells:
                if "deliveryPairedProsodyEffect" in metric_keys:
                    parts = str(take.get("cell", "")).split("/")
                    if parts[:2] != [take.get("mode"), take.get("variant")]:
                        raise PromotionError(f"{identity} delivery cell disagrees with the take mode or variant")
                metrics = take.get("metrics")
                for key in metric_keys:
                    value = metrics.get(key) if isinstance(metrics, dict) else None
                    if type(value) is not int and not (type(value) is float and math.isfinite(value)):
                        raise PromotionError(
                            f"{identity} lacks required analyzer metrics on {pattern or '*'}: {key}"
                        )


def allowed_warning_names(contract: dict[str, Any]) -> set[str]:
    """Every name `--accept-warning` may give: a listed warning, or a family's prefix."""
    return set(contract["allowedWarnings"]) | set(contract.get("allowedWarningFamilies", {}))


def warning_acceptance_name(contract: dict[str, Any], warning: str) -> str | None:
    """The name a record's warning is accepted under: itself when the contract lists it, the
    prefix of the family it belongs to, or None when the contract allows neither. A family covers
    warnings whose names carry measured values (`cadence:excess2(2/0)`), which no exact list can
    name before the run."""
    if warning in contract["allowedWarnings"]:
        return warning
    return next(
        (prefix for prefix in contract.get("allowedWarningFamilies", {}) if warning.startswith(prefix)), None
    )


def validate_record(
    identity: str, record: object, definition: dict[str, Any], release: dict[str, Any],
    commit: str, accepted_warnings: set[str], contract: dict[str, Any], now: datetime,
    built_with: dict[str, str] | None = None,
    accepted_differences: dict[str, dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """`accepted_differences`, when given, collects per evidence id the toolchain fields that differ
    from the release's instead of refusing them; the caller decides whether they were accepted."""
    if not isinstance(record, dict):
        raise PromotionError(f"{identity} benchmark record is invalid: record must be a JSON object")
    try:
        benchmark_history.validate_record(record)
    except benchmark_history.HistoryError as error:
        raise PromotionError(f"{identity} benchmark record is invalid: {error}") from error
    run = record["run"]
    source = record["source"]
    toolchain = record["toolchain"]
    if (
        run.get("platform") != definition["platform"]
        or run.get("kind") != definition["kind"]
        or run.get("matrixScope") != definition["matrixScope"]
        or run.get("classification") not in definition["classifications"]
    ):
        raise PromotionError(f"{identity} benchmark record has the wrong lane identity")
    validate_take_coverage(identity, record, definition)
    if source.get("commit") != commit or source.get("dirty") is not False or source.get("fingerprintsMatch") is not True:
        raise PromotionError(f"{identity} benchmark record is dirty or cross-source")
    if source.get("changedPaths") != []:
        raise PromotionError(f"{identity} benchmark record carries changed source paths")
    if (
        toolchain.get("appVersion") != release.get("marketingVersion")
        or toolchain.get("appBuild") != release.get("buildNumber")
        or not toolchain.get("executableHashes")
        or not toolchain.get("executableUUIDs")
    ):
        raise PromotionError(f"{identity} benchmark record differs from the release build identity")
    # The same version and build number from another compiler is another binary.
    for field, expected in (built_with or {}).items():
        observed = toolchain.get(field)
        if observed != expected:
            if accepted_differences is not None:
                accepted_differences.setdefault(identity, {})[field] = observed
                continue
            label = RELEASE_TOOLCHAIN_FIELDS[field][1]
            raise PromotionError(
                f"{identity} benchmark record was built with {label} {observed!r}, the release with "
                f"{label} {expected!r}: acceptance evidence must come from the toolchain that built the "
                "release (or the maintainer accepts the difference by name: create "
                "--accept-toolchain-difference \"REASON\")"
            )
    warnings = sorted(set(run.get("warnings") or []))
    names = {warning: warning_acceptance_name(contract, warning) for warning in warnings}
    refused = [warning for warning in warnings if names[warning] is None]
    if refused:
        raise PromotionError(
            f"{identity} uses warnings not allowed by the promotion contract: {', '.join(refused)}"
        )
    unaccepted = sorted({name for name in names.values() if name is not None and name not in accepted_warnings})
    if unaccepted:
        raise PromotionError(
            f"{identity} has warnings that were not explicitly accepted: --accept-warning "
            + " --accept-warning ".join(unaccepted)
        )
    finished = parse_time(run.get("finishedAt"), f"{identity}.run.finishedAt")
    age = (now - finished).total_seconds()
    if age < -300 or age > contract["maxEvidenceAgeSeconds"]:
        raise PromotionError(f"{identity} benchmark record is outside the promotion freshness window")
    return {
        "type": "benchmark-record",
        "record": record,
        "recordDigest": record["digest"],
        "runID": run["id"],
        "hardwareProfileID": record["hardware"]["profileID"],
    }


def accepted_receipt_contract_digests(
    root: Path, commit: str, contract: dict[str, Any],
) -> set[str]:
    """Contract digests a managed-command receipt captured on `commit` may carry.

    Normally only the current contract's digest is accepted. When a maintainer later adds a new
    advisory prefix to `allowedWarningFamilies` on `main` without altering any other contract
    field or existing family entry, a clean tag receipt captured before that additive warning
    decision stays valid for the exact frozen tag commit.
    """
    accepted = {digest_value(contract)}
    try:
        tag_contract = json.loads(git(root, "show", f"{commit}:{CONTRACT_PATH.as_posix()}"))
    except (PromotionError, json.JSONDecodeError):
        return accepted
    if not isinstance(tag_contract, dict):
        return accepted
    current_other = {k: v for k, v in contract.items() if k != "allowedWarningFamilies"}
    tag_other = {k: v for k, v in tag_contract.items() if k != "allowedWarningFamilies"}
    if current_other != tag_other:
        return accepted
    current_families = contract.get("allowedWarningFamilies") or {}
    tag_families = tag_contract.get("allowedWarningFamilies") or {}
    if (
        isinstance(current_families, dict)
        and isinstance(tag_families, dict)
        and all(current_families.get(prefix) == reason for prefix, reason in tag_families.items())
    ):
        accepted.add(digest_value(tag_contract))
    return accepted


def validate_receipt(
    identity: str, receipt: object, definition: dict[str, Any], commit: str,
    contract_digest: str, max_age_seconds: int, now: datetime,
    *, accepted_contract_digests: set[str] | None = None,
) -> dict[str, Any]:
    expected_keys = {
        "schemaVersion", "evidenceID", "platform", "sourceCommit", "sourceDirty",
        "command", "commandDigest", "startedAt", "finishedAt", "exitCode", "outputDigest",
        "contractDigest", "digest",
    }
    if (not isinstance(receipt, dict) or set(receipt) != expected_keys
            or type(receipt["schemaVersion"]) is not int or receipt["schemaVersion"] != 1
            or type(receipt["exitCode"]) is not int or not isinstance(receipt["contractDigest"], str)):
        raise PromotionError(f"{identity} managed-command receipt is malformed")
    unsigned = dict(receipt)
    claimed = unsigned.pop("digest")
    if claimed != digest_value(unsigned):
        raise PromotionError(f"{identity} managed-command receipt digest is invalid")
    valid_contract_digests = accepted_contract_digests if accepted_contract_digests is not None else {contract_digest}
    if (
        receipt.get("evidenceID") != identity
        or receipt.get("platform") != definition["platform"]
        or receipt.get("sourceCommit") != commit
        or receipt.get("sourceDirty") is not False
        or receipt.get("command") != definition["command"]
        or receipt.get("commandDigest") != digest_value(definition["command"])
        or receipt.get("contractDigest") not in valid_contract_digests
        or receipt.get("exitCode") != 0
        or not isinstance(receipt["outputDigest"], str)
        or DIGEST_RE.fullmatch(receipt["outputDigest"]) is None
    ):
        raise PromotionError(f"{identity} managed-command receipt is cross-source or did not pass")
    started = parse_time(receipt.get("startedAt"), f"{identity}.startedAt")
    finished = parse_time(receipt.get("finishedAt"), f"{identity}.finishedAt")
    if finished < started:
        raise PromotionError(f"{identity} managed-command receipt has reversed timestamps")
    age = (now - finished).total_seconds()
    if age < -300 or age > max_age_seconds:
        raise PromotionError(f"{identity} managed-command receipt is outside the promotion freshness window")
    return {"type": "managed-command", "receipt": receipt, "receiptDigest": receipt["digest"]}


def declared_toolchain(args: argparse.Namespace) -> Path | None:
    path = getattr(args, "release_toolchain", None)
    return path.resolve() if path is not None else None


def assignments(values: list[str], label: str) -> dict[str, Path]:
    result: dict[str, Path] = {}
    for value in values:
        identity, separator, path = value.partition("=")
        if not separator or not identity or not path or identity in result:
            raise PromotionError(f"{label} must use unique evidence-id=path assignments")
        result[identity] = Path(path).resolve()
    return result


def create(args: argparse.Namespace) -> dict[str, Any]:
    root = args.root.resolve()
    contract = load_contract(root)
    validate_contract(contract, root=root)
    release_evidence, commit = release_identity(args.release_evidence.resolve(), args.platform, args.tag, root)
    built_with = release_toolchain(release_evidence, args.release_evidence.resolve(), declared_toolchain(args))
    base_commit, paths = changed_paths(root, args.base, commit)
    require_public_base(root, args.platform, base_commit, commit, args.tag)
    impact_result = classify_paths(contract, paths)
    required = required_evidence(contract, impact_result, args.platform)
    capabilities, unsupported_dimensions = capability_coverage(
        contract, impact_result, args.platform
    )
    record_paths = assignments(args.record, "--record")
    receipt_paths = assignments(args.receipt, "--receipt")
    supplied = set(record_paths) | set(receipt_paths)
    missing = sorted(set(required) - supplied)
    extra = sorted(supplied - set(required))
    if missing or extra:
        raise PromotionError(f"promotion evidence set differs from required set: missing={missing} extra={extra}")
    accepted = set(args.accept_warning)
    if accepted - allowed_warning_names(contract):
        raise PromotionError("accepted warnings exceed the promotion allowlist")
    now = datetime.now(timezone.utc).replace(microsecond=0)
    contract_digest = digest_value(contract)
    receipt_contract_digests = accepted_receipt_contract_digests(root, commit, contract)
    difference_reason = getattr(args, "accept_toolchain_difference", None)
    if difference_reason is not None:
        difference_reason = toolchain_difference_reason(difference_reason)
    differences: dict[str, dict[str, Any]] | None = {} if difference_reason is not None else None
    lanes: dict[str, Any] = {}
    for identity in required:
        definition = contract["evidence"][identity]
        if definition["type"] == "benchmark-record":
            path = record_paths.get(identity)
            if path is None:
                raise PromotionError(f"{identity} requires --record")
            lanes[identity] = validate_record(
                identity, read_json(path), definition, release_evidence["release"], commit,
                accepted, contract, now, built_with, differences,
            )
        else:
            path = receipt_paths.get(identity)
            if path is None:
                raise PromotionError(f"{identity} requires --receipt")
            lanes[identity] = validate_receipt(
                identity, read_json(path), definition, commit, contract_digest,
                contract["maxEvidenceAgeSeconds"], now,
                accepted_contract_digests=receipt_contract_digests,
            )
    manifest: dict[str, Any] = {
        "schemaVersion": SCHEMA_VERSION,
        "platform": args.platform,
        "tag": args.tag,
        "sourceCommit": commit,
        "baseCommit": base_commit,
        "createdAt": now.isoformat().replace("+00:00", "Z"),
        "release": {
            "marketingVersion": release_evidence["release"]["marketingVersion"],
            "buildNumber": release_evidence["release"]["buildNumber"],
            "sourceIdentityDigest": release_evidence["sourceIdentity"]["identityDigest"],
            "releaseEvidenceSHA256": file_digest(args.release_evidence.resolve()),
        },
        "contractDigest": contract_digest,
        "impact": impact_result,
        "capabilityCoverage": capabilities,
        "unsupportedDimensions": unsupported_dimensions,
        "requiredEvidence": required,
        "acceptedWarnings": sorted(accepted),
        "lanes": lanes,
        "privacy": {"containsPrivateDeviceIdentity": False, "containsAbsolutePaths": False},
    }
    if difference_reason is not None:
        if not differences:
            raise PromotionError(
                "--accept-toolchain-difference was given, but every record was built with the release's "
                "toolchain: drop the option"
            )
        manifest["toolchainDifference"] = {
            "release": built_with, "evidence": differences, "reason": difference_reason,
        }
    manifest["digest"] = digest_value(manifest)
    privacy_scan(manifest, contract)
    return manifest


def validate_manifest(args: argparse.Namespace) -> dict[str, Any]:
    root = args.root.resolve()
    contract = load_contract(root)
    validate_contract(contract, root=root)
    manifest = read_json(args.manifest.resolve())
    expected_top_level = {
        "schemaVersion", "platform", "tag", "sourceCommit", "baseCommit", "createdAt",
        "release", "contractDigest", "impact", "requiredEvidence", "acceptedWarnings",
        "capabilityCoverage", "unsupportedDimensions", "lanes", "privacy", "digest",
    }
    if set(manifest) - {"toolchainDifference"} != expected_top_level:
        raise PromotionError("quality promotion manifest top-level fields are malformed")
    privacy_scan(manifest, contract)
    claimed_digest = manifest.get("digest")
    unsigned = dict(manifest)
    unsigned.pop("digest", None)
    if claimed_digest != digest_value(unsigned):
        raise PromotionError("quality promotion manifest digest is invalid")
    release_evidence, commit = release_identity(args.release_evidence.resolve(), args.platform, args.tag, root)
    built_with = release_toolchain(release_evidence, args.release_evidence.resolve(), declared_toolchain(args))
    if (
        manifest.get("schemaVersion") != SCHEMA_VERSION
        or manifest.get("platform") != args.platform
        or manifest.get("tag") != args.tag
        or manifest.get("sourceCommit") != commit
        or manifest.get("contractDigest") != digest_value(contract)
        or manifest.get("privacy") != {"containsPrivateDeviceIdentity": False, "containsAbsolutePaths": False}
    ):
        raise PromotionError("quality promotion manifest identity is malformed or cross-source")
    release = manifest.get("release")
    if not isinstance(release, dict) or release != {
        "marketingVersion": release_evidence["release"]["marketingVersion"],
        "buildNumber": release_evidence["release"]["buildNumber"],
        "sourceIdentityDigest": release_evidence["sourceIdentity"]["identityDigest"],
        "releaseEvidenceSHA256": file_digest(args.release_evidence.resolve()),
    }:
        raise PromotionError("quality promotion manifest differs from release evidence")
    base_commit, paths = changed_paths(root, str(manifest.get("baseCommit", "")), commit)
    require_public_base(root, args.platform, base_commit, commit, args.tag)
    impact_result = classify_paths(contract, paths)
    impact = manifest.get("impact")
    expected_impact = impact_result
    required = required_evidence(contract, impact_result, args.platform)
    capabilities, unsupported_dimensions = capability_coverage(contract, impact_result, args.platform)
    if (
        base_commit != manifest.get("baseCommit")
        or impact != expected_impact
        or manifest.get("requiredEvidence") != required
        or manifest.get("capabilityCoverage") != capabilities
        or manifest.get("unsupportedDimensions") != unsupported_dimensions
    ):
        raise PromotionError("quality promotion impact classification is stale or incomplete")
    accepted = manifest.get("acceptedWarnings")
    if (
        not isinstance(accepted, list)
        or not all(isinstance(name, str) for name in accepted)
        or accepted != sorted(set(accepted))
    ):
        raise PromotionError("quality promotion accepted warnings are malformed")
    if set(accepted) - allowed_warning_names(contract):
        raise PromotionError("quality promotion accepted warnings exceed the promotion allowlist")
    lanes = manifest.get("lanes")
    if not isinstance(lanes, dict) or sorted(lanes) != required:
        raise PromotionError("quality promotion lane set is incomplete")
    now = datetime.now(timezone.utc).replace(microsecond=0)
    declared_difference = manifest.get("toolchainDifference")
    if "toolchainDifference" in manifest:
        if (
            not isinstance(declared_difference, dict)
            or set(declared_difference) != TOOLCHAIN_DIFFERENCE_FIELDS
            or declared_difference["release"] != built_with
            or not isinstance(declared_difference["evidence"], dict)
            or not declared_difference["evidence"]
        ):
            raise PromotionError("quality promotion toolchain difference is malformed or names another release")
        toolchain_difference_reason(declared_difference["reason"])
    differences: dict[str, dict[str, Any]] | None = {} if declared_difference is not None else None
    receipt_contract_digests = accepted_receipt_contract_digests(root, commit, contract)
    for identity in required:
        lane = lanes[identity]
        definition = contract["evidence"][identity]
        if not isinstance(lane, dict):
            raise PromotionError(f"{identity} lane is malformed")
        if definition["type"] == "benchmark-record":
            expected = validate_record(
                identity, lane.get("record"), definition, release_evidence["release"], commit,
                set(accepted), contract, now, built_with, differences,
            )
        else:
            expected = validate_receipt(
                identity, lane.get("receipt"), definition, commit, digest_value(contract),
                contract["maxEvidenceAgeSeconds"], now,
                accepted_contract_digests=receipt_contract_digests,
            )
        if lane != expected:
            raise PromotionError(f"{identity} lane wrapper differs from its evidence")
    if declared_difference is not None and differences != declared_difference["evidence"]:
        raise PromotionError(
            "quality promotion toolchain difference does not name exactly the records that differ from "
            "the release's toolchain"
        )
    return manifest


def capture(args: argparse.Namespace) -> dict[str, Any]:
    root = args.root.resolve()
    contract = load_contract(root)
    validate_contract(contract, root=root)
    definition = contract["evidence"].get(args.evidence_id)
    if not isinstance(definition, dict) or definition.get("type") != "managed-command":
        raise PromotionError("capture requires a managed-command evidence id")
    if args.platform != definition["platform"] or args.command != definition["command"]:
        raise PromotionError("capture command differs from the contract-bound command")
    commit = resolve_commit(root, args.tag)
    if resolve_commit(root, "HEAD") != commit or git(root, "status", "--porcelain", "--untracked-files=all"):
        raise PromotionError("managed quality capture requires a clean tag checkout")
    started = datetime.now(timezone.utc).replace(microsecond=0)
    scratch = root / "build/scratch/transient/quality-promotion"
    scratch.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=scratch, prefix="capture-", delete=False) as output:
        output_path = Path(output.name)
        completed = subprocess.run(args.command, cwd=root, stdout=output, stderr=subprocess.STDOUT, check=False)
    try:
        output_digest = file_digest(output_path)
        sys.stdout.buffer.write(output_path.read_bytes())
    finally:
        output_path.unlink(missing_ok=True)
    finished = datetime.now(timezone.utc).replace(microsecond=0)
    if completed.returncode != 0:
        raise PromotionError(f"managed quality command failed with exit code {completed.returncode}")
    if git(root, "status", "--porcelain", "--untracked-files=all"):
        raise PromotionError("managed quality command changed the source tree")
    receipt: dict[str, Any] = {
        "schemaVersion": 1,
        "evidenceID": args.evidence_id,
        "platform": args.platform,
        "sourceCommit": commit,
        "sourceDirty": False,
        "command": args.command,
        "commandDigest": digest_value(args.command),
        "startedAt": started.isoformat().replace("+00:00", "Z"),
        "finishedAt": finished.isoformat().replace("+00:00", "Z"),
        "exitCode": 0,
        "outputDigest": output_digest,
        "contractDigest": digest_value(contract),
    }
    receipt["digest"] = digest_value(receipt)
    return receipt


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(description=__doc__)
    result.add_argument("--root", type=Path, default=ROOT, help=argparse.SUPPRESS)
    commands = result.add_subparsers(dest="operation", required=True)
    commands.add_parser("validate-contract")
    classify_parser = commands.add_parser(
        "classify", help="show the lanes a candidate must prove, from the paths changed since --base"
    )
    classify_parser.add_argument("--base", required=True)
    classify_parser.add_argument("--platform", choices=("macos", "ios"))
    capture_parser = commands.add_parser("capture")
    capture_parser.add_argument("--evidence-id", required=True)
    capture_parser.add_argument("--platform", choices=("macos", "ios"), required=True)
    capture_parser.add_argument("--tag", required=True)
    capture_parser.add_argument("--output", type=Path, required=True)
    capture_parser.add_argument("command", nargs=argparse.REMAINDER)
    create_parser = commands.add_parser("create")
    create_parser.add_argument("--platform", choices=("macos", "ios"), required=True)
    create_parser.add_argument("--tag", required=True)
    create_parser.add_argument("--base", required=True)
    create_parser.add_argument("--release-evidence", type=Path, required=True)
    create_parser.add_argument("--record", action="append", default=[])
    create_parser.add_argument("--receipt", action="append", default=[])
    create_parser.add_argument("--accept-warning", action="append", default=[])
    create_parser.add_argument(
        "--accept-toolchain-difference", metavar="REASON",
        help="accept benchmark records built with another Xcode or Swift than the release's, and write "
             "what differs and this one-line reason into the manifest; without it such a record is refused",
    )
    create_parser.add_argument("--output", type=Path, required=True)
    validate_parser = commands.add_parser("validate")
    validate_parser.add_argument("--platform", choices=("macos", "ios"), required=True)
    validate_parser.add_argument("--tag", required=True)
    validate_parser.add_argument("--release-evidence", type=Path, required=True)
    validate_parser.add_argument("--manifest", type=Path, required=True)
    for command in (create_parser, validate_parser):
        command.add_argument(
            "--release-toolchain", type=Path,
            help="JSON object naming what built the release (xcodeVersion; optionally xcodeBuild, "
                 "swiftVersion), for release evidence that binds no release-metadata.txt; every benchmark "
                 "record must then match it",
        )
    return result


def main() -> int:
    args = parser().parse_args()
    try:
        if args.operation == "validate-contract":
            contract = load_contract(args.root.resolve())
            validate_contract(contract, root=args.root.resolve())
            print(f"Quality promotion contract: PASS ({digest_value(contract)})")
            return 0
        if args.operation == "classify":
            root = args.root.resolve()
            contract = load_contract(root)
            validate_contract(contract, root=root)
            _base, paths = changed_paths(root, args.base, resolve_commit(root, "HEAD"))
            result = classify_paths(contract, paths)
            platforms = [args.platform] if args.platform else ["macos", "ios"]
            result["requiredEvidenceByPlatform"] = {
                platform: required_evidence(contract, result, platform) for platform in platforms
            }
            print(json.dumps(result, indent=2, sort_keys=True))
            return 0
        if args.operation == "capture":
            if args.command and args.command[0] == "--":
                args.command = args.command[1:]
            value = capture(args)
            atomic_json(args.output.resolve(), value)
        elif args.operation == "create":
            value = create(args)
            atomic_json(args.output.resolve(), value)
        else:
            value = validate_manifest(args)
        print(f"Quality promotion: PASS ({value['digest']})")
        return 0
    except (PromotionError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
