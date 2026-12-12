import CryptoKit
import Foundation
@testable import QwenVoiceCore
import Synchronization
import XCTest

final class ModelDownloadLifecycleTests: XCTestCase {
    private var ledgerVerifiedFile: IOSModelDownloadLedger.VerifiedFile {
        .init(
            relativePath: "weights/model.safetensors",
            expectedSize: 42,
            sha256: String(repeating: "b", count: 64)
        )
    }

    private func ledgerRequest(
        logicalRequestID: String,
        artifactVersion: String = "v1",
        status: IOSModelDownloadLedger.Status,
        receivedBytes: Int64,
        verifiedFiles: [IOSModelDownloadLedger.VerifiedFile]
    ) -> IOSModelDownloadLedger.Request {
        .init(
            logicalRequestID: logicalRequestID,
            modelID: "model-a",
            artifactVersion: artifactVersion,
            repo: "org/model",
            revision: String(repeating: "a", count: 40),
            targetFolder: "model-a",
            expectedFiles: ["weights/model.safetensors"],
            verifiedFiles: verifiedFiles,
            retryCount: 0,
            receivedBytes: receivedBytes,
            totalBytes: 42,
            status: status
        )
    }

    private actor EventRecorder {
        private var values: [String] = []

        func append(_ value: String) {
            values.append(value)
        }

        func snapshot() -> [String] {
            values
        }
    }

    private actor SuspensionGate {
        private var isOpen = false
        private var continuation: CheckedContinuation<Void, Never>?

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            isOpen = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func identity(
        request: String = "request-a",
        model: String = "model-a",
        artifact: String = "v1",
        path: String = "weights/model.safetensors"
    ) -> ModelDownloadTaskIdentity {
        ModelDownloadTaskIdentity(
            logicalRequestID: request,
            modelID: model,
            artifactVersion: artifact,
            relativePath: path,
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64)
        )
    }

    func testTaskIdentityRoundTripsWithoutURLOrFilesystemPath() throws {
        let original = identity()
        let encoded = try XCTUnwrap(original.encodedTaskDescription)
        let decoded = try XCTUnwrap(ModelDownloadTaskIdentity.decode(taskDescription: encoded))

        XCTAssertEqual(decoded, original)
        XCTAssertFalse(encoded.contains("https"))
        XCTAssertFalse(encoded.contains("/Users/"))
    }

    func testArtifactURLPolicyRejectsUnsafeInitialHostsAndRedirects() throws {
        let policy = ModelArtifactURLPolicy(
            allowedInitialHosts: ["huggingface.co"],
            allowedRedirectHostSuffixes: ["huggingface.co", "hf.co"]
        )
        let source = try XCTUnwrap(URL(string: "https://huggingface.co/org/model/resolve/"))
        XCTAssertTrue(policy.allowsInitialRequest(source))
        XCTAssertTrue(policy.allowsRedirect(
            from: source,
            to: try XCTUnwrap(URL(string: "https://cdn-lfs.huggingface.co/object"))
        ))
        XCTAssertTrue(policy.allowsRedirect(
            from: source,
            to: try XCTUnwrap(URL(string: "https://cas-bridge.xethub.hf.co/object"))
        ))
        for value in [
            "http://huggingface.co/object",
            "https://attacker.invalid/object",
            "https://127.0.0.1/object",
            "https://localhost/object",
            "https://user:secret@huggingface.co/object",
        ] {
            XCTAssertFalse(policy.allowsRedirect(
                from: source,
                to: try XCTUnwrap(URL(string: value))
            ), value)
        }
        XCTAssertFalse(policy.allowsRedirect(
            from: try XCTUnwrap(URL(string: "https://attacker.invalid/source")),
            to: try XCTUnwrap(URL(string: "https://huggingface.co/object"))
        ))
    }

