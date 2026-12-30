from __future__ import annotations

import importlib.util
import hashlib
import plistlib
import sys
import tempfile
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any
from unittest import mock


SCRIPTS = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "verify_ios_release_artifacts", SCRIPTS / "verify_ios_release_artifacts.py"
)
assert SPEC and SPEC.loader
module = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = module
SPEC.loader.exec_module(module)


class IOSReleaseArtifactVerificationTests(unittest.TestCase):
    TEAM = "ABCDE12345"
    PREFIX = "ABCDE12345"
    BUNDLE = "com.patricedery.vocello"
    GROUP = "group.com.patricedery.vocello.shared"
    LEAF_CERTIFICATE = b"fixture-signing-leaf"
    PRIVACY_DIGEST = "1" * 64
    ATTRIBUTION_DIGEST = "2" * 64

    def setUp(self) -> None:
        self.expected = module.ExpectedIOSIdentity(
            bundle_identifier=self.BUNDLE,
            marketing_version="2.1.0",
            build_number="18",
            application_groups=(self.GROUP,),
            increased_memory_limit=True,
            privacy_manifest_sha256=self.PRIVACY_DIGEST,
            attribution_manifest_sha256=self.ATTRIBUTION_DIGEST,
        )
        self.info = {
            "CFBundleIdentifier": self.BUNDLE,
            "CFBundleShortVersionString": "2.1.0",
            "CFBundleVersion": "18",
            "CFBundlePackageType": "APPL",
            "CFBundleSupportedPlatforms": ["iPhoneOS"],
            "UIRequiredDeviceCapabilities": ["arm64", "iphone-performance-gaming-tier"],
            "LSSupportsGameMode": False,
        }
        self.entitlements = {
            "application-identifier": f"{self.PREFIX}.{self.BUNDLE}",
            "com.apple.developer.team-identifier": self.TEAM,
            "com.apple.security.application-groups": [self.GROUP],
            "com.apple.developer.kernel.increased-memory-limit": True,
        }
        self.profile = {
            "TeamIdentifier": [self.TEAM],
            "ApplicationIdentifierPrefix": [self.PREFIX],
            "DeveloperCertificates": [self.LEAF_CERTIFICATE],
            "ExpirationDate": datetime.now(timezone.utc) + timedelta(days=365),
            "Entitlements": {
                "application-identifier": f"{self.PREFIX}.{self.BUNDLE}",
                "com.apple.security.application-groups": [self.GROUP],
                "com.apple.developer.kernel.increased-memory-limit": True,
            },
        }

    def snapshot(self, **overrides: object) -> Any:
        arguments = {
            "label": "archive",
            "info": self.info,
            "entitlements": self.entitlements,
            "profile": self.profile,
            "authorities": ["Apple Development: Fixture"],
            "signing_leaf_certificate": self.LEAF_CERTIFICATE,
            "signing_certificate_trust_verified": True,
            "architectures": ["arm64"],
            "macho_uuids": ["AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"],
            "expected": self.expected,
            "expected_team_id": self.TEAM,
            "require_app_store_distribution": False,
            "executable_sha256": "a" * 64,
            "signature_normalized_executable_sha256": "c" * 64,
            "bundle_sha256": "b" * 64,
            "privacy_manifest_sha256": self.PRIVACY_DIGEST,
            "attribution_manifest_sha256": self.ATTRIBUTION_DIGEST,
        }
        arguments.update(overrides)
        return module.validate_bundle_contract(**arguments)

    def test_expected_identity_resolves_from_the_live_project(self) -> None:
        # Regression: version identity moved to project-scope settings in 2.2.1 and
        # the release-lane verifier (which regex-parses project.yml rather than
        # xcodebuild output) only looked at the target block, failing the v2.2.1
        # ipa-verification step on CI. Bind the verifier to the real tree so a
        # settings-layout change breaks here, before a tag freezes it.
        identity = module.load_expected_identity()
        self.assertEqual(identity.bundle_identifier, "com.patricedery.vocello")
        self.assertRegex(identity.marketing_version, r"^\d+\.\d+\.\d+$")
        self.assertRegex(identity.build_number, r"^\d+$")

    def test_valid_distribution_bundle_passes_without_exposing_team(self) -> None:
        snapshot = self.snapshot(
            label="export",
            authorities=["Apple Distribution: Fixture"],
            require_app_store_distribution=True,
        )
        self.assertTrue(snapshot.signature_verified)
        self.assertTrue(snapshot.signing_certificate_trust_verified)
        self.assertTrue(snapshot.distribution_authority_verified)
        self.assertTrue(snapshot.provisioning_profile_verified)
        self.assertTrue(snapshot.signer_profile_certificate_match)
        self.assertNotIn(self.TEAM, str(snapshot.public_dict()))

    def test_bundle_version_and_build_must_match_project(self) -> None:
        info = dict(self.info, CFBundleShortVersionString="2.2.0")
        with self.assertRaisesRegex(module.VerificationError, "identity"):
            self.snapshot(info=info)

    def test_only_arm64_is_accepted(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "exactly arm64"):
            self.snapshot(architectures=["arm64", "x86_64"])

    def test_device_capabilities_must_match_the_runtime_hardware_floor(self) -> None:
        for capabilities in [
            ["arm64"],
            ["iphone-performance-gaming-tier"],
            ["arm64", "gps", "iphone-performance-gaming-tier"],
        ]:
            with self.subTest(capabilities=capabilities):
                info = dict(self.info, UIRequiredDeviceCapabilities=capabilities)
                with self.assertRaisesRegex(module.VerificationError, "device capabilities"):
                    self.snapshot(info=info)

    def test_internal_probe_is_refused_even_with_original_capabilities(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "internal hardware probe"):
            self.snapshot(info=dict(self.info, VocelloInternalPhoneProbe="iPhone15,4"))
        self.assertTrue(any(pattern.search("VocelloInternalPhoneProbe")
                            for pattern in module.PROHIBITED_RELEASE_STRING_PATTERNS))

    def test_the_bundle_must_opt_out_of_game_mode(self) -> None:
        missing = {key: value for key, value in self.info.items() if key != "LSSupportsGameMode"}
        for info in [missing, dict(self.info, LSSupportsGameMode=True)]:
            with self.subTest(gameMode=info.get("LSSupportsGameMode")):
                with self.assertRaisesRegex(module.VerificationError, "Game Mode"):
                    self.snapshot(info=info)

    def test_file_sharing_must_not_be_enabled_in_info_plist(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "UIFileSharingEnabled"):
            self.snapshot(info=dict(self.info, UIFileSharingEnabled=True))

    def test_archive_and_export_device_capabilities_must_match(self) -> None:
        archived = self.snapshot()
        exported = replace(
            archived,
            label="export",
            required_device_capabilities=("arm64",),
        )
        with self.assertRaisesRegex(module.VerificationError, "identities differ"):
            module.compare_archive_and_export(archived, exported)

    def test_debug_entitlement_is_rejected(self) -> None:
        entitlements = dict(self.entitlements, **{"get-task-allow": True})
        with self.assertRaisesRegex(module.VerificationError, "get-task-allow"):
            self.snapshot(
                label="export",
                entitlements=entitlements,
                authorities=["Apple Distribution: Fixture"],
                require_app_store_distribution=True,
            )

    def test_development_signed_archive_is_valid_and_may_allow_debugging(self) -> None:
        entitlements = dict(self.entitlements, **{"get-task-allow": True})
        profile: dict[str, Any] = {**self.profile, "ProvisionedDevices": ["fixture-device"]}
        profile["Entitlements"] = dict(self.profile["Entitlements"], **{"get-task-allow": True})
        snapshot = self.snapshot(entitlements=entitlements, profile=profile)
        self.assertTrue(snapshot.signing_authority_verified)
        self.assertFalse(snapshot.distribution_authority_verified)
        self.assertTrue(snapshot.get_task_allow)

    def test_wrong_or_ad_hoc_profile_is_rejected(self) -> None:
        wrong_team = dict(self.profile, TeamIdentifier=["ZZZZZ99999"])
        with self.assertRaisesRegex(module.VerificationError, "provisioning team"):
            self.snapshot(profile=wrong_team)
        ad_hoc = dict(self.profile, ProvisionedDevices=["fixture-device"])
        with self.assertRaisesRegex(module.VerificationError, "App Store distribution"):
            self.snapshot(
                label="export",
                profile=ad_hoc,
                authorities=["Apple Distribution: Fixture"],
                require_app_store_distribution=True,
            )

    def test_profile_must_authorize_app_group_and_memory_capability(self) -> None:
        profile = dict(self.profile)
        profile["Entitlements"] = dict(self.profile["Entitlements"], **{
            "com.apple.security.application-groups": [],
        })
        with self.assertRaisesRegex(module.VerificationError, "App Groups"):
            self.snapshot(profile=profile)

    def test_distribution_authority_is_required(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "Apple Distribution"):
            self.snapshot(label="export", require_app_store_distribution=True)
        with self.assertRaisesRegex(module.VerificationError, "Apple development or distribution"):
            self.snapshot(authorities=["Fixture Signing: Invalid"])

    def test_signing_leaf_must_be_authorized_by_profile(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "not authorized"):
            self.snapshot(signing_leaf_certificate=b"unlisted-certificate")
        with self.assertRaisesRegex(module.VerificationError, "trust evaluation"):
            self.snapshot(signing_certificate_trust_verified=False)

    def test_app_identifier_prefix_may_differ_from_team_identifier(self) -> None:
        prefix = "ZYXWV98765"
        entitlements = dict(self.entitlements, **{
            "application-identifier": f"{prefix}.{self.BUNDLE}",
        })
        profile: dict[str, Any] = {**self.profile, "ApplicationIdentifierPrefix": [prefix]}
        profile["Entitlements"] = dict(self.profile["Entitlements"], **{
            "application-identifier": f"{prefix}.{self.BUNDLE}",
        })
        snapshot = self.snapshot(entitlements=entitlements, profile=profile)
        self.assertTrue(snapshot.application_identifier_verified)

        mismatched: dict[str, Any] = dict(profile)
        mismatched["Entitlements"] = dict(profile["Entitlements"], **{
            "application-identifier": f"{self.TEAM}.{self.BUNDLE}",
        })
        with self.assertRaisesRegex(module.VerificationError, "application identifier"):
            self.snapshot(entitlements=entitlements, profile=mismatched)

    def test_archive_and_export_uuid_identity_must_match(self) -> None:
        archived = self.snapshot()
        exported = replace(
            archived,
            label="export",
            macho_uuids=("11111111-2222-3333-4444-555555555555",),
        )
        with self.assertRaisesRegex(module.VerificationError, "identities differ"):
            module.compare_archive_and_export(archived, exported)

    def test_archive_and_export_may_have_different_signed_bytes_but_not_different_code(self) -> None:
        archived = self.snapshot()
        exported = replace(
            archived,
            label="export",
            executable_sha256="d" * 64,
            distribution_authority_verified=True,
        )
        module.compare_archive_and_export(archived, exported)

        changed_code = replace(exported, signature_normalized_executable_sha256="e" * 64)
        with self.assertRaisesRegex(module.VerificationError, "identities differ"):
            module.compare_archive_and_export(archived, changed_code)

    def test_privacy_manifest_must_match_source_contract(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "privacy manifest differs"):
            self.snapshot(privacy_manifest_sha256="f" * 64)

    def test_attribution_manifest_must_match_source_contract(self) -> None:
        with self.assertRaisesRegex(module.VerificationError, "attribution manifest differs"):
            self.snapshot(attribution_manifest_sha256="f" * 64)

    def test_root_privacy_manifest_is_required_and_semantically_hashed(self) -> None:
        payload = {
            "NSPrivacyTracking": False,
            "NSPrivacyTrackingDomains": [],
            "NSPrivacyCollectedDataTypes": [],
            "NSPrivacyAccessedAPITypes": [{
                "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
                "NSPrivacyAccessedAPITypeReasons": ["CA92.1"],
            }],
        }
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Fixture.app"
            app.mkdir()
            with self.assertRaisesRegex(module.VerificationError, "exactly one root"):
                module._root_privacy_manifest_digest(app, "archive")
            (app / "PrivacyInfo.xcprivacy").write_bytes(module.plistlib.dumps(payload))
            self.assertEqual(
                module._root_privacy_manifest_digest(app, "archive"),
                module._canonical_plist_digest(payload),
            )
            (app / "PrivacyInfo.xcprivacy").write_bytes(module.plistlib.dumps({"NSPrivacyTracking": True}))
            with self.assertRaisesRegex(module.VerificationError, "disable tracking"):
                module._root_privacy_manifest_digest(app, "archive")

    def test_root_attribution_manifest_is_required_and_complete(self) -> None:
        payload = {
            "schemaVersion": 1,
            "components": [{"id": "fixture"}],
            "modelArtifacts": [{"id": "model"}],
            "licenses": [{"id": "MIT"}],
        }
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Fixture.app"
            app.mkdir()
            with self.assertRaisesRegex(module.VerificationError, "exactly one root"):
                module._root_attribution_manifest_digest(app, "archive")
            manifest = app / "third_party_attributions.json"
            manifest.write_text(module.json.dumps(payload), encoding="utf-8")
            self.assertEqual(module._root_attribution_manifest_digest(app, "archive"), module._sha256(manifest))
            manifest.write_text(module.json.dumps({"schemaVersion": 1}), encoding="utf-8")
            with self.assertRaisesRegex(module.VerificationError, "incomplete"):
                module._root_attribution_manifest_digest(app, "archive")

    def test_signature_normalized_digest_removes_signature_from_a_copy(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / "Vocello"
            executable.write_bytes(b"CODE|SIGNATURE-A")

            def remove_signature(arguments: list[str]) -> tuple[bytes, bytes]:
                self.assertIn("--remove-signature", arguments)
                copied = Path(arguments[-1])
                copied.write_bytes(copied.read_bytes().split(b"|SIGNATURE", 1)[0])
                return b"", b""

            with mock.patch.object(module, "_run_bytes", side_effect=remove_signature):
                digest = module._signature_normalized_executable_digest(executable)
            self.assertEqual(digest, hashlib.sha256(b"CODE").hexdigest())
            self.assertEqual(executable.read_bytes(), b"CODE|SIGNATURE-A")

    def test_signing_leaf_is_returned_only_after_local_code_signing_trust_passes(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Fixture.app"
            app.mkdir()
            observed_verification: list[str] = []

            def trusted_run(arguments: list[str]) -> tuple[bytes, bytes]:
                extraction = next(
                    (value for value in arguments if value.startswith("--extract-certificates=")), None
                )
                if extraction is not None:
                    prefix = Path(extraction.partition("=")[2])
                    Path(f"{prefix}0").write_bytes(self.LEAF_CERTIFICATE)
                    Path(f"{prefix}1").write_bytes(b"fixture-intermediate")
                elif "verify-cert" in arguments:
                    observed_verification.extend(arguments)
                return b"", b""

            with mock.patch.object(module, "_run_bytes", side_effect=trusted_run):
                leaf = module._trusted_signing_leaf_certificate(app)
            self.assertEqual(leaf, self.LEAF_CERTIFICATE)
            self.assertIn("codeSign", observed_verification)
            self.assertIn("-L", observed_verification)
            self.assertEqual(observed_verification.count("-c"), 2)

            def untrusted_run(arguments: list[str]) -> tuple[bytes, bytes]:
                extraction = next(
                    (value for value in arguments if value.startswith("--extract-certificates=")), None
                )
                if extraction is not None:
                    prefix = Path(extraction.partition("=")[2])
                    Path(f"{prefix}0").write_bytes(self.LEAF_CERTIFICATE)
                    return b"", b""
                raise module.VerificationError("certificate trust failed")

            with mock.patch.object(module, "_run_bytes", side_effect=untrusted_run):
                with self.assertRaisesRegex(module.VerificationError, "trust failed"):
                    module._trusted_signing_leaf_certificate(app)

    def test_repository_expected_identity_matches_capability_contract(self) -> None:
        expected = module.load_expected_identity(SCRIPTS.parent)
        self.assertEqual(expected.bundle_identifier, self.BUNDLE)
        self.assertEqual(expected.application_groups, (self.GROUP,))
        self.assertRegex(expected.privacy_manifest_sha256, r"^[0-9a-f]{64}$")

    @staticmethod
    def add_shader_bundles(app: Path) -> None:
        for name in module.SHADER_BUNDLES:
            (app / name).mkdir()
            (app / name / "default.metallib").write_bytes(b"MTLBfixture")

    def test_release_bundle_hygiene_accepts_only_expected_macho_locations(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Vocello.app"
            frameworks = app / "Frameworks"
            frameworks.mkdir(parents=True)
            (app / "Vocello").write_bytes(b"\xcf\xfa\xed\xfe" + b"release")
            (frameworks / "libswiftCore.dylib").write_bytes(b"\xcf\xfa\xed\xfe" + b"swift")
            self.add_shader_bundles(app)

            def tool(arguments: list[str]) -> tuple[bytes, bytes]:
                if arguments[0] == "/usr/bin/strings":
                    return b"Vocello release\n", b""
                if arguments[0] == "/usr/bin/nm":
                    return b"                 U _$s10Foundation\n", b""
                self.fail(f"unexpected tool: {arguments}")

            with mock.patch.object(module, "_run_bytes", side_effect=tool):
                result = module._validate_bundle_hygiene(app, "export", "Vocello")
            self.assertTrue(result["verified"])
            self.assertEqual(result["machOCount"], 2)

    def test_release_bundle_hygiene_rejects_scripts_and_unexpected_executables(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Vocello.app"
            app.mkdir()
            (app / "Vocello").write_bytes(b"\xcf\xfa\xed\xfe" + b"release")
            self.add_shader_bundles(app)
            (app / "payload.py").write_text("print('unexpected')", encoding="utf-8")
            with mock.patch.object(module, "_run_bytes", return_value=(b"", b"")):
                with self.assertRaisesRegex(module.VerificationError, "script content"):
                    module._validate_bundle_hygiene(app, "export", "Vocello")

            (app / "payload.py").unlink()
            # The runtime prefers a library named vocello_metal4 to the checked one.
            for leaked, reason in (
                (app / "TalkerKernels.metal", "raw Metal shader sources"),
                (app / "VocelloExactShaders.bundle" / "steel" / "gemm.h", "raw Metal shader sources"),
                (app / "default.metallib", "unexpected Metal library"),
                (app / "VocelloMetal4Shaders.bundle" / "vocello_metal4.metallib", "unexpected Metal library"),
            ):
                leaked.parent.mkdir(exist_ok=True)
                leaked.write_text("kernel void leak() {}", encoding="utf-8")
                with self.subTest(leaked=leaked.name), mock.patch.object(module, "_run_bytes", return_value=(b"", b"")):
                    with self.assertRaisesRegex(module.VerificationError, reason):
                        module._validate_bundle_hygiene(app, "export", "Vocello")
                leaked.unlink()

            (app / "helper").write_bytes(b"\xcf\xfa\xed\xfe" + b"helper")
            with mock.patch.object(module, "_run_bytes", return_value=(b"", b"")):
                with self.assertRaisesRegex(module.VerificationError, "unexpected executable"):
                    module._validate_bundle_hygiene(app, "export", "Vocello")

            (app / "helper").unlink()
            # Each library is scanned, and none may be missing or empty.
            self.assertEqual(len(module.SHADER_BUNDLES), 3)
            leaked_path = str(Path("/").joinpath("Users", "builder", "Shaders", "TalkerKernels.metal")).encode()
            for name in module.SHADER_BUNDLES:
                library = app / name / "default.metallib"

                def leaky(arguments: list[str], library: Path = library) -> tuple[bytes, bytes]:
                    return (leaked_path + b"\n" if arguments[-1] == str(library) else b""), b""

                with self.subTest(bundle=name), mock.patch.object(module, "_run_bytes", side_effect=leaky):
                    with self.assertRaisesRegex(module.VerificationError, rf"{name}/default\.metallib.*prohibited"):
                        module._validate_bundle_hygiene(app, "export", "Vocello")
                for contents in (b"", None):
                    library.unlink()
                    if contents is not None:
                        library.write_bytes(contents)
                    with self.subTest(bundle=name, contents=contents), \
                            mock.patch.object(module, "_run_bytes", return_value=(b"", b"")):
                        with self.assertRaisesRegex(module.VerificationError, rf"AOT Metal 4 shader library \({name}"):
                            module._validate_bundle_hygiene(app, "export", "Vocello")
                library.write_bytes(b"MTLBfixture")
            with mock.patch.object(module, "_run_bytes", return_value=(b"", b"")):
                self.assertTrue(module._validate_bundle_hygiene(app, "export", "Vocello")["verified"])

    def test_release_string_and_dynamic_loading_scans_fail_closed(self) -> None:
        for leaked in [
            str(Path("/").joinpath("Users", "operator", "private.wav")),
            "/private/var/folders/fixture",
            "VOCELLO_INTERNAL_DIAGNOSTICS",
            "QVOICE_DEVICE_DIAGNOSTICS",
            "QVOICE_IOS_DEVICE_DIAGNOSTICS_SPEC",
            "QVOICE_IOS_MODEL_CATALOG_URL",
            "QVOICE_APP_SUPPORT_DIR",
            "QVOICE_TALKER_KV_QUANT",
            "QWENVOICE_DEBUG",
            "QWENVOICE_FAKE_MIC_WAV",
            "QWENVOICE_MARKING",
            "QWENVOICE_MIXED_PRECISION",
            "QWENVOICE_UIPERF_FRAME_PROBE",
            "QVOICE_IOS_FORCE_STARTUP_FAILURE_ONCE",
            "IOSDeviceDiagnosticsRunner",
            "IOSDeviceDiagnosticsRecorder",
            "IOSStartupReliabilityRunner",
            "IOSStartupReliabilityPlan",
            "debug_force_critical_once",
            "pullable-diagnostics-mirror",
            "vocello-bench-current-take",
            "vocello-ui-bench-seed",
        ]:
            with self.assertRaisesRegex(module.VerificationError, "prohibited release"):
                module._validate_release_strings(leaked, "export")
        # Legitimate Info.plist keys and module names use camelCase, never uppercase env prefixes.
        module._validate_release_strings(
            "QVoiceModelCatalogURL\nQVoiceSharedAppGroupIdentifier\nQwenVoiceCore\n",
            "export",
        )
        with self.assertRaisesRegex(module.VerificationError, r"dynamic-loading APIs \(_dlopen\)"):
            module._validate_undefined_symbols(["U _dlopen", "U _dlsym"], "export")
        # Lookups in images already loaded (metal-cpp's dlsym, MLX's dladdr) cannot load code.
        module._validate_undefined_symbols(["U _dlsym", "U _dladdr", "U _objc_msgSend"], "export")

    def test_third_party_framework_requires_valid_privacy_manifest(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            framework = Path(directory) / "Vendor.framework"
            framework.mkdir()
            (framework / "Info.plist").write_bytes(plistlib.dumps({
                "CFBundleIdentifier": "org.vendor.library",
            }))
            with self.assertRaisesRegex(module.VerificationError, "privacy manifest"):
                module._validate_framework_privacy_manifest(framework, "export")

            privacy = {
                "NSPrivacyTracking": False,
                "NSPrivacyTrackingDomains": [],
                "NSPrivacyCollectedDataTypes": [],
                "NSPrivacyAccessedAPITypes": [{
                    "NSPrivacyAccessedAPIType": "NSPrivacyAccessedAPICategoryUserDefaults",
                    "NSPrivacyAccessedAPITypeReasons": ["CA92.1"],
                }],
            }
            (framework / "PrivacyInfo.xcprivacy").write_bytes(plistlib.dumps(privacy))
            module._validate_framework_privacy_manifest(framework, "export")

    def test_dsym_must_exist_and_match_archived_executable_uuid(self) -> None:
        uuid = "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "Fixture.xcarchive"
            dwarf = archive / "dSYMs/Vocello.app.dSYM/Contents/Resources/DWARF/Vocello"
            dwarf.parent.mkdir(parents=True)
            dwarf.write_bytes(b"\xcf\xfa\xed\xfe")
            with mock.patch.object(module, "_macho_uuids", return_value=(uuid,)):
                module._validate_dsym_uuid_match(archive, "Vocello", (uuid,))
            with mock.patch.object(module, "_macho_uuids", return_value=("11111111-2222-3333-4444-555555555555",)):
                with self.assertRaisesRegex(module.VerificationError, "dSYM UUIDs"):
                    module._validate_dsym_uuid_match(archive, "Vocello", (uuid,))

    def test_owned_runtime_does_not_emit_raw_model_paths(self) -> None:
        for directory in (
            SCRIPTS.parent / "Packages/VocelloQwen3Core/Sources/VocelloQwen3Core",
            SCRIPTS.parent / "Packages/VocelloMetal4Core/Sources/VocelloMetal4Core",
        ):
            for swift_file in sorted(directory.glob("*.swift")):
                source = swift_file.read_text(encoding="utf-8")
                self.assertNotRegex(source, r'print\([^\n]*(modelDir|hubRepoDir|modelDirectory)\.path')


if __name__ == "__main__":
    unittest.main()
