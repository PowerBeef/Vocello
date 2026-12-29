#!/usr/bin/env python3
"""Build and validate Vocello's offline third-party attribution manifest."""

from __future__ import annotations

import argparse
import itertools
import json
import os
from pathlib import Path
import re
import sys
import tempfile
from urllib.parse import urlparse
from lib import jsonio  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
POLICY = Path("config/third-party-attribution-policy.json")
RESOLVED = Path("QwenVoice.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved")
OWNED_RESOLVED = Path("Packages/VocelloQwen3Core/Package.resolved")
CATALOG = Path("Sources/Resources/qwenvoice_production_model_catalog.json")
OUTPUT = Path("Sources/Resources/third_party_attributions.json")
# The licenses the policy defines: packages and models use Apache-2.0 or MIT;
# Unicode-3.0 covers data derived from Unicode CLDR and ICU (dataComponents).
LICENSE_IDS = frozenset({"Apache-2.0", "MIT", "Unicode-3.0"})


class ContractError(ValueError):
    pass


digest = jsonio.sha256_bytes


def read_bytes(root: Path, relative: str | Path) -> bytes:
    path = root / relative
    try:
        return path.read_bytes()
    except OSError as error:
        raise ContractError(f"cannot read {relative}: {error}") from error


def read_json(root: Path, relative: str | Path) -> dict:
    try:
        value = json.loads(read_bytes(root, relative))
    except json.JSONDecodeError as error:
        raise ContractError(f"invalid JSON in {relative}: {error}") from error
    if not isinstance(value, dict):
        raise ContractError(f"{relative} must contain an object")
    return value


def unique_map(rows: object, key: str, label: str) -> dict[str, dict]:
    if not isinstance(rows, list):
        raise ContractError(f"{label} must be an array")
    result: dict[str, dict] = {}
    for row in rows:
        if not isinstance(row, dict) or not isinstance(row.get(key), str) or not row[key]:
            raise ContractError(f"{label} contains an invalid {key}")
        if row[key] in result:
            raise ContractError(f"duplicate {label} {key}: {row[key]}")
        result[row[key]] = row
    return result


def https_url(value: object, label: str) -> str:
    if not isinstance(value, str):
        raise ContractError(f"{label} must be a URL")
    parsed = urlparse(value)
    if parsed.scheme != "https" or not parsed.netloc or parsed.username or parsed.password:
        raise ContractError(f"{label} must be a public HTTPS URL")
    return value


REPOSITORY = re.compile(r"[A-Za-z0-9][\w.-]*/[A-Za-z0-9][\w.-]*")
REVISION = re.compile(r"[0-9a-f]{40}")
COPYRIGHT = re.compile(r"copyright\s*(?:©|\(c\)|\d{4})[\s\d,–-]*(.*?)\s*(?:\*/)?$", re.IGNORECASE)


def copyright_holder(line: str) -> str | None:
    found = COPYRIGHT.search(line)
    return found[1] if found else None


def other_notices(source: str, own: str, label: str) -> list[str]:
    """The comments of a vendored source file that name a copyright holder other than `own`, word for word.

    Their licences ask for the notice with every binary copy. One that is not written as `//` lines
    fails, so that no author is left out."""
    notices = []
    for commented, lines in itertools.groupby(source.splitlines(), lambda line: line.startswith("//")):
        block = list(lines)
        if {copyright_holder(line) for line in block} <= {own, None}:
            continue
        if not commented:
            raise ContractError(f"{label} names another copyright holder outside a // comment")
        notices.append("\n".join(line[2:].removeprefix(" ") for line in block))
    return notices


def repository_at(row: object, repo_key: str, revision_key: str, label: str) -> tuple[str, str]:
    """A Hugging Face repository pinned to an immutable 40-character revision."""
    repo = row.get(repo_key) if isinstance(row, dict) else None
    revision = row.get(revision_key) if isinstance(row, dict) else None
    if not isinstance(repo, str) or not REPOSITORY.fullmatch(repo):
        raise ContractError(f"{label} names no {repo_key}")
    if not isinstance(revision, str) or not REVISION.fullmatch(revision):
        raise ContractError(f"{label} pins {repo} to no exact {revision_key}")
    return repo, revision


