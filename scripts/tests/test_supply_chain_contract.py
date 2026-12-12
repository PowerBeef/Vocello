from __future__ import annotations

import importlib.util
import base64
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path
from typing import Any
from unittest import mock


SCRIPT = Path(__file__).resolve().parents[1] / "supply_chain_contract.py"
SPEC = importlib.util.spec_from_file_location("supply_chain_contract", SCRIPT)
assert SPEC and SPEC.loader
module: Any = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)


class SupplyChainContractTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        for relative in (".github/workflows", "config", "website"):
            (self.root / relative).mkdir(parents=True, exist_ok=True)
        self.sha = "a" * 40
        self.write_toolchain({
            "actions/checkout": {"version": "v4", "sha": self.sha},
            "actions/upload-artifact": {"version": "v4", "sha": self.sha},
        })
        (self.root / ".github/workflows/ci.yml").write_text(
            "jobs:\n  test:\n    steps:\n"
            f"      - name: Checkout\n        uses: actions/checkout@{self.sha} # v4\n"
            f"      - name: Upload\n        uses: actions/upload-artifact@{self.sha} # v4\n",
            encoding="utf-8",
        )
        (self.root / ".github/dependabot.yml").write_text(
            "\n".join(f'  - package-ecosystem: "{eco}"' for eco in ("github-actions", "npm", "swift"))
            + '\n    directories:\n      - "/Packages/VocelloQwen3Core"\n      - "/Packages/VocelloMetal4Core"\n',
            encoding="utf-8",
        )
        (self.root / "website/package.json").write_text(json.dumps({
            "scripts": {"lint": "x", "test": "x", "build": "x", "check": "x"},
        }), encoding="utf-8")

    def tearDown(self) -> None:
        self.temp.cleanup()

    def write_toolchain(self, actions: dict, native: dict | None = None) -> None:
        (self.root / "config/toolchain.json").write_text(json.dumps({
            "schemaVersion": 1,
            "native": native or {}, "release": {}, "website": {},
            "actions": actions,
        }), encoding="utf-8")

    def test_action_proposal_is_read_only_coordinated_and_applicable(self) -> None:
        workflow = self.root / ".github/workflows/ci.yml"
        original = workflow.read_text()
        composite = self.root / ".github/actions/test/action.yml"
        composite.parent.mkdir(parents=True)
        composite.write_text(f"  - uses: actions/checkout/subpath@{self.sha} # v4\n")
        releases = [{"tag_name": tag, "draft": False, "prerelease": tag == "v8.0.0"}
                    for tag in ("codeql-bundle-v9.0.0", "v4.9.0", "v4.10.0", "v8.0.0", "v6.0.0-rc.1")]

        def public(path):
            if "commits/" in path:
                self.assertEqual(path, "actions/checkout/commits/v4.10.0")
                return {"sha": "b" * 40}
            return releases if "checkout" in path else [{"tag_name": "v3.1.0", "draft": False, "prerelease": False}]

        with mock.patch.object(module, "_public_github", side_effect=public):
            patch = module.action_proposal(self.root)
            self.assertEqual(workflow.read_text(), original)
            self.assertEqual(module.validate(self.root), [])
            subprocess.run(["git", "apply", "-"], input=patch, text=True, cwd=self.root, check=True)
            self.assertEqual(module.validate(self.root), [])
            self.assertIn("b" * 40 + " # v4.10.0", composite.read_text())
            self.assertIn("b" * 40 + " # v4.10.0", workflow.read_text())
            self.assertEqual(module.action_proposal(self.root), "")

    def test_action_proposal_refuses_invalid_commit(self) -> None:
        release = {"tag_name": "v5.0.0", "prerelease": False, "draft": False}
        with mock.patch.object(module, "_public_github", side_effect=[[release], {"sha": "main"}]):
            with self.assertRaisesRegex(ValueError, "full release SHA"):
                module.action_proposal(self.root)

    def test_pyright_lock_requires_matching_pin_and_integrity(self) -> None:
        directory = self.root / "config/pyright"
        directory.mkdir()
        pins = {"npmPins": {"pyright": {"version": "1.2.3"}}}
        package = {"dependencies": {"pyright": "1.2.3"}}
        entry = {"version": "1.2.3", "integrity": "sha512-" + "a" * 86 + "=="}
        lock = {"lockfileVersion": 3, "packages": {"": package, "node_modules/pyright": entry}}
        (directory / "package.json").write_text(json.dumps(package))
        (directory / "package-lock.json").write_text(json.dumps(lock))
        self.assertEqual(module.pyright_lock_errors(self.root, pins), [])
        self.assertTrue(module.pyright_lock_errors(self.root, {}))
        for field, invalid in (("version", "1.2.4"), ("integrity", "wrong")):
            (directory / "package-lock.json").write_text(json.dumps(lock).replace(entry[field], invalid))
            self.assertTrue(module.pyright_lock_errors(self.root, pins))

    def test_valid_fixture_passes(self) -> None:
        self.assertEqual(module.validate(self.root), [])

    def test_mutable_action_ref_fails(self) -> None:
        path = self.root / ".github/workflows/ci.yml"
        path.write_text(path.read_text().replace(f"actions/checkout@{self.sha}", "actions/checkout@v4"))
        self.assertTrue(any("not pinned to a full SHA" in e for e in module.validate(self.root)))

    def test_composite_actions_under_github_actions_are_validated_and_synced(self) -> None:
        action_dir = self.root / ".github/actions/sample"
        action_dir.mkdir(parents=True, exist_ok=True)
        cache_sha = "c" * 40
        action_file = action_dir / "action.yml"
        action_file.write_text(
            "runs:\n  using: composite\n  steps:\n"
            f"    - uses: actions/cache@{cache_sha} # v6.1.0\n",
            encoding="utf-8",
        )
        errors = module.validate(self.root)
        self.assertTrue(any("absent from config/toolchain.json: actions/cache" in e for e in errors), errors)
        changes, sync_errors = module.sync_actions(self.root)
        self.assertEqual(sync_errors, [])
        self.assertTrue(any("actions/cache" in c for c in changes), changes)
        self.assertEqual(module.validate(self.root), [])
        action_file.write_text(
            "runs:\n  using: composite\n  steps:\n"
            "    - uses: actions/cache@v6\n",
            encoding="utf-8",
        )
        self.assertTrue(any("not pinned to a full SHA" in e for e in module.validate(self.root)))

    def test_sha_must_match_toolchain_manifest(self) -> None:
        self.write_toolchain({
            "actions/checkout": {"version": "v4", "sha": "b" * 40},
            "actions/upload-artifact": {"version": "v4", "sha": self.sha},
        })
        self.assertTrue(any("SHA differs" in e for e in module.validate(self.root)))

    def test_unlisted_and_unused_actions_fail(self) -> None:
        self.write_toolchain({
            "actions/checkout": {"version": "v4", "sha": self.sha},
            "actions/setup-node": {"version": "v4", "sha": self.sha},
        })
        errors = module.validate(self.root)
        self.assertTrue(any("absent from config/toolchain.json: actions/upload-artifact" in e for e in errors))
        self.assertTrue(any("configured action is unused: actions/setup-node" in e for e in errors))

    def test_dependabot_must_cover_every_ecosystem(self) -> None:
        (self.root / ".github/dependabot.yml").write_text('  - package-ecosystem: "npm"\n')
        errors = module.validate(self.root)
        self.assertTrue(any("does not cover github-actions" in e for e in errors))
        self.assertTrue(any("does not cover swift" in e for e in errors))

    def test_website_scripts_must_stay_deterministic(self) -> None:
        (self.root / "website/package.json").write_text(json.dumps({"scripts": {"lint": "x"}}))
        self.assertTrue(any("missing the deterministic check script" in e for e in module.validate(self.root)))

    def test_installed_tool_versions_are_checked_exactly(self) -> None:
        self.write_toolchain(
            {"actions/checkout": {"version": "v4", "sha": self.sha},
             "actions/upload-artifact": {"version": "v4", "sha": self.sha}},
            native={"xcodegen": {"version": "2.46.0", "versionCommand": ["xcodegen", "--version"]}},
        )
        original = module._tool_output
        try:
            module._tool_output = lambda command: "Version: 2.46.0\n"
            self.assertEqual(module.validate(self.root, "native"), [])
            module._tool_output = lambda command: "Version: 2.46.10\n"
            self.assertTrue(any("expected 2.46.0" in e for e in module.validate(self.root, "native")))
            # A major-only pin (the website's Node) accepts any release in that line only.
            self.write_toolchain(
                {"actions/checkout": {"version": "v4", "sha": self.sha},
                 "actions/upload-artifact": {"version": "v4", "sha": self.sha}},
                native={"node": {"version": "24", "versionCommand": ["node", "--version"]}},
            )
            module._tool_output = lambda command: "v24.21.0\n"
            self.assertEqual(module.validate(self.root, "native"), [])
            for observed in ("v26.9.0\n", "v26.24.0\n", "v124.0.0\n"):
                module._tool_output = lambda command, observed=observed: observed
                self.assertTrue(any("expected 24" in e for e in module.validate(self.root, "native")), observed)
        finally:
            module._tool_output = original

    def test_codeql_installed_group_validates_codeql_xcode_and_shared_native_tools(self) -> None:
        manifest = {
            "schemaVersion": 1,
            "native": {
                "xcode": {"version": "27.2", "versionCommand": ["xcodebuild", "-version"]},
                "swift": {"version": "6.4.2", "versionCommand": ["swift", "--version"]},
                "xcodegen": {"version": "2.46.0", "versionCommand": ["xcodegen", "--version"]},
            },
            "codeql": {
                "xcode": {"version": "26.6", "versionCommand": ["xcodebuild", "-version"]},
                "swift": {"version": "6.3.3", "versionCommand": ["swift", "--version"]},
            },
            "release": {},
            "website": {},
            "actions": {
                "actions/checkout": {"version": "v4", "sha": self.sha},
                "actions/upload-artifact": {"version": "v4", "sha": self.sha},
            },
        }
        (self.root / "config/toolchain.json").write_text(json.dumps(manifest), encoding="utf-8")
        original = module._tool_output
        try:
            outputs = {
                ("xcodebuild", "-version"): "Xcode 26.6\nBuild version 17F113\n",
                ("swift", "--version"): "Apple Swift version 6.3.3\n",
                ("xcodegen", "--version"): "Version: 2.46.0\n",
            }
            module._tool_output = lambda command: outputs[tuple(command)]
            self.assertEqual(module.validate(self.root, "codeql"), [])
            outputs[("xcodebuild", "-version")] = "Xcode 27.2\n"
            errors = module.validate(self.root, "codeql")
            self.assertTrue(any("xcode: expected 26.6" in e for e in errors), errors)
            outputs[("xcodebuild", "-version")] = "Xcode 26.6\n"
            outputs[("xcodegen", "--version")] = "Version: 2.45.4\n"
            errors = module.validate(self.root, "codeql")
            self.assertTrue(any("xcodegen: expected 2.46.0" in e for e in errors), errors)
        finally:
            module._tool_output = original

    def write_sparkle(self, artifact_version: str | None, package_version: str | None, url: str | None = None) -> None:
        manifest = json.loads((self.root / "config/toolchain.json").read_text())
        if artifact_version is not None:
            manifest["artifactPins"] = {"sparkle": {
                "version": artifact_version,
                "url": url or ("https://github.com/sparkle-project/Sparkle/releases/download/"
                               f"{artifact_version}/Sparkle-{artifact_version}.tar.xz"),
                "sha256": "0" * 64, "archivePath": "bin/sign_update",
            }}
        (self.root / "config/toolchain.json").write_text(json.dumps(manifest), encoding="utf-8")
        pins = [{"identity": "swift-argument-parser", "kind": "remoteSourceControl",
                 "state": {"revision": "f" * 40, "version": "1.6.1"}}]
        if package_version is not None:
            pins.append({"identity": "sparkle", "kind": "remoteSourceControl",
                         "location": "https://github.com/sparkle-project/Sparkle",
                         "state": {"revision": "e" * 40, "version": package_version}})
        resolved = self.root / module.PACKAGE_RESOLVED
        resolved.parent.mkdir(parents=True, exist_ok=True)
        resolved.write_text(json.dumps({"pins": pins, "version": 3}), encoding="utf-8")

    def test_sign_update_moves_with_the_sparkle_package_pin(self) -> None:
        self.write_sparkle("2.10.0", "2.10.0")
        self.assertEqual(module.validate(self.root), [])
        self.write_sparkle("2.10.0", "2.10.1")
        self.assertTrue(any("artifactPins.sparkle is 2.10.0" in e and "pins sparkle 2.10.1" in e
                            for e in module.validate(self.root)))

    def test_the_sparkle_artifact_url_names_its_version(self) -> None:
        self.write_sparkle("2.10.1", "2.10.1",
                           url="https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-2.10.0.tar.xz")
        self.assertTrue(any("does not name the Sparkle-2.10.1 tarball" in e for e in module.validate(self.root)))

    def test_either_sparkle_pin_alone_fails(self) -> None:
        self.write_sparkle(None, "2.10.0")
        self.assertTrue(any("no artifactPins.sparkle" in e for e in module.validate(self.root)))
        self.write_sparkle("2.10.0", None)
        self.assertTrue(any("has no sparkle pin" in e for e in module.validate(self.root)))

    def test_without_sparkle_there_is_nothing_to_match(self) -> None:
        self.write_sparkle(None, None)
        self.assertEqual(module.validate(self.root), [])

    def test_the_repository_sparkle_pins_agree(self) -> None:
        root = SCRIPT.parent.parent
        manifest = json.loads((root / "config/toolchain.json").read_text(encoding="utf-8"))
        self.assertEqual(module.sparkle_pin_errors(root, manifest), [])

    def bump_checkout(self, sha: str, version: str) -> None:
        """What a Dependabot action bump does: the workflow SHA and comment move, the manifest does not."""
        path = self.root / ".github/workflows/ci.yml"
        path.write_text(path.read_text().replace(f"actions/checkout@{self.sha} # v4", f"actions/checkout@{sha} # {version}"))

    def test_dependabot_bump_fails_with_the_sync_command_until_synced(self) -> None:
        new = "c" * 40
        self.bump_checkout(new, "v5.0.1")
        errors = module.validate(self.root)
        self.assertTrue(any("SHA differs" in e and "--sync-actions" in e for e in errors), errors)
        changes, sync_errors = module.sync_actions(self.root)
        self.assertEqual(sync_errors, [])
        self.assertEqual(len(changes), 1)
        manifest = json.loads((self.root / "config/toolchain.json").read_text())
        self.assertEqual(manifest["actions"]["actions/checkout"], {"version": "v5.0.1", "sha": new})
        self.assertEqual(manifest["actions"]["actions/upload-artifact"], {"version": "v4", "sha": self.sha})
        self.assertEqual(module.validate(self.root), [])
        self.assertEqual(module.sync_actions(self.root), ([], []))

    def test_sync_refuses_inconsistent_or_mutable_pins_and_writes_nothing(self) -> None:
        before = (self.root / "config/toolchain.json").read_text()
        path = self.root / ".github/workflows/ci.yml"
        path.write_text(path.read_text() + f"      - uses: actions/checkout@{'d' * 40} # v5\n")
        changes, errors = module.sync_actions(self.root)
        self.assertTrue(any("inconsistently" in e for e in errors), errors)
        path.write_text(path.read_text().replace(f"actions/checkout@{'d' * 40} # v5", "actions/checkout@v5"))
        changes, errors = module.sync_actions(self.root)
        self.assertTrue(any("not a full SHA" in e for e in errors), errors)
        self.assertEqual((self.root / "config/toolchain.json").read_text(), before)
        # A `- uses:` step (no `name:` first) is held to the same pin contract.
        self.assertTrue(any("not pinned to a full SHA" in e for e in module.validate(self.root)))

    def test_hashed_python_requirements_match_toolchain_and_workflows(self) -> None:
        self.write_toolchain(
            {"actions/checkout": {"version": "v4", "sha": self.sha},
             "actions/upload-artifact": {"version": "v4", "sha": self.sha}},
            native={
                "numpy": {"version": "2.4.6", "versionCommand": ["python3", "-c", "pass"]},
                "pytest": {"version": "9.1.1", "versionCommand": ["python3", "-c", "pass"]},
                "pytest-xdist": {"version": "3.8.0", "versionCommand": ["python3", "-c", "pass"]},
            },
        )
        req_path = self.root / module.CI_PYTHON_REQUIREMENTS
        digest = "a" * 64
        valid_reqs = (
            f"numpy==2.4.6 \\\n    --hash=sha256:{digest}\n"
            f"pytest==9.1.1 \\\n    --hash=sha256:{digest}\n"
            f"pytest-xdist==3.8.0 \\\n    --hash=sha256:{digest}\n"
        )
        req_path.write_text(valid_reqs, encoding="utf-8")
        action_dir = self.root / ".github/actions/native-toolchain"
        action_dir.mkdir(parents=True, exist_ok=True)
        action_path = action_dir / "action.yml"
        action_path.write_text(
            "runs:\n  steps:\n    - run: python3 -m pip install --require-hashes -r config/ci-python-requirements.txt\n",
            encoding="utf-8",
        )
        self.assertEqual(module.validate(self.root), [])

        # Missing hash fails.
        req_path.write_text("numpy==2.4.6\npytest==9.1.1\npytest-xdist==3.8.0\n", encoding="utf-8")
        self.assertTrue(any("no --hash=sha256 entry" in e for e in module.validate(self.root)))

        # Version drift against config/toolchain.json fails.
        req_path.write_text(valid_reqs.replace("numpy==2.4.6", "numpy==2.4.5"), encoding="utf-8")
        self.assertTrue(any("numpy is 2.4.5" in e for e in module.validate(self.root)))

        # Unhashed pip install in an action or workflow fails.
        req_path.write_text(valid_reqs, encoding="utf-8")
        action_path.write_text(
            "runs:\n  steps:\n    - run: python3 -m pip install numpy==2.4.6\n",
            encoding="utf-8",
        )
        self.assertTrue(any("must use --require-hashes" in e for e in module.validate(self.root)))

    def test_the_repository_python_requirements_agree(self) -> None:
        root = SCRIPT.parent.parent
        manifest = json.loads((root / "config/toolchain.json").read_text(encoding="utf-8"))
        self.assertEqual(module.python_requirements_errors(root, manifest), [])