    func testTaskIdentityRejectsMissingDigestUnsafePathAndUnsafeIdentity() {
        let missingDigest = ModelDownloadTaskIdentity(
            logicalRequestID: "request",
            modelID: "model",
            artifactVersion: "v1",
            relativePath: "weights/model.safetensors",
            expectedSize: 42,
            expectedSHA256: nil
        )
        let unsafePath = ModelDownloadTaskIdentity(
            logicalRequestID: "request",
            modelID: "model",
            artifactVersion: "v1",
            relativePath: "../model.safetensors",
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64)
        )
        let unsafeModel = ModelDownloadTaskIdentity(
            logicalRequestID: "request",
            modelID: "https://attacker.invalid/model",
            artifactVersion: "v1",
            relativePath: "weights/model.safetensors",
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64)
        )

        for identity in [missingDigest, unsafePath, unsafeModel] {
            XCTAssertFalse(identity.isValidProductionIdentity)
            XCTAssertNil(identity.encodedTaskDescription)
            let plan = ModelDownloadTaskReconciler.plan(
                expected: [self.identity()],
                existing: [ModelDownloadExistingTask(taskID: 1, identity: identity)]
            )
            XCTAssertEqual(plan.cancelledTaskIDs, [1])
        }
    }

    func testExistingTaskIsAdoptedWithNoDuplicateCreation() {
        let expected = identity()
        let plan = ModelDownloadTaskReconciler.plan(
            expected: [expected],
            existing: [ModelDownloadExistingTask(taskID: 7, identity: expected)]
        )

        XCTAssertEqual(plan.adoptedTaskByReconciliationKey, [expected.relativePath: 7])
        XCTAssertTrue(plan.cancelledTaskIDs.isEmpty)
        XCTAssertTrue(plan.missingReconciliationKeys.isEmpty)
    }

    func testUnknownStaleAndDuplicateTasksAreCancelled() {
        let expected = identity()
        let stale = identity(artifact: "v0")
        let plan = ModelDownloadTaskReconciler.plan(
            expected: [expected],
            existing: [
                ModelDownloadExistingTask(taskID: 4, identity: nil),
                ModelDownloadExistingTask(taskID: 3, identity: stale),
                ModelDownloadExistingTask(taskID: 2, identity: expected),
                ModelDownloadExistingTask(taskID: 8, identity: expected),
            ]
        )

        XCTAssertEqual(plan.adoptedTaskByReconciliationKey, [expected.relativePath: 2])
        XCTAssertEqual(plan.cancelledTaskIDs, [3, 4, 8])
        XCTAssertTrue(plan.missingReconciliationKeys.isEmpty)
    }

    func testMissingTaskIsCreatedOnlyForMissingIdentity() {
        let first = identity(path: "a.safetensors")
        let second = identity(path: "b.safetensors")
        let plan = ModelDownloadTaskReconciler.plan(
            expected: [first, second],
            existing: [ModelDownloadExistingTask(taskID: 1, identity: first)]
        )
        XCTAssertEqual(plan.missingReconciliationKeys, ["b.safetensors"])
    }

    func testProgressPreservesValidRelaunchFloorButDropsInvalidatedRetryBytes() {
        XCTAssertEqual(
            ModelDownloadProgressReconciler.visibleBytes(current: 20, persisted: 40, total: 100),
            40
        )
        XCTAssertEqual(
            ModelDownloadProgressReconciler.visibleBytes(current: 70, persisted: 40, total: 100),
            70
        )
        XCTAssertEqual(
            ModelDownloadProgressReconciler.visibleBytes(current: 120, persisted: 40, total: 100),
            100
        )
        XCTAssertEqual(
            ModelDownloadProgressReconciler.visibleBytes(
                current: 25,
                persisted: 100,
                total: 100,
                persistedBytesAreValid: false
            ),
            25
        )
    }

    func testExplicitInstallStartsFreshAfterTerminalTombstone() {
        let replacement = ledgerRequest(
            logicalRequestID: "new-request",
            status: .queued,
            receivedBytes: 0,
            verifiedFiles: []
        )

        for status in [
            IOSModelDownloadLedger.Status.cancelRequested,
            .installed,
            .deleted,
        ] {
            let terminal = ledgerRequest(
                logicalRequestID: "old-request",
                status: status,
                receivedBytes: 42,
                verifiedFiles: [ledgerVerifiedFile]
            )
            XCTAssertEqual(
                terminal.queuedForExplicitInstall(replacing: replacement),
                replacement,
                "\(status) must not carry terminal bytes into a fresh install"
            )
        }
    }

    func testExplicitRetryPreservesSameArtifactResumeEvidence() {
        let failed = ledgerRequest(
            logicalRequestID: "retained-request",
            status: .failed,
            receivedBytes: 21,
            verifiedFiles: [ledgerVerifiedFile]
        )
        let replacement = ledgerRequest(
            logicalRequestID: "new-request",
            status: .queued,
            receivedBytes: 0,
            verifiedFiles: []
        )

        let resumed = failed.queuedForExplicitInstall(replacing: replacement)
        XCTAssertEqual(resumed.logicalRequestID, "retained-request")
        XCTAssertEqual(resumed.status, .queued)
        XCTAssertEqual(resumed.receivedBytes, 21)
        XCTAssertEqual(resumed.verifiedFiles, [ledgerVerifiedFile])
    }

    func testExplicitRetryRejectsResumeEvidenceFromAnotherArtifact() {
        let failed = ledgerRequest(
            logicalRequestID: "retained-request",
            artifactVersion: "v1",
            status: .failed,
            receivedBytes: 21,
            verifiedFiles: [ledgerVerifiedFile]
        )
        let replacement = ledgerRequest(
            logicalRequestID: "new-request",
            artifactVersion: "v2",
            status: .queued,
            receivedBytes: 0,
            verifiedFiles: []
        )

        XCTAssertEqual(failed.queuedForExplicitInstall(replacing: replacement), replacement)
    }

    /// NET-1: what a launch does with each durable request. A failed request stays failed,
    /// keeping its staging for an explicit Retry, instead of re-downloading at every launch; a
    /// cancel intent or tombstone is discarded; interrupted live work is requeued.
    func testRestoreActionTable() {
        typealias Status = IOSModelDownloadLedger.Status
        func action(
            _ status: Status,
            artifactIsCurrent: Bool = true,
            targetIsInstalled: Bool = false
        ) -> IOSModelDownloadLedger.RestoreAction {
            ledgerRequest(
                logicalRequestID: "request",
                status: status,
                receivedBytes: 21,
                verifiedFiles: [ledgerVerifiedFile]
            ).restoreAction(artifactIsCurrent: artifactIsCurrent, targetIsInstalled: targetIsInstalled)
        }

        XCTAssertEqual(action(.failed), .keepFailed, "a failure never restarts on its own")
        XCTAssertEqual(action(.cancelRequested), .discard)
        XCTAssertEqual(action(.deleted), .discard)
        let live: [Status] = [.queued, .waitingForConnectivity, .downloading, .retrying, .verifying, .installing]
        for status in live {
            XCTAssertEqual(action(status), .requeue, "\(status)")
        }

        let nonTombstones: [Status] = live + [Status.failed, Status.installed]
        // Installed files win over every non-tombstone status.
        for status in nonTombstones {
            XCTAssertEqual(action(status, targetIsInstalled: true), .markInstalled, "\(status)")
        }
        XCTAssertEqual(action(.installed), .keepInstalled, "Install starts afresh")
        // An artifact this build no longer delivers is recorded failed, never resumed...
        for status in nonTombstones {
            XCTAssertEqual(action(status, artifactIsCurrent: false), .markFailed, "\(status)")
        }
        // ...while a durable cancel or tombstone always discards its staging.
        let tombstones: [Status] = [.cancelRequested, .deleted]
        for status in tombstones {
            XCTAssertEqual(action(status, artifactIsCurrent: false), .discard, "\(status)")
            XCTAssertEqual(action(status, targetIsInstalled: true), .discard, "\(status)")
        }

        // The kept failure still resumes from its verified work on an explicit Retry.
        let keptFailure = ledgerRequest(
            logicalRequestID: "kept-request",
            status: .failed,
            receivedBytes: 21,
            verifiedFiles: [ledgerVerifiedFile]
        )
        XCTAssertEqual(
            keptFailure.restoreAction(artifactIsCurrent: true, targetIsInstalled: false),
            .keepFailed
        )
        let retried = keptFailure.queuedForExplicitInstall(replacing: ledgerRequest(
            logicalRequestID: "new-request",
            status: .queued,
            receivedBytes: 0,
            verifiedFiles: []
        ))
        XCTAssertEqual(retried.logicalRequestID, "kept-request")
        XCTAssertEqual(retried.status, .queued)
        XCTAssertEqual(retried.verifiedFiles, [ledgerVerifiedFile])
    }

    func testDelegateProgressGateBoundsIngressAndAlwaysForwardsTerminalBytes() {
        var gate = ModelDownloadDelegateProgressGate()

        XCTAssertTrue(gate.shouldForward(
            taskID: 7,
            totalBytesWritten: 1,
            totalBytesExpected: 100,
            uptime: 10
        ))
        XCTAssertFalse(gate.shouldForward(
            taskID: 7,
            totalBytesWritten: 50,
            totalBytesExpected: 100,
            uptime: 10.1
        ))
        XCTAssertFalse(gate.shouldForward(
            taskID: 7,
            totalBytesWritten: 1,
            totalBytesExpected: 100,
            uptime: 10.5
        ))
        XCTAssertTrue(gate.shouldForward(
            taskID: 7,
            totalBytesWritten: 60,
            totalBytesExpected: 100,
            uptime: 10.5
        ))
        XCTAssertTrue(gate.shouldForward(
            taskID: 7,
            totalBytesWritten: 100,
            totalBytesExpected: 100,
            uptime: 10.51
        ))

        gate.finish(taskID: 7)
        XCTAssertTrue(gate.shouldForward(
            taskID: 7,
            totalBytesWritten: 1,
            totalBytesExpected: 100,
            uptime: 11
        ))
    }

    @concurrent func testDelegateTerminalSequencerAwaitsDurableStageBeforeCompletion() async {
        let sequencer = ModelDownloadDelegateTerminalSequencer()
        let suspension = SuspensionGate()
        let events = EventRecorder()

        sequencer.stage(taskID: 9) { @concurrent in
            await suspension.wait()
            await events.append("staged")
        }
        let completion = sequencer.complete(taskID: 9) { @concurrent in
            await events.append("completed")
        }

        await suspension.open()
        await completion.value

        let recordedEvents = await events.snapshot()
        XCTAssertEqual(recordedEvents, ["staged", "completed"])
        XCTAssertEqual(sequencer.pendingStageCount, 0)
    }

    func testDownloadedFileValidationStatsAtomicReplacementAuthoritatively() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let partial = root.appendingPathComponent("model.safetensors.partial")
        let durableTemporary = root.appendingPathComponent("background-download.tmp")
        try Data().write(to: partial)
        // Prime the URL metadata path with the old zero-byte file before replacing it,
        // matching the physical-device background download sequence.
        XCTAssertEqual(try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize, 0)

        let payload = Data(repeating: 0xA5, count: 8_193)
        try payload.write(to: durableTemporary)
        try FileManager.default.removeItem(at: partial)
        try FileManager.default.moveItem(at: durableTemporary, to: partial)

        let expectedSHA256 = try HuggingFaceDownloader.sha256Hex(for: partial)
        XCTAssertEqual(
            try HuggingFaceDownloader.authoritativeFileSize(at: partial),
            Int64(payload.count)
        )
        XCTAssertNoThrow(try HuggingFaceDownloader.validateDownloadedFile(
            at: partial,
            expectedSize: Int64(payload.count),
            sha256: expectedSHA256
        ))
        XCTAssertThrowsError(try HuggingFaceDownloader.validateDownloadedFile(
            at: partial,
            expectedSize: Int64(payload.count + 1),
            sha256: expectedSHA256
        ))
    }

    func testValidateDownloadedFileRefusesMissingOrMalformedSHA256() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let file = root.appendingPathComponent("model.safetensors")
        let payload = Data("vocello-digest-required".utf8)
        try payload.write(to: file)

        for badDigest in [nil, "", "   ", "not-a-digest", String(repeating: "a", count: 63)] as [String?] {
            XCTAssertThrowsError(
                try HuggingFaceDownloader.validateDownloadedFile(
                    at: file,
                    expectedSize: Int64(payload.count),
                    sha256: badDigest
                ),
                "digest \(String(describing: badDigest)) must be refused"
            ) { error in
                guard case HuggingFaceDownloader.DownloadError.integrityCheckFailed(_, let reason) = error else {
                    return XCTFail("expected integrityCheckFailed, got \(error)")
                }
                XCTAssertTrue(reason.contains("sha256"), reason)
            }
        }
    }

    @concurrent func testDownloadFilesRefusesPlanMissingSHA256BeforeAnyNetworkTransfer() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let host = "bkl79-\(UUID().uuidString.lowercased()).range-stub.invalid"
        let payload = Data("vocello-stub-bytes".utf8)
        RangeStubURLProtocol.install(host: host, payload: payload, faults: [:], ignoreRange: false)
        defer { RangeStubURLProtocol.uninstall(host: host) }

        let stubURL = URL(string: "https://\(host)/weights/model.safetensors")!
        let validSHA = String(repeating: "a", count: 64)
        let cases: [(name: String, files: [HuggingFaceDownloader.RepoFile], installed: [HuggingFaceDownloader.RepoFile]?)] = [
            (
                "nil-digest",
                [HuggingFaceDownloader.RepoFile(path: "weights/model.safetensors", size: Int64(payload.count), sha256: nil, absoluteURL: stubURL)],
                nil
            ),
            (
                "malformed-digest",
                [HuggingFaceDownloader.RepoFile(path: "weights/model.safetensors", size: Int64(payload.count), sha256: "not-hex", absoluteURL: stubURL)],
                nil
            ),
            (
                "files-missing-digest-with-valid-installedFiles",
                [HuggingFaceDownloader.RepoFile(path: "weights/model.safetensors", size: Int64(payload.count), sha256: nil, absoluteURL: stubURL)],
                [HuggingFaceDownloader.RepoFile(path: "weights/model.safetensors", size: Int64(payload.count), sha256: validSHA, absoluteURL: stubURL)]
            ),
        ]

        for testCase in cases {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [RangeStubURLProtocol.self]
            let downloader = HuggingFaceDownloader(
                progressHandler: nil,
                sessionConfiguration: configuration
            )
            let stagingRoot = root.appendingPathComponent("staging-\(testCase.name)", isDirectory: true)
            do {
                _ = try await downloader.downloadFiles(
                    testCase.files,
                    repo: "stub/model",
                    revision: String(repeating: "a", count: 40),
                    to: root.appendingPathComponent("models/\(testCase.name)", isDirectory: true),
                    stagingRoot: stagingRoot,
                    installedFiles: testCase.installed
                )
                XCTFail("\(testCase.name): downloadFiles must refuse missing/invalid SHA-256")
            } catch let error as HuggingFaceDownloader.DownloadError {
                guard case .integrityCheckFailed(let path, let reason) = error else {
                    return XCTFail("\(testCase.name): expected integrityCheckFailed, got \(error)")
                }
                XCTAssertEqual(path, "weights/model.safetensors", testCase.name)
                XCTAssertTrue(reason.contains("sha256"), "\(testCase.name): \(reason)")
            }
            XCTAssertTrue(
                RangeStubURLProtocol.requests(host: host).isEmpty,
                "\(testCase.name): refused plan must issue zero network requests"
            )
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: stagingRoot.appendingPathComponent("files").path),
                "\(testCase.name): refused plan must not create staging files directory"
            )
        }
    }

    func testRetryPolicySeparatesTransientPermanentTLSDiskAndIntegrity() {
        let transient = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
        let tls = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted)
        let disk = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotWriteToFile)

        guard case .retry = ModelDownloadRetryPolicy.disposition(
            error: transient,
            retryNumber: 1,
            integrityRetryAlreadyUsed: false
        ) else { return XCTFail("connection loss must retry") }
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(error: tls, retryNumber: 1, integrityRetryAlreadyUsed: false),
            .fail
        )
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(error: disk, retryNumber: 1, integrityRetryAlreadyUsed: false),
            .fail
        )

        let integrity = HuggingFaceDownloader.DownloadError.integrityCheckFailed(
            path: "weights",
            reason: "fixture"
        )
        guard case .retryClean = ModelDownloadRetryPolicy.disposition(
            error: integrity,
            retryNumber: 1,
            integrityRetryAlreadyUsed: false
        ) else { return XCTFail("first integrity mismatch must retry clean") }
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(
                error: integrity,
                retryNumber: 2,
                integrityRetryAlreadyUsed: true
            ),
            .fail
        )
    }

    /// NET-3: a TLS handshake reset (-1200, the catch-all for connection resets and Wi-Fi
    /// handoffs), a bad, empty or unparseable response and a disconnected background
    /// session retry within the unchanged bound, at every attempt and wrapped as the
    /// downloader reports them; certificate and trust failures never retry.
    func testFoundationErrorDispositionTablePerCodeAndRetryNumber() {
        func disposition(_ error: Error, _ retryNumber: Int) -> ModelDownloadRetryDisposition {
            ModelDownloadRetryPolicy.disposition(
                error: error,
                retryNumber: retryNumber,
                integrityRetryAlreadyUsed: false
            )
        }
        func wrapped(_ code: Int) -> Error {
            HuggingFaceDownloader.DownloadError.fileDownloadFailed(
                path: "weights/model.safetensors",
                underlying: NSError(domain: NSURLErrorDomain, code: code)
            )
        }
        let backoffByRetryNumber: [(retryNumber: Int, delay: Double)] = [(1, 1), (2, 2), (3, 4)]
        let transient: [(code: Int, name: String)] = [
            (NSURLErrorSecureConnectionFailed, "-1200 secure connection failed"),
            (NSURLErrorBadServerResponse, "-1011 bad server response"),
            (NSURLErrorZeroByteResource, "-1014 zero-byte resource"),
            (NSURLErrorCannotParseResponse, "-1017 cannot parse response"),
            (NSURLErrorBackgroundSessionInUseByAnotherProcess, "-996 background session in use"),
            (NSURLErrorBackgroundSessionWasDisconnected, "-997 background session disconnected"),
            (NSURLErrorNetworkConnectionLost, "-1005 connection lost"),
            (NSURLErrorTimedOut, "-1001 timed out"),
        ]
        XCTAssertEqual(ModelDownloadRetryPolicy.maxRetryNumber, 3, "the retry bound is unchanged")
        for (code, name) in transient {
            for (retryNumber, delay) in backoffByRetryNumber {
                XCTAssertEqual(
                    disposition(NSError(domain: NSURLErrorDomain, code: code), retryNumber),
                    .retry(afterSeconds: delay),
                    "\(name), retry \(retryNumber)"
                )
                XCTAssertEqual(
                    disposition(wrapped(code), retryNumber),
                    .retry(afterSeconds: delay),
                    "\(name) as a file failure, retry \(retryNumber)"
                )
            }
            XCTAssertEqual(
                disposition(wrapped(code), ModelDownloadRetryPolicy.maxRetryNumber + 1),
                .fail,
                "\(name) stops at the bound"
            )
            XCTAssertEqual(
                HuggingFaceDownloader.rangeRetryDelay(for: wrapped(code), retryNumber: 1),
                1,
                "\(name) retries the one range it hit"
            )
        }

        let permanent: [(code: Int, name: String)] = [
            (NSURLErrorServerCertificateHasBadDate, "-1201 certificate has bad date"),
            (NSURLErrorServerCertificateUntrusted, "-1202 certificate untrusted"),
            (NSURLErrorServerCertificateHasUnknownRoot, "-1203 certificate has unknown root"),
            (NSURLErrorServerCertificateNotYetValid, "-1204 certificate not yet valid"),
            (NSURLErrorClientCertificateRejected, "-1205 client certificate rejected"),
            (NSURLErrorClientCertificateRequired, "-1206 client certificate required"),
            (NSURLErrorCannotWriteToFile, "-3003 cannot write to file"),
        ]
        for (code, name) in permanent {
            for retryNumber in 1...(ModelDownloadRetryPolicy.maxRetryNumber + 1) {
                XCTAssertEqual(
                    disposition(NSError(domain: NSURLErrorDomain, code: code), retryNumber),
                    .fail,
                    "\(name), retry \(retryNumber)"
                )
                XCTAssertEqual(
                    disposition(wrapped(code), retryNumber),
                    .fail,
                    "\(name) as a file failure, retry \(retryNumber)"
                )
            }
            XCTAssertNil(
                HuggingFaceDownloader.rangeRetryDelay(for: wrapped(code), retryNumber: 1),
                "\(name) never retries a range"
            )
        }
        XCTAssertEqual(disposition(wrapped(NSURLErrorCancelled), 1), .cancelled)
    }

    /// E-02: the cancellation classifier the downloader and the iPhone coordinator share.
    func testCancellationClassifierSeparatesCancellationsFromFailures() {
        typealias DownloadError = HuggingFaceDownloader.DownloadError
        let cancellations: [Error] = [
            CancellationError(),
            DownloadError.cancelled,
            DownloadError.fileDownloadFailed(path: "config.json", underlying: URLError(.cancelled)),
            URLError(.cancelled),
        ]
        for error in cancellations {
            XCTAssertTrue(ModelDownloadRetryPolicy.isCancellation(error), "\(error)")
        }
        let failures: [Error] = [
            DownloadError.httpError(statusCode: 404, path: "config.json"),
            DownloadError.fileDownloadFailed(path: "config.json", underlying: URLError(.secureConnectionFailed)),
            DownloadError.integrityCheckFailed(path: "config.json", reason: "fixture"),
            URLError(.timedOut),
            CocoaError(.fileWriteOutOfSpace),
        ]
        for error in failures {
            XCTAssertFalse(ModelDownloadRetryPolicy.isCancellation(error), "\(error)")
        }
    }

    /// E-02: a failed file's error is what the run reports, never the `.cancelled` its
    /// stopped siblings end with (on the Mac that `.cancelled` hid the failure reason, on the
    /// iPhone it left the row at Cancelling); a run cancelled first reports its cancellation.
    @concurrent func testARunReportsItsRootFailureRatherThanASiblingsCancellation() async {
        typealias DownloadError = HuggingFaceDownloader.DownloadError
        let registry = HuggingFaceDownloader.DownloadStateRegistry(repositoryProgressHandler: nil)

        await registry.recordFailureAndCancelPeers(
            DownloadError.httpError(statusCode: 404, path: "weights/model.safetensors")
        )
        let siblingsStopped = await registry.cancellationRequested()
        XCTAssertTrue(siblingsStopped, "a failed file stops its siblings")
        // The stopped siblings end with `.cancelled`, or fail on their own afterwards.
        await registry.recordFailureAndCancelPeers(DownloadError.cancelled)
        await registry.recordFailureAndCancelPeers(
            DownloadError.httpError(statusCode: 503, path: "config.json")
        )
        let reported = await registry.failureToReport(for: DownloadError.cancelled)
        guard case .httpError(let statusCode, _, _)? = reported as? DownloadError else {
            return XCTFail("the root failure must be reported, not \(reported)")
        }
        XCTAssertEqual(statusCode, 404)

        // A new run starts clean; a run cancelled first, as by a user's cancel, reports its
        // cancellation even when a file fails afterwards.
        await registry.resetForNewRepositoryDownload(preserveUnclaimedCompletions: false)
        await registry.requestCancellation()
        await registry.recordFailureAndCancelPeers(
            DownloadError.httpError(statusCode: 503, path: "config.json")
        )
        let afterUserCancel = await registry.failureToReport(for: DownloadError.cancelled)
        XCTAssertTrue(ModelDownloadRetryPolicy.isCancellation(afterUserCancel), "\(afterUserCancel)")

        // A cancellation is never recorded as the root failure.
        await registry.resetForNewRepositoryDownload(preserveUnclaimedCompletions: false)
        await registry.recordFailureAndCancelPeers(
            DownloadError.fileDownloadFailed(path: "config.json", underlying: URLError(.cancelled))
        )
        let afterTaskCancel = await registry.failureToReport(for: DownloadError.cancelled)
        XCTAssertTrue(ModelDownloadRetryPolicy.isCancellation(afterTaskCancel), "\(afterTaskCancel)")
    }

    func testHTTPRetryAfterIsCappedAndPermanent4xxFails() {
        let throttled = HuggingFaceDownloader.DownloadError.httpError(
            statusCode: 429,
            path: "weights",
            retryAfterSeconds: 900
        )
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(
                error: throttled,
                retryNumber: 1,
                integrityRetryAlreadyUsed: false
            ),
            .retry(afterSeconds: 300)
        )
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(
                error: HuggingFaceDownloader.DownloadError.httpError(statusCode: 404, path: "weights"),
                retryNumber: 1,
                integrityRetryAlreadyUsed: false
            ),
            .fail
        )
        for status in [408, 500, 503] {
            let error = HuggingFaceDownloader.DownloadError.httpError(
                statusCode: status,
                path: "weights"
            )
            guard case .retry = ModelDownloadRetryPolicy.disposition(
                error: error,
                retryNumber: 3,
                integrityRetryAlreadyUsed: false
            ) else { return XCTFail("HTTP \(status) must retry through attempt three") }
            XCTAssertEqual(
                ModelDownloadRetryPolicy.disposition(
                    error: error,
                    retryNumber: 4,
                    integrityRetryAlreadyUsed: false
                ),
                .fail
            )
        }
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(
                error: CancellationError(),
                retryNumber: 1,
                integrityRetryAlreadyUsed: false
            ),
            .cancelled
        )
    }

    func testBackgroundCompletionWaitsForDurablePostprocessingAndDeliversOnce() {
        var eventsFirst = ModelDownloadBackgroundCompletionGate()
        XCTAssertFalse(eventsFirst.markEventsFinished())
        XCTAssertTrue(eventsFirst.markPostprocessingFinished())
        XCTAssertFalse(eventsFirst.markPostprocessingFinished())
        XCTAssertFalse(eventsFirst.markEventsFinished())

        eventsFirst.resetForRequest()
        XCTAssertFalse(eventsFirst.completionDelivered)
        XCTAssertFalse(eventsFirst.markPostprocessingFinished())
        XCTAssertTrue(eventsFirst.markEventsFinished())

        // RB-08: coordinator-deferred completion defaults false for standalone callers and
        // preserves an already-delivered events signal across a request reset until postprocessing ends.
        XCTAssertFalse(HuggingFaceDownloader.Configuration().defersBackgroundEventCompletionToCaller)
        var deferred = ModelDownloadBackgroundCompletionGate()
        XCTAssertFalse(deferred.markEventsFinished())
        deferred.resetForRequest()
        XCTAssertTrue(deferred.eventsFinished, "undelivered background wake must survive request reset")
        XCTAssertTrue(deferred.markPostprocessingFinished(), "flushes once coordinator postprocessing completes")
        XCTAssertFalse(deferred.markPostprocessingFinished(), "never delivers twice")
    }

    /// RB-06 / NET-1: a superseded 3.0 `.installed` request marked `.failed` during 3.1 launch
    /// restore (`restoreAction(artifactIsCurrent: false, ...) == .markFailed`) must NOT count as
    /// a failure of the current 3.1 artifact, or the RF-59 upgrade prompt is silently suppressed.
    func testLedgerCurrentArtifactFailedIgnoresSupersededAppVersionArtifact() {
        var superseded = ledgerRequest(
            logicalRequestID: "req-v30",
            artifactVersion: "v3.0",
            status: .installed,
            receivedBytes: 42,
            verifiedFiles: [ledgerVerifiedFile]
        )
        XCTAssertEqual(
            superseded.restoreAction(artifactIsCurrent: false, targetIsInstalled: false),
            .markFailed
        )
        superseded.status = .failed
        let upgradedLedger = IOSModelDownloadLedger(requests: [superseded])
        XCTAssertFalse(
            upgradedLedger.isCurrentArtifactFailed(modelID: "model-a", artifactVersion: "v3.1"),
            "superseded 3.0 failure record must never suppress 3.1 upgrade prompt"
        )
        XCTAssertTrue(
            upgradedLedger.isCurrentArtifactFailed(modelID: "model-a", artifactVersion: "v3.0")
        )

        let currentFailed = ledgerRequest(
            logicalRequestID: "req-v31",
            artifactVersion: "v3.1",
            status: .failed,
            receivedBytes: 10,
            verifiedFiles: []
        )
        let currentLedger = IOSModelDownloadLedger(requests: [currentFailed])
        XCTAssertTrue(
            currentLedger.isCurrentArtifactFailed(modelID: "model-a", artifactVersion: "v3.1")
        )
    }

    /// RB-08: drives `HuggingFaceDownloader.urlSessionDidFinishEvents(forBackgroundURLSession:)`
    /// and `finishRun` directly without duplicating background session identifiers or leaking
    /// session delegates. Verifies:
    /// 1. `defersBackgroundEventCompletionToCaller == true` forwards `urlSessionDidFinishEvents`
    ///    immediately to the coordinator handler and does NOT double-flush in `finishRun`.
    /// 2. `defersBackgroundEventCompletionToCaller == false` gates `urlSessionDidFinishEvents`
    ///    until `finishRun` completes postprocessing.
    func testDeferredBackgroundEventCompletionForwardsDidFinishEventsDirectly() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-rb08-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let unauthenticatedFile = HuggingFaceDownloader.RepoFile(
            path: "model.safetensors",
            size: 16,
            sha256: nil
        )

        // 1. Deferred mode (iOS coordinator owns completion): forwards didFinishEvents directly,
        //    and finishRun does not flush a second time even if the internal gate is marked.
        let deferredID = "com.patricedery.vocello.test.rb08.deferred.\(UUID().uuidString)"
        var deferredEngineConfig = HuggingFaceDownloader.Configuration()
        deferredEngineConfig.defersBackgroundEventCompletionToCaller = true
        let deferredReceived = Mutex<[String]>([])
        let deferredDownloader = HuggingFaceDownloader(
            progressHandler: nil,
            sessionConfiguration: .background(withIdentifier: deferredID),
            engineConfiguration: deferredEngineConfig,
            backgroundSessionCompletionHandler: { identifier in
                deferredReceived.withLock { $0.append(identifier) }
            }
        )
        defer { deferredDownloader.invalidateSessions() }
        deferredDownloader.urlSessionDidFinishEvents(
            forBackgroundURLSession: deferredDownloader.primarySession
        )
        XCTAssertEqual(
            deferredReceived.withLock { $0 },
            [deferredID],
            "defersBackgroundEventCompletionToCaller=true must forward didFinishEvents directly"
        )
        deferredReceived.withLock { $0.removeAll() }
        _ = await deferredDownloader.state.markBackgroundEventsFinished()
        do {
            _ = try await deferredDownloader.downloadFiles(
                [unauthenticatedFile],
                repo: "org/model",
                revision: String(repeating: "a", count: 40),
                to: tempDir.appendingPathComponent("deferred", isDirectory: true)
            )
            XCTFail("expected fail-closed integrity error before network I/O")
        } catch {}
        XCTAssertEqual(
            deferredReceived.withLock { $0 },
            [],
            "finishRun must NOT flush background completion when defersBackgroundEventCompletionToCaller=true"
        )

        // 2. Non-deferred mode (standalone caller): gates didFinishEvents until finishRun runs.
        let gatedID = "com.patricedery.vocello.test.rb08.gated.\(UUID().uuidString)"
        var gatedEngineConfig = HuggingFaceDownloader.Configuration()
        gatedEngineConfig.defersBackgroundEventCompletionToCaller = false
        let gatedReceived = Mutex<[String]>([])
        let gatedDownloader = HuggingFaceDownloader(
            progressHandler: nil,
            sessionConfiguration: .background(withIdentifier: gatedID),
            engineConfiguration: gatedEngineConfig,
            backgroundSessionCompletionHandler: { identifier in
                gatedReceived.withLock { $0.append(identifier) }
            }
        )
        defer { gatedDownloader.invalidateSessions() }
        gatedDownloader.urlSessionDidFinishEvents(
            forBackgroundURLSession: gatedDownloader.primarySession
        )
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(
            gatedReceived.withLock { $0 },
            [],
            "defersBackgroundEventCompletionToCaller=false must stay gated until finishRun completes"
        )
        do {
            _ = try await gatedDownloader.downloadFiles(
                [unauthenticatedFile],
                repo: "org/model",
                revision: String(repeating: "a", count: 40),
                to: tempDir.appendingPathComponent("gated", isDirectory: true)
            )
            XCTFail("expected fail-closed integrity error before network I/O")
        } catch {}
        XCTAssertEqual(
            gatedReceived.withLock { $0 },
            [gatedID],
            "finishRun must flush gated background completion when defersBackgroundEventCompletionToCaller=false"
        )
    }

    /// RB-08: directly exercises `DownloadStateRegistry` background submission flushing across:
    /// - Path A: failed attempt 0 (unclaimed slot) followed by live retry attempt 1 on the same slot.
    /// - Path B: >6-file rollover live task submitted while initial slots are still draining/verifying.
    func testDownloadStateRegistryBackgroundSubmissionFlushHandlesRetriesAndRollover() async {
        let registry = HuggingFaceDownloader.DownloadStateRegistry(repositoryProgressHandler: nil)

        // Path A: attempt 0 fails before claiming slot (dead adopted task), attempt 1 submits live task.
        await registry.resetForNewRepositoryDownload(preserveUnclaimedCompletions: false)
        let operation1 = HuggingFaceDownloader.RepositoryOperation(
            request: .init(logicalRequestID: "req-retry", modelID: "model-a", artifactVersion: "v1"),
            generation: 1
        )
        await registry.beginRepositoryDownload(totalBytes: 42, totalFiles: 1, operation: operation1)
        await registry.beginBackgroundSubmissionBatch(slots: 1)
        let retryFlush = await registry.completeBackgroundSubmissionSlot(submittedLiveTask: true)
        XCTAssertEqual(
            retryFlush,
            .init(shouldFlush: true, operation: operation1)
        )
        let duplicateAfterRetry = await registry.completeBackgroundSubmissionSlot(submittedLiveTask: false)
        XCTAssertFalse(duplicateAfterRetry.shouldFlush, "never double-flushes after retry submission")

        // Path B: rollover file 7 submits live task while initial files 2..6 are still draining & verifying.
        await registry.resetForNewRepositoryDownload(preserveUnclaimedCompletions: false)
        let operation2 = HuggingFaceDownloader.RepositoryOperation(
            request: .init(logicalRequestID: "req-rollover", modelID: "model-a", artifactVersion: "v1"),
            generation: 2
        )
        await registry.beginRepositoryDownload(totalBytes: 42, totalFiles: 2, operation: operation2)
        await registry.beginBackgroundSubmissionBatch(slots: 2)
        let file1Drained = await registry.completeBackgroundSubmissionSlot(submittedLiveTask: false)
        XCTAssertFalse(file1Drained.shouldFlush, "parked file drain alone must not flush")

        // Rollover file 7 starts and submits live task before file 2 finishes verifying.
        await registry.beginFileVerification()
        let rolloverWhileBusy = await registry.recordLiveBackgroundTaskSubmitted()
        XCTAssertFalse(
            rolloverWhileBusy.shouldFlush,
            "rollover live submission must latch until remaining initial slots & verification finish"
        )
        let file2SlotDoneWhileVerifying = await registry.completeBackgroundSubmissionSlot(submittedLiveTask: false)
        XCTAssertFalse(
            file2SlotDoneWhileVerifying.shouldFlush,
            "must still wait for active file verification to finish"
        )
        let flushedAfterVerify = await registry.endFileVerification()
        XCTAssertEqual(
            flushedAfterVerify,
            .init(shouldFlush: true, operation: operation2),
            "latched rollover live submission must flush as soon as verification drains"
        )
        let noDoubleFlush = await registry.endFileVerification()
        XCTAssertFalse(noDoubleFlush.shouldFlush, "latched rollover flush must fire exactly once")
        await registry.finishRepositoryDownload()
    }

    func testVerifiedReceiptInvalidatesOnProcessOrMetadataChange() {
        let receipt = VerifiedArtifactReceipt(
            relativePath: "weights/model.safetensors",
            artifactVersion: "v1",
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64),
            fileSize: 42,
            modificationTimeNanoseconds: 100,
            fileIdentifier: 7,
            verificationProcessGeneration: "process-a"
        )
        XCTAssertTrue(receipt.matches(
            relativePath: "weights/model.safetensors",
            artifactVersion: "v1",
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64),
            fileSize: 42,
            modificationTimeNanoseconds: 100,
            fileIdentifier: 7,
            processGeneration: "process-a"
        ))
        XCTAssertFalse(receipt.matches(
            relativePath: "weights/model.safetensors",
            artifactVersion: "v1",
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64),
            fileSize: 42,
            modificationTimeNanoseconds: 101,
            fileIdentifier: 7,
            processGeneration: "process-a"
        ))
        XCTAssertFalse(receipt.matches(
            relativePath: "weights/model.safetensors",
            artifactVersion: "v1",
            expectedSize: 42,
            expectedSHA256: String(repeating: "a", count: 64),
            fileSize: 42,
            modificationTimeNanoseconds: 100,
            fileIdentifier: 7,
            processGeneration: "process-b"
        ))
    }

    func testRangeValidationAcceptsExactAndRejectsIgnoredOrMalformedResponses() {
        XCTAssertTrue(HuggingFaceDownloader.contentRange("bytes 100-199/1000", startsAt: 100))
        XCTAssertTrue(HuggingFaceDownloader.contentRange("bytes 100-199/1000", matchesStart: 100, end: 199))
        XCTAssertFalse(HuggingFaceDownloader.contentRange(nil, startsAt: 100))
        XCTAssertFalse(HuggingFaceDownloader.contentRange("bytes 0-999/1000", startsAt: 100))
        XCTAssertFalse(HuggingFaceDownloader.contentRange("bytes 100-*/1000", startsAt: 100))
        XCTAssertFalse(HuggingFaceDownloader.contentRange("bytes 100-200/1000", matchesStart: 100, end: 199))
    }

    func testLedgerRoundTripAndAtomicReplacement() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IOSModelDownloadLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))
        let request = IOSModelDownloadLedger.Request(
            logicalRequestID: "logical",
            modelID: "model",
            artifactVersion: "v1",
            repo: "org/repo",
            revision: String(repeating: "a", count: 40),
            targetFolder: "model-folder",
            expectedFiles: ["weights/model.safetensors"],
            verifiedFiles: [],
            retryCount: 0,
            receivedBytes: 12,
            totalBytes: 42,
            status: .downloading
        )
        try store.save(IOSModelDownloadLedger(requests: [request]))
        XCTAssertEqual(try store.load().requests, [request])

        var updated = request
        updated.receivedBytes = 20
        try store.save(IOSModelDownloadLedger(requests: [updated]))
        XCTAssertEqual(try store.load().requests.first?.receivedBytes, 20)
    }

    func testFailedTerminalWriteCannotRequeueVerifiedWorkAndRetryNeedsANewPermit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ledger.json")
        let store = IOSModelDownloadLedgerStore(fileURL: url)
        let full = IOSModelDownloadLedgerStore(fileURL: url) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        let row = ledgerRequest(
            logicalRequestID: "original", status: .queued, receivedBytes: 42, verifiedFiles: [ledgerVerifiedFile]
        )
        var ledger = IOSModelDownloadLedger(requests: [row])
        try store.saveQueuedRequests(&ledger)
        let previous = try XCTUnwrap(ledger.requests.first?.resumePermitID)
        ledger.requests[0].status = .downloading
        try store.save(ledger)
        XCTAssertEqual(try store.load(), ledger)
        let live = try Data(contentsOf: url)
        XCTAssertThrowsError(try full.saveTerminal(modelID: row.modelID, status: .failed))
        XCTAssertEqual(try Data(contentsOf: url), live, "The previous live JSON must really be on disk")
        var restored = try store.loadRecoveringUnusableDocument().ledger
        let failed = try XCTUnwrap(restored.requests.first)
        XCTAssertEqual(failed.restoreAction(artifactIsCurrent: true, targetIsInstalled: false), .keepFailed)
        XCTAssertEqual(failed.restoreAction(artifactIsCurrent: true, targetIsInstalled: true), .markInstalled)
        XCTAssertEqual(failed.verifiedFiles, row.verifiedFiles)
        XCTAssertEqual(failed.receivedBytes, 42)
        restored.requests[0] = failed.queuedForExplicitInstall(replacing: row)
        XCTAssertThrowsError(try full.saveQueuedRequests(&restored))
        XCTAssertEqual(try store.load().requests.first?.status, .failed, "An uncommitted Retry cannot revive the old row")
        try store.saveQueuedRequests(&restored)
        let queued = try XCTUnwrap(store.load().requests.first)
        XCTAssertNotEqual(try XCTUnwrap(queued.resumePermitID), previous)
        XCTAssertEqual(queued.logicalRequestID, row.logicalRequestID)
        XCTAssertEqual(queued.verifiedFiles, row.verifiedFiles)
        XCTAssertEqual(queued.restoreAction(artifactIsCurrent: true, targetIsInstalled: false), .requeue)
        try store.saveTerminal(modelID: row.modelID, status: .installed, receivedBytes: 42)
        let installed = try XCTUnwrap(store.load().requests.first)
        XCTAssertEqual(installed.status, .installed)
        XCTAssertNil(installed.resumePermitID)
    }

    func testBlockedPermitNeverRemovesOtherFilesAndReportsDualPersistenceFailure() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: root) }
        let url = root.appendingPathComponent("ledger.json")
        let store = IOSModelDownloadLedgerStore(fileURL: url)
        let row = ledgerRequest(logicalRequestID: "a", status: .queued, receivedBytes: 7, verifiedFiles: [])
        var ledger = IOSModelDownloadLedger(requests: [row])
        try store.saveQueuedRequests(&ledger)
        let files = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let permit = try XCTUnwrap(files.first { $0.pathExtension == "resume" })
        try manager.removeItem(at: permit)
        try manager.createDirectory(at: permit, withIntermediateDirectories: true)
        let sentinel = permit.appendingPathComponent("keep")
        try Data([1]).write(to: sentinel)
        XCTAssertThrowsError(try store.loadRecoveringUnusableDocument())
        XCTAssertFalse(manager.fileExists(atPath: store.unusableDocumentURL.path))
        let blocked = IOSModelDownloadLedgerStore(fileURL: url) { _, _ in throw CocoaError(.fileWriteOutOfSpace) }
        XCTAssertThrowsError(try blocked.saveTerminal(modelID: row.modelID, status: .failed)) { error in
            XCTAssertEqual(error as? IOSModelDownloadLedgerStore.TerminalError, .resumeSuppressionUnavailable)
        }
        try store.saveTerminal(modelID: row.modelID, status: .failed)
        XCTAssertEqual(try store.load().requests.first?.status, .failed)
        XCTAssertEqual(try Data(contentsOf: sentinel), Data([1]))
    }

    func testLegacyQueueUpgradesBeforeStartAndCancellationRemainsAuthoritative() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IOSModelDownloadLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))
        let row = ledgerRequest(
            logicalRequestID: "original", status: .verifying, receivedBytes: 42, verifiedFiles: [ledgerVerifiedFile]
        )
        try store.save(IOSModelDownloadLedger(requests: [row]))
        var restored = try store.load()
        XCTAssertNil(restored.requests[0].resumePermitID)
        XCTAssertEqual(restored.requests[0].restoreAction(artifactIsCurrent: true, targetIsInstalled: false), .requeue)
        restored.requests[0].status = .queued
        try store.saveQueuedRequests(&restored)
        XCTAssertNotNil(try store.load().requests.first?.resumePermitID)
        restored.requests[0].status = .cancelRequested
        try store.save(restored)
        XCTAssertThrowsError(try store.saveTerminal(modelID: row.modelID, status: .failed))
        XCTAssertEqual(try store.load().requests.first?.status, .cancelRequested)
        try store.saveTerminal(modelID: row.modelID, status: .deleted)
        XCTAssertEqual(try store.load().requests.first?.status, .deleted)
        XCTAssertNoThrow(try store.saveTerminal(modelID: "untracked", status: .deleted))
        XCTAssertThrowsError(try store.saveTerminal(modelID: "untracked", status: .failed))
    }

    /// IOS-20: an undecodable, invalid or newer-schema ledger is set aside once and
    /// installs continue on an empty ledger; a usable or missing one is untouched.
    func testUnusableLedgerIsSetAsideInsteadOfBlockingInstalls() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = IOSModelDownloadLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))

        let missing = try store.loadRecoveringUnusableDocument()
        XCTAssertNil(missing.setAsideReason)
        XCTAssertTrue(missing.ledger.requests.isEmpty)

        let valid = ledgerRequest(
            logicalRequestID: "logical",
            status: .downloading,
            receivedBytes: 12,
            verifiedFiles: []
        )
        try store.save(IOSModelDownloadLedger(requests: [valid]))
        let usable = try store.loadRecoveringUnusableDocument()
        XCTAssertNil(usable.setAsideReason)
        XCTAssertEqual(usable.ledger.requests, [valid])

        let newerSchema = Data(#"{"schemaVersion": 99, "requests": []}"#.utf8)
        for (document, expectLedgerError) in [
            (Data("not json".utf8), false),
            (newerSchema, true),
        ] {
            try document.write(to: store.fileURL)
            XCTAssertThrowsError(try store.load(), "the strict load still fails closed")
            let recovery = try store.loadRecoveringUnusableDocument()
            XCTAssertTrue(recovery.ledger.requests.isEmpty)
            XCTAssertEqual(recovery.setAsideReason is IOSModelDownloadLedgerError, expectLedgerError)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
            XCTAssertEqual(try Data(contentsOf: store.unusableDocumentURL), document, "kept for diagnosis")
            // Installs resume: the next save and load work on a fresh document.
            try store.save(IOSModelDownloadLedger(requests: [valid]))
            XCTAssertEqual(try store.load().requests, [valid])
        }

        var invalid = valid
        invalid.receivedBytes = 99
        let encoder = JSONEncoder()
        try encoder.encode(IOSModelDownloadLedger(requests: [invalid])).write(to: store.fileURL)
        let recovered = try store.loadRecoveringUnusableDocument()
        XCTAssertEqual(recovered.setAsideReason as? IOSModelDownloadLedgerError, .invalidDocument)
        XCTAssertTrue(recovered.ledger.requests.isEmpty)
    }

    func testArtifactUpdateMustReplaceSupersededLedgerRequestWholesale() throws {
        // Regression: a fully received request for a superseded (larger)
        // artifact cannot be resumed into a smaller replacement. Patching only
        // status/totalBytes leaves receivedBytes above the new total, which
        // fail-closes every subsequent ledger save ("ledger is invalid") and
        // bricks the visible Update/Retry loop.
        let installed = IOSModelDownloadLedger.Request(
            logicalRequestID: "old-logical",
            modelID: "pro_custom",
            artifactVersion: "2026.04.05.2",
            repo: "mlx-community/old-repo",
            revision: String(repeating: "a", count: 40),
            targetFolder: "pro_custom",
            expectedFiles: ["model.safetensors"],
            verifiedFiles: [
                .init(
                    relativePath: "model.safetensors",
                    expectedSize: 2_300_000_000,
                    sha256: String(repeating: "b", count: 64)
                ),
            ],
            retryCount: 0,
            receivedBytes: 2_300_000_000,
            totalBytes: 2_300_000_000,
            status: .installed
        )
        let replacement = IOSModelDownloadLedger.Request(
            logicalRequestID: "new-logical",
            modelID: "pro_custom",
            artifactVersion: "2026.07.26.1",
            repo: "PowerBeef02/new-repo",
            revision: String(repeating: "c", count: 40),
            targetFolder: "pro_custom",
            expectedFiles: ["model.safetensors"],
            verifiedFiles: [],
            retryCount: 0,
            receivedBytes: 0,
            totalBytes: 2_020_000_000,
            status: .queued
        )

        XCTAssertFalse(installed.hasSameArtifactIdentity(as: replacement))
        XCTAssertTrue(installed.hasSameArtifactIdentity(as: installed))

        // The trap: reusing the superseded entry with only status/totalBytes
        // patched produces an invalid document.
        var patched = installed
        patched.status = .queued
        patched.totalBytes = replacement.totalBytes
        XCTAssertThrowsError(
            try IOSModelDownloadLedger(requests: [patched]).validated()
        ) { error in
            XCTAssertEqual(error as? IOSModelDownloadLedgerError, .invalidDocument)
        }

        // The fix: wholesale replacement validates and round-trips.
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IOSModelDownloadLedgerStore(fileURL: root.appendingPathComponent("ledger.json"))
        try store.save(IOSModelDownloadLedger(requests: [replacement]))
        XCTAssertEqual(try store.load().requests, [replacement])
    }

    func testCorruptAndUnsupportedLedgerFailClosed() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("ledger.json")
        let store = IOSModelDownloadLedgerStore(fileURL: url)

        try Data("not-json".utf8).write(to: url)
        XCTAssertThrowsError(try store.load())

        try Data(#"{"schemaVersion":99,"requests":[]}"#.utf8).write(to: url)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? IOSModelDownloadLedgerError, .unsupportedSchema(99))
        }
    }

    func testLedgerRejectsAbsoluteTraversalAndDuplicateModelRequests() {
        func request(id: String, path: String) -> IOSModelDownloadLedger.Request {
            IOSModelDownloadLedger.Request(
                logicalRequestID: id,
                modelID: "model",
                artifactVersion: "v1",
                repo: "org/repo",
                revision: String(repeating: "a", count: 40),
                targetFolder: "model-folder",
                expectedFiles: [path],
                verifiedFiles: [],
                retryCount: 0,
                receivedBytes: 0,
                totalBytes: 42,
                status: .queued
            )
        }

        XCTAssertThrowsError(try IOSModelDownloadLedger(requests: [request(id: "a", path: "/tmp/file")]).validated())
        XCTAssertThrowsError(try IOSModelDownloadLedger(requests: [request(id: "a", path: "../file")]).validated())
        XCTAssertThrowsError(try IOSModelDownloadLedger(requests: [request(id: "a", path: "%2e%2e/file")]).validated())
        XCTAssertThrowsError(try IOSModelDownloadLedger(requests: [
            request(id: "a", path: "one"),
            request(id: "b", path: "two"),
        ]).validated())
    }

    func testLedgerRejectsMutableRevisionAndUnverifiedReceiptIdentity() {
        func request(revision: String, verifiedSHA: String?) -> IOSModelDownloadLedger.Request {
            IOSModelDownloadLedger.Request(
                logicalRequestID: "logical",
                modelID: "model",
                artifactVersion: "v1",
                repo: "org/repo",
                revision: revision,
                targetFolder: "model-folder",
                expectedFiles: ["weights/model.safetensors"],
                verifiedFiles: [IOSModelDownloadLedger.VerifiedFile(
                    relativePath: "weights/model.safetensors",
                    expectedSize: 42,
                    sha256: verifiedSHA
                )],
                retryCount: 0,
                receivedBytes: 42,
                totalBytes: 42,
                status: .verifying
            )
        }

        XCTAssertThrowsError(try IOSModelDownloadLedger(requests: [
            request(revision: "main", verifiedSHA: String(repeating: "a", count: 64))
        ]).validated())
        XCTAssertThrowsError(try IOSModelDownloadLedger(requests: [
            request(revision: String(repeating: "a", count: 40), verifiedSHA: nil)
        ]).validated())
    }

    func testDiagnosticsAreBoundedAndRecordTypedFailuresWithoutErrorText() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelDownloadDiagnosticsStore(directory: root)
        let cap = ModelDownloadDiagnosticsStore.maxRetainedRecords
        let failures = PrivateDiagnosticFixture.failures
        for index in 0..<(cap + 10) {
            store.recordFailure(
                classification: "network-\(index)",
                error: failures[index % failures.count]
            )
        }
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertLessThanOrEqual(files.count, cap)
        let payload = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined()
        PrivateDiagnosticFixture.assertNoPrivateContent(payload)
        XCTAssertFalse(payload.contains("example.invalid"))
        XCTAssertTrue(payload.contains("download.integrity_failed"))
        XCTAssertTrue(payload.contains("storage.permission_denied"))
    }

    func testModelManagementTraceIsCorrelatedOrderedAndRedacted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelDownloadDiagnosticsStore(
            directory: root,
            diagnosticTraceRunID: "ios-run-1"
        )
        store.recordEvent(
            layer: "url-session",
            event: "task-completed",
            modelID: "pro_custom",
            logicalRequestID: "request-1",
            operationGeneration: 7,
            artifactVersion: "speed-v1",
            durableBytes: 42,
            totalBytes: 100,
            error: HuggingFaceDownloader.DownloadError.fileDownloadFailed(
                path: PrivateDiagnosticFixture.path,
                underlying: URLError(.networkConnectionLost, userInfo: [
                    NSURLErrorFailingURLErrorKey: URL(string: "https://example.invalid/private")!,
                ])
            )
        )
        store.recordEvent(
            layer: "ledger",
            event: "write",
            modelID: "pro_custom",
            logicalRequestID: "request-1",
            operationGeneration: 7,
            artifactVersion: "speed-v1",
            durableBytes: 100,
            totalBytes: 100,
            ledgerStatus: "verifying"
        )

        let traceRoot = root.appendingPathComponent("trace", isDirectory: true)
            .appendingPathComponent("ios-run-1", isDirectory: true)
        let journal = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: traceRoot,
            includingPropertiesForKeys: nil
        ).first { $0.pathExtension == "jsonl" })
        let rows = try String(contentsOf: journal, encoding: .utf8)
            .split(separator: "\n")
            .map {
                try JSONDecoder().decode(
                ModelDownloadDiagnosticsStore.DeliveryEvent.self,
                    from: Data($0.utf8)
                )
            }
        XCTAssertEqual(rows.map(\.runID), ["ios-run-1", "ios-run-1"])
        XCTAssertEqual(rows.map(\.sequence), [1, 2])
        XCTAssertEqual(Set(rows.map(\.processInstanceID)).count, 1)
        XCTAssertEqual(rows.last?.ledgerStatus, "verifying")
        let failureSummary = try XCTUnwrap(rows.first?.errorMessage)
        XCTAssertTrue(failureSummary.hasPrefix("download.transfer_failed "))
        XCTAssertTrue(failureSummary.contains("underlying=\(NSURLErrorDomain)#\(URLError.Code.networkConnectionLost.rawValue)"))
        XCTAssertFalse(failureSummary.contains("example.invalid"))
        PrivateDiagnosticFixture.assertNoPrivateContent(failureSummary)
        XCTAssertNil(rows.last?.errorMessage)

        let attemptRoot = root.appendingPathComponent("attempts", isDirectory: true)
            .appendingPathComponent("ios-run-1", isDirectory: true)
        store.recordFailure(classification: "network", error: URLError(.timedOut))
        let attemptJournal = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: attemptRoot,
            includingPropertiesForKeys: nil
        ).first { $0.pathExtension == "jsonl" })
        XCTAssertTrue(try String(contentsOf: attemptJournal, encoding: .utf8).contains("network.request_failed"))
    }

    func testModelManagementTraceRetentionCoversOneWorstCaseTransferAndStaysBounded() {
        let oneHourLedgerWrites = 60 * 60 * 2
        let oneHourHeartbeats = 60 * 60 / 5
        XCTAssertGreaterThanOrEqual(
            ModelDownloadDiagnosticsStore.maxRetainedTraceEvents,
            oneHourLedgerWrites + oneHourHeartbeats
        )
        XCTAssertGreaterThan(ModelDownloadDiagnosticsStore.maxRetainedTraceBytes, 0)
        XCTAssertLessThanOrEqual(
            ModelDownloadDiagnosticsStore.maxRetainedTraceBytes,
            40 * 1_024 * 1_024
        )
    }

    func testDiagnosticsSummarizePhaseTimingWireBytesAndFinalIntegrity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelDownloadDiagnosticsStore(directory: root)

        func progress(_ phase: HuggingFaceDownloader.DownloadPhase) -> HuggingFaceDownloader.RepositoryProgress {
            HuggingFaceDownloader.RepositoryProgress(
                downloadedBytes: phase == .downloading ? 20 : 100,
                totalBytes: 100,
                completedFiles: phase == .downloading ? 0 : 1,
                totalFiles: 1,
                bytesPerSecond: phase == .downloading ? 10 : nil,
                isStalled: false,
                estimatedSecondsRemaining: phase == .downloading ? 8 : nil,
                retryCount: 1,
                statusMessage: nil,
                phase: phase
            )
        }

        store.record(progress: progress(.downloading))
        store.record(metrics: HuggingFaceDownloader.TransferMetrics(
            relativePath: "weights/model.safetensors",
            protocolName: "h3",
            redirectCount: 1,
            reusedConnection: true,
            cellular: false,
            constrained: false,
            expensive: false,
            transferredBytes: 120,
            durationSeconds: 2
        ))
        store.record(metrics: HuggingFaceDownloader.TransferMetrics(
            relativePath: nil,
            protocolName: "h3",
            redirectCount: 0,
            reusedConnection: true,
            cellular: false,
            constrained: false,
            expensive: false,
            transferredBytes: 20,
            durationSeconds: 0.1
        ))
        store.record(progress: progress(.verifying))
        store.record(progress: progress(.installing))
        store.recordSuccess(expectedBytes: 150, reusedBytes: 30)

        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let objects = try files.compactMap { file -> [String: Any]? in
            let data = try Data(contentsOf: file)
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let success = try XCTUnwrap(objects.first { $0["kind"] as? String == "success" })
        XCTAssertEqual(success["wireBytes"] as? Int, 120)
        XCTAssertEqual(success["controlBytes"] as? Int, 20)
        XCTAssertEqual(success["expectedBytes"] as? Int, 150)
        XCTAssertEqual(success["reusedBytes"] as? Int, 30)
        XCTAssertEqual(success["duplicateBytes"] as? Int, 0)
        XCTAssertEqual(success["retryCount"] as? Int, 1)
        XCTAssertEqual(success["protocols"] as? [String], ["h3"])
        XCTAssertEqual(success["finalIntegrity"] as? Bool, true)
        XCTAssertNotNil(success["thermalState"] as? String)
    }

    // MARK: - Typed retry reasons and per-range retry diagnostics

    private func diagnosticObjects(in root: URL) throws -> [[String: Any]] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .compactMap { file -> [String: Any]? in
                try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            }
    }

    func testDiagnosticsPersistTypedRetryReasonAndRangeRetryEvents() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelDownloadDiagnosticsStore(directory: root)

        func progress(
            _ phase: HuggingFaceDownloader.DownloadPhase,
            reason: HuggingFaceDownloader.RetryReason? = nil
        ) -> HuggingFaceDownloader.RepositoryProgress {
            HuggingFaceDownloader.RepositoryProgress(
                downloadedBytes: 20,
                totalBytes: 100,
                completedFiles: 0,
                totalFiles: 1,
                bytesPerSecond: nil,
                isStalled: false,
                estimatedSecondsRemaining: nil,
                retryCount: phase == .retrying ? 1 : 0,
                statusMessage: nil,
                phase: phase,
                retryReason: reason
            )
        }

        store.record(progress: progress(.downloading))
        store.record(rangeRetry: HuggingFaceDownloader.RangeRetryEvent(
            relativePath: "weights/model.safetensors",
            rangeStart: 134_217_728,
            rangeLength: 134_217_728,
            attempt: 1,
            reason: .shortRange,
            delaySeconds: 1
        ))
        store.record(rangeRetry: HuggingFaceDownloader.RangeRetryEvent(
            relativePath: "/private/var/mobile/fixture/model.safetensors",
            rangeStart: 0,
            rangeLength: 33_554_432,
            attempt: 2,
            reason: .http5xx,
            delaySeconds: 2
        ))
        store.record(progress: progress(.retrying, reason: .shortRange))
        store.record(progress: progress(.downloading))
        store.recordSuccess(expectedBytes: 100)

        let objects = try diagnosticObjects(in: root)
        let phases = objects.filter { $0["kind"] as? String == "phase" }
        let retrying = try XCTUnwrap(phases.first { $0["phase"] as? String == "retrying" })
        XCTAssertEqual(retrying["retryReason"] as? String, "short-range")
        XCTAssertEqual(retrying["retryCount"] as? Int, 1)
        XCTAssertTrue(
            phases.filter { $0["phase"] as? String == "downloading" }
                .allSatisfy { $0["retryReason"] == nil },
            "only a retrying phase carries a retry reason"
        )

        let rangeRetries = objects
            .filter { $0["kind"] as? String == "range-retry" }
            .sorted { ($0["attempt"] as? Int ?? 0) < ($1["attempt"] as? Int ?? 0) }
        XCTAssertEqual(rangeRetries.count, 2)
        XCTAssertEqual(rangeRetries.first?["relativePath"] as? String, "weights/model.safetensors")
        XCTAssertEqual(rangeRetries.first?["attempt"] as? Int, 1)
        XCTAssertEqual(rangeRetries.first?["retryReason"] as? String, "short-range")
        XCTAssertEqual(rangeRetries.first?["rangeStart"] as? Int, 134_217_728)
        XCTAssertEqual(rangeRetries.first?["rangeLength"] as? Int, 134_217_728)
        XCTAssertEqual(rangeRetries.first?["retryDelaySeconds"] as? Double, 1)
        XCTAssertNil(rangeRetries.last?["relativePath"], "an absolute path is never persisted")
        XCTAssertEqual(rangeRetries.last?["retryReason"] as? String, "http-5xx")

        let success = try XCTUnwrap(objects.first { $0["kind"] as? String == "success" })
        XCTAssertEqual(success["retryCount"] as? Int, 1)
        XCTAssertEqual(success["rangeRetryCount"] as? Int, 2)

        let payload = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .joined()
        XCTAssertFalse(payload.contains("/private/var"))
    }

    func testRangeRetryRecordsAreCappedPerRunButFullyCounted() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ModelDownloadDiagnosticsStore(directory: root)
        let cap = ModelDownloadDiagnosticsStore.maxRangeRetryRecordsPerRun
        XCTAssertLessThan(cap, ModelDownloadDiagnosticsStore.maxRetainedRecords / 4)
        for index in 0..<(cap + 6) {
            store.record(rangeRetry: HuggingFaceDownloader.RangeRetryEvent(
                relativePath: "weights/model.safetensors",
                rangeStart: Int64(index) * 1_024,
                rangeLength: 1_024,
                attempt: 1,
                reason: .network,
                delaySeconds: 1
            ))
        }
        store.recordSuccess(expectedBytes: 100)

        let objects = try diagnosticObjects(in: root)
        XCTAssertEqual(objects.filter { $0["kind"] as? String == "range-retry" }.count, cap)
        let success = try XCTUnwrap(objects.first { $0["kind"] as? String == "success" })
        XCTAssertEqual(success["rangeRetryCount"] as? Int, cap + 6)
    }

    // MARK: - Range-level retry through a stubbed foreground session
    //
    // These drive the real chunked path (`downloadFiles` -> chunk workers -> assembly ->
    // sidecar -> verification -> install) over a foreground URLSession whose only
    // protocol is an in-process stub, so they are network-free. One worker keeps the
    // range order deterministic.

    fileprivate static let stubRelativePath = "weights/model.safetensors"

    private struct StubbedDelivery {
        let host: String
        let root: URL
        let payload: Data
        let ranges: [HuggingFaceDownloader.ChunkRange]
        let downloader: HuggingFaceDownloader
        let retries: RangeRetryStubSink<HuggingFaceDownloader.RangeRetryEvent>
        let progress: RangeRetryStubSink<HuggingFaceDownloader.RepositoryProgress>

        var targetDir: URL { root.appendingPathComponent("models/stub-model", isDirectory: true) }

        func header(_ index: Int) -> String {
            "bytes=\(ranges[index].start)-\(ranges[index].end)"
        }

        var stagingRoot: URL { root.appendingPathComponent("staging", isDirectory: true) }

        @discardableResult
        @concurrent func run(
            requestIdentity: ModelDownloadRequestIdentity? = nil
        ) async throws -> HuggingFaceDownloader.RepositoryTransferAccounting {
            let digest = SHA256.hash(data: payload).map { unsafe String(format: "%02x", $0) }.joined()
            let file = HuggingFaceDownloader.RepoFile(
                path: ModelDownloadLifecycleTests.stubRelativePath,
                size: Int64(payload.count),
                sha256: digest,
                absoluteURL: URL(string: "https://\(host)/\(ModelDownloadLifecycleTests.stubRelativePath)")
            )
            return try await downloader.downloadFiles(
                [file],
                repo: "stub/model",
                revision: String(repeating: "a", count: 40),
                to: targetDir,
                requestIdentity: requestIdentity,
                stagingRoot: stagingRoot
            )
        }

        func installedPayload() throws -> Data {
            try Data(contentsOf: targetDir.appendingPathComponent(
                ModelDownloadLifecycleTests.stubRelativePath
            ))
        }

        var requests: [String] { RangeStubURLProtocol.requests(host: host) }

        /// Every response body byte the stub served: the wire bytes of this delivery.
        var servedBodyBytes: Int { RangeStubURLProtocol.servedBodyBytes(host: host) }

        func requestCount(_ header: String) -> Int {
            requests.filter { $0 == header }.count
        }
    }

    private func makeStubbedDelivery(
        faults: [Int: [RangeStubURLProtocol.Fault]] = [:],
        rawFaults: [String: [RangeStubURLProtocol.Fault]] = [:],
        ignoreRange: Bool = false,
        chunkLargeFiles: Bool = true,
        maxRangeRetries: Int = 3,
        maxDownloadRetries: Int = 3,
        cellularAccess: (@Sendable () -> Bool)? = nil
    ) throws -> StubbedDelivery {
        let host = "\(UUID().uuidString.lowercased()).range-stub.invalid"
        let payload = Data((0..<8_192).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) })
        var configuration = HuggingFaceDownloader.Configuration()
        configuration.maxConcurrentFiles = 1
        configuration.chunkLargeFiles = chunkLargeFiles
        configuration.chunkedDownloadThreshold = 1_024
        configuration.chunkTargetSize = 1_024
        configuration.chunkWorkerCount = 1
        configuration.maxRangeRetries = maxRangeRetries
        configuration.maxDownloadRetries = maxDownloadRetries
        configuration.stagingLockPatience = .milliseconds(300)
        configuration.cellularAccess = cellularAccess
        let ranges = HuggingFaceDownloader.chunkRanges(
            total: Int64(payload.count),
            chunkSize: configuration.chunkTargetSize,
            tailWorkerCount: configuration.chunkWorkerCount
        )
        var faultsByHeader = rawFaults
        for (index, queue) in faults {
            faultsByHeader["bytes=\(ranges[index].start)-\(ranges[index].end)"] = queue
        }
        RangeStubURLProtocol.install(
            host: host,
            payload: payload,
            faults: faultsByHeader,
            ignoreRange: ignoreRange
        )

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("range-retry-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [RangeStubURLProtocol.self]
        let retries = RangeRetryStubSink<HuggingFaceDownloader.RangeRetryEvent>()
        let progress = RangeRetryStubSink<HuggingFaceDownloader.RepositoryProgress>()
        let downloader = HuggingFaceDownloader(
            progressHandler: { progress.append($0) },
            sessionConfiguration: sessionConfiguration,
            engineConfiguration: configuration,
            durableTemporaryDirectory: root.appendingPathComponent("delegate", isDirectory: true),
            rangeRetryHandler: { retries.append($0) }
        )
        return StubbedDelivery(
            host: host,
            root: root,
            payload: payload,
            ranges: ranges,
            downloader: downloader,
            retries: retries,
            progress: progress
        )
    }

    private func tearDownStubbedDelivery(_ delivery: StubbedDelivery) {
        RangeStubURLProtocol.uninstall(host: delivery.host)
        try? FileManager.default.removeItem(at: delivery.root)
    }

    /// RF-35: the iPhone's cellular opt-in rides on every request the downloader builds,
    /// byte ranges and the whole-file fallback alike, so a download started while it is
    /// off stays on Wi-Fi even though the iPhone's session allows cellular.
    @concurrent func testCellularOptInRidesOnEveryRangeAndWholeFileRequest() async throws {
        for allowed in [false, true] {
            let delivery = try makeStubbedDelivery(ignoreRange: true, cellularAccess: { allowed })
            defer { tearDownStubbedDelivery(delivery) }

            try await delivery.run()

            XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
            XCTAssertTrue(delivery.requests.contains(""), "the ignored range fell back to a whole-file request")
            XCTAssertTrue(delivery.requests.contains { !$0.isEmpty }, "a byte range was requested first")
            let observed = RangeStubURLProtocol.cellularAccess(host: delivery.host)
            XCTAssertEqual(observed.count, delivery.requests.count)
            XCTAssertEqual(Set(observed), [allowed], "every request carries the opt-in")
        }
    }

    /// Without a cellular policy (macOS, the CLI) a request keeps URLRequest's default and
    /// the session's `allowsCellularAccess` decides; with one, the request carries it.
    func testDownloadRequestCarriesTheCellularPolicyOnlyWhenGiven() {
        let url = URL(string: "https://example.invalid/model.safetensors")!
        let unset = HuggingFaceDownloader.downloadRequest(for: url, existingBytes: 0)
        XCTAssertTrue(unset.allowsCellularAccess)
        XCTAssertNil(unset.value(forHTTPHeaderField: "Range"))

        let wifiOnly = HuggingFaceDownloader.downloadRequest(for: url, existingBytes: 8, allowsCellularAccess: false)
        XCTAssertFalse(wifiOnly.allowsCellularAccess)
        XCTAssertEqual(wifiOnly.value(forHTTPHeaderField: "Range"), "bytes=8-")
    }

    @concurrent func testShortRangeBodyRetriesOnlyThatRangeAndKeepsEveryOtherRange() async throws {
        let delivery = try makeStubbedDelivery(faults: [2: [.shortBody(900)]])
        defer { tearDownStubbedDelivery(delivery) }

        try await delivery.run()

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        XCTAssertEqual(delivery.requestCount(delivery.header(2)), 2, "only the short range is re-requested")
        for index in delivery.ranges.indices where index != 2 {
            XCTAssertEqual(delivery.requestCount(delivery.header(index)), 1, "range \(index) is untouched")
        }
        XCTAssertFalse(delivery.requests.contains(""), "no whole-file fetch")
        let retries = delivery.retries.values
        XCTAssertEqual(retries.count, 1)
        XCTAssertEqual(retries.first?.reason, .shortRange)
        XCTAssertEqual(retries.first?.attempt, 1)
        XCTAssertEqual(retries.first?.rangeStart, delivery.ranges[2].start)
        XCTAssertEqual(retries.first?.rangeLength, 1_024)
        XCTAssertEqual(retries.first?.relativePath, Self.stubRelativePath)
        XCTAssertFalse(
            delivery.progress.values.contains { $0.phase == .retrying },
            "a recovered range never reaches the file-level retry"
        )
    }

    @concurrent func testTransientNetworkErrorOnOneRangeRetriesThatRange() async throws {
        let delivery = try makeStubbedDelivery(
            faults: [1: [.transportError(NSURLErrorNetworkConnectionLost)]]
        )
        defer { tearDownStubbedDelivery(delivery) }

        try await delivery.run()

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        XCTAssertEqual(delivery.requestCount(delivery.header(1)), 2)
        for index in delivery.ranges.indices where index != 1 {
            XCTAssertEqual(delivery.requestCount(delivery.header(index)), 1)
        }
        XCTAssertFalse(delivery.requests.contains(""))
        XCTAssertEqual(delivery.retries.values.map(\.reason), [.network])
        XCTAssertFalse(delivery.progress.values.contains { $0.phase == .retrying })
    }

    /// SEC-16: a range whose body outgrows the range is stopped as an integrity
    /// failure, never assembled, and the file recovers through one clean single
    /// stream bounded by the catalog size.
    @concurrent func testOversizedRangeBodyIsRejectedAndTheFileRecoversCleanly() async throws {
        let delivery = try makeStubbedDelivery(faults: [2: [.oversizedBody(4_096)]])
        defer { tearDownStubbedDelivery(delivery) }

        try await delivery.run(requestIdentity: ModelDownloadRequestIdentity(
            logicalRequestID: "request-oversized",
            modelID: "stub-model",
            artifactVersion: "v1"
        ))

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        XCTAssertTrue(delivery.requests.contains(delivery.header(2)))
        XCTAssertEqual(delivery.requests.last, "", "the retry streams the whole file once")
        XCTAssertTrue(delivery.retries.values.isEmpty, "an oversized range is not a transient range failure")
        let retrying = delivery.progress.values.filter { $0.phase == .retrying }
        XCTAssertFalse(retrying.isEmpty)
        XCTAssertTrue(retrying.allSatisfy { $0.retryReason == .integrity })
    }

    /// CORE-13 and CORE-14: a run refused before any transfer (here by a busy
    /// staging lock) still releases the downloader, and a foreground downloader
    /// runs once.
    @concurrent func testRefusedRunReleasesTheDownloaderWhichIsSingleUse() async throws {
        let delivery = try makeStubbedDelivery()
        defer { tearDownStubbedDelivery(delivery) }
        let holder = try HuggingFaceDownloader.StagingLock(
            stagingRoot: delivery.stagingRoot,
            fileManager: .default
        )
        do {
            try await delivery.run()
            XCTFail("a staging tree another process owns must refuse the run")
        } catch let error as HuggingFaceDownloader.DownloadError {
            guard case .apiError(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("already downloading"), message)
        }
        XCTAssertTrue(delivery.requests.isEmpty, "nothing was fetched")
        holder.release()

        do {
            try await delivery.run()
            XCTFail("a finished foreground downloader must not run again")
        } catch let error as HuggingFaceDownloader.DownloadError {
            guard case .apiError(let message) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(message.contains("already ran"), message)
        }
        XCTAssertTrue(delivery.requests.isEmpty)

        // A fresh downloader that fails its plan validation is not kept alive by its
        // URLSession, which retains its delegate until it is invalidated.
        weak var released: HuggingFaceDownloader?
        do {
            let downloader = HuggingFaceDownloader(
                progressHandler: nil,
                sessionConfiguration: .ephemeral
            )
            released = downloader
            let file = HuggingFaceDownloader.RepoFile(path: "weights/a.bin", size: 1, sha256: nil)
            do {
                try await downloader.downloadFiles(
                    [file, file],
                    repo: "stub/model",
                    revision: String(repeating: "a", count: 40),
                    to: delivery.root.appendingPathComponent("models/other", isDirectory: true)
                )
                XCTFail("a duplicate file plan must be refused")
            } catch {}
        }
        for _ in 0..<500 where released != nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(released, "an early failure invalidates the session")
    }

    @concurrent func testStagingLockAdmitsOneOwnerAtATime() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let staging = root.appendingPathComponent("staging/pro_custom", isDirectory: true)
        let first = try HuggingFaceDownloader.StagingLock(stagingRoot: staging, fileManager: .default)
        XCTAssertThrowsError(
            try HuggingFaceDownloader.StagingLock(stagingRoot: staging, fileManager: .default)
        ) { error in
            XCTAssertTrue(error is HuggingFaceDownloader.StagingLock.Busy, "\(error)")
        }
        do {
            _ = try await HuggingFaceDownloader.StagingLock.acquire(
                stagingRoot: staging,
                fileManager: .default,
                patience: .milliseconds(150)
            )
            XCTFail("a held lock must refuse once its patience runs out")
        } catch let error as HuggingFaceDownloader.DownloadError {
            guard case .apiError = error else { return XCTFail("\(error)") }
        }

        // A run that is still unwinding lets go within the patience window.
        let releaser = Task { @concurrent in
            try? await Task.sleep(for: .milliseconds(150))
            first.release()
        }
        let second = try await HuggingFaceDownloader.StagingLock.acquire(
            stagingRoot: staging,
            fileManager: .default,
            patience: .seconds(5)
        )
        await releaser.value
        second.release()
        let lockURL = HuggingFaceDownloader.StagingLock.lockURL(forStagingRoot: staging)
        XCTAssertEqual(lockURL.deletingLastPathComponent().lastPathComponent, "staging")
        XCTAssertTrue(lockURL.lastPathComponent.hasPrefix("."), "hidden beside the staging tree")
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockURL.path), "the lock inode is never unlinked")
    }

    func testTransferCeilingBoundsWholeFilesAndRanges() {
        let sha = String(repeating: "a", count: 64)
        let whole = ModelDownloadTaskIdentity(
            logicalRequestID: "request",
            modelID: "model",
            artifactVersion: "v1",
            relativePath: "weights/model.safetensors",
            expectedSize: 8_192,
            expectedSHA256: sha
        )
        let chunk = ModelDownloadTaskIdentity(
            logicalRequestID: "request",
            modelID: "model",
            artifactVersion: "v1",
            relativePath: "weights/model.safetensors",
            expectedSize: 8_192,
            expectedSHA256: sha,
            rangeStart: 1_024,
            rangeEnd: 2_047
        )
        XCTAssertEqual(whole.transferByteCeiling, 8_192)
        XCTAssertEqual(chunk.transferByteCeiling, 1_024)
        typealias Identity = ModelDownloadTaskIdentity
        XCTAssertFalse(Identity.exceedsTransferCeiling(1_024, totalBytesWritten: 1_024, totalBytesExpectedToWrite: 1_024))
        XCTAssertFalse(Identity.exceedsTransferCeiling(1_024, totalBytesWritten: 10, totalBytesExpectedToWrite: -1))
        XCTAssertTrue(Identity.exceedsTransferCeiling(1_024, totalBytesWritten: 1_025, totalBytesExpectedToWrite: -1))
        XCTAssertTrue(Identity.exceedsTransferCeiling(1_024, totalBytesWritten: 0, totalBytesExpectedToWrite: 8_192))
        XCTAssertFalse(Identity.exceedsTransferCeiling(0, totalBytesWritten: 99, totalBytesExpectedToWrite: 99))
    }

    /// SEC-08: the background-session checks accept only allowlisted HTTPS hosts.
    func testArtifactPolicyAllowsOnlyAllowlistedTransferURLs() {
        let policy = ModelArtifactURLPolicy(
            allowedInitialHosts: ["huggingface.co"],
            allowedRedirectHostSuffixes: ["hf.co"]
        )
        XCTAssertTrue(policy.allowsTransferURL(URL(string: "https://huggingface.co/org/repo/resolve/abc/model.safetensors")))
        XCTAssertTrue(policy.allowsTransferURL(URL(string: "https://cas-bridge.xethub.hf.co/xet/abc")))
        XCTAssertFalse(policy.allowsTransferURL(URL(string: "https://evil.example/model.safetensors")))
        XCTAssertFalse(policy.allowsTransferURL(URL(string: "https://nothf.co.evil.example/model")))
        XCTAssertFalse(policy.allowsTransferURL(URL(string: "http://cdn.hf.co/model")))
        XCTAssertFalse(policy.allowsTransferURL(nil))
    }

    /// AUD-08: error descriptions reach the CLI, the Mac model list and the iPhone
    /// installer, so they name a file, never where it lives.
    func testErrorDescriptionsNeverCarryTheLocalPath() throws {
        let home = PrivateDiagnosticFixture.homeFragment
        let privatePath = "/" + "Users/" + home
            + "/Library/Application Support/QwenVoice/models/.qwenvoice-downloads/pro_custom/files/weights/model.safetensors"
        let downloads: [HuggingFaceDownloader.DownloadError] = [
            .httpError(statusCode: 404, path: privatePath),
            .fileDownloadFailed(
                path: privatePath,
                underlying: CocoaError(.fileWriteOutOfSpace, userInfo: [NSFilePathErrorKey: privatePath])
            ),
            .integrityCheckFailed(path: privatePath, reason: "expected 42 bytes, found 0"),
            .rangeUnsupported(path: privatePath),
            .shortRange(path: privatePath, expectedBytes: 2, receivedBytes: 1),
            .chunkAssemblyFailed(path: privatePath, reason: "expected 2 bytes, wrote 1"),
            .invalidRemotePath(privatePath),
            .invalidLocalDestination(privatePath),
        ]
        for error in downloads {
            let text = try XCTUnwrap(error.errorDescription)
            XCTAssertFalse(text.contains(home), text)
            XCTAssertFalse(text.contains("Application Support"), text)
        }
        XCTAssertTrue(
            try XCTUnwrap(downloads[2].errorDescription).contains("model.safetensors"),
            "the catalog file name stays"
        )

        let audio: [any LocalizedError] = [
            AudioPreparationError.missingInputFile(privatePath),
            AudioPreparationError.inputFileTooLarge(path: privatePath, maxBytes: 1, actualBytes: 2),
            AudioPreparationError.failedToCreateOutputDirectory(privatePath),
            AudioPreparationError.failedToReadAudio(privatePath),
            AudioPreparationError.failedToCreateOutput(privatePath),
            AudioPreparationError.conversionFailed("The file “\(home) voice.m4a” couldn’t be opened at \(privatePath)"),
            DocumentIOError.missingSource(privatePath),
            DocumentIOError.failedToCreateDirectory(privatePath),
            DocumentIOError.failedToCopy(privatePath),
        ]
        for error in audio {
            let text = try XCTUnwrap(error.errorDescription)
            XCTAssertFalse(text.contains(home), text)
            XCTAssertFalse(text.contains("Application Support"), text)
        }
    }

    @concurrent func testIgnoredRangeStillFallsBackToOneCleanSingleStream() async throws {
        let delivery = try makeStubbedDelivery(ignoreRange: true)
        defer { tearDownStubbedDelivery(delivery) }

        try await delivery.run()

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        // The first range got HTTP 200: no range retry; the file-level retry clears the
        // partial and re-fetches once as a single stream with no Range header.
        XCTAssertEqual(delivery.requests, [delivery.header(0), ""])
        XCTAssertTrue(delivery.retries.values.isEmpty)
        let retrying = delivery.progress.values.filter { $0.phase == .retrying }
        XCTAssertFalse(retrying.isEmpty)
        XCTAssertTrue(retrying.allSatisfy { $0.retryReason == .rangeResponse })
    }

    @concurrent func testExhaustedRangeRetriesEscalateWithoutClearingTheSidecar() async throws {
        let last = HuggingFaceDownloader.chunkRanges(
            total: 8_192,
            chunkSize: 1_024,
            tailWorkerCount: 1
        ).count - 1
        let delivery = try makeStubbedDelivery(
            faults: [last: [.shortBody(10), .shortBody(10)]],
            maxRangeRetries: 1
        )
        defer { tearDownStubbedDelivery(delivery) }

        let accounting = try await delivery.run()

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        // The initial request and its one range retry come back short; the file-level
        // retry then resumes from the sidecar and fetches only the missing range.
        XCTAssertEqual(delivery.requestCount(delivery.header(last)), 3)
        // Ranges this run put on the wire are restored by the retry, never reported as
        // reused: reuse covers only bytes from a prior process.
        XCTAssertEqual(accounting.reusedVerifiedBytes, 0)
        XCTAssertEqual(
            delivery.servedBodyBytes,
            delivery.payload.count + 10 + 10,
            "the wire carries the file once plus only the two short bodies of the re-fetched range"
        )
        for index in delivery.ranges.indices where index != last {
            XCTAssertEqual(
                delivery.requestCount(delivery.header(index)),
                1,
                "completed range \(index) survives the file-level retry"
            )
        }
        XCTAssertFalse(delivery.requests.contains(""), "no single-stream fallback")
        XCTAssertEqual(delivery.retries.values.map(\.attempt), [1])
        let retrying = delivery.progress.values.filter { $0.phase == .retrying }
        XCTAssertFalse(retrying.isEmpty)
        XCTAssertTrue(retrying.allSatisfy { $0.retryReason == .shortRange && $0.retryCount == 1 })
    }

    @concurrent func testServerThatAlwaysTruncatesARangeEndsInOneSingleStream() async throws {
        let last = HuggingFaceDownloader.chunkRanges(
            total: 8_192,
            chunkSize: 1_024,
            tailWorkerCount: 1
        ).count - 1
        // RFC 9110 lets a server answer a range with a 206 for a shorter prefix; this
        // one always does for the last range.
        let delivery = try makeStubbedDelivery(
            faults: [last: Array(repeating: .truncatedContentRange(100), count: 8)],
            maxRangeRetries: 0,
            maxDownloadRetries: 2
        )
        defer { tearDownStubbedDelivery(delivery) }

        let accounting = try await delivery.run()

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        // The first file-level retry keeps the partial and re-requests only the
        // truncated range; the last attempt clears it and streams the whole file once.
        XCTAssertEqual(delivery.requestCount(delivery.header(last)), 2)
        for index in delivery.ranges.indices where index != last {
            XCTAssertEqual(delivery.requestCount(delivery.header(index)), 1, "range \(index) is fetched once")
        }
        XCTAssertEqual(delivery.requestCount(""), 1, "exactly one single-stream fallback")
        XCTAssertEqual(delivery.requests.last, "")
        XCTAssertEqual(accounting.reusedVerifiedBytes, 0)
        let retrying = delivery.progress.values.filter { $0.phase == .retrying }
        XCTAssertFalse(retrying.isEmpty)
        XCTAssertTrue(retrying.allSatisfy { $0.retryReason == .shortRange })
    }

    @concurrent func testCancellationDuringRangeRetryBackoffNeverRetries() async throws {
        let delivery = try makeStubbedDelivery(
            faults: [0: [.status(503, retryAfter: "30")]]
        )
        defer { tearDownStubbedDelivery(delivery) }

        let started = ContinuousClock.now
        let transfer = Task { @concurrent in try await delivery.run() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while delivery.retries.values.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(delivery.retries.values.map(\.reason), [.http5xx])
        XCTAssertEqual(delivery.retries.values.first?.delaySeconds, 30, "Retry-After is honored")

        await delivery.downloader.cancel()
        do {
            _ = try await transfer.value
            XCTFail("a cancelled delivery must not complete")
        } catch let error as HuggingFaceDownloader.DownloadError {
            guard case .cancelled = error else { return XCTFail("unexpected error: \(error)") }
        }
        XCTAssertLessThan(
            ContinuousClock.now - started,
            .seconds(15),
            "cancellation interrupts the Retry-After backoff"
        )
        XCTAssertEqual(delivery.requests, [delivery.header(0)], "the cancelled range is never re-requested")
    }

    /// RF-69: HTTP 416 maps to `.retryClean` once and fails on a second 416.
    func testHTTP416PolicyRetriesCleanOnceThenFails() {
        let error = HuggingFaceDownloader.DownloadError.httpError(
            statusCode: 416,
            path: "weights/model.safetensors",
            retryAfterSeconds: 0
        )
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(
                error: error,
                retryNumber: 1,
                integrityRetryAlreadyUsed: false,
                rangeNotSatisfiableRetryAlreadyUsed: false
            ),
            .retryClean(afterSeconds: 0)
        )
        XCTAssertEqual(
            ModelDownloadRetryPolicy.disposition(
                error: error,
                retryNumber: 2,
                integrityRetryAlreadyUsed: false,
                rangeNotSatisfiableRetryAlreadyUsed: true
            ),
            .fail
        )
        let adjustment = HuggingFaceDownloader.chunkFallbackAdjustment(for: error)
        XCTAssertTrue(adjustment.avoidChunking)
        XCTAssertTrue(adjustment.clearPartial)
    }

    /// RF-69: a resumed single-stream Range request receiving HTTP 416 clears its
    /// partial and retries cleanly without a Range header once, succeeding if the
    /// clean fetch succeeds and failing immediately on a second 416.
    @concurrent func testResumedSingleStreamHTTP416RetriesCleanOnceThenFailsOnSecond416() async throws {
        // Case 1: first Range request returns 416, clean retry without Range succeeds.
        let recovering = try makeStubbedDelivery(
            rawFaults: ["bytes=1024-": [.status(416, retryAfter: "0")]],
            chunkLargeFiles: false
        )
        defer { tearDownStubbedDelivery(recovering) }
        let recoveringPartial = recovering.stagingRoot
            .appendingPathComponent("partials", isDirectory: true)
            .appendingPathComponent(Self.stubRelativePath)
            .appendingPathExtension("partial")
        try FileManager.default.createDirectory(
            at: recoveringPartial.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try recovering.payload.prefix(1_024).write(to: recoveringPartial)

        try await recovering.run()
        XCTAssertEqual(try recovering.installedPayload(), recovering.payload)
        XCTAssertEqual(
            recovering.requests,
            ["bytes=1024-", ""],
            "416 on a resumed Range clears the partial and retries cleanly without Range"
        )

        // Case 2: a second 416 on the clean retry fails without further retries.
        let failing = try makeStubbedDelivery(
            rawFaults: [
                "bytes=1024-": [.status(416, retryAfter: "0")],
                "": [.status(416, retryAfter: "0")],
            ],
            chunkLargeFiles: false
        )
        defer { tearDownStubbedDelivery(failing) }
        let failingPartial = failing.stagingRoot
            .appendingPathComponent("partials", isDirectory: true)
            .appendingPathComponent(Self.stubRelativePath)
            .appendingPathExtension("partial")
        try FileManager.default.createDirectory(
            at: failingPartial.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try failing.payload.prefix(1_024).write(to: failingPartial)

        do {
            try await failing.run()
            XCTFail("a second HTTP 416 must fail")
        } catch let error as HuggingFaceDownloader.DownloadError {
            guard case .httpError(let statusCode, _, _) = error else {
                return XCTFail("expected HTTP 416, got \(error)")
            }
            XCTAssertEqual(statusCode, 416)
        }
        XCTAssertEqual(failing.requests, ["bytes=1024-", ""])
    }

    /// RF-69 (E-03): non-shared `installStagedRepository` installs only the exact
    /// verified artifact relative paths plus the integrity manifest, dropping any
    /// stray files or directories present in staging.
    @concurrent func testInstallStagedRepositoryFiltersOutStrayStagedFiles() async throws {
        let delivery = try makeStubbedDelivery(chunkLargeFiles: false)
        defer { tearDownStubbedDelivery(delivery) }

        let filesRoot = delivery.stagingRoot.appendingPathComponent("files", isDirectory: true)
        let strayFile = filesRoot.appendingPathComponent("stray-from-older-version.bin")
        let strayDirFile = filesRoot
            .appendingPathComponent("stale_dir", isDirectory: true)
            .appendingPathComponent("old.txt")
        try FileManager.default.createDirectory(
            at: strayDirFile.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("stray".utf8).write(to: strayFile)
        try Data("old".utf8).write(to: strayDirFile)

        try await delivery.run()

        XCTAssertEqual(try delivery.installedPayload(), delivery.payload)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: delivery.targetDir
                    .appendingPathComponent(ModelAssetIntegrityManifest.filename).path
            )
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: delivery.targetDir.appendingPathComponent("stray-from-older-version.bin").path
            ),
            "stray staged file must never be installed"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: delivery.targetDir.appendingPathComponent("stale_dir").path
            ),
            "stray staged directory must never be installed"
        )

        // An intra-root symlink at an allowed relative path must fail closed in non-shared install too.
        let symlinkStageRoot = delivery.root.appendingPathComponent("symlink-stage", isDirectory: true)
        let symlinkFiles = symlinkStageRoot.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkFiles, withIntermediateDirectories: true)
        let realTarget = symlinkFiles.appendingPathComponent("other.bin")
        try Data("payload".utf8).write(to: realTarget)
        try FileManager.default.createSymbolicLink(
            at: symlinkFiles.appendingPathComponent("weights.bin"),
            withDestinationURL: realTarget
        )
        let symlinkTarget = delivery.root.appendingPathComponent("symlink-installed", isDirectory: true)
        XCTAssertThrowsError(
            try HuggingFaceDownloader().installStagedRepository(
                filesRoot: symlinkFiles,
                targetDir: symlinkTarget,
                allowedRelativePaths: ["weights.bin"]
            ),
            "intra-root symlink at an allowed staged path must fail closed"
        )
    }

    /// RF-69: cancelling the Swift task running a single-stream `downloadTemporaryFile`
    /// (as CLI Ctrl-C does, without calling `downloader.cancel()`) cancels the underlying
    /// URLSessionDownloadTask and terminates promptly with `DownloadError.cancelled`.
    @concurrent func testStructuredTaskCancellationInterruptsSingleStreamDownloadTemporaryFile() async throws {
        let delivery = try makeStubbedDelivery(
            rawFaults: ["": [.hangUntilStopped]],
            chunkLargeFiles: false
        )
        defer { tearDownStubbedDelivery(delivery) }

        let started = ContinuousClock.now
        let transfer = Task { @concurrent in
            try await delivery.run()
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while delivery.requests.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(delivery.requests, [""], "single-stream request must be suspended in downloadTemporaryFile")

        transfer.cancel()
        do {
            _ = try await transfer.value
            XCTFail("a task-cancelled download must not complete")
        } catch let error as HuggingFaceDownloader.DownloadError {
            guard case .cancelled = error else {
                return XCTFail("expected DownloadError.cancelled, got \(error)")
            }
        } catch is CancellationError {
            // Also acceptable if cancellation landed before the continuation suspended.
        }
        XCTAssertLessThan(
            ContinuousClock.now - started,
            .seconds(5),
            "structured task cancellation must cancel URLSessionDownloadTask promptly"
        )
    }
}

