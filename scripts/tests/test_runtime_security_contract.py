#!/usr/bin/env python3

import copy
import importlib.util
import re
import unittest
from datetime import date
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location(
    "runtime_security_contract", ROOT / "scripts/runtime_security_contract.py"
)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class RuntimeSecurityContractTests(unittest.TestCase):
    def test_runtime_debug_registry_covers_production_sources(self) -> None:
        self.assertEqual(MODULE.validate_debug_contract(), [])

    def test_cli_codec_replay_attests_package_reference_conditioning_capability(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-debug-knobs.json")
        sources = {
            path.relative_to(ROOT).as_posix(): path.read_text(encoding="utf-8")
            for path in MODULE.swift_files(contract["sourceRoots"])
        }
        relative = "Sources/QwenVoiceCore/NativeCloneSupport.swift"
        original = sources[relative]
        sources[relative] = original.replace(
            MODULE.PRODUCT_CAPABILITY_ATTESTATION, "internalDiagnosticsAvailable: other"
        )
        errors = MODULE.package_debug_gate_capability_errors(sources)
        self.assertTrue(any("reference conditioning does not attest" in item for item in errors), errors)
        sources[relative] = f"VocelloQwen3LoadBehavior({MODULE.PRODUCT_CAPABILITY_ATTESTATION})"
        errors = MODULE.package_debug_gate_capability_errors(sources)
        self.assertTrue(any("unsupported compatibility" in item for item in errors), errors)
        self.assertTrue(any("never attests" in item for item in errors), errors)

    def test_concurrency_registry_metadata_and_budget_are_current(self) -> None:
        contract = MODULE.load_json(ROOT / "config/concurrency-safety.json")
        # The newest review is the registry's own "today": a reviewed growth
        # or a fresh review never needs this test edited.
        newest_review = max(
            date.fromisoformat(item["reviewedAt"])
            for item in contract["entries"] + contract["unsafeDeclarations"]
            if "reviewedAt" in item
        )
        self.assertEqual(
            MODULE.concurrency_metadata_errors(
                contract,
                observed_unchecked_count=contract["budget"]["maximumUncheckedSendableDeclarations"],
                observed_unsafe_count=contract["budget"]["maximumNonisolatedUnsafeDeclarations"],
                today=newest_review,
            ),
            [],
        )

    def test_concurrency_registry_rejects_unreviewed_growth(self) -> None:
        contract = MODULE.load_json(ROOT / "config/concurrency-safety.json")
        budget = contract["budget"]
        errors = MODULE.concurrency_metadata_errors(
            contract,
            observed_unchecked_count=budget["maximumUncheckedSendableDeclarations"] + 1,
            observed_unsafe_count=budget["maximumNonisolatedUnsafeDeclarations"] + 1,
            today=date(2026, 8, 29),
        )
        self.assertTrue(any("unchecked Sendable declarations exceed" in error for error in errors))
        self.assertTrue(any("nonisolated unsafe declarations exceed" in error for error in errors))

    def test_concurrency_registry_requires_review_and_removal_condition(self) -> None:
        contract = MODULE.load_json(ROOT / "config/concurrency-safety.json")
        del contract["entries"][0]["reviewedAt"]
        contract["unsafeDeclarations"][0]["removalCondition"] = "later"
        errors = MODULE.concurrency_metadata_errors(
            contract,
            observed_unchecked_count=41,
            observed_unsafe_count=9,
            today=date(2026, 8, 29),
        )
        self.assertTrue(any("requires reviewedAt" in error for error in errors))
        self.assertTrue(any("substantive removalCondition" in error for error in errors))

    def test_concurrency_registry_rejects_stale_review(self) -> None:
        contract = MODULE.load_json(ROOT / "config/concurrency-safety.json")
        contract["entries"][0]["reviewedAt"] = "2024-01-01"
        errors = MODULE.concurrency_metadata_errors(
            contract,
            observed_unchecked_count=41,
            observed_unsafe_count=9,
            today=date(2026, 8, 29),
        )
        self.assertTrue(any("review is stale" in error for error in errors))

    def test_tsan_policy_is_valid(self) -> None:
        self.assertEqual(MODULE.validate_tsan_contract(), [])

    def test_tsan_blocking_status_needs_passes_decision_and_a_required_job(self) -> None:
        policy = MODULE.load_json(ROOT / "config/tsan-policy.json")
        self.assertEqual(policy["status"], "blocking-on-push-ci")
        self.assertEqual(MODULE.tsan_policy_errors(policy), [])
        for mutate, message in (
            (lambda p: p.update(status="blocking-someday"), "status must be"),
            (lambda p: p["characterization"].update(recordedConsecutivePasses=2), "required consecutive passes"),
            (lambda p: p["characterization"].update(openConfirmedRaceCount=1), "open confirmed races"),
            (lambda p: p.pop("blockingDecision"), "dated blockingDecision"),
            (lambda p: p["blockingDecision"].update(decision="characterizing-non-blocking"), "dated blockingDecision"),
            (lambda p: p.update(blockingJob=""), "must name its blockingJob"),
        ):
            broken = copy.deepcopy(policy)
            mutate(broken)
            errors = MODULE.tsan_policy_errors(broken)
            self.assertTrue(any(message in error for error in errors), (message, errors))
        relaxed = copy.deepcopy(policy)
        relaxed["status"] = "characterizing-non-blocking"
        relaxed.pop("blockingDecision")
        self.assertEqual(MODULE.tsan_policy_errors(relaxed), [])

    def test_tsan_skipped_tests_are_named_justified_and_real(self) -> None:
        policy = MODULE.load_json(ROOT / "config/tsan-policy.json")
        self.assertIn(
            "VocelloCoreTests.CLIExecutionTests/testRealSignalsReachNativeSupervisorAndAwaitCleanup",
            policy["skippedUnderSanitizer"],
        )
        broken = dict(policy)
        broken["skippedUnderSanitizer"] = {
            "VocelloCoreTests.CLIExecutionTests/testDoesNotExist": "x" * 50,
            "not a test id": "y" * 50,
            "VocelloCoreTests.CLIExecutionTests/testRealSignalsReachNativeSupervisorAndAwaitCleanup": "short",
        }
        errors = MODULE.tsan_policy_errors(broken)
        self.assertTrue(any("does not exist" in error for error in errors), errors)
        self.assertTrue(any("must be Suite/testMethod" in error for error in errors), errors)
        self.assertTrue(any("at least 40 characters" in error for error in errors), errors)

    def test_tsan_inventory_matches_explicit_skips_in_the_subset(self) -> None:
        policy = MODULE.load_json(ROOT / "config/tsan-policy.json")
        # Fixture availability and hardware skips also appear in XCTest logs.
        # Only the sanitizer-specific guard belongs to this inventory.
        guarded = set()
        for bundle in policy["subset"]:
            for path in (ROOT / "Tests" / bundle).rglob("*.swift"):
                suite = method = None
                for line in path.read_text(encoding="utf-8").splitlines():
                    code = line.partition("//")[0]
                    if match := re.match(r"^(?:\w+\s+)*(?:class|extension)\s+(\w+)", code):
                        suite, method = match.group(1), None
                    if match := re.search(r"\bfunc\s+(\w+)\s*\(", code):
                        method = match.group(1)
                    if re.search(r"\bNativeHelperProcess\.skipUnderThreadSanitizer\s*\(", code):
                        self.assertTrue(suite and method and method.startswith("test"), path.name)
                        guarded.add(f"{bundle}.{suite}/{method}")
        self.assertEqual(guarded, set(policy["skippedUnderSanitizer"]))

    def test_runtime_debug_groups_classify_behavior_and_observability(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-debug-knobs.json")
        classifications = {
            group["id"]: group["classification"] for group in contract["groups"]
        }
        self.assertEqual(
            classifications["production-affecting-debug"],
            "behavior-or-policy-mutation",
        )
        self.assertEqual(
            classifications["bounded-observability"],
            "observability-only",
        )
        self.assertEqual(classifications["master-gate"], "capability-gate")

    @staticmethod
    def route_fixtures(capability: dict) -> dict[str, str]:
        """Route sources that satisfy the boundary: enabled routes compile the capability,
        distributed ones never name it. The real routes are checked by
        validate_debug_contract (test_runtime_debug_registry_covers_production_sources)."""
        routes = {relative: "build --flag VOCELLO_INTERNAL_DIAGNOSTICS\n"
                  for relative in capability["enabledBuildRoutes"]}
        routes.update({relative: "build --distribution\n" for relative in capability["distributedBuildRoutes"]})
        return routes

    def test_route_fixtures_pass_the_boundary(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-debug-knobs.json")
        route_sources = self.route_fixtures(contract["internalBuildCapability"])
        self.assertEqual(MODULE.internal_diagnostics_capability_errors(contract, route_sources=route_sources), [])

    def test_internal_capability_may_not_leak_into_distribution_routes(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-debug-knobs.json")
        capability = contract["internalBuildCapability"]
        route_sources = self.route_fixtures(capability)
        release_route = capability["distributedBuildRoutes"][0]
        route_sources[release_route] += "\nVOCELLO_INTERNAL_DIAGNOSTICS\n"
        errors = MODULE.internal_diagnostics_capability_errors(
            contract,
            route_sources=route_sources,
        )
        self.assertTrue(any("leaked into distributed" in error for error in errors))

    def test_every_enabled_route_must_compile_internal_capability(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-debug-knobs.json")
        capability = contract["internalBuildCapability"]
        route_sources = self.route_fixtures(capability)
        enabled_route = capability["enabledBuildRoutes"][0]
        route_sources[enabled_route] = route_sources[enabled_route].replace(
            "VOCELLO_INTERNAL_DIAGNOSTICS",
            "REMOVED_INTERNAL_CAPABILITY",
        )
        errors = MODULE.internal_diagnostics_capability_errors(
            contract,
            route_sources=route_sources,
        )
        self.assertTrue(any("absent from enabled" in error for error in errors))

    def test_production_affecting_key_must_use_gate_api(self) -> None:
        errors = MODULE.debug_gate_enforcement_errors(
            relative_path="Sources/Example.swift",
            source='let value = environment["QWENVOICE_APP_SUPPORT_DIR"]',
            gated_keys={"QWENVOICE_APP_SUPPORT_DIR"},
            master_gate="QWENVOICE_DEBUG",
        )
        self.assertEqual(len(errors), 1)
        self.assertIn("bypasses RuntimeDebugGate.value", errors[0])

        errors = MODULE.debug_gate_enforcement_errors(
            relative_path="Sources/Example.swift",
            source=(
                'let direct = environment["QWENVOICE_APP_SUPPORT_DIR"]\n'
                'let other = RuntimeDebugGate.value(for: "QWENVOICE_FORCE_MEMORY_CLASS")'
            ),
            gated_keys={"QWENVOICE_APP_SUPPORT_DIR", "QWENVOICE_FORCE_MEMORY_CLASS"},
            master_gate="QWENVOICE_DEBUG",
        )
        self.assertEqual(len(errors), 1)
        self.assertIn("QWENVOICE_APP_SUPPORT_DIR", errors[0])

        self.assertEqual(
            MODULE.debug_gate_enforcement_errors(
                relative_path="Sources/Example.swift",
                source=(
                    'let key = "QWENVOICE_APP_SUPPORT_DIR"\n'
                    "let value = RuntimeDebugGate.value(for: key)"
                ),
                gated_keys={"QWENVOICE_APP_SUPPORT_DIR"},
                master_gate="QWENVOICE_DEBUG",
            ),
            [],
        )

    def test_unchecked_sendable_registry_is_complete(self) -> None:
        self.assertEqual(MODULE.validate_concurrency_contract(), [])

    def test_release_evidence_is_publish_last(self) -> None:
        self.assertEqual(MODULE.validate_release_contract(), [])

    def test_runtime_refactor_contract_is_grounded_for_phase4_shipping(self) -> None:
        self.assertEqual(MODULE.validate_runtime_refactor_contract(), [])

    def test_runtime_refactor_contract_rejects_chunk_and_shadow_drift(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        contract["shippingPolicy"] = "run-shadow-generation"
        contract["constrainedTierChunkFrames"]["clone"]["later"] = 7

        errors = MODULE.runtime_refactor_contract_errors(contract)
        self.assertTrue(any("second shadow generation" in error for error in errors))
        self.assertTrue(any("chunk frames drifted" in error for error in errors))

    def test_runtime_refactor_contract_rejects_unverified_or_mixed_shipping_claims(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        contract["phaseStatus"]["modeCutover"] = "implemented"
        contract["phaseStatus"]["telemetryV9"] = "shipping"
        contract["phaseStatus"]["engineActor"] = "shipping"
        contract["phase2PublicMutationBoundary"]["status"] = "complete-nonshipping"
        contract["phase2PublicMutationBoundary"]["shippingAuthorityChanged"] = False

        errors = MODULE.runtime_refactor_contract_errors(contract)
        self.assertTrue(any("mode-cutover" in error for error in errors))
        self.assertTrue(any("telemetry v9" in error for error in errors))
        self.assertTrue(any("retired-SPI actor-owned state" in error for error in errors))
        self.assertTrue(any("shipping-authority change" in error for error in errors))
        self.assertTrue(any("engine actor shipping status" in error for error in errors))

        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        contract["currentShippingAuthorities"]["clone"] = "compatibility-path"
        contract["phase4ProductCutover"]["mixedShippingAuthorityAllowed"] = True
        contract["phase4ProductCutover"]["audioBearingBufferedEventsAllowed"] = True
        contract["phase4ProductCutover"]["physicalIPhoneFocusedAcceptance"] = "pending-device"
        contract["phase4ProductCutover"]["overallPromotion"] = "passed"
        errors = MODULE.runtime_refactor_contract_errors(contract)
        self.assertTrue(any("mixed shipping authority" in error for error in errors))
        self.assertTrue(any("current authorities differ" in error for error in errors))
        self.assertTrue(any("audio-bearing buffered events" in error for error in errors))
        self.assertTrue(any("before all acceptance passes" in error for error in errors))

        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        compatibility = MODULE.load_json(
            ROOT / "Packages/VocelloQwen3Core/COMPATIBILITY.json"
        )
        observed = MODULE.phase2_legacy_spi_product_consumers()
        contract["phase2PublicMutationBoundary"]["legacyShippingSPIConsumers"].append(
            "Sources/QwenVoiceCore/ReintroducedConsumer.swift"
        )
        contract["phase2PublicMutationBoundary"]["cloneHandleLifecycle"][
            "defaultCapacity"
        ] = 2
        drifted_compatibility = copy.deepcopy(compatibility)
        drifted_compatibility["sourceCompatibility"]["stableContracts"].remove(
            "VocelloQwen3CloneHandle"
        )

        errors = MODULE.runtime_refactor_contract_errors(
            contract,
            compatibility=drifted_compatibility,
            observed_spi_consumers=observed,
        )
        self.assertTrue(
            any("SPI consumers differ from COMPATIBILITY" in error for error in errors)
        )
        self.assertTrue(
            any("SPI consumers differ from actual imports" in error for error in errors)
        )
        self.assertTrue(any("clone-handle lifecycle" in error for error in errors))
        self.assertTrue(any("stable contracts" in error for error in errors))

    def test_runtime_refactor_contract_requires_every_numbered_plan_phase(self) -> None:
        for key in (
            "chunkAndPreviewExperiments",
            "runtimeComponentReuse",
            "spokenTextPlanning",
            "longFormV4",
            "boundedAnalyzers",
            "mechanicalRetirement",
        ):
            contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
            del contract["phaseStatus"][key]
            errors = MODULE.runtime_refactor_contract_errors(contract)
            self.assertTrue(
                any("every convergence phase status" in error for error in errors),
                msg=f"missing {key} was accepted",
            )

    def test_runtime_refactor_contract_rejects_acceptance_only_cutover_claim(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        contract["phaseStatus"]["modeCutover"] = "pending-focused-platform-acceptance"

        errors = MODULE.runtime_refactor_contract_errors(contract)
        self.assertTrue(any("mode-cutover" in error for error in errors))

    def test_runtime_refactor_contract_rejects_direct_product_mode_calls(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        # The actor's internal prime path legitimately calls the completion
        # generators; adding it to the scanned product sources must trip the
        # direct-mode detector, proving the scanner still sees such calls.
        contract["phase4ProductCutover"]["shippingImplementationSources"].append(
            "Packages/VocelloQwen3Core/Sources/VocelloQwen3Core/Engine.swift"
        )

        errors = MODULE.runtime_refactor_contract_errors(contract)
        self.assertTrue(any("invokes direct mode streams" in error for error in errors))

    def test_runtime_refactor_contract_records_overall_promotion_passed(self) -> None:
        contract = MODULE.load_json(ROOT / "config/runtime-refactor-contract.json")
        self.assertEqual(
            contract["reviewCheckpoint"]["promotionEvidence"],
            "overall-promotion-passed-phase0-5-6-closed-canonical-matrices",
        )
        self.assertEqual(
            contract["phase4ProductCutover"]["deterministicVerification"],
            "passed",
        )
        self.assertEqual(
            contract["phase4ProductCutover"]["macosFocusedAcceptance"],
            "passed",
        )
        self.assertEqual(
            contract["phase4ProductCutover"]["physicalIPhoneFocusedAcceptance"],
            "passed",
        )
        self.assertEqual(contract["phase4ProductCutover"]["overallPromotion"], "passed")
        self.assertEqual(
            contract["phaseStatus"]["modeCutover"],
            "implementation-complete-focused-platform-acceptance-passed-"
            "overall-promotion-passed",
        )
        self.assertEqual(MODULE.runtime_refactor_contract_errors(contract), [])

        contract["reviewCheckpoint"]["promotionEvidence"] = (
            "focused-platform-acceptance-passed-overall-promotion-pending"
        )
        errors = MODULE.runtime_refactor_contract_errors(contract)
        self.assertTrue(any("promotion evidence must match" in error for error in errors))

    def test_security_adrs_exist(self) -> None:
        self.assertEqual(MODULE.validate_docs(), [])


if __name__ == "__main__":
    unittest.main()