def model_lineage(rule: dict, repo: str) -> dict:
    """The repositories a model artifact derives from, each at an exact revision.

    `baseRepo` is the third-party conversion that supplied most of the artifact, and the one the
    iPhone's license screen reads. A mixed-precision artifact takes tensors from a second
    conversion: `additionalBases` names each with what it contributed. `builtFrom` names the
    Vocello artifacts the build read, when it read published artifacts and not a base directly."""
    label = f"model {repo}"
    base_repo, base_revision = repository_at(rule, "baseRepo", "baseRevision", label)
    lineage: dict = {"baseRepo": base_repo, "baseRevision": base_revision}
    named = {base_repo}
    if "additionalBases" in rule:
        rows = rule["additionalBases"]
        if not isinstance(rows, list) or not rows:
            raise ContractError(f"{label} additionalBases must be a non-empty array")
        additional = []
        for row in rows:
            other_repo, other_revision = repository_at(row, "baseRepo", "baseRevision", f"{label} additional base")
            contribution = row.get("contribution")
            if not isinstance(contribution, str) or not contribution.strip():
                raise ContractError(f"{label} does not say what {other_repo} contributed")
            if other_repo in named:
                raise ContractError(f"{label} names base {other_repo} twice")
            named.add(other_repo)
            additional.append({"baseRepo": other_repo, "baseRevision": other_revision, "contribution": contribution})
        lineage["additionalBases"] = additional
    if "builtFrom" in rule:
        rows = rule["builtFrom"]
        if not isinstance(rows, list) or not rows:
            raise ContractError(f"{label} builtFrom must be a non-empty array")
        parents = [repository_at(row, "repo", "revision", f"{label} parent") for row in rows]
        if len({parent for parent, _ in parents}) != len(parents) or repo in {parent for parent, _ in parents}:
            raise ContractError(f"{label} builtFrom must name distinct artifacts other than itself")
        lineage["builtFrom"] = [{"repo": parent, "revision": revision} for parent, revision in parents]
    return lineage


def redistribution_decision(rule: dict, repo: str) -> str:
    """Every shipped model artifact carries its recorded redistribution decision; none is implied."""
    decision = rule.get("redistributionDecision")
    if not isinstance(decision, str) or not decision.strip():
        raise ContractError(f"model {repo} carries no redistributionDecision")
    return decision


def platform_list(value: object, label: str) -> list[str]:
    if (
        not isinstance(value, list)
        or not value
        or any(not isinstance(p, str) or p not in {"macOS", "iOS"} for p in value)
    ):
        raise ContractError(f"{label} platforms must be a non-empty list of macOS/iOS")
    return value


def resolved_pins(document: dict, label: str) -> dict[str, dict]:
    if document.get("version") != 3:
        raise ContractError(f"{label} must use Package.resolved schema 3")
    pins = unique_map(document.get("pins"), "identity", f"{label} pins")
    for identity, pin in pins.items():
        state = pin.get("state")
        if not isinstance(state, dict) or not isinstance(state.get("revision"), str):
            raise ContractError(f"{label} pin {identity} has no revision")
    return pins