/// Lock-protected collector for downloader callbacks in the stubbed range-retry tests.
private final class RangeRetryStubSink<Value: Sendable>: Sendable {
    private let storage = Mutex<[Value]>([])

    func append(_ value: Value) {
        storage.withLock { $0.append(value) }
    }

    var values: [Value] {
        storage.withLock { $0 }
    }
}

/// In-process HTTP stub for `*.range-stub.invalid` hosts: serves one in-memory payload,
/// honors `Range: bytes=start-end` (and `bytes=start-`) with 206 + Content-Range, and
/// consumes a per-host, per-Range-header queue of injected faults. It records every
/// request's Range header ("" for none) so tests can prove which ranges were fetched.
private final class RangeStubURLProtocol: URLProtocol {
    enum Fault: Sendable {
        /// 206 with the full Content-Range but only this many body bytes.
        case shortBody(Int)
        /// 206 whose Content-Range and body cover only this many leading bytes.
        case truncatedContentRange(Int)
        case transportError(Int)
        case status(Int, retryAfter: String?)
        /// 206 with the full Content-Range but this many bytes more than the range.
        case oversizedBody(Int)
        /// Never responds until URLSession cancels the task (`stopLoading()`).
        case hangUntilStopped
    }

    private struct Scenario: Sendable {
        var payload: Data
        var faults: [String: [Fault]]
        var ignoreRange: Bool
        var requests: [String] = []
        var cellularAccess: [Bool] = []
        var servedBodyBytes = 0
    }