class ReleaseCredentialHygieneTests(unittest.TestCase):
    """Execute real workflow blocks with dummy bytes; never call Apple/ASC tools.

    Only home paths and the platform-specific plist executable are substituted.
    Permission checks run before chmod/import and after copies, not just at the end.
    """

    ROOT = SCRIPT.parent.parent
    SETUP_MAC = "Setup signing keychain"
    SETUP_KEY = "Write App Store Connect API key file"
    SETUP_IOS = "Import signing assets"
    STUBS = r'''
assert_private() {
  "$CREDENTIAL_TEST_PYTHON" -c 'import os,pathlib,stat; root=pathlib.Path(os.environ["CREDENTIAL_TEST_ROOT"]); files=[p for p in root.rglob("*") if p.is_file() and p.suffix in (".p8",".p12",".mobileprovision",".keychain-db")]; assert all(stat.S_IMODE(p.stat().st_mode)==0o600 for p in files), "credential permissions"'
}
security() {
  assert_private || return 99
  case "$1" in
    create-keychain) : > "${@: -1}" ;;
    delete-keychain)
      [ "$FAIL_STAGE" != cleanup ] || return 57
      command rm -f "${@: -1}"; return ;;
    import)
      # Which file each import read and whether its private key stays non-extractable (-x).
      case " $* " in *" -x "*) extractable=non-extractable ;; *) extractable=extractable ;; esac
      printf '%s %s\n' "${2##*/}" "$extractable" >> "$CREDENTIAL_TEST_ROOT/security-imports.log"
      if [ "$FAIL_STAGE" = terminate ]; then kill -TERM "$$"; fi
      if [ "$FAIL_STAGE" = installer-import ] && [[ " $* " == *installer-cert.p12* ]]; then return 41; fi ;;
    find-identity)
      printf '%s\n' '1) FIXTURE "Developer ID Application: Fixture"'
      [ "$FAIL_STAGE" = no-installer-identity ] || printf '%s\n' '2) FIXTURE2 "Developer ID Installer: Fixture (FIXTURE123)"' ;;
    cms) printf '%s\n' '<plist><dict/></plist>' ;;
    list-keychain|list-keychains|set-keychain-settings|unlock-keychain|set-key-partition-list) : ;;
    *) return 98 ;;
  esac
  [ "$FAIL_STAGE" != "$1" ] || return 41
}
base64() {
  assert_private || return 99
  if [ "$FAIL_STAGE" = decode ]; then printf 'partial'; return 41; fi
  "$CREDENTIAL_TEST_PYTHON" -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.stdin.buffer.read(),validate=False))'
}
chmod() {
  assert_private || return 99
  [ "$FAIL_STAGE" != chmod ] || return 41
  command chmod "$@"
}
cp() {
  assert_private || return 99
  command cp "$@" || return
  assert_private || return 99
  case "$1:$FAIL_STAGE" in
    *.mobileprovision:profile-copy|*.p8:key-copy) return 41 ;;
  esac
}
fixture_plistbuddy() { printf '%s\n' 'AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE'; }
openssl() { printf '%s\n' 'fixture-random-password'; }
uuidgen() { printf '%s\n' 'fixture-random-password'; }
'''

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="vocello-credential-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.runner = self.root / "runner with spaces"
        self.runner.mkdir()
        self.user_root = self.root / "isolated user"
        self.user_root.mkdir()
        self.env_file = self.root / "github-env"
        self.env_file.touch()
        encoded = base64.b64encode(b"fixture-only-not-a-real-credential").decode()
        self.env = {
            "PATH": os.environ["PATH"], "RUNNER_TEMP": str(self.runner),
            "GITHUB_ENV": str(self.env_file), "CREDENTIAL_TEST_ROOT": str(self.root),
            "CREDENTIAL_TEST_HOME": str(self.user_root), "CREDENTIAL_TEST_PYTHON": sys.executable,
            "CERT_BASE64": encoded, "CERT_PASSWORD": "fixture-password",
            "INSTALLER_CERT_BASE64": encoded, "INSTALLER_CERT_PASSWORD": "fixture-installer-password",
            "IOS_DIST_CERT_P12": encoded, "IOS_DIST_CERT_PASSWORD": "fixture-password",
            "IOS_PROVISION_PROFILE": encoded, "ASC_API_KEY_P8": encoded,
            "APPLE_API_KEY_ID": "FIXTURE123", "ASC_API_KEY_ID": "FIXTURE123",
            "NOTARY_KEY_P8": "-----BEGIN PRIVATE KEY-----\nfixture-only-invalid-key\n",
            "FAIL_STAGE": "",
        }

    def block(self, name):
        workflow = (self.ROOT / ".github/workflows/release.yml").read_text()
        step = workflow.split("      - name: " + name + "\n", 1)[1]
        step = step.split("\n      - name:", 1)[0]
        run = step.split("        run: |\n", 1)[1]
        lines = []
        for line in run.splitlines():
            if line.strip() and not line.startswith("          "):
                break
            lines.append(line)
        return textwrap.dedent("\n".join(lines))

    def run_block(self, name, failure="", mutation=None):
        body = self.block(name)
        if mutation:
            body = mutation(body)
        # Do not repurpose HOME or touch real home/Keychain state.
        body = body.replace("$HOME", "${CREDENTIAL_TEST_HOME}").replace("~/", '"${CREDENTIAL_TEST_HOME}"/')
        body = body.replace("/usr/libexec/PlistBuddy", "fixture_plistbuddy")
        self.assertNotIn("${{", body)
        self.assertNotIn("$HOME", body)
        env = self.env | {"FAIL_STAGE": failure}
        result = subprocess.run(["bash", "-euo", "pipefail", "-c", self.STUBS + "\n" + body],
                                cwd=self.root, env=env, capture_output=True, text=True, timeout=15)
        for secret in ("fixture-password", "fixture-installer-password", "fixture-random-password",
                       "fixture-only-not-a-real-credential", self.env["CERT_BASE64"]):
            self.assertNotIn(secret, result.stdout + result.stderr)
        # Mimic GitHub's next-step environment; partial setup registrations survive.
        for line in self.env_file.read_text().splitlines():
            key, value = line.split("=", 1)
            self.env[key] = value
        return result

    def credentials(self):
        return [p for p in self.root.rglob("*") if p.is_file()
                and p.suffix in (".p8", ".p12", ".mobileprovision", ".keychain-db")]

    def test_gitignore_blocks_credentials_but_keeps_documented_examples(self):
        (self.root / ".gitignore").write_text((self.ROOT / ".gitignore").read_text())
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        blocked = ["key.p8", "nested/key.p12", "key.pfx", "secret.key", "private.pem",
                   "signing.keychain-db", "signing.keychain", "app.mobileprovision", "app.provisionprofile",
                   ".env", ".env.local", "nested/.env.production", ".asc/config.json",
                   ".appstoreconnect/private_keys/key.p8", "id_rsa", "nested/id_ed25519"]
        allowed = [".env.example", "nested/.env.sample", "Tests/Fixtures/VocelloExports.storekit",
                   "Sources/iOS/Commerce/IOSStoreKitClient.swift", "config/public-product-facts.json"]
        r = subprocess.run(["git", "-c", "core.excludesFile=/dev/null", "check-ignore", "--stdin"],
                           cwd=self.root, input="\n".join(blocked + allowed), capture_output=True, text=True)
        self.assertEqual(set(r.stdout.splitlines()), set(blocked))

    def test_permissions_and_success_cleanup_on_both_platforms(self):
        for name in (self.SETUP_MAC, self.SETUP_KEY):
            r = self.run_block(name)
            self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.credentials()), 2)  # keychain + notary key, no decoded P12
        # Both identities reach release.sh through the next steps' environment.
        self.assertEqual(self.env["QWENVOICE_SIGNING_IDENTITY"], "Developer ID Application: Fixture")
        self.assertEqual(self.env["APPLE_DEV_ID_INSTALLER"], "Developer ID Installer: Fixture (FIXTURE123)")
        self.assertEqual(self.run_block("Cleanup signing material").returncode, 0)
        self.assertFalse(self.credentials())
        r = self.run_block(self.SETUP_IOS)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.credentials()), 4)  # keychain + profile + two key copies
        self.assertEqual(self.run_block("Cleanup iOS signing material").returncode, 0)
        self.assertFalse(self.credentials())
        self.assertEqual(self.run_block("Cleanup iOS signing material").returncode, 0)

    def test_macos_signing_keys_are_imported_non_extractable(self):
        r = self.run_block(self.SETUP_MAC)
        self.assertEqual(r.returncode, 0, r.stderr)
        # The Developer ID Application and Installer identities, each with a non-extractable key.
        self.assertEqual((self.root / "security-imports.log").read_text().splitlines(),
                         ["cert.p12 non-extractable", "installer-cert.p12 non-extractable"])
        self.assertEqual(self.run_block("Cleanup signing material").returncode, 0)
        self.assertFalse(self.credentials())

    def test_early_failures_and_termination_remove_partial_material(self):
        cases = [(self.SETUP_MAC, x) for x in ("decode", "create-keychain", "import", "installer-import",
                                               "set-key-partition-list", "terminate")]
        cases += [(self.SETUP_KEY, "chmod")]
        cases += [(self.SETUP_IOS, x) for x in ("create-keychain", "decode", "import", "profile-copy", "chmod", "key-copy", "terminate")]
        for name, failure in cases:
            with self.subTest(step=name, failure=failure):
                r = self.run_block(name, failure)
                self.assertEqual(r.returncode, 143 if failure == "terminate" else 41, r.stderr)
                self.assertFalse(self.credentials(), str(self.credentials()))

    def test_a_missing_installer_identity_fails_and_removes_the_keychain(self):
        r = self.run_block(self.SETUP_MAC, "no-installer-identity")
        self.assertEqual(r.returncode, 1, r.stderr)
        self.assertIn("No 'Developer ID Installer' identity", r.stdout + r.stderr)
        self.assertFalse(self.credentials(), str(self.credentials()))
        self.assertNotIn("APPLE_DEV_ID_INSTALLER", self.env)

    def test_existing_files_are_not_overwritten_or_deleted(self):
        cases = [(self.SETUP_MAC, self.runner / "cert.p12"),
                 (self.SETUP_MAC, self.runner / "installer-cert.p12"),
                 (self.SETUP_KEY, self.runner / "AuthKey_FIXTURE123.p8"),
                 (self.SETUP_IOS, self.user_root / ".appstoreconnect/private_keys/AuthKey_FIXTURE123.p8"),
                 (self.SETUP_IOS, self.user_root / "Library/MobileDevice/Provisioning Profiles/AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE.mobileprovision")]
        for name, path in cases:
            with self.subTest(step=name, path=path.name):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b"existing-owner")
                path.chmod(0o600)
                r = self.run_block(name)
                self.assertNotEqual(r.returncode, 0)
                self.assertEqual(path.read_bytes(), b"existing-owner")
                self.assertEqual(self.credentials(), [path])
                path.unlink()

    def test_cleanup_failure_does_not_skip_remaining_credentials(self):
        self.assertEqual(self.run_block(self.SETUP_IOS).returncode, 0)
        self.assertEqual(self.run_block("Cleanup iOS signing material", "cleanup").returncode, 1)
        self.assertEqual([p.suffix for p in self.credentials()], [".keychain-db"])
        self.assertEqual(self.run_block("Cleanup iOS signing material").returncode, 0)
        self.assertFalse(self.credentials())

    def test_invalid_key_content_and_missing_environment_file_fail_cleanly(self):
        self.env["NOTARY_KEY_P8"] = "invalid-fixture-key"
        self.assertEqual(self.run_block(self.SETUP_KEY).returncode, 1)
        self.assertFalse(self.credentials())
        self.env["GITHUB_ENV"] = str(self.root / "missing-parent" / "env")
        for name in (self.SETUP_MAC, self.SETUP_KEY, self.SETUP_IOS):
            with self.subTest(step=name):
                self.assertNotEqual(self.run_block(name).returncode, 0)
                self.assertFalse(self.credentials())

    def test_cleanup_steps_are_safe_without_prior_setup(self):
        for name in ("Cleanup signing material", "Cleanup iOS signing material"):
            self.assertEqual(self.run_block(name).returncode, 0)
            self.assertFalse(self.credentials())

    def test_missing_restrictions_and_traps_are_detected(self):
        r = self.run_block(self.SETUP_KEY, mutation=lambda s: s.replace("umask 077", "umask 022"))
        self.assertEqual(r.returncode, 99)  # permission check before chmod
        self.assertFalse(self.credentials())
        r = self.run_block(self.SETUP_KEY, "chmod", mutation=lambda s: s.replace("trap cleanup_setup EXIT", "trap - EXIT"))
        self.assertEqual(r.returncode, 41)
        self.assertEqual(len(self.credentials()), 1)  # deliberate-negative fixture
        self.assertEqual(self.run_block("Cleanup signing material").returncode, 0)
        self.assertFalse(self.credentials())


if __name__ == "__main__":
    unittest.main()