def build(root: Path) -> dict:
    policy_bytes = read_bytes(root, POLICY)
    policy = json.loads(policy_bytes)
    if policy.get("schemaVersion") != 1:
        raise ContractError("attribution policy schemaVersion must be 1")

    license_paths = policy.get("licenses")
    if not isinstance(license_paths, dict) or set(license_paths) != LICENSE_IDS:
        raise ContractError("attribution policy must define Apache-2.0, MIT and Unicode-3.0 license sources")
    licenses: dict[str, dict] = {}
    for identifier, relative in sorted(license_paths.items()):
        if not isinstance(relative, str):
            raise ContractError(f"license path for {identifier} is invalid")
        body = read_bytes(root, relative)
        licenses[identifier] = {
            "id": identifier,
            "sha256": digest(body),
            "text": body.decode("utf-8"),
        }

    resolved_bytes = read_bytes(root, RESOLVED)
    resolved = resolved_pins(json.loads(resolved_bytes), "application resolution")
    owned_path = root / OWNED_RESOLVED
    if owned_path.is_file():
        owned_bytes = read_bytes(root, OWNED_RESOLVED)
        owned = resolved_pins(json.loads(owned_bytes), "owned-runtime resolution")
    else:
        package_swift_rel = Path("Packages/VocelloQwen3Core/Package.swift")
        owned_bytes = read_bytes(root, package_swift_rel)
        if re.search(r"\.package\s*\(\s*url\s*:", owned_bytes.decode("utf-8")):
            raise ContractError(
                f"missing {OWNED_RESOLVED} while {package_swift_rel} declares remote packages"
            )
        owned = {}
    unexpected_owned = sorted(set(owned) - set(resolved))
    if unexpected_owned:
        raise ContractError(f"owned runtime introduces unregistered resolution pins: {unexpected_owned}")
    for identity in sorted(owned):
        if owned[identity]["state"] != resolved[identity]["state"]:
            raise ContractError(f"owned-runtime pin drifts from application resolution: {identity}")

    package_policy = unique_map(policy.get("packages"), "identity", "package policy")
    if set(package_policy) != set(resolved):
        missing = sorted(set(resolved) - set(package_policy))
        extra = sorted(set(package_policy) - set(resolved))
        raise ContractError(f"package policy does not match resolved graph; missing={missing}, extra={extra}")

    components: list[dict] = []
    for identity in sorted(resolved):
        pin = resolved[identity]
        rule = package_policy[identity]
        state = pin["state"]
        license_id = rule.get("licenseID")
        if license_id not in licenses:
            raise ContractError(f"package {identity} has unsupported licenseID")
        upstream_digest = rule.get("upstreamLicenseSHA256")
        if not isinstance(upstream_digest, str) or not re.fullmatch(r"[0-9a-f]{64}", upstream_digest):
            raise ContractError(f"package {identity} lacks an exact upstream license digest")
        notice = None
        notice_path = rule.get("noticePath")
        if notice_path is not None:
            if not isinstance(notice_path, str):
                raise ContractError(f"package {identity} noticePath is invalid")
            notice_bytes = read_bytes(root, notice_path)
            expected = rule.get("upstreamNoticeSHA256")
            if digest(notice_bytes) != expected:
                raise ContractError(f"package {identity} NOTICE digest drift")
            notice = notice_bytes.decode("utf-8")
        component = {
            "id": identity,
            "displayName": rule.get("displayName"),
            "version": state.get("version") or "revision",
            "revision": state["revision"],
            "sourceURL": https_url(rule.get("sourceURL"), f"package {identity} sourceURL"),
            "licenseID": license_id,
            "upstreamLicenseSHA256": upstream_digest,
            "copyrightNotice": rule.get("copyrightNotice"),
            "notice": notice,
            "scope": "application" if identity not in owned else "application-and-owned-runtime",
        }
        if rule.get("platforms") is not None:
            component["platforms"] = platform_list(rule["platforms"], f"package {identity}")
        components.append(component)

    owned_policy = unique_map(policy.get("ownedComponents"), "identity", "owned components")
    marketing_match = re.search(
        r"^\s*MARKETING_VERSION:\s*[\"']?([^\"'\s]+)",
        read_bytes(root, "project.yml").decode("utf-8"),
        re.MULTILINE,
    )
    if not marketing_match:
        raise ContractError("project.yml has no MARKETING_VERSION")
    for identity in sorted(owned_policy):
        rule = owned_policy[identity]
        if identity == "vocello" and rule.get("version") != marketing_match.group(1):
            raise ContractError("Vocello owned-component version drifts from project.yml")
        license_path = rule.get("licensePath")
        license_bytes = read_bytes(root, license_path)
        notice = None
        if rule.get("noticePath"):
            notice = read_bytes(root, rule["noticePath"]).decode("utf-8")
        origins = None
        if rule.get("originsPath"):
            origins = read_bytes(root, rule["originsPath"]).decode("utf-8")
        components.append({
            "id": identity,
            "displayName": rule.get("displayName"),
            "version": rule.get("version"),
            "revision": None,
            "sourceURL": https_url(rule.get("sourceURL"), f"owned component {identity} sourceURL"),
            "licenseID": rule.get("licenseID"),
            "upstreamLicenseSHA256": digest(license_bytes),
            "copyrightNotice": rule.get("copyrightNotice"),
            "notice": notice,
            "origins": origins,
            "scope": "owned",
            "licenseTextOverride": license_bytes.decode("utf-8"),
        })

    # Third-party data the app compiles in, each described by a committed
    # manifest whose digest must match the shipped bytes (AQ-02: the Chinese
    # Traditional-to-Simplified fold table derived from ICU, Unicode-3.0).
    data_policy = unique_map(policy.get("dataComponents"), "identity", "data components")
    for identity in sorted(data_policy):
        rule = data_policy[identity]
        license_id = rule.get("licenseID")
        if license_id not in licenses:
            raise ContractError(f"data component {identity} has unsupported licenseID")
        manifest_path = rule.get("dataManifestPath")
        if not isinstance(manifest_path, str):
            raise ContractError(f"data component {identity} dataManifestPath is invalid")
        data_manifest = read_json(root, manifest_path)
        data_path = data_manifest.get("table")
        if not isinstance(data_path, str):
            raise ContractError(f"data component {identity} manifest names no data file")
        data_digest = digest(read_bytes(root, data_path))
        if data_digest != data_manifest.get("sha256"):
            raise ContractError(f"data component {identity} data digest drifts from its manifest")
        data_license = data_manifest.get("license")
        if not isinstance(data_license, dict) or data_license.get("spdx") != license_id:
            raise ContractError(f"data component {identity} license drifts from its manifest")
        components.append({
            "id": identity,
            "displayName": rule.get("displayName"),
            "version": data_manifest.get("id"),
            "revision": None,
            "sourceURL": https_url(rule.get("sourceURL"), f"data component {identity} sourceURL"),
            "licenseID": license_id,
            "upstreamLicenseSHA256": licenses[license_id]["sha256"],
            "copyrightNotice": data_license.get("copyrightNotice"),
            "notice": rule.get("notice"),
            "dataSHA256": data_digest,
            "scope": "application-data",
        })

    # Third-party source compiled into the products, each file named by a committed
    # manifest with its digest: the MLX kernels of the exact 3.2.1 path (R400-10).
    source_policy = unique_map(policy.get("sourceComponents"), "identity", "source components")
    for identity in sorted(source_policy):
        rule = source_policy[identity]
        label = f"source component {identity}"
        license_id = rule.get("licenseID")
        if license_id not in licenses:
            raise ContractError(f"{label} has unsupported licenseID")
        manifest_path = rule.get("sourceManifestPath")
        if not isinstance(manifest_path, str):
            raise ContractError(f"{label} sourceManifestPath is invalid")
        source_manifest = read_json(root, manifest_path)
        files = source_manifest.get("files")
        if not isinstance(files, dict) or "LICENSE" not in files:
            raise ContractError(f"{label} manifest names no files or no LICENSE")
        own = copyright_holder(rule.get("copyrightNotice") or "")
        if own is None:
            raise ContractError(f"{label} copyrightNotice names no holder")
        folder = Path(manifest_path).parent
        notices = [rule["notice"]] if rule.get("notice") else []
        for name, expected in sorted(files.items()):
            body = read_bytes(root, folder / name)
            if digest(body) != expected:
                raise ContractError(f"{label} file drifts from its manifest: {name}")
            notices += [f"{name}:\n\n{text}" for text in other_notices(body.decode("utf-8"), own, f"{label} file {name}")]
        revision = source_manifest.get("revision")
        if source_manifest.get("license") != license_id or not isinstance(revision, str) or not REVISION.fullmatch(revision):
            raise ContractError(f"{label} license or revision drifts from its manifest")
        components.append({
            "id": identity,
            "displayName": rule.get("displayName"),
            "version": rule.get("version"),
            "revision": revision,
            "sourceURL": https_url(source_manifest.get("source"), f"{label} source"),
            "licenseID": license_id,
            "upstreamLicenseSHA256": files["LICENSE"],
            "copyrightNotice": rule.get("copyrightNotice"),
            "notice": "\n\n".join(notices) or None,
            "scope": "application-source",
            "platforms": platform_list(rule.get("platforms"), label),
        })

    catalog_bytes = read_bytes(root, CATALOG)
    catalog = json.loads(catalog_bytes)
    artifacts = catalog.get("artifacts")
    if not isinstance(artifacts, list) or not artifacts:
        raise ContractError("production model catalog has no artifacts")
    model_policy = unique_map(policy.get("modelCards"), "repo", "model-card policy")
    catalog_repos = {row.get("repo") for row in artifacts if isinstance(row, dict)}
    if set(model_policy) != catalog_repos:
        raise ContractError("model-card policy does not exactly cover the production catalog")
    models: list[dict] = []
    for artifact in sorted(artifacts, key=lambda row: (row["modelID"], row["variantID"])):
        rule = model_policy[artifact["repo"]]
        readmes = [row for row in artifact.get("files", []) if row.get("relativePath") == "README.md"]
        if len(readmes) != 1:
            raise ContractError(f"model {artifact['repo']} must have exactly one README.md receipt")
        if rule.get("licenseID") not in licenses:
            raise ContractError(f"model {artifact['repo']} has unsupported license")
        models.append({
            "id": f"{artifact['modelID']}-{artifact['variantID']}",
            "displayName": artifact["folder"],
            "modelID": artifact["modelID"],
            "variantID": artifact["variantID"],
            "repo": artifact["repo"],
            "revision": artifact["revision"],
            "modelCardSHA256": readmes[0]["sha256"],
            "licenseID": rule["licenseID"],
            **model_lineage(rule, artifact["repo"]),
            "redistributionDecision": redistribution_decision(rule, artifact["repo"]),
            "sourceURL": f"https://huggingface.co/{artifact['repo']}/tree/{artifact['revision']}",
        })

    # Shared auxiliary model weights bundled with every catalog artifact (e.g. Meta AudioSeal
    # watermark generator weights, MIT-licensed; RF-73 / E3).
    auxiliary_weights = unique_map(policy.get("auxiliaryModelWeights", []), "id", "auxiliary model weights")
    for aux_id in sorted(auxiliary_weights):
        rule = auxiliary_weights[aux_id]
        relative_path = rule.get("relativePath")
        if not isinstance(relative_path, str) or not relative_path.strip():
            raise ContractError(f"auxiliary model {aux_id} names no relativePath")
        digests: set[str] = set()
        for artifact in artifacts:
            matches = [row for row in artifact.get("files", []) if row.get("relativePath") == relative_path]
            if len(matches) != 1:
                raise ContractError(
                    f"auxiliary model {aux_id} ({relative_path}) missing from catalog artifact {artifact['repo']}"
                )
            digests.add(matches[0]["sha256"])
        if len(digests) != 1:
            raise ContractError(f"auxiliary model {aux_id} ({relative_path}) digest differs across catalog artifacts")
        aux_digest = next(iter(digests))
        aux_repo, aux_revision = repository_at(rule, "repo", "revision", f"auxiliary model {aux_id}")
        if rule.get("licenseID") not in licenses:
            raise ContractError(f"auxiliary model {aux_id} has unsupported license")
        models.append({
            "id": aux_id,
            "displayName": rule.get("displayName"),
            "modelID": aux_id,
            "variantID": "shared",
            "repo": aux_repo,
            "revision": aux_revision,
            "modelCardSHA256": aux_digest,
            "licenseID": rule["licenseID"],
            "baseRepo": aux_repo,
            "baseRevision": aux_revision,
            "copyrightNotice": rule.get("copyrightNotice"),
            "notice": rule.get("notice"),
            "redistributionDecision": redistribution_decision(rule, aux_repo),
            "sourceURL": https_url(rule.get("sourceURL"), f"auxiliary model {aux_id} sourceURL"),
        })

    rights = policy.get("contentRights")
    unique_map(rights, "id", "content-rights records")
    for row in rights:
        if row.get("status") not in {
            "source-proven-not-redistributed",
            "attested-maintainer-asr04-2026-11-01",
            "attested-account-declaration-verified",
            "pending-qualified-review",
            "pending-account-and-qualified-review",
            "pending-qualified-review-account-declaration-verified",
        }:
            raise ContractError(f"invalid content-rights status for {row.get('id')}")

    return {
        "schemaVersion": 1,
        "generatedFrom": {
            "applicationPackageResolutionSHA256": digest(resolved_bytes),
            "ownedRuntimePackageResolutionSHA256": digest(owned_bytes),
            "productionModelCatalogSHA256": digest(catalog_bytes),
            "policySHA256": digest(policy_bytes),
        },
        "summary": {
            "componentCount": len(components),
            "modelArtifactCount": len(models),
            "pendingContentRightsCount": sum(1 for row in rights if row["status"].startswith("pending")),
        },
        "licenses": [licenses[key] for key in sorted(licenses)],
        "components": sorted(components, key=lambda row: row["displayName"].lower()),
        "modelArtifacts": models,
        "contentRights": rights,
    }


def encoded(value: dict) -> bytes:
    return (json.dumps(value, indent=2, ensure_ascii=False, sort_keys=True) + "\n").encode("utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("rebuild", "validate"))
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args()
    root = args.root.resolve()
    try:
        expected = encoded(build(root))
        output = root / OUTPUT
        if args.command == "validate" or args.check:
            actual = output.read_bytes()
            if actual != expected:
                raise ContractError(f"{OUTPUT} is stale; run scripts/attribution_manifest.py rebuild")
        else:
            output.parent.mkdir(parents=True, exist_ok=True)
            with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as temporary:
                temporary.write(expected)
                temporary.flush()
                os.fsync(temporary.fileno())
                temporary_path = Path(temporary.name)
            os.replace(temporary_path, output)
    except (ContractError, OSError, json.JSONDecodeError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1
    print(f"Attribution manifest {args.command}: PASS")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