    private struct Plan: Sendable {
        let payload: Data
        let fault: Fault?
        let ignoreRange: Bool
    }

    private static let scenarios = Mutex<[String: Scenario]>([:])

    static func install(host: String, payload: Data, faults: [String: [Fault]], ignoreRange: Bool) {
        scenarios.withLock {
            $0[host] = Scenario(payload: payload, faults: faults, ignoreRange: ignoreRange)
        }
    }

    static func uninstall(host: String) {
        _ = scenarios.withLock { $0.removeValue(forKey: host) }
    }

    static func requests(host: String) -> [String] {
        scenarios.withLock { $0[host]?.requests ?? [] }
    }

    /// Each request's `allowsCellularAccess`, in arrival order (RF-35).
    static func cellularAccess(host: String) -> [Bool] {
        scenarios.withLock { $0[host]?.cellularAccess ?? [] }
    }

    static func servedBodyBytes(host: String) -> Int {
        scenarios.withLock { $0[host]?.servedBodyBytes ?? 0 }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".range-stub.invalid") ?? false
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host else { return }
        let rangeHeader = request.value(forHTTPHeaderField: "Range") ?? ""
        let plan: Plan? = Self.scenarios.withLock { all in
            guard var scenario = all[host] else { return nil }
            scenario.requests.append(rangeHeader)
            scenario.cellularAccess.append(request.allowsCellularAccess)
            var fault: Fault?
            if var queue = scenario.faults[rangeHeader], !queue.isEmpty {
                fault = queue.removeFirst()
                scenario.faults[rangeHeader] = queue
            }
            all[host] = scenario
            return Plan(payload: scenario.payload, fault: fault, ignoreRange: scenario.ignoreRange)
        }
        guard let plan else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch plan.fault {
        case .transportError(let code):
            client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: code))
            return
        case .status(let statusCode, let retryAfter):
            var headers: [String: String] = [:]
            if let retryAfter { headers["Retry-After"] = retryAfter }
            respond(statusCode: statusCode, headers: headers, body: Data("unavailable".utf8))
            return
        case .hangUntilStopped:
            return
        case .shortBody, .truncatedContentRange, .oversizedBody, nil:
            break
        }
        let total = Int64(plan.payload.count)
        guard !plan.ignoreRange, let bounds = Self.bounds(of: rangeHeader, total: total) else {
            respond(statusCode: 200, headers: [:], body: plan.payload)
            return
        }
        var end = bounds.end
        if case .truncatedContentRange(let count) = plan.fault {
            end = min(end, bounds.start + Int64(count) - 1)
        }
        var body = plan.payload.subdata(in: Int(bounds.start)..<Int(end + 1))
        if case .shortBody(let count) = plan.fault {
            body = body.prefix(count)
        }
        if case .oversizedBody(let extra) = plan.fault {
            body.append(Data(repeating: 0x5A, count: extra))
        }
        respond(
            statusCode: 206,
            headers: ["Content-Range": "bytes \(bounds.start)-\(end)/\(total)"],
            body: body
        )
    }

    override func stopLoading() {}

    private func respond(statusCode: Int, headers: [String: String], body: Data) {
        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
              ) else { return }
        if let host = url.host {
            _ = Self.scenarios.withLock { $0[host]?.servedBodyBytes += body.count }
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func bounds(of header: String, total: Int64) -> (start: Int64, end: Int64)? {
        guard header.hasPrefix("bytes=") else { return nil }
        let parts = header.dropFirst("bytes=".count)
            .split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int64(parts[0]), start < total else { return nil }
        let end = parts[1].isEmpty ? total - 1 : min(Int64(parts[1]) ?? (total - 1), total - 1)
        guard start <= end else { return nil }
        return (start, end)
    }
}
