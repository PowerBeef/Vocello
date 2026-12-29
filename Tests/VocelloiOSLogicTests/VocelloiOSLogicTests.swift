import Foundation
import QwenVoiceCore
import XCTest
import VocelloSharedPolicies
import VocelloiOSPolicies

private actor CriticalMemoryReliefProbe {
    enum Action: Equatable {
        case cancellation(GenerationCancellationReason)
        case reliefStarted
        case reliefCompleted
        case ownershipReleased
    }

    private var actions: [Action] = []
    private var cancellationStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var reliefStartedWaiters: [CheckedContinuation<Void, Never>] = []
    private var reliefReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationReleased = false
    private var reliefReleased = false

    func recordCancellation(_ reason: GenerationCancellationReason) {
        actions.append(.cancellation(reason))
        let waiters = cancellationStartedWaiters
        cancellationStartedWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitForCancellationStart() async {
        if actions.contains(where: {
            if case .cancellation = $0 { return true }
            return false
        }) {
            return
        }

        await withCheckedContinuation { continuation in
            cancellationStartedWaiters.append(continuation)
        }
    }

    func waitForCancellationRelease() async {
        guard !cancellationReleased else { return }
        await withCheckedContinuation { continuation in
            cancellationReleaseWaiters.append(continuation)
        }
    }

    func releaseCancellation() {
        cancellationReleased = true
        let waiters = cancellationReleaseWaiters
        cancellationReleaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func recordReliefAndWaitForRelease() async {
        actions.append(.reliefStarted)
        let waiters = reliefStartedWaiters
        reliefStartedWaiters.removeAll()
        waiters.forEach { $0.resume() }

        guard !reliefReleased else {
            actions.append(.reliefCompleted)
            return
        }
        await withCheckedContinuation { continuation in
            reliefReleaseWaiters.append(continuation)
        }
        actions.append(.reliefCompleted)
    }

    func waitForReliefStart() async {
        if actions.contains(.reliefStarted) {
            return
        }
        await withCheckedContinuation { continuation in
            reliefStartedWaiters.append(continuation)
        }
    }

    func releaseRelief() {
        reliefReleased = true
        let waiters = reliefReleaseWaiters
        reliefReleaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func recordOwnershipReleased() {
        actions.append(.ownershipReleased)
    }

    func snapshot() -> [Action] {
        actions
    }
}

private struct CriticalMemoryReliefTestError: Error {}

/// Pure iOS policy tests. This bundle has no application host, performs no
/// network requests, loads no model, and is never routed through Simulator.
final class VocelloiOSLogicTests: XCTestCase {
    private let immutableRevision = String(repeating: "a", count: 40)
    private let digest = String(repeating: "b", count: 64)

    func testCatalogValidationAcceptsPinnedHTTPSArtifact() throws {
        let configuration = IOSModelDeliveryConfiguration(
            catalogURL: try XCTUnwrap(URL(string: "bundle://vocello/ios/catalog/v1/models.json")),
            allowedHosts: ["huggingface.co"],
            backgroundSessionIdentifier: "com.patricedery.vocello.logic-tests"
        )
        let entry = IOSModelCatalogEntry(
            modelID: "model-speed",
            artifactVersion: "v1",
            totalBytes: 42,
            baseURL: try XCTUnwrap(URL(string: "https://huggingface.co/example/model/resolve/\(immutableRevision)/")),
            files: [
                IOSModelCatalogFile(
                    relativePath: "weights/model.safetensors",
                    sizeBytes: 42,
                    sha256: digest,
                    url: nil
                ),
            ]
        )

        XCTAssertNoThrow(try IOSModelDeliverySupport.validate(entry: entry, configuration: configuration))
        XCTAssertEqual(
            try IOSModelDeliverySupport.downloadURL(
                for: entry.files[0],
                entry: entry,
                configuration: configuration
            ).scheme,
            "https"
        )
    }

    /// RF-19 review: a Retry resumes the staging NET-1 kept, so its free-space check counts
    /// only the bytes still to fetch, as the transfer's own start check does (IOS-20).
    func testFreeSpaceIsCheckedForTheBytesStillToFetch() {
        let gib: Int64 = 1_073_741_824
        let cases: [(plan: Int64, total: Int64, received: Int64, expected: Int64)] = [
            (plan: 3 * gib, total: 3 * gib, received: 0, expected: 3 * gib), // first install
            (plan: 3 * gib, total: 3 * gib, received: 2 * gib, expected: gib), // Retry of a failure
            (plan: 2 * gib, total: 3 * gib, received: 0, expected: 2 * gib), // shared component reused
            (plan: 2 * gib, total: 3 * gib, received: 2 * gib, expected: gib),
            (plan: 3 * gib, total: 3 * gib, received: 4 * gib, expected: 0), // never negative
        ]
        for item in cases {
            XCTAssertEqual(
                IOSModelDeliverySupport.bytesStillToFetch(
                    planBytes: item.plan,
                    totalBytes: item.total,
                    receivedBytes: item.received
                ),
                item.expected,
                "\(item)"
            )
        }
    }

    func testCatalogValidationRejectsMutableOrUnsafeArtifactRoute() throws {
        let configuration = IOSModelDeliveryConfiguration(
            catalogURL: try XCTUnwrap(URL(string: "bundle://vocello/ios/catalog/v1/models.json")),
            allowedHosts: ["huggingface.co"],
            backgroundSessionIdentifier: "com.patricedery.vocello.logic-tests"
        )
        let entry = IOSModelCatalogEntry(
            modelID: "model-speed",
            artifactVersion: "v1",
            totalBytes: 42,
            baseURL: try XCTUnwrap(URL(string: "http://huggingface.co/example/model/resolve/main/")),
            files: [
                IOSModelCatalogFile(
                    relativePath: "weights/model.safetensors",
                    sizeBytes: 42,
                    sha256: digest,
                    url: nil
                ),
            ]
        )

        XCTAssertThrowsError(try IOSModelDeliverySupport.validate(entry: entry, configuration: configuration))
    }

    func testLedgerRoundTripPreservesTerminalAndByteState() throws {
        let request = IOSModelDownloadLedger.Request(
            logicalRequestID: "request-a",
            modelID: "model-speed",
            artifactVersion: "v1",
            repo: "example/model",
            revision: immutableRevision,
            targetFolder: "model-speed",
            expectedFiles: ["weights/model.safetensors"],
            verifiedFiles: [
                IOSModelDownloadLedger.VerifiedFile(
                    relativePath: "weights/model.safetensors",
                    expectedSize: 42,
                    sha256: digest
                ),
            ],
            retryCount: 1,
            receivedBytes: 42,
            totalBytes: 42,
            status: .installed
        )
        let ledger = try IOSModelDownloadLedger(requests: [request]).validated()
        let decoded = try JSONDecoder().decode(
            IOSModelDownloadLedger.self,
            from: JSONEncoder().encode(ledger)
        )

        XCTAssertEqual(try decoded.validated(), ledger)
        XCTAssertEqual(decoded.requests.first?.status, .installed)
    }

    func testMemoryPolicyClassifiesHeadroomAndTrimDeterministically() {
        let policy = IOSMemoryBudgetPolicy.iPhoneShippingDefault
        let mebibyte = UInt64(1_048_576)
        let healthy = snapshot(headroom: 900 * mebibyte, footprint: 2_000 * mebibyte)
        let guarded = snapshot(headroom: 500 * mebibyte, footprint: 2_000 * mebibyte)
        let critical = snapshot(headroom: 300 * mebibyte, footprint: 2_000 * mebibyte)

        XCTAssertEqual(policy.band(for: healthy), .healthy)
        XCTAssertEqual(policy.band(for: guarded), .guarded)
        XCTAssertEqual(policy.band(for: critical), .critical)
        XCTAssertEqual(policy.trimLevelForPressureEvent(snapshot: guarded, isBackgroundTransition: false), .hardTrim)
        XCTAssertEqual(policy.trimLevelForPressureEvent(snapshot: healthy, isBackgroundTransition: true), .fullUnload)
    }

    /// RB-05 / R400-07: the clone-capability launch gate must be derived from
    /// `IOSMemoryBudgetPolicy.iPhoneShippingDefault` so Metal 4 hybrid Clone's
    /// working peak (`768 MiB`, 1.76x binary margin above the measured `458.4 MB` /
    /// `437.2 MiB` physical iPhone 17 Pro peak) stays `.healthy` at the threshold and
    /// preserves the scaled-footprint invariant for larger hypothetical peaks.
    func testCloneCapableMinimumProcessLimitAlignsWithScaledFootprintBands() {
        let policy = IOSMemoryBudgetPolicy.iPhoneShippingDefault
        let mebibyte = UInt64(1_048_576)
        let threshold = policy.minimumCloneCapableProcessLimitBytes()
        let peakBytes = IOSMemoryBudgetPolicy.hybridCloneWorkingPeakMiB * mebibyte

        // Metal 4 default: 768 MiB peak + 768 MiB healthy headroom = 1,536 MiB.
        XCTAssertEqual(IOSMemoryBudgetPolicy.hybridCloneWorkingPeakMiB, 768)
        XCTAssertEqual(threshold, 1_536 * mebibyte)
        // Admits the 5,000 MiB `iphone15pro` floor and real 6,144 MiB entitled iPhones.
        XCTAssertLessThanOrEqual(threshold, 5_000 * mebibyte)
        XCTAssertLessThanOrEqual(threshold, 6_144 * mebibyte)

        // At the threshold, a Metal 4 Clone peak classifies `.healthy` under both
        // headroom and aggregate footprint bands; 1 MiB below trips `.guarded`.
        let atThreshold = snapshot(headroom: threshold - peakBytes, footprint: peakBytes)
        let atThresholdContext = policy.context(appSnapshot: atThreshold, reason: "rb05", source: "test")
        XCTAssertEqual(policy.band(for: atThreshold), .healthy)
        XCTAssertEqual(atThresholdContext.aggregatePressureBand, .healthy)
        XCTAssertEqual(atThresholdContext.pressureBand, .healthy)

        let belowThresholdBudget = threshold - mebibyte
        let belowThreshold = snapshot(headroom: belowThresholdBudget - peakBytes, footprint: peakBytes)
        let belowThresholdContext = policy.context(appSnapshot: belowThreshold, reason: "rb05", source: "test")
        XCTAssertEqual(policy.band(for: belowThreshold), .guarded)
        XCTAssertEqual(belowThresholdContext.pressureBand, .guarded)

        // When a hypothetical heavier working peak binds the proportionally scaled
        // `.guarded` footprint band (e.g., 3,500 MiB), the gate still scales up
        // to 4,779 MiB so the peak stays strictly `.healthy` and 1 MiB below trips
        // `.guarded` on the aggregate footprint band.
        let heavyPeakMiB: UInt64 = 3_500
        let heavyThreshold = policy.minimumCloneCapableProcessLimitBytes(workingPeakMiB: heavyPeakMiB)
        let heavyPeakBytes = heavyPeakMiB * mebibyte
        XCTAssertEqual(heavyThreshold, 4_779 * mebibyte)
        let atHeavy = snapshot(headroom: heavyThreshold - heavyPeakBytes, footprint: heavyPeakBytes)
        XCTAssertEqual(policy.context(appSnapshot: atHeavy, reason: "rb05", source: "test").aggregatePressureBand, .healthy)
        let belowHeavy = snapshot(headroom: heavyThreshold - mebibyte - heavyPeakBytes, footprint: heavyPeakBytes)
        XCTAssertEqual(policy.context(appSnapshot: belowHeavy, reason: "rb05", source: "test").aggregatePressureBand, .guarded)

        // Unscaled fallback policy (referenceProcessBudgetBytes == nil) still clears peak + healthy headroom.
        let unscaled = IOSMemoryBudgetPolicy(
            healthyHeadroomBytes: 768 * mebibyte,
            guardedHeadroomBytes: 384 * mebibyte,
            criticalGPUWorkingSetUsageRatio: 0.80,
            aggregateGuardedFootprintBytes: 4_500 * mebibyte,
            aggregateCriticalFootprintBytes: 5_200 * mebibyte,
            referenceProcessBudgetBytes: nil
        )
        XCTAssertEqual(unscaled.minimumCloneCapableProcessLimitBytes(), (768 + 768) * mebibyte)
    }

    /// RB-11: `IOSAttributionManifest` must decode `additionalBases` (8-bit hybrid attention
    /// parents) and `builtFrom` from the real bundled `third_party_attributions.json` and include
    /// them in the notice rendered by `OpenSourceLicensesScreen`.
    func testAttributionManifestDecodesRealBundledHybridAdditionalBasesAndBuiltFrom() throws {
        let manifest = try IOSAttributionManifest.load(from: Bundle(for: Self.self))
        let byID = Dictionary(uniqueKeysWithValues: manifest.modelArtifacts.map { ($0.id, $0) })

        for (artifactID, expected8BitBase) in [
            ("pro_clone-speed", "mlx-community/Qwen3-TTS-12Hz-1.7B-Base-8bit"),
            ("pro_custom-speed", "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit"),
            ("pro_design-speed", "mlx-community/Qwen3-TTS-12Hz-1.7B-VoiceDesign-8bit"),
        ] {
            let artifact = try XCTUnwrap(byID[artifactID], "missing \(artifactID) in third_party_attributions.json")
            let additional = try XCTUnwrap(artifact.additionalBases, "\(artifactID) must decode additionalBases")
            XCTAssertTrue(
                additional.contains(where: { $0.baseRepo == expected8BitBase }),
                "\(artifactID) must attribute \(expected8BitBase)"
            )
            let builtFrom = try XCTUnwrap(artifact.builtFrom, "\(artifactID) must decode builtFrom")
            XCTAssertGreaterThanOrEqual(builtFrom.count, 2)

            let notice = artifact.attributionNoticeText
            XCTAssertTrue(notice.contains("Model card SHA-256: \(artifact.modelCardSHA256)"))
            XCTAssertTrue(notice.contains("Base: \(artifact.baseRepo) @ \(artifact.baseRevision)"))
            XCTAssertTrue(notice.contains("Additional base: \(expected8BitBase)"))
            XCTAssertTrue(notice.contains("Contribution:"))
            XCTAssertTrue(notice.contains("Built from:"))
            for source in builtFrom {
                XCTAssertTrue(notice.contains("- \(source.repo) @ \(source.revision)"))
            }
        }

        // RF-73 / E3: Meta AudioSeal MIT model entry is bundled under Models. Sparkle and
        // MLX's kernels ship on macOS only and are omitted from iOS software components.
        let audioseal = try XCTUnwrap(byID["meta-audioseal-wm16"], "missing Meta AudioSeal model entry")
        XCTAssertEqual(audioseal.licenseID, "MIT")
        XCTAssertEqual(audioseal.copyrightNotice, "Copyright (c) Meta Platforms, Inc. and affiliates.")
        XCTAssertTrue(audioseal.attributionNoticeText.contains("audioseal_wm16_generator_fp16.safetensors"))
        XCTAssertTrue(audioseal.attributionNoticeText.contains("Artifact SHA-256: \(audioseal.modelCardSHA256)"))

        for id in ["sparkle", "mlx"] {
            XCTAssertTrue(manifest.components.contains(where: { $0.id == id }))
            XCTAssertFalse(manifest.iosComponents.contains(where: { $0.id == id }))
        }
        XCTAssertEqual(manifest.iosComponents.count, manifest.components.count - 2)
        XCTAssertTrue(manifest.iosComponents.contains(where: { $0.id == "vocello" }))
        XCTAssertTrue(manifest.iosComponents.contains(where: { $0.id == "grdb.swift" }))
        XCTAssertFalse(manifest.components.contains(where: { $0.id == "mlx-swift" }))
        XCTAssertFalse(manifest.components.contains(where: { $0.id == "mlx-swift-lm" }))

        let iosOnlyJSON = """
        {"id":"ios-only","displayName":"iOS Only","version":"1.0","revision":null,"sourceURL":"https://example.com","licenseID":"MIT","copyrightNotice":null,"notice":null,"origins":null,"licenseTextOverride":null,"platforms":["iOS"]}
        """
        let iosOnly = try JSONDecoder().decode(IOSAttributionManifest.Component.self, from: Data(iosOnlyJSON.utf8))
        XCTAssertTrue(iosOnly.appliesToIOS)
    }

    func testCancellationReasonIsTypedAndRoundTrips() throws {
        let summary = GenerationCancellationSummary(
            generationID: UUID(uuidString: "00000000-0000-0000-0000-000000000001"),
            reason: .memoryPressure
        )
        let decoded = try JSONDecoder().decode(
            GenerationCancellationSummary.self,
            from: JSONEncoder().encode(summary)
        )

        XCTAssertEqual(decoded, summary)
        XCTAssertEqual(decoded.reason, .memoryPressure)
    }

    @MainActor
    func testCriticalPressureRequestsImmediateActiveCancellation() {
        let coordinator = RuntimeReleaseCoordinator()

        XCTAssertEqual(
            coordinator.requestCacheRelief(
                reason: "memory_warning",
                severity: .critical,
                hasActiveGeneration: true
            ),
            .execute(reason: "memory_warning", cancelActiveGeneration: true)
        )
        XCTAssertNil(coordinator.pendingCacheReliefReason)
    }

    @MainActor
    func testWarningPressureDefersUntilGenerationTerminates() {
        let coordinator = RuntimeReleaseCoordinator()

        XCTAssertEqual(
            coordinator.requestCacheRelief(
                reason: "memory_warning",
                severity: .warning,
                hasActiveGeneration: true
            ),
            .deferred(reason: "memory_warning")
        )
        XCTAssertEqual(
            coordinator.executeDeferredCacheReliefIfReady(hasActiveGeneration: true),
            .none
        )
        XCTAssertEqual(
            coordinator.executeDeferredCacheReliefIfReady(hasActiveGeneration: false),
            .execute(reason: "memory_warning", cancelActiveGeneration: false)
        )
        XCTAssertNil(coordinator.pendingCacheReliefReason)
        XCTAssertEqual(
            coordinator.executeDeferredCacheReliefIfReady(hasActiveGeneration: false),
            .none
        )
    }

    @MainActor
    func testCriticalMemoryReliefWaitsForCancellationBarrierBeforeUnload() async {
        let probe = CriticalMemoryReliefProbe()
        var ownershipHeld = true
        let reliefTask = Task { @MainActor in
            await CriticalMemoryReliefExecutor.execute(
                cancel: { reason in
                    await probe.recordCancellation(reason)
                    await probe.waitForCancellationRelease()
                },
                applyRelief: {
                    await probe.recordReliefAndWaitForRelease()
                },
                releaseOwnership: {
                    ownershipHeld = false
                    await probe.recordOwnershipReleased()
                }
            )
        }

        await probe.waitForCancellationStart()
        let actionsBeforeRelease = await probe.snapshot()
        XCTAssertEqual(actionsBeforeRelease, [.cancellation(.memoryPressure)])

        await probe.releaseCancellation()
        await probe.waitForReliefStart()
        let actionsDuringRelief = await probe.snapshot()
        XCTAssertEqual(
            actionsDuringRelief,
            [.cancellation(.memoryPressure), .reliefStarted]
        )
        XCTAssertTrue(ownershipHeld)

        await probe.releaseRelief()
        let outcome = await reliefTask.value
        XCTAssertEqual(outcome, .completed)
        XCTAssertFalse(ownershipHeld)
        let finalActions = await probe.snapshot()
        XCTAssertEqual(
            finalActions,
            [
                .cancellation(.memoryPressure),
                .reliefStarted,
                .reliefCompleted,
                .ownershipReleased,
            ]
        )
    }

    @MainActor
    func testCriticalMemoryReliefFailureNeverAppliesUnload() async {
        let probe = CriticalMemoryReliefProbe()
        var ownershipHeld = true

        let outcome = await CriticalMemoryReliefExecutor.execute(
            cancel: { reason in
                await probe.recordCancellation(reason)
                throw CriticalMemoryReliefTestError()
            },
            applyRelief: {
                await probe.recordReliefAndWaitForRelease()
            },
            releaseOwnership: {
                ownershipHeld = false
                await probe.recordOwnershipReleased()
            }
        )

        XCTAssertEqual(outcome, .cancellationFailed)
        XCTAssertTrue(ownershipHeld)
        let actions = await probe.snapshot()
        XCTAssertEqual(actions, [.cancellation(.memoryPressure)])
    }

    private let appSupportOverrideKey = "QVOICE_APP_SUPPORT_DIR"

    func testAppSupportOverrideRequiresExplicitDebugGateAndConfinedPath() {
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
        XCTAssertEqual(appSupportOverrideKey, AppPaths.appSupportOverrideEnvironmentKey)
        #endif
        let override = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-ios-logic", isDirectory: true)
            .standardizedFileURL

        XCTAssertNotEqual(
            AppPaths.resolvedAppSupportDir(environment: [
                appSupportOverrideKey: override.path,
            ]),
            override
        )
        XCTAssertNotEqual(
            AppPaths.resolvedAppSupportDir(environment: [
                "QWENVOICE_DEBUG": "1",
                appSupportOverrideKey: "relative/path",
            ]),
            URL(fileURLWithPath: "relative/path", isDirectory: true).standardizedFileURL
        )
        let fallback = AppPaths.resolvedAppSupportDir(environment: ["QWENVOICE_DEBUG": "1"])
        for unsafeValue in ["../escape", ".", "..", "nested/path", "nested\\path"] {
            XCTAssertEqual(
                AppPaths.resolvedAppSupportDir(environment: [
                    "QWENVOICE_DEBUG": "1",
                    appSupportOverrideKey: unsafeValue,
                ]),
                fallback
            )
        }
        XCTAssertEqual(
            AppPaths.resolvedAppSupportDir(environment: [
                "QWENVOICE_DEBUG": "1",
                appSupportOverrideKey: "model-download-acceptance",
            ]),
            AppPaths.managedAppSupportDir
                .appendingPathComponent("model-download-acceptance", isDirectory: true)
                .standardizedFileURL
        )
        XCTAssertEqual(
            AppPaths.resolvedAppSupportDir(environment: [
                "QWENVOICE_DEBUG": "1",
                appSupportOverrideKey: override.path,
            ]),
            override
        )
    }

    // RF-38: a device farm re-signs the app without the App Group. Only a diagnostics support
    // root the gate admits may replace it; every other launch still needs the App Group.
    func testStorageRootNeedsTheAppGroupUnlessADiagnosticsRootReplacesIt() {
        let farmRoot = [
            "QWENVOICE_DEBUG": "1",
            appSupportOverrideKey: "farm-smoke",
        ]

        XCTAssertTrue(AppPaths.hasUsableStorageRoot(environment: [:], sharedContainerAvailable: true))
        XCTAssertTrue(AppPaths.hasUsableStorageRoot(environment: farmRoot, sharedContainerAvailable: true))
        XCTAssertFalse(AppPaths.hasUsableStorageRoot(environment: [:], sharedContainerAvailable: false))
        XCTAssertTrue(AppPaths.hasUsableStorageRoot(environment: farmRoot, sharedContainerAvailable: false))
        XCTAssertEqual(
            AppPaths.diagnosticSupportRoot(environment: farmRoot),
            AppPaths.managedAppSupportDir
                .appendingPathComponent("farm-smoke", isDirectory: true)
                .standardizedFileURL
        )
        // Without the gate, with an absolute root, or with a value the resolver would not honor,
        // the App Group stays required.
        XCTAssertNil(AppPaths.diagnosticSupportRoot(environment: [:]))
        XCTAssertFalse(AppPaths.hasUsableStorageRoot(
            environment: [appSupportOverrideKey: "farm-smoke"],
            sharedContainerAvailable: false
        ))
        XCTAssertFalse(AppPaths.hasUsableStorageRoot(
            environment: [
                "QWENVOICE_DEBUG": "1",
                appSupportOverrideKey: FileManager.default.temporaryDirectory.path,
            ],
            sharedContainerAvailable: false
        ))
        for unsafeValue in ["../escape", ".", "nested/path", ""] {
            XCTAssertFalse(AppPaths.hasUsableStorageRoot(
                environment: ["QWENVOICE_DEBUG": "1", appSupportOverrideKey: unsafeValue],
                sharedContainerAvailable: false
            ), unsafeValue)
        }
    }

    func testStorageProtectionPolicyCoversEveryPersistentIOSDataClass() {
        XCTAssertEqual(
            IOSStorageProtectionPolicy.protectionClass,
            .completeUntilFirstUserAuthentication
        )
        XCTAssertEqual(
            Set(IOSStorageProtectionPolicy.entries.map(\.id)),
            Set([
                "application-support-root",
                "models",
                "downloads",
                "cache",
                "diagnostics",
                "outputs",
                "voices",
                "voice-candidates",
                "voice-transactions",
                "voice-transactions-quarantine",
                "history-outbox",
                "history",
            ])
        )

        let byID = Dictionary(uniqueKeysWithValues: IOSStorageProtectionPolicy.entries.map {
            ($0.id, $0)
        })
        for id in ["models", "downloads", "cache", "diagnostics", "voice-candidates", "voice-transactions"] {
            XCTAssertEqual(byID[id]?.backup, .excluded)
            XCTAssertEqual(byID[id]?.recursive, true)
        }
        for id in ["outputs", "voices", "voice-transactions-quarantine", "history-outbox", "history"] {
            XCTAssertEqual(byID[id]?.backup, .included)
        }
        XCTAssertEqual(byID["voice-transactions-quarantine"]?.recursive, true)
        XCTAssertEqual(byID["voice-transactions-quarantine"]?.isDirectory, true)
        XCTAssertEqual(byID["history"]?.pathPrefix, "history.sqlite")
    }

    /// IOS-06: one file that cannot take the governed attributes is counted and left for the
    /// next launch; it no longer fails startup.
    func testStorageProtectionDescendantFailureIsCountedNotFatal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vocello-storage-policy-descendant-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let outputs = root.appendingPathComponent("outputs", isDirectory: true)
        try FileManager.default.createDirectory(at: outputs, withIntermediateDirectories: true)
        try Data("take".utf8).write(to: outputs.appendingPathComponent("take.wav"))
        try Data("take".utf8).write(to: outputs.appendingPathComponent("unwritable.wav"))

        let report = try IOSStorageProtectionPolicy.apply(
            at: root,
            fileManager: StorageProtectionFaultFileManager(failingName: "unwritable.wav")
        )

        XCTAssertEqual(report.descendantFailureCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices").path))
    }

    /// A governed directory that cannot be protected still fails the pass, which the app shows
    /// with Retry.
    func testStorageProtectionGovernedDirectoryFailureStillThrows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vocello-storage-policy-governed-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }

        XCTAssertThrowsError(
            try IOSStorageProtectionPolicy.apply(
                at: root,
                fileManager: StorageProtectionFaultFileManager(failingName: "voices")
            )
        )
    }

    /// PA-21 review: a descendant model file that was made writable for its metadata update
    /// and could not be made read-only again fails the pass instead of being counted, so a
    /// digest-verified component is never left writable while startup continues.
    func testStorageProtectionModeRestoreFailureOnADescendantIsFatal() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vocello-storage-policy-restore-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let models = root.appendingPathComponent("models", isDirectory: true)
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        let component = models.appendingPathComponent("model.safetensors", isDirectory: false)
        try Data("immutable-model".utf8).write(to: component)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o444)],
            ofItemAtPath: component.path
        )
        XCTAssertThrowsError(
            try IOSStorageProtectionPolicy.apply(
                at: root,
                fileManager: StorageProtectionModeRestoreFaultFileManager()
            )
        ) { error in
            XCTAssertTrue(
                error is IOSStorageProtectionPolicy.ModeRestoreFailure,
                "a failed restore is not a countable descendant failure"
            )
        }
        let mode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: component.path)[.posixPermissions]
                as? NSNumber
        ).intValue
        XCTAssertEqual(mode & 0o777, 0o644, "the widening ran; only the restore failed")
    }

    func testStorageProtectionMetadataUpdateRestoresImmutableModelFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vocello-storage-policy-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = root.appendingPathComponent("model.safetensors", isDirectory: false)
        try Data("immutable-model".utf8).write(to: model)
        let installedModel = root.appendingPathComponent("installed-model.safetensors", isDirectory: false)
        try FileManager.default.linkItem(at: model, to: installedModel)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o444)],
            ofItemAtPath: model.path
        )

        var modeDuringMetadataUpdate: Int?
        try IOSStorageProtectionPolicy.withMetadataWriteAccess(at: model) {
            modeDuringMetadataUpdate = try XCTUnwrap(
                FileManager.default.attributesOfItem(atPath: model.path)[.posixPermissions]
                    as? NSNumber
            ).intValue
        }

        XCTAssertEqual(modeDuringMetadataUpdate.map { $0 & 0o777 }, 0o644)
        let restored = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: model.path)[.posixPermissions]
                as? NSNumber
        ).intValue
        XCTAssertEqual(restored & 0o777, 0o444)
        let linkedMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: installedModel.path)[.posixPermissions]
                as? NSNumber
        ).intValue
        XCTAssertEqual(linkedMode & 0o777, 0o444)
    }

    func testStorageProtectionMetadataFailureStillRestoresImmutableModelFile() throws {
        struct ExpectedFailure: Error {}

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "vocello-storage-policy-failure-\(UUID().uuidString)",
            isDirectory: true
        )
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let model = root.appendingPathComponent("model.safetensors", isDirectory: false)
        try Data("immutable-model".utf8).write(to: model)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o444)],
            ofItemAtPath: model.path
        )

        XCTAssertThrowsError(
            try IOSStorageProtectionPolicy.withMetadataWriteAccess(at: model) {
                throw ExpectedFailure()
            }
        )
        let restored = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: model.path)[.posixPermissions]
                as? NSNumber
        ).intValue
        XCTAssertEqual(restored & 0o777, 0o444)
    }

    func testModelDeliveryBackgroundSessionSeparatesManagedDebugRoot() {
        let bundleIdentifier = "com.patricedery.vocello"
        let canonical = IOSModelDeliveryConfiguration.backgroundSessionIdentifier(
            bundleIdentifier: bundleIdentifier,
            environment: [:]
        )
        let isolated = IOSModelDeliveryConfiguration.backgroundSessionIdentifier(
            bundleIdentifier: bundleIdentifier,
            environment: [
                "QWENVOICE_DEBUG": "1",
                appSupportOverrideKey: "model-download-acceptance",
            ]
        )

        XCTAssertEqual(
            canonical,
            "com.patricedery.vocello.model-delivery.com.patricedery.vocello"
        )
        XCTAssertEqual(
            isolated,
            "\(canonical).isolated.8c79ad70e4699136f06e8843"
        )
        XCTAssertFalse(isolated.contains("model-download-acceptance"))
    }

    func testModelDeliveryBackgroundSessionRejectsUnconfinedNamespaces() {
        let bundleIdentifier = "com.patricedery.vocello"
        let canonical = IOSModelDeliveryConfiguration.backgroundSessionIdentifier(
            bundleIdentifier: bundleIdentifier,
            environment: [:]
        )
        let absolute = FileManager.default.temporaryDirectory
            .appendingPathComponent("private-model-delivery", isDirectory: true)
            .path
        let rejectedOverrides = [
            "model-download-acceptance", // Missing the debug master gate.
            absolute,
            "../escape",
            "nested/path",
            "nested\\path",
            ".",
            "..",
        ]

        for override in rejectedOverrides {
            var environment = [
                "QWENVOICE_DEBUG": "1",
                appSupportOverrideKey: override,
            ]
            if override == "model-download-acceptance" {
                environment.removeValue(forKey: "QWENVOICE_DEBUG")
            }
            XCTAssertEqual(
                IOSModelDeliveryConfiguration.backgroundSessionIdentifier(
                    bundleIdentifier: bundleIdentifier,
                    environment: environment
                ),
                canonical,
                "Rejected override created a background-session namespace: \(override)"
            )
        }
    }

    @MainActor
    func testBackgroundEventHandlerStoreSeparatesCanonicalAndIsolatedSessions() {
        let canonical = "com.patricedery.vocello.model-delivery.com.patricedery.vocello"
        let isolated = "\(canonical).isolated.8c79ad70e4699136f06e8843"
        let canonicalStore = IOSModelDeliveryBackgroundEventHandlerStore()
        var canonicalCompletions = 0
        var isolatedCompletions = 0

        XCTAssertTrue(
            canonicalStore.store(
                { canonicalCompletions += 1 },
                forDeliveredSessionIdentifier: canonical,
                ownedSessionIdentifier: canonical
            )
        )
        XCTAssertFalse(
            canonicalStore.store(
                { isolatedCompletions += 1 },
                forDeliveredSessionIdentifier: isolated,
                ownedSessionIdentifier: canonical
            )
        )

        XCTAssertEqual(canonicalStore.completeOwnedSession(canonical), 1)
        XCTAssertEqual(canonicalCompletions, 1)
        XCTAssertEqual(isolatedCompletions, 0)
        XCTAssertEqual(canonicalStore.completeOwnedSession(isolated), 0)

        let isolatedStore = IOSModelDeliveryBackgroundEventHandlerStore()
        XCTAssertFalse(
            isolatedStore.store(
                { canonicalCompletions += 1 },
                forDeliveredSessionIdentifier: canonical,
                ownedSessionIdentifier: isolated
            )
        )
        XCTAssertTrue(
            isolatedStore.store(
                { isolatedCompletions += 1 },
                forDeliveredSessionIdentifier: isolated,
                ownedSessionIdentifier: isolated
            )
        )
        XCTAssertEqual(isolatedStore.completeOwnedSession(isolated), 1)
        XCTAssertEqual(canonicalCompletions, 1)
        XCTAssertEqual(isolatedCompletions, 1)
    }

    @MainActor
    func testBackgroundEventHandlerStoreCompletesOwnedNoWorkWithoutConsumingForeignHandler() {
        let owned = "com.patricedery.vocello.model-delivery.owned"
        let foreign = "com.patricedery.vocello.model-delivery.foreign"
        let store = IOSModelDeliveryBackgroundEventHandlerStore()
        var ownedCompletions = 0
        var foreignCompletions = 0

        XCTAssertFalse(
            store.store(
                { foreignCompletions += 1 },
                forDeliveredSessionIdentifier: foreign,
                ownedSessionIdentifier: owned
            )
        )
        XCTAssertTrue(
            store.store(
                { ownedCompletions += 1 },
                forDeliveredSessionIdentifier: owned,
                ownedSessionIdentifier: owned
            )
        )

        XCTAssertEqual(store.completeOwnedSession(owned), 1)
        XCTAssertEqual(store.completeOwnedSession(owned), 0)
        XCTAssertEqual(store.completeOwnedSession(foreign), 0)
        XCTAssertEqual(ownedCompletions, 1)
        XCTAssertEqual(foreignCompletions, 0)
    }

    func testFailureDiagnosticsRecordTypedSummaryWithoutPrivateRoutes() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelDownloadDiagnosticsStore(directory: root)
        let stagedPath = "/private/var/mobile/fixture/Tell Mara the vault.part"
        store.recordFailure(
            classification: "network/failure",
            error: NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: [
                NSLocalizedDescriptionKey: "request https://example.invalid/private failed in \(stagedPath)",
                NSURLErrorFailingURLErrorKey: URL(string: "https://example.invalid/private")!,
                NSFilePathErrorKey: stagedPath,
            ])
        )

        let file = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first
        )
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(text.contains("example.invalid"))
        XCTAssertFalse(text.contains("private/var"))
        XCTAssertFalse(text.contains("Mara"))
        XCTAssertTrue(text.contains("network.request_failed"))
        XCTAssertTrue(text.contains("NSURLErrorDomain#\(NSURLErrorTimedOut)"))
    }

    func testModelProgressPresentationUsesExactDurableByteFraction() {
        let presentation = IOSModelProgressPresentation.transfer(
            durableBytes: 25,
            catalogBytes: 100,
            bytesPerSecond: 5,
            estimatedSecondsRemaining: 15,
            formatBytes: { "\($0) B" }
        )

        XCTAssertEqual(
            presentation.indicator,
            .determinate(fraction: 0.25, accessibilityValue: "25% — 25 of 100 bytes")
        )
        XCTAssertEqual(presentation.detail, "25% · 25 B of 100 B · 5 B/s · about 15s remaining")
    }

    func testModelProgressPresentationNeverCountsBytesBeyondCatalogTotal() {
        let presentation = IOSModelProgressPresentation.transfer(
            durableBytes: 125,
            catalogBytes: 100,
            bytesPerSecond: 20,
            estimatedSecondsRemaining: 1,
            formatBytes: { "\($0) B" }
        )

        XCTAssertEqual(presentation.indicator, .indeterminate)
        XCTAssertEqual(presentation.detail, "Download complete — finishing setup.")
    }

    /// R321-07 / BKL-39: preverified reused shared bytes (such as `speech_tokenizer`)
    /// are called out separately so active transfer progress begins honestly at 0%
    /// of the remaining bytes to fetch.
    func testModelProgressPresentationSeparatesReusedSharedBytesFromActiveTransfer() {
        let initial = IOSModelProgressPresentation.transfer(
            durableBytes: 300,
            catalogBytes: 900,
            reusedBytes: 300,
            suffix: "Downloads require Wi-Fi",
            formatBytes: { "\($0) B" }
        )
        XCTAssertEqual(
            initial.indicator,
            .determinate(fraction: 0, accessibilityValue: "0% — 0 of 600 bytes")
        )
        XCTAssertEqual(
            initial.detail,
            "0% · 0 B of 600 B · 300 B already installed · Downloads require Wi-Fi"
        )

        let halfway = IOSModelProgressPresentation.transfer(
            durableBytes: 600,
            catalogBytes: 900,
            reusedBytes: 300,
            formatBytes: { "\($0) B" }
        )
        XCTAssertEqual(
            halfway.indicator,
            .determinate(fraction: 0.5, accessibilityValue: "50% — 300 of 600 bytes")
        )
        XCTAssertEqual(halfway.detail, "50% · 300 B of 600 B · 300 B already installed")

        // Edge cases: durableBytes < reusedBytes clamps cleanly to 0%; nil catalog subtracts reusedBytes.
        let underReused = IOSModelProgressPresentation.transfer(
            durableBytes: 100,
            catalogBytes: 900,
            reusedBytes: 300,
            formatBytes: { "\($0) B" }
        )
        XCTAssertEqual(
            underReused.indicator,
            .determinate(fraction: 0, accessibilityValue: "0% — 0 of 600 bytes")
        )
        let unknownTotal = IOSModelProgressPresentation.transfer(
            durableBytes: 500,
            catalogBytes: nil,
            reusedBytes: 300,
            formatBytes: { "\($0) B" }
        )
        XCTAssertEqual(unknownTotal.indicator, .indeterminate)
        XCTAssertEqual(unknownTotal.detail, "200 B downloaded · 300 B already installed")
    }

    /// R321-06 / M-2: untyped Cocoa/system errors and `LongFormPlanningError` must
    /// render localized path-free copy instead of leaking raw paths or enum text.
    func testPresentationErrorFormattersNeverLeakRawPaths() {
        let presentation = VocelloPresentationText()
        let rawPathError = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadNoSuchFileError,
            userInfo: [
                NSLocalizedDescriptionKey: "The file '/Users/example/Library/Voices/secret.wav' couldn't be opened.",
            ]
        )

        let savedVoiceMessage = presentation.savedVoiceErrorMessage(rawPathError)
        XCTAssertFalse(savedVoiceMessage.contains("/Users/example"))
        XCTAssertEqual(savedVoiceMessage, presentation.savedVoiceOperationFailed)

        let spanMessage = presentation.longFormPlanningErrorMessage(LongFormPlanningError.protectedSpanExceedsTokenLimit)
        XCTAssertFalse(spanMessage.contains("protectedSpanExceedsTokenLimit"))
        XCTAssertFalse(spanMessage.isEmpty)

        let manifestMessage = presentation.longFormPlanningErrorMessage(
            LongFormPlanningError.invalidManifest("/Users/example/manifest.json")
        )
        XCTAssertFalse(manifestMessage.contains("/Users/example"))

        let cancelMessage = presentation.batchCancellationErrorDetail(rawPathError)
        XCTAssertFalse(cancelMessage.contains("/Users/example"))
        XCTAssertEqual(cancelMessage, presentation.batchCancellationFallback)

        let startupMessage = presentation.startupFailureMessage(for: rawPathError)
        XCTAssertFalse(startupMessage.contains("/Users/example"))
        XCTAssertEqual(startupMessage, presentation.startupOperationFailed)
    }

    /// R321-06 / L-1: once Pro Export is unlocked, a slow or hung StoreKit product
    /// metadata load must never block Export Now, while active purchase/restore
    /// operations still disable buttons.
    func testExportPurchaseSheetPolicyNeverBlocksUnlockedExportOnMetadataLoad() {
        XCTAssertFalse(
            IOSExportPurchaseSheetPolicy.isBusy(
                access: .unlocked, operation: .loading, hasAttemptedProductLoad: false
            )
        )
        XCTAssertFalse(
            IOSExportPurchaseSheetPolicy.isBusy(
                access: .unlocked, operation: .idle, hasAttemptedProductLoad: false
            )
        )
        XCTAssertTrue(
            IOSExportPurchaseSheetPolicy.isBusy(
                access: .unlocked, operation: .purchasing, hasAttemptedProductLoad: true
            )
        )
        XCTAssertTrue(
            IOSExportPurchaseSheetPolicy.isBusy(
                access: .unlocked, operation: .restoring, hasAttemptedProductLoad: true
            )
        )
        XCTAssertTrue(
            IOSExportPurchaseSheetPolicy.isBusy(
                access: .locked, operation: .idle, hasAttemptedProductLoad: false
            )
        )
        XCTAssertFalse(
            IOSExportPurchaseSheetPolicy.isBusy(
                access: .locked, operation: .idle, hasAttemptedProductLoad: true
            )
        )
    }

    func testModelProgressFinalizationPhasesAreIndeterminate() {
        XCTAssertEqual(IOSModelProgressPresentation.verification.indicator, .indeterminate)
        XCTAssertEqual(
            IOSModelProgressPresentation.verification.detail,
            "Checking downloaded files."
        )
        XCTAssertEqual(IOSModelProgressPresentation.installation.indicator, .indeterminate)
        XCTAssertEqual(
            IOSModelProgressPresentation.installation.detail,
            "Making the model available offline."
        )
        let retry = IOSModelProgressPresentation.retrying(
            retryCount: 1,
            reason: "Integrity verification"
        )
        XCTAssertEqual(retry.indicator, .indeterminate)
        XCTAssertEqual(
            retry.detail,
            "Preparing retry 1: Integrity verification. Verified files will be reused."
        )
    }

    func testModelProgressIncompleteRailRetainsVisibleTrackAtPixelBoundary() {
        XCTAssertEqual(
            IOSModelProgressPresentation.visibleDeterminateFillWidth(
                fraction: 0.9995,
                width: 300,
                thickness: 6
            ),
            294
        )
        XCTAssertEqual(
            IOSModelProgressPresentation.visibleDeterminateFillWidth(
                fraction: 0.5,
                width: 300,
                thickness: 6
            ),
            150
        )
        XCTAssertEqual(
            IOSModelProgressPresentation.visibleDeterminateFillWidth(
                fraction: 1,
                width: 300,
                thickness: 6
            ),
            300
        )
    }

    private func snapshot(headroom: UInt64, footprint: UInt64) -> IOSMemorySnapshot {
        IOSMemorySnapshot(
            processRole: .app,
            pid: 1,
            capturedAtUptimeSeconds: 1,
            totalDeviceRAMBytes: 8_000 * 1_048_576,
            availableHeadroomBytes: headroom,
            residentBytes: footprint,
            physFootprintBytes: footprint,
            compressedBytes: 0,
            gpuAllocatedBytes: nil,
            gpuRecommendedWorkingSetBytes: nil,
            hasUnifiedMemory: true
        )
    }
}

/// Skips the data-protection class (it is iOS-only; the macOS host would reject it) and fails
/// every metadata write to items named `failingName`, so a test can place one fault.
private final class StorageProtectionFaultFileManager: FileManager {
    private let failingName: String

    init(failingName: String) {
        self.failingName = failingName
        super.init()
    }

    override func setAttributes(
        _ attributes: [FileAttributeKey: Any],
        ofItemAtPath path: String
    ) throws {
        if URL(fileURLWithPath: path).lastPathComponent == failingName {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard attributes[.protectionKey] == nil else { return }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}

/// Skips the data-protection class like `StorageProtectionFaultFileManager` and fails only the
/// second of the two `.posixPermissions` writes around a read-only file's metadata window: the
/// widening (owner write added) succeeds, the restore (owner write removed) fails.
private final class StorageProtectionModeRestoreFaultFileManager: FileManager {
    override func setAttributes(
        _ attributes: [FileAttributeKey: Any],
        ofItemAtPath path: String
    ) throws {
        if let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue, mode & 0o200 == 0 {
            throw CocoaError(.fileWriteNoPermission)
        }
        guard attributes[.protectionKey] == nil else { return }
        try super.setAttributes(attributes, ofItemAtPath: path)
    }
}
