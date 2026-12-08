import Foundation
@testable import QwenVoiceCore
import XCTest

final class PreparedVoiceRepositoryTests: XCTestCase {
    private enum Injected: Error { case filesystem }

    @concurrent func testNativeStoreWorker() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["VOCELLO_TEST_STORE_ROOT"], let phase = environment["VOCELLO_TEST_STORE_PHASE"] else { return }
        let shared = URL(fileURLWithPath: path)
        let source = shared.appendingPathComponent("source.wav")
        try Data([1, 2, 3]).write(to: source)
        let normal = PreparedVoiceRepository(appSupportDirectory: shared, supportedAudioExtensions: ["wav"])
        if phase == "review" {
            // F-01: an open review in a running copy, held until released.
            _ = try await normal.prepare(
                name: "Held", audioURL: source, transcript: nil, qualityWarnings: ["warning"],
                replacingVoiceID: nil, heldForReview: true
            )
            try Data("locked".utf8).write(to: shared.appendingPathComponent("locked"), options: .atomic)
            let deadline = Date().addingTimeInterval(15)
            while !FileManager.default.fileExists(atPath: shared.appendingPathComponent("release").path) {
                guard Date() < deadline else { throw Injected.filesystem }
                try await Task.sleep(for: .milliseconds(20))
            }
            return
        }
        if phase != "prepare" {
            let old = try await normal.prepare(name: "Same", audioURL: source, transcript: "old", qualityWarnings: [], replacingVoiceID: nil)
            _ = try await normal.commit(id: old.id)
        }
        let worker = PreparedVoiceRepository(appSupportDirectory: shared, supportedAudioExtensions: ["wav"], fault: { point in
            let matches: Bool
            switch point {
            case .beforeCandidatePublication: matches = phase == "prepare"
            case .beforeAudioPublication: matches = phase == "replace"
            case .beforeTransactionCleanup: matches = phase == "delete"
            case .beforeClonePromptPublication: matches = phase == "publish"
            default: matches = false
            }
            guard matches else { return }
            try Data("locked".utf8).write(to: shared.appendingPathComponent("locked"), options: .atomic)
            let deadline = Date().addingTimeInterval(15)
            while !FileManager.default.fileExists(atPath: shared.appendingPathComponent("release").path) {
                guard Date() < deadline else { throw Injected.filesystem }
                Thread.sleep(forTimeInterval: 0.02) // Test-only bounded condition poll inside the held operation.
            }
        })
        switch phase {
        case "prepare":
            _ = try await worker.prepare(name: "New", audioURL: source, transcript: "new", qualityWarnings: [], replacingVoiceID: nil)
        case "replace":
            let candidate = try await normal.prepare(name: "Same", audioURL: source, transcript: "new", qualityWarnings: [], replacingVoiceID: "Same")
            _ = try await worker.commit(id: candidate.id)
        case "delete":
            _ = try await worker.delete(id: "Same")
        case "publish":
            let voices = shared.appendingPathComponent("voices")
            let audio = voices.appendingPathComponent("Same.wav")
            let staging = voices.appendingPathComponent(".clone-prompt-staging-test")
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            try Data([4]).write(to: staging.appendingPathComponent("payload"))
            _ = try await worker.publishClonePromptArtifact(
                from: staging, to: voices.appendingPathComponent("Same.clone_prompt/model/digest"),
                voiceID: "Same", sourceURL: audio,
                sourceFingerprint: NativePreparedCloneConditioningCache.stableCloneReferenceFingerprint(for: audio),
                checksStoredTranscript: true, expectedStoredTranscript: "old")
        default: XCTFail("Unknown fixture phase")
        }
    }

    @concurrent func testTwoNativeProcessesExcludePreparationReplacementAndDeletion() async throws {
        try NativeHelperProcess.skipUnderThreadSanitizer()
        for phase in ["prepare", "replace", "delete", "publish"] {
            let shared = root.appendingPathComponent(phase)
            try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
            let child = NativeHelperProcess.xctest(
                running: "VocelloCoreTests.PreparedVoiceRepositoryTests/testNativeStoreWorker", in: Bundle(for: Self.self))
            var environment = ProcessInfo.processInfo.environment
            environment["VOCELLO_TEST_STORE_ROOT"] = shared.path
            environment["VOCELLO_TEST_STORE_PHASE"] = phase
            child.environment = environment
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            defer { if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() } }
            let deadline = ContinuousClock.now + .seconds(15)
            while !FileManager.default.fileExists(atPath: shared.appendingPathComponent("locked").path), child.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("locked").path))
            let competing = PreparedVoiceRepository(appSupportDirectory: shared, supportedAudioExtensions: ["wav"])
            do { _ = try await competing.list(); XCTFail("Live operation must exclude startup reconciliation") }
            catch { XCTAssertEqual(error as? PreparedVoiceRepositoryError, .storeBusy) }
            do { try await competing.reconcile(); XCTFail("Live transaction must not be recovered") }
            catch { XCTAssertEqual(error as? PreparedVoiceRepositoryError, .storeBusy) }
            if phase == "publish" {
                do { try await competing.delete(id: "Same"); XCTFail("Delete must share the prompt publication lock") }
                catch { XCTAssertEqual(error as? PreparedVoiceRepositoryError, .storeBusy) }
            }
            try Data().write(to: shared.appendingPathComponent("release"), options: .atomic)
            while child.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(child.isRunning)
            guard !child.isRunning else { continue }
            XCTAssertEqual(child.terminationStatus, 0)
            let voices = try await competing.list()
            XCTAssertEqual(voices.map(\.id), ["replace", "publish"].contains(phase) ? ["Same"] : [])
            if phase == "publish" {
                XCTAssertEqual(try Data(contentsOf: shared.appendingPathComponent("voices/Same.clone_prompt/model/digest/payload")), Data([4]))
            }
            if phase == "replace" {
                XCTAssertEqual(try Data(contentsOf: XCTUnwrap(voices.first).audioURL), Data([1, 2, 3]))
                XCTAssertEqual(try String(contentsOf: shared.appendingPathComponent("voices/Same.txt"), encoding: .utf8), "new")
            }
        }
    }

    @concurrent func testFailedRollbackRetainsBackupAndRecoveryIsIdempotent() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "old.wav", bytes: [1, 2, 3])
        let original = try await repository.prepare(name: "Same", audioURL: source, transcript: "old",
            qualityWarnings: [], replacingVoiceID: nil)
        _ = try await repository.commit(id: original.id)
        let next = try writeSource(named: "new.wav", bytes: [4, 5, 6])
        let candidate = try await repository.prepare(name: "Same", audioURL: next, transcript: "new",
            qualityWarnings: [], replacingVoiceID: "Same")
        let failing = PreparedVoiceRepository(appSupportDirectory: root, supportedAudioExtensions: extensions, fault: { point in
            switch point {
            case .beforeAudioPublication, .beforeRestoreAsset: throw Injected.filesystem
            default: break
            }
        })
        do {
            _ = try await failing.commit(id: candidate.id)
            XCTFail("injected failure must surface")
        } catch { XCTAssertEqual(error as? PreparedVoiceRepositoryError, .recoveryRequired) }
        let transactions = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("voice-transactions"), includingPropertiesForKeys: nil)
        let journal = try XCTUnwrap(transactions.first)
        XCTAssertEqual(try Data(contentsOf: journal.appendingPathComponent("Same.wav")), Data([1, 2, 3]))
        try await repository.reconcile()
        try await repository.reconcile()
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("voices/Same.wav")), Data([1, 2, 3]))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("voices/Same.txt"), encoding: .utf8), "old")
        _ = try await repository.commit(id: candidate.id)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("voices/Same.wav")), Data([4, 5, 6]))
    }

    @concurrent func testCommittedCleanupFailureNeverRollsBackNewVoice() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "old.wav", bytes: [1])
        let original = try await repository.prepare(name: "Same", audioURL: source, transcript: "old", qualityWarnings: [], replacingVoiceID: nil)
        _ = try await repository.commit(id: original.id)
        let next = try writeSource(named: "new.wav", bytes: [2])
        let candidate = try await repository.prepare(name: "Same", audioURL: next, transcript: "new", qualityWarnings: [], replacingVoiceID: "Same")
        let failing = PreparedVoiceRepository(appSupportDirectory: root, supportedAudioExtensions: extensions, fault: { point in
            if case .beforeTransactionCleanup = point { throw Injected.filesystem }
        })
        let committed = try await failing.commit(id: candidate.id)
        XCTAssertTrue(committed.cleanupPending)
        XCTAssertEqual(try Data(contentsOf: committed.audioURL), Data([2]))
        try await repository.reconcile()
        try await repository.reconcile()
        XCTAssertEqual(try Data(contentsOf: committed.audioURL), Data([2]))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("voices/Same.txt"), encoding: .utf8), "new")
    }

    @concurrent func testRollbackCleanupFailureDoesNotDeleteRestoredSidecarsOnRetry() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "old.wav", bytes: [1])
        let original = try await repository.prepare(name: "Same", audioURL: source, transcript: "old", qualityWarnings: [], replacingVoiceID: nil)
        _ = try await repository.commit(id: original.id)
        let candidate = try await repository.prepare(name: "Same", audioURL: source, transcript: "new", qualityWarnings: [], replacingVoiceID: "Same")
        let failing = PreparedVoiceRepository(appSupportDirectory: root, supportedAudioExtensions: extensions, fault: { point in
            switch point {
            case .beforeAudioPublication, .beforeTransactionCleanup: throw Injected.filesystem
            default: break
            }
        })
        await XCTAssertThrowsErrorAsync { @concurrent in _ = try await failing.commit(id: candidate.id) }
        try await repository.reconcile()
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("voices/Same.txt"), encoding: .utf8), "old")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("voices/Same.wav")), Data([1]))
    }

    @concurrent func testChangedPublishedAudioRetainsBothVersionsInsteadOfGuessingRollback() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "old.wav", bytes: [1])
        let original = try await repository.prepare(name: "Same", audioURL: source, transcript: "old", qualityWarnings: [], replacingVoiceID: nil)
        _ = try await repository.commit(id: original.id)
        let newer = try writeSource(named: "new.wav", bytes: [2])
        let candidate = try await repository.prepare(name: "Same", audioURL: newer, transcript: "new", qualityWarnings: [], replacingVoiceID: "Same")
        let failing = PreparedVoiceRepository(appSupportDirectory: root, supportedAudioExtensions: extensions, fault: { point in
            if case .beforeCandidateCleanup = point { throw Injected.filesystem }
        })
        let committed = try await failing.commit(id: candidate.id)
        XCTAssertTrue(committed.cleanupPending)
        try Data([3]).write(to: committed.audioURL)
        for _ in 0..<2 {
            do { try await repository.reconcile(); XCTFail("Changed publication must remain unresolved") }
            catch { XCTAssertEqual(error as? PreparedVoiceRepositoryError, .recoveryRequired) }
        }
        let transaction = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root.appendingPathComponent("voice-transactions"), includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try Data(contentsOf: transaction.appendingPathComponent("Same.wav")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: committed.audioURL), Data([3]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: transaction.appendingPathComponent("transaction.json").path))
        // Once exact published bytes are restored, forward recovery is safe.
        try Data([2]).write(to: committed.audioURL)
        try await repository.reconcile()
        XCTAssertEqual(try Data(contentsOf: committed.audioURL), Data([2]))
    }

    @concurrent func testDeleteCleanupFailureRetainsWitnessAndFinishesWithoutResurrection() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "source.wav")
        let candidate = try await repository.prepare(name: "Delete", audioURL: source, transcript: "delete", qualityWarnings: [], replacingVoiceID: nil)
        _ = try await repository.commit(id: candidate.id)
        let failing = PreparedVoiceRepository(appSupportDirectory: root, supportedAudioExtensions: extensions, fault: { point in
            if case .beforeTransactionCleanup = point { throw Injected.filesystem }
        })
        try await failing.delete(id: "Delete")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Delete.wav").path))
        try await repository.reconcile()
        try await repository.reconcile()
        let listed = try await repository.list()
        XCTAssertTrue(listed.isEmpty)
    }

    #if os(macOS)
    @concurrent func testAnotherProcessLockRefusesAllOperationsWithoutReconciliation() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let partial = root.appendingPathComponent("voice-candidates/.partial-active")
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        let process = Process()
        let output = Pipe()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", "import fcntl,sys; f=open(sys.argv[1],'a'); fcntl.flock(f,fcntl.LOCK_EX); print('locked',flush=True); sys.stdin.read(1)", root.appendingPathComponent(".voice-store.lock").path]
        process.standardOutput = output
        process.standardInput = input
        try process.run()
        defer { try? input.fileHandleForWriting.close(); process.waitUntilExit() }
        XCTAssertEqual(String(data: output.fileHandleForReading.availableData, encoding: .utf8), "locked\n")
        for action in 0..<6 {
            do {
                switch action {
                case 0: try await repository.reconcile()
                case 1: _ = try await repository.list()
                case 2: _ = try await repository.prepare(name: "test", audioURL: root, transcript: nil, qualityWarnings: [], replacingVoiceID: nil)
                case 3: _ = try await repository.commit(id: UUID())
                case 4: try await repository.discard(id: UUID())
                default: try await repository.delete(id: "test")
                }
                XCTFail("must reject while the other process holds the lock")
            } catch { XCTAssertEqual(error as? PreparedVoiceRepositoryError, .storeBusy) }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: partial.path), "must not sweep another process's active staging")
    }

    /// F-25: process A (a real second process holding the F-22 flock, like the
    /// CLI) owns the store while process B, this test, starts the engine. B's
    /// initialization must proceed with a typed startup issue, its Saved Voice
    /// calls must report the typed busy state, and B must recover, including
    /// A's pending journal, once A releases the lock.
    @MainActor
    func testEngineInitializationProceedsWhileAnotherProcessHoldsStoreAndRecovers() async throws {
        let voices = root.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voices, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: voices.appendingPathComponent("Pending.wav"))
        let journal = root.appendingPathComponent("voice-transactions/delete-pending", isDirectory: true)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "voiceID": "Pending"])
            .write(to: journal.appendingPathComponent("transaction.json"))

        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let runtime = try NativeRuntimeFactory.make(
            manifestURL: source.appendingPathComponent("Sources/Resources/qwenvoice_contract.json"),
            paths: .rooted(at: root), storeVersionSeed: "saved-voice-store-busy-fixture"
        )
        let engine = runtime.engine
        defer { engine.stop() }

        let holder = try StoreLockHolder(lockURL: root.appendingPathComponent(".voice-store.lock"))
        defer { holder.release() }

        try await engine.initialize(appSupportDirectory: root)
        XCTAssertEqual(engine.savedVoiceStoreStartupIssue, .storeBusy)
        XCTAssertEqual(engine.savedVoiceStoreStartupIssue?.diagnosticCode, "saved_voices.store_busy")
        XCTAssertNil(engine.savedVoiceStoreStartupSummary)
        do {
            _ = try await engine.listPreparedVoices()
            XCTFail("Saved Voices must report the busy store while another process holds it")
        } catch {
            XCTAssertEqual(error as? TTSEngineError, .savedVoiceStoreBusy)
            XCTAssertEqual(
                GenerationFailureDiagnosticLogger.errorMetadata(for: error).code,
                "saved_voices.store_busy"
            )
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path), "B must not touch A's store")
        XCTAssertTrue(FileManager.default.fileExists(atPath: voices.appendingPathComponent("Pending.wav").path))

        holder.release()
        let recovered = try await engine.listPreparedVoices()
        XCTAssertEqual(recovered.map(\.id), [])
        XCTAssertNil(engine.savedVoiceStoreStartupIssue)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: voices.appendingPathComponent("Pending.wav").path))
    }

    /// Holds the store's flock from a separate process, the same way another
    /// Vocello process does, until `release()`.
    private final class StoreLockHolder {
        private let process = Process()
        private let input = Pipe()

        init(lockURL: URL) throws {
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [
                "-c",
                "import fcntl,sys; f=open(sys.argv[1],'a'); fcntl.flock(f,fcntl.LOCK_EX); print('locked',flush=True); sys.stdin.read(1)",
                lockURL.path,
            ]
            process.standardOutput = output
            process.standardInput = input
            try process.run()
            XCTAssertEqual(String(data: output.fileHandleForReading.availableData, encoding: .utf8), "locked\n")
        }

        func release() {
            guard process.isRunning else { return }
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
        }
    }

    /// F-01: the discard of a closed surface's candidate that cannot take the
    /// store (another process holds it) is remembered, and the next operation
    /// that can take it finishes the discard, so the candidate does not keep
    /// its name until it expires. An explicit Discard that fails leaves its
    /// candidate under review: Keep after it still publishes.
    @concurrent func testAnAbandonedDiscardThatCannotTakeTheStoreIsFinishedByTheNextOperation() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "source.wav")
        let abandoned = try await repository.prepare(
            name: "Ava", audioURL: source, transcript: nil, qualityWarnings: ["warning"],
            replacingVoiceID: nil, heldForReview: true
        )
        let reviewed = try await repository.prepare(
            name: "Bea", audioURL: source, transcript: nil, qualityWarnings: ["warning"],
            replacingVoiceID: nil, heldForReview: true
        )
        let holder = try StoreLockHolder(lockURL: root.appendingPathComponent(".voice-store.lock"))
        for (candidate, isAbandoned) in [(abandoned, true), (reviewed, false)] {
            do {
                try await repository.discard(id: candidate.id, abandoned: isAbandoned)
                XCTFail("A discard cannot take a store another process holds")
            } catch {
                XCTAssertEqual(error as? PreparedVoiceRepositoryError, .storeBusy)
            }
        }
        holder.release()
        XCTAssertTrue(exists(candidateDirectory(abandoned.id)))

        let listed = try await repository.list()
        XCTAssertEqual(listed.map(\.id), [])
        XCTAssertFalse(exists(candidateDirectory(abandoned.id)), "the next operation finishes the abandoned discard")
        XCTAssertTrue(exists(candidateDirectory(reviewed.id)), "an explicit Discard that failed stays under review")
        _ = try await repository.commit(id: reviewed.id)
        _ = try await repository.prepare(
            name: "Ava", audioURL: source, transcript: nil, qualityWarnings: [],
            replacingVoiceID: nil, heldForReview: true
        )
    }

    /// F-01: a review save never removes the open review of another copy of the
    /// app that is still running (the Mac runs several on one store); once
    /// that copy has ended, the next review save does.
    @concurrent func testAReviewSaveKeepsAnotherRunningCopysReviewUntilItEnds() async throws {
        try NativeHelperProcess.skipUnderThreadSanitizer()
        let shared = root.appendingPathComponent("review")
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let child = NativeHelperProcess.xctest(
            running: "VocelloCoreTests.PreparedVoiceRepositoryTests/testNativeStoreWorker", in: Bundle(for: Self.self))
        var environment = ProcessInfo.processInfo.environment
        environment["VOCELLO_TEST_STORE_ROOT"] = shared.path
        environment["VOCELLO_TEST_STORE_PHASE"] = "review"
        child.environment = environment
        child.standardOutput = FileHandle.nullDevice
        child.standardError = FileHandle.nullDevice
        try child.run()
        // Killed, never waited for: `waitUntilExit()` can block an async test for good.
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        let deadline = ContinuousClock.now + .seconds(15)
        while !FileManager.default.fileExists(atPath: shared.appendingPathComponent("locked").path),
              child.isRunning, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.appendingPathComponent("locked").path))

        let source = shared.appendingPathComponent("parent.wav")
        try Data([1, 2, 3]).write(to: source)
        let app = PreparedVoiceRepository(appSupportDirectory: shared, supportedAudioExtensions: ["wav"])
        _ = try await app.prepare(
            name: "Other", audioURL: source, transcript: nil, qualityWarnings: [],
            replacingVoiceID: nil, heldForReview: true
        )
        do {
            _ = try await app.prepare(
                name: "Held", audioURL: source, transcript: nil, qualityWarnings: [],
                replacingVoiceID: nil, heldForReview: true
            )
            XCTFail("A running copy's open review keeps its name")
        } catch {
            XCTAssertEqual(error as? PreparedVoiceRepositoryError, .duplicateName("Held"))
        }

        try Data().write(to: shared.appendingPathComponent("release"), options: .atomic)
        while child.isRunning, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(child.isRunning)
        // Not `waitUntilExit()`: on a test's cooperative thread it can block for
        // good once the child has gone, which hung the full suite.
        guard !child.isRunning else { return }
        XCTAssertEqual(child.terminationStatus, 0)
        _ = try await app.prepare(
            name: "Held", audioURL: source, transcript: nil, qualityWarnings: [],
            replacingVoiceID: nil, heldForReview: true
        )
    }
    #endif

    /// F-01: a review candidate lives only as long as the process whose review
    /// holds it. A review save removes one an ended session left, so its name
    /// is free again at once, and keeps this session's open reviews and every
    /// one-shot candidate.
    @concurrent func testAReviewSaveRemovesCandidatesAnEndedSessionLeftBehind() async throws {
        let source = try writeSource(named: "source.wav")
        let ended = makeRepository(reviewSession: UUID())
        let abandoned = try await ended.prepare(
            name: "Ava", audioURL: source, transcript: nil, qualityWarnings: ["warning"],
            replacingVoiceID: nil, heldForReview: true
        )
        let oneShot = try await ended.prepare(
            name: "Bea", audioURL: source, transcript: nil, qualityWarnings: [], replacingVoiceID: nil
        )

        let current = makeRepository(reviewSession: UUID())
        let open = try await current.prepare(
            name: "Cy", audioURL: source, transcript: nil, qualityWarnings: ["warning"],
            replacingVoiceID: nil, heldForReview: true
        )
        let again = try await current.prepare(
            name: "Ava", audioURL: source, transcript: nil, qualityWarnings: [],
            replacingVoiceID: nil, heldForReview: true
        )

        XCTAssertFalse(exists(candidateDirectory(abandoned.id)))
        XCTAssertTrue(exists(candidateDirectory(oneShot.id)), "a one-shot candidate is not a review")
        XCTAssertTrue(exists(candidateDirectory(open.id)), "this session's open review stays")
        _ = try await current.commit(id: again.id)
        _ = try await current.commit(id: open.id)
        let listed = try await current.list()
        XCTAssertEqual(listed.map(\.id), ["Ava", "Cy"])
    }

    /// F-01: a one-shot enrollment (the CLI's) never removes another process's
    /// open review, whose name stays taken; nor does a review while a journal a
    /// newer build left may still own a candidate.
    @concurrent func testOnlyAReviewSweepsAndNeverPastANewerJournal() async throws {
        let source = try writeSource(named: "source.wav")
        let app = makeRepository(reviewSession: UUID())
        let review = try await app.prepare(
            name: "Ava", audioURL: source, transcript: nil, qualityWarnings: ["warning"],
            replacingVoiceID: nil, heldForReview: true
        )
        let cli = makeRepository(reviewSession: UUID())
        do {
            _ = try await cli.prepare(name: "Ava", audioURL: source, transcript: nil, qualityWarnings: [], replacingVoiceID: nil)
            XCTFail("A one-shot enrollment must not take a name another review holds")
        } catch {
            XCTAssertEqual(error as? PreparedVoiceRepositoryError, .duplicateName("Ava"))
        }
        XCTAssertTrue(exists(candidateDirectory(review.id)))

        let journal = root.appendingPathComponent("voice-transactions/commit-future", isDirectory: true)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 99, "candidateID": review.id.uuidString, "newVoiceName": "Ava",
            "newAudioFileName": "Ava.wav",
        ]).write(to: journal.appendingPathComponent("transaction.json"))
        let later = makeRepository(reviewSession: UUID())
        _ = try await later.prepare(
            name: "Bea", audioURL: source, transcript: nil, qualityWarnings: [],
            replacingVoiceID: nil, heldForReview: true
        )
        XCTAssertTrue(exists(candidateDirectory(review.id)), "a newer journal may own it")
    }

    @concurrent func testReconcileSkipsHiddenAndNonDirectoryRootEntries() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "source.wav")
        let candidate = try await repository.prepare(name: "Kept", audioURL: source, transcript: nil, qualityWarnings: [], replacingVoiceID: nil)
        _ = try await repository.commit(id: candidate.id)

        let transactions = root.appendingPathComponent("voice-transactions", isDirectory: true)
        let candidates = root.appendingPathComponent("voice-candidates", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: outside.appendingPathComponent("transaction.json"))
        let hiddenDirectory = transactions.appendingPathComponent(".sync-metadata", isDirectory: true)
        try FileManager.default.createDirectory(at: hiddenDirectory, withIntermediateDirectories: true)
        try Data("sync".utf8).write(to: hiddenDirectory.appendingPathComponent("state"))
        let strays = [
            transactions.appendingPathComponent(".DS_Store"),
            transactions.appendingPathComponent("commit-notes.txt"),
            candidates.appendingPathComponent(".DS_Store"),
            candidates.appendingPathComponent("stray.txt"),
        ]
        for url in strays {
            try Data("stray".utf8).write(to: url)
        }
        let link = transactions.appendingPathComponent("commit-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        try await repository.reconcile()
        try await repository.reconcile()

        let listed = try await repository.list()
        XCTAssertEqual(listed.map(\.id), ["Kept"])
        for url in strays + [hiddenDirectory.appendingPathComponent("state"), outside.appendingPathComponent("transaction.json")] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(url.lastPathComponent) must stay in place")
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), outside.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voice-transactions-quarantine").path))
    }

    @concurrent func testUninterpretableTransactionsAreQuarantinedNotDeleted() async throws {
        let repository = makeRepository()
        let source = try writeSource(named: "source.wav")
        for name in ["Kept", "Gone"] {
            let candidate = try await repository.prepare(name: name, audioURL: source, transcript: nil, qualityWarnings: [], replacingVoiceID: nil)
            _ = try await repository.commit(id: candidate.id)
        }
        let transactions = root.appendingPathComponent("voice-transactions", isDirectory: true)
        let quarantine = root.appendingPathComponent("voice-transactions-quarantine", isDirectory: true)

        func journal(_ name: String, manifest: Data?, asset: [UInt8]) throws {
            let directory = transactions.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let manifest {
                try manifest.write(to: directory.appendingPathComponent("transaction.json"))
            }
            try Data(asset).write(to: directory.appendingPathComponent("Backup.wav"))
        }
        let unknown = try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "voiceID": "Kept"])
        try journal("rename-legacy", manifest: unknown, asset: [1])
        try journal("commit-garbage", manifest: Data("not json".utf8), asset: [2])
        try journal("commit-missing-manifest", manifest: nil, asset: [3])
        try journal("commit-bad-name", manifest: try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2, "candidateID": UUID().uuidString, "newVoiceName": "Kept",
            "newAudioFileName": "../Kept.wav", "phase": "prepared", "audioDigest": String(repeating: "0", count: 64),
        ]), asset: [4])
        try journal("delete-escape", manifest: try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 2, "voiceID": "../Kept",
        ]), asset: [5])
        // Journals a newer build wrote (the app and CLI share this store, and an
        // older build may run after a newer one) stay exactly where they are.
        let newer: [String: UInt8] = ["commit-future": 7, "rename-future": 8]
        try journal("commit-future", manifest: try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 99, "candidateID": UUID().uuidString, "newVoiceName": "Kept",
            "newAudioFileName": "Kept.wav",
        ]), asset: [7])
        try journal("rename-future", manifest: try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 3, "shape": "unknown to this build",
        ]), asset: [8])
        // A valid journal beside them still completes.
        let valid = transactions.appendingPathComponent("delete-valid", isDirectory: true)
        try FileManager.default.createDirectory(at: valid, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["schemaVersion": 2, "voiceID": "Gone"])
            .write(to: valid.appendingPathComponent("transaction.json"))

        let summary = try await repository.reconcile()
        XCTAssertEqual(summary, PreparedVoiceReconciliationSummary(quarantinedJournals: 5, skippedNewerJournals: 2))
        XCTAssertEqual(summary.diagnosticCode, "saved_voices.reconcile.quarantined_5.skipped_newer_2")

        let listed = try await repository.list()
        XCTAssertEqual(listed.map(\.id), ["Kept"])
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: transactions.path)), Set(newer.keys))
        for (name, byte) in newer {
            XCTAssertEqual(try Data(contentsOf: transactions.appendingPathComponent("\(name)/Backup.wav")), Data([byte]))
            XCTAssertTrue(FileManager.default.fileExists(atPath: transactions.appendingPathComponent("\(name)/transaction.json").path))
        }
        let expected: [String: UInt8] = [
            "rename-legacy": 1, "commit-garbage": 2, "commit-missing-manifest": 3,
            "commit-bad-name": 4, "delete-escape": 5,
        ]
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: quarantine.path)), Set(expected.keys))
        for (name, byte) in expected {
            XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("\(name)/Backup.wav")), Data([byte]))
        }
        XCTAssertEqual(
            try Data(contentsOf: quarantine.appendingPathComponent("rename-legacy/transaction.json")),
            unknown
        )

        // A later journal with the same name never overwrites the quarantined one.
        try journal("rename-legacy", manifest: unknown, asset: [6])
        let secondPass = try await repository.reconcile()
        XCTAssertEqual(secondPass, PreparedVoiceReconciliationSummary(quarantinedJournals: 1, skippedNewerJournals: 2))
        let renamed = try FileManager.default.contentsOfDirectory(atPath: quarantine.path)
            .filter { $0.hasPrefix("rename-legacy-") }
        XCTAssertEqual(renamed.count, 1)
        XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("rename-legacy/Backup.wav")), Data([1]))
        XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("\(try XCTUnwrap(renamed.first))/Backup.wav")), Data([6]))
        let relisted = try await repository.list()
        XCTAssertEqual(relisted.map(\.id), ["Kept"])
    }

    func testBusyStoreStaysTypedAcrossEngineAndPresentation() {
        let busy = PreparedVoiceRepositoryError.storeBusy
        XCTAssertEqual(MLXTTSEngine.preparedVoiceEngineError(busy), .savedVoiceStoreBusy)
        XCTAssertEqual(MLXTTSEngine.savedVoiceStoreStartupIssue(for: busy), .storeBusy)
        XCTAssertEqual(
            MLXTTSEngine.preparedVoiceEngineError(PreparedVoiceRepositoryError.recoveryRequired),
            .generationFailed(PreparedVoiceRepositoryError.recoveryRequired.localizedDescription)
        )
        // Startup issues carry a category, never a message that could hold a
        // path or voice name.
        let privatePath = root.appendingPathComponent("voices/Private Name.wav").path
        let cases: [(Error, SavedVoiceStoreStartupIssue)] = [
            (PreparedVoiceRepositoryError.recoveryRequired, .reconciliationFailed(.recoveryRequired)),
            (PreparedVoiceRepositoryError.voiceMissing("Private Name"), .reconciliationFailed(.invalidStore)),
            (CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: privatePath]), .reconciliationFailed(.filesystem)),
            (POSIXError(.ENOSPC), .reconciliationFailed(.filesystem)),
            (Injected.filesystem, .reconciliationFailed(.unknown)),
        ]
        for (error, expected) in cases {
            let issue = MLXTTSEngine.savedVoiceStoreStartupIssue(for: error)
            XCTAssertEqual(issue, expected)
            XCTAssertFalse(issue.diagnosticCode.contains("/"))
            XCTAssertFalse(issue.diagnosticCode.contains("Private"))
        }
        XCTAssertEqual(
            MLXTTSEngine.savedVoiceStoreStartupIssue(for: PreparedVoiceRepositoryError.recoveryRequired).diagnosticCode,
            "saved_voices.reconcile_failed.recovery_required"
        )
        // Interface copy for the busy state comes from the typed presentation
        // layer; untyped failures fall back to localized path-free copy so raw
        // system error paths never reach the interface (R321-06 / M-2).
        let presentation = VocelloPresentationText()
        XCTAssertEqual(
            presentation.savedVoiceErrorMessage(TTSEngineError.savedVoiceStoreBusy),
            presentation.savedVoicesStoreBusy
        )
        let sanitized = presentation.savedVoiceErrorMessage(
            TTSEngineError.generationFailed("disk full at \(privatePath)")
        )
        XCTAssertEqual(sanitized, presentation.savedVoiceOperationFailed)
        XCTAssertFalse(sanitized.contains("/"))
        XCTAssertFalse(sanitized.contains("Private"))
    }

    private var root: URL!
    private let extensions: Set<String> = ["wav", "mp3", "aiff", "m4a"]

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "prepared-voice-repository-tests-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root, FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    @concurrent func testPreparedCandidateIsInvisibleUntilCommit() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "source.m4a")

        let candidate = try await repository.prepare(
            name: "Review Voice",
            audioURL: source,
            transcript: "  visible only after keep  ",
            qualityWarnings: ["reference_duration_short"],
            replacingVoiceID: nil
        )

        XCTAssertEqual(candidate.name, "Review Voice")
        XCTAssertTrue(candidate.hasTranscript)
        let voicesBeforeCommit = try await repository.list()
        XCTAssertEqual(voicesBeforeCommit, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Review Voice.m4a").path))

        let committed = try await repository.commit(id: candidate.id)
        XCTAssertEqual(committed.id, "Review Voice")
        XCTAssertEqual(committed.audioURL.pathExtension, "m4a")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("voices/Review Voice.txt"), encoding: .utf8), "visible only after keep")
        let committedIDs = (try await repository.list()).map(\.id)
        XCTAssertEqual(committedIDs, ["Review Voice"])
    }

    @concurrent func testReviewedReferenceMetadataPublishesTransactionallyAndSurvivesRelaunch() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "metadata-source.wav")
        let metadata = PreparedVoiceEnrollmentMetadata(
            referenceLanguage: .french,
            transcriptSource: .manual,
            automaticTranscriptionOutcome: "lowConfidence",
            transcriptionEvidenceDigest: String(repeating: "a", count: 64)
        )
        let candidate = try await repository.prepare(
            name: "Reviewed French",
            audioURL: source,
            transcript: "Texte corrigé manuellement.",
            qualityWarnings: [],
            enrollmentMetadata: metadata,
            replacingVoiceID: nil
        )

        XCTAssertEqual(candidate.enrollmentMetadata, metadata)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("voices/Reviewed French.voice.json").path
        ))
        _ = try await repository.commit(id: candidate.id)

        let relaunched = makeRepository()
        try await relaunched.reconcile()
        let listed = try await relaunched.list()
        let voice = try XCTUnwrap(listed.first)
        XCTAssertEqual(voice.enrollmentMetadata, metadata)
        try await relaunched.delete(id: voice.id)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("voices/Reviewed French.voice.json").path
        ))
    }

    @concurrent func testUnreadableOrNewerSidecarIsReportedRatherThanTreatedAsAbsent() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "sidecar-source.wav")
        let metadata = PreparedVoiceEnrollmentMetadata(
            referenceLanguage: .french,
            transcriptSource: .manual,
            generatedSourceMode: "design"
        )
        let candidate = try await repository.prepare(
            name: "Designed",
            audioURL: source,
            transcript: "Texte.",
            qualityWarnings: [],
            enrollmentMetadata: metadata,
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: candidate.id)
        let sidecar = root.appendingPathComponent("voices/Designed.voice.json")

        @concurrent func relisted() async throws -> PreparedVoiceStorageRecord {
            let relaunched = makeRepository()
            try await relaunched.reconcile()
            let listed = try await relaunched.list()
            return try XCTUnwrap(listed.first)
        }

        var voice = try await relisted()
        XCTAssertEqual(voice.enrollmentMetadata, metadata)
        XCTAssertFalse(voice.enrollmentMetadataUnreadable)

        try Data("{".utf8).write(to: sidecar)
        voice = try await relisted()
        XCTAssertNil(voice.enrollmentMetadata)
        XCTAssertTrue(voice.enrollmentMetadataUnreadable, "a truncated sidecar is unreadable, not absent")
        XCTAssertNil(voice.audioProvenanceMode, "audio without Vocello provenance is a recording")

        try Data(#"{"schemaVersion":2,"transcriptSource":"manual","generatedSourceMode":"design"}"#.utf8)
            .write(to: sidecar)
        voice = try await relisted()
        XCTAssertTrue(voice.enrollmentMetadataUnreadable, "a newer sidecar is unreadable to this build")

        try FileManager.default.removeItem(at: sidecar)
        voice = try await relisted()
        XCTAssertNil(voice.enrollmentMetadata)
        XCTAssertFalse(voice.enrollmentMetadataUnreadable, "no sidecar is an older or recorded voice")
    }

    /// G-08: the store refuses what every review surface refuses, so a
    /// one-shot enrollment cannot keep a reference that cannot condition a take.
    @concurrent func testACandidateWithABlockingFindingCannotBeCommitted() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "source.wav")
        for blocking in ["reference_duration_excessive", "reference_quality_unreadable", "reference_near_silence"] {
            let candidate = try await repository.prepare(
                name: "Blocked Voice", audioURL: source, transcript: nil,
                qualityWarnings: ["reference_duration_short", blocking], replacingVoiceID: nil)
            do {
                _ = try await repository.commit(id: candidate.id)
                XCTFail("\(blocking) must not be committed")
            } catch let error as PreparedVoiceRepositoryError {
                XCTAssertEqual(error, .referenceRejected([blocking]))
            }
            let voices = try await repository.list()
            XCTAssertEqual(voices, [])
            try await repository.discard(id: candidate.id)
        }
        // Advice never blocks the store.
        let advised = try await repository.prepare(
            name: "Advised Voice", audioURL: source, transcript: nil,
            qualityWarnings: ["reference_duration_short", "reference_source_rate_low", "reference_possible_clipping"],
            replacingVoiceID: nil)
        let record = try await repository.commit(id: advised.id)
        XCTAssertEqual(record.name, "Advised Voice")
    }

    @concurrent func testDiscardIsIdempotentAndAllowsSameNameRetry() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "source.wav")
        let first = try await repository.prepare(
            name: "Retry Voice",
            audioURL: source,
            transcript: nil,
            qualityWarnings: ["reference_duration_excessive"],
            replacingVoiceID: nil
        )

        try await repository.discard(id: first.id)
        try await repository.discard(id: first.id)
        let voicesAfterDiscard = try await repository.list()
        XCTAssertEqual(voicesAfterDiscard, [])

        _ = try await repository.prepare(
            name: "Retry Voice",
            audioURL: source,
            transcript: nil,
            qualityWarnings: [],
            replacingVoiceID: nil
        )
    }

    @concurrent func testPendingAndCommittedNamesAreReserved() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "source.wav")
        let candidate = try await repository.prepare(
            name: "Unique",
            audioURL: source,
            transcript: nil,
            qualityWarnings: [],
            replacingVoiceID: nil
        )

        await XCTAssertThrowsErrorAsync { @concurrent in
            _ = try await repository.prepare(
                name: "Unique",
                audioURL: source,
                transcript: nil,
                qualityWarnings: [],
                replacingVoiceID: nil
            )
        }
        _ = try await repository.commit(id: candidate.id)
        await XCTAssertThrowsErrorAsync { @concurrent in
            _ = try await repository.prepare(
                name: "Unique",
                audioURL: source,
                transcript: nil,
                qualityWarnings: [],
                replacingVoiceID: nil
            )
        }
    }

    @concurrent func testReplacementPublishesNewVoiceAndRemovesOldAssets() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let firstSource = try writeSource(named: "first.wav", bytes: [1, 2, 3])
        let first = try await repository.prepare(
            name: "Bank Base",
            audioURL: firstSource,
            transcript: "old",
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: first.id)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("voices/Bank Base.clone_prompt"),
            withIntermediateDirectories: true
        )

        let replacementSource = try writeSource(named: "second.mp3", bytes: [9, 8, 7])
        let replacement = try await repository.prepare(
            name: "Renamed Base",
            audioURL: replacementSource,
            transcript: "new",
            qualityWarnings: [],
            replacingVoiceID: "Bank Base"
        )
        _ = try await repository.commit(id: replacement.id)

        let replacementIDs = (try await repository.list()).map(\.id)
        XCTAssertEqual(replacementIDs, ["Renamed Base"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Bank Base.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Bank Base.clone_prompt").path))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("voices/Renamed Base.mp3")), Data([9, 8, 7]))
    }

    /// U16: Replace reference keeps the name, so the store must accept its own
    /// ID (spaces and apostrophes kept) as the replaced voice, and refuse the
    /// underscored form the Mac sheet used to send.
    @concurrent func testReplacingKeepsTheNameWhenTheReplacedIDIsTheStoreID() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let original = try await repository.prepare(
            name: "Grandma Rose's",
            audioURL: try writeSource(named: "first.wav", bytes: [1, 2, 3]),
            transcript: "old",
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: original.id)

        do {
            _ = try await repository.prepare(
                name: "Grandma Rose's",
                audioURL: try writeSource(named: "second.wav", bytes: [4, 5, 6]),
                transcript: "new",
                qualityWarnings: [],
                replacingVoiceID: "Grandma_Roses"
            )
            XCTFail("A sanitized ID names no saved voice and must not replace one")
        } catch {
            XCTAssertEqual(error as? PreparedVoiceRepositoryError, .duplicateName("Grandma Rose's"))
        }

        let replacement = try await repository.prepare(
            name: "Grandma Rose's",
            audioURL: try writeSource(named: "third.wav", bytes: [7, 8, 9]),
            transcript: "new",
            qualityWarnings: [],
            replacingVoiceID: "Grandma Rose's"
        )
        _ = try await repository.commit(id: replacement.id)

        let ids = (try await repository.list()).map(\.id)
        XCTAssertEqual(ids, ["Grandma Rose's"])
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("voices/Grandma Rose's.wav")), Data([7, 8, 9]))
    }

    @concurrent func testDeleteRemovesOnlySelectedVoiceAndPromptArtifacts() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "source.wav")
        for name in ["Persona", "Persona (Happy)"] {
            let candidate = try await repository.prepare(
                name: name,
                audioURL: source,
                transcript: nil,
                qualityWarnings: [],
                replacingVoiceID: nil
            )
            _ = try await repository.commit(id: candidate.id)
        }
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("voices/Persona.clone_prompt"),
            withIntermediateDirectories: true
        )

        try await repository.delete(id: "Persona")

        let remainingIDs = (try await repository.list()).map(\.id)
        XCTAssertEqual(remainingIDs, ["Persona (Happy)"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Persona.clone_prompt").path))
    }

    /// A8-01: the 24 kHz copy and mirrored transcript cloning derived from a
    /// voice's audio go with the voice. "Alice" and "Alice!" share a sanitized
    /// stem and their audio, so they derive the same files, which stay until
    /// neither voice is left; nothing else in the directory is touched.
    @concurrent func testDeleteRemovesTheNormalizedCopyClonedFromTheVoice() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "memo.m4a", bytes: [7, 7, 7])
        for name in ["Alice", "Alice!", "Bob"] {
            let candidate = try await repository.prepare(
                name: name,
                audioURL: source,
                transcript: "a private transcript",
                qualityWarnings: [],
                replacingVoiceID: nil
            )
            _ = try await repository.commit(id: candidate.id)
        }
        let alice = try writeDerivedCloneReference(forVoice: "Alice")
        XCTAssertEqual(try derivedCloneReferenceURL(forVoice: "Alice!"), alice)
        let bob = try writeDerivedCloneReference(forVoice: "Bob")
        let unrelated = MLXTTSEngine.normalizedCloneReferenceDirectory(in: root)
            .appendingPathComponent("Other_\(String(repeating: "0", count: 64)).wav")
        try Data([1]).write(to: unrelated)

        try await repository.delete(id: "Bob")
        XCTAssertFalse(exists(bob))
        XCTAssertFalse(exists(sidecar(of: bob)))

        try await repository.delete(id: "Alice")
        XCTAssertTrue(exists(alice), "\"Alice!\" still derives the same copy")
        XCTAssertTrue(exists(sidecar(of: alice)))

        try await repository.delete(id: "Alice!")
        XCTAssertFalse(exists(alice))
        XCTAssertFalse(exists(sidecar(of: alice)))
        XCTAssertTrue(exists(unrelated))
    }

    /// G-13: a prepared copy carries the preparation version of the build that
    /// made it, so a deleted voice's copies go under every version's name, and
    /// stay under every version's name while another voice derives them.
    @concurrent func testDeleteRemovesThePreparedCopiesOfEveryPreparationVersion() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "memo.m4a", bytes: [9, 8, 7])
        for name in ["Carol", "Carol!"] {
            let candidate = try await repository.prepare(
                name: name, audioURL: source, transcript: "a private transcript",
                qualityWarnings: [], replacingVoiceID: nil)
            _ = try await repository.commit(id: candidate.id)
        }
        let audio = root.appendingPathComponent("voices/Carol.m4a")
        let fingerprints = try NativePreparedCloneConditioningCache
            .cloneReferenceFingerprintsOfEveryPreparationVersion(for: audio)
        XCTAssertEqual(fingerprints.count, NativeAudioPreparationService.newestCloneReferencePreparationVersion)
        XCTAssertEqual(Set(fingerprints).count, fingerprints.count)
        let directory = MLXTTSEngine.normalizedCloneReferenceDirectory(in: root)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let copies = fingerprints.map { fingerprint in
            directory.appendingPathComponent(NativePreparedCloneConditioningCache
                .stableNormalizedCloneReferenceFileName(for: audio, referenceFingerprint: fingerprint))
        }
        for copy in copies {
            try Data([0x52, 0x49, 0x46, 0x46]).write(to: copy)
            try "a private transcript".write(to: sidecar(of: copy), atomically: true, encoding: .utf8)
        }

        try await repository.delete(id: "Carol")
        for copy in copies {
            XCTAssertTrue(exists(copy), "\"Carol!\" still derives it")
            XCTAssertTrue(exists(sidecar(of: copy)))
        }
        try await repository.delete(id: "Carol!")
        for copy in copies {
            XCTAssertFalse(exists(copy), "no version's copy outlives the voice")
            XCTAssertFalse(exists(sidecar(of: copy)), "nor its transcript")
        }
    }

    /// A8-01: a replacement retires the old audio's derived copy, and keeps it
    /// when the replacement publishes the same name and audio.
    @concurrent func testReplacementRemovesTheReplacedVoicesNormalizedCopy() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let first = try await repository.prepare(
            name: "Alice",
            audioURL: try writeSource(named: "first.m4a", bytes: [1, 2, 3]),
            transcript: "old",
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: first.id)
        let original = try writeDerivedCloneReference(forVoice: "Alice")

        let sameAudio = try await repository.prepare(
            name: "Alice",
            audioURL: try writeSource(named: "same.m4a", bytes: [1, 2, 3]),
            transcript: "edited",
            qualityWarnings: [],
            replacingVoiceID: "Alice"
        )
        _ = try await repository.commit(id: sameAudio.id)
        XCTAssertTrue(exists(original), "the republished voice still derives it")

        let newAudio = try await repository.prepare(
            name: "Alice",
            audioURL: try writeSource(named: "new.m4a", bytes: [9, 8, 7]),
            transcript: nil,
            qualityWarnings: [],
            replacingVoiceID: "Alice"
        )
        _ = try await repository.commit(id: newAudio.id)
        XCTAssertFalse(exists(original))
        XCTAssertFalse(exists(sidecar(of: original)))
    }

    @concurrent func testReconcileExpiresCandidatesAndRemovesPartialAndDeleteTombstones() async throws {
        let createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        let repository = PreparedVoiceRepository(
            appSupportDirectory: root,
            supportedAudioExtensions: extensions,
            now: { createdAt }
        )
        try await repository.reconcile()
        let source = try writeSource(named: "source.wav")
        _ = try await repository.prepare(
            name: "Expired",
            audioURL: source,
            transcript: nil,
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("voice-candidates/.partial-orphan"),
            withIntermediateDirectories: true
        )
        let deleteTombstone = root.appendingPathComponent("voice-transactions/delete-orphan")
        try FileManager.default.createDirectory(
            at: deleteTombstone,
            withIntermediateDirectories: true
        )
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "voiceID": "Already Removed",
        ], options: [.sortedKeys]).write(
            to: deleteTombstone.appendingPathComponent("transaction.json"),
            options: [.atomic]
        )

        let relaunched = PreparedVoiceRepository(
            appSupportDirectory: root,
            supportedAudioExtensions: extensions,
            now: { createdAt.addingTimeInterval(PreparedVoiceRepository.candidateLifetime + 1) }
        )
        try await relaunched.reconcile()

        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("voice-candidates").path).isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("voice-transactions").path).isEmpty)
    }

    @concurrent func testMalformedCandidateManifestIsRemovedDuringReconcile() async throws {
        let directory = root.appendingPathComponent("voice-candidates/not-a-uuid", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":1,"audioFileName":"../escape.wav"}"#.utf8)
            .write(to: directory.appendingPathComponent("manifest.json"))

        let repository = makeRepository()
        try await repository.reconcile()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    @concurrent func testReconcileRollsBackInterruptedReplacementBeforeAudioPublication() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let originalSource = try writeSource(named: "original.wav", bytes: [1, 2, 3])
        let original = try await repository.prepare(
            name: "Original",
            audioURL: originalSource,
            transcript: "old transcript",
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: original.id)

        let replacementSource = try writeSource(named: "replacement.mp3", bytes: [9, 8, 7])
        let replacement = try await repository.prepare(
            name: "Replacement",
            audioURL: replacementSource,
            transcript: "new transcript",
            qualityWarnings: [],
            replacingVoiceID: "Original"
        )
        let candidateDirectory = root.appendingPathComponent(
            "voice-candidates/\(replacement.id.uuidString.lowercased())",
            isDirectory: true
        )
        let transactionDirectory = root.appendingPathComponent(
            "voice-transactions/commit-interrupted",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("voices/Original.wav"),
            to: transactionDirectory.appendingPathComponent("Original.wav")
        )
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("voices/Original.txt"),
            to: transactionDirectory.appendingPathComponent("Original.txt")
        )
        try FileManager.default.moveItem(
            at: candidateDirectory.appendingPathComponent("transcript.txt"),
            to: root.appendingPathComponent("voices/Replacement.txt")
        )
        try writeTransactionManifest(
            candidateID: replacement.id,
            newAudioFileName: "Replacement.mp3",
            newTranscriptFileName: "Replacement.txt",
            to: transactionDirectory
        )

        let relaunched = makeRepository()
        try await relaunched.reconcile()

        let recoveredIDs = (try await relaunched.list()).map(\.id)
        XCTAssertEqual(recoveredIDs, ["Original"])
        XCTAssertEqual(
            try String(contentsOf: candidateDirectory.appendingPathComponent("transcript.txt"), encoding: .utf8),
            "new transcript"
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionDirectory.path))

        _ = try await relaunched.commit(id: replacement.id)
        let replacementIDs = (try await relaunched.list()).map(\.id)
        XCTAssertEqual(replacementIDs, ["Replacement"])
    }

    @concurrent func testReconcileCompletesInterruptedReplacementAfterAudioPublication() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let originalSource = try writeSource(named: "original.wav", bytes: [1, 2, 3])
        let original = try await repository.prepare(
            name: "Original",
            audioURL: originalSource,
            transcript: nil,
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: original.id)

        let replacementSource = try writeSource(named: "replacement.mp3", bytes: [9, 8, 7])
        let replacement = try await repository.prepare(
            name: "Replacement",
            audioURL: replacementSource,
            transcript: nil,
            qualityWarnings: [],
            replacingVoiceID: "Original"
        )
        let candidateDirectory = root.appendingPathComponent(
            "voice-candidates/\(replacement.id.uuidString.lowercased())",
            isDirectory: true
        )
        let transactionDirectory = root.appendingPathComponent(
            "voice-transactions/commit-interrupted",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true)
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("voices/Original.wav"),
            to: transactionDirectory.appendingPathComponent("Original.wav")
        )
        try FileManager.default.moveItem(
            at: candidateDirectory.appendingPathComponent("reference.mp3"),
            to: root.appendingPathComponent("voices/Replacement.mp3")
        )
        try writeTransactionManifest(
            candidateID: replacement.id,
            newAudioFileName: "Replacement.mp3",
            newTranscriptFileName: nil,
            to: transactionDirectory
        )

        let relaunched = makeRepository()
        try await relaunched.reconcile()

        let committedIDs = (try await relaunched.list()).map(\.id)
        XCTAssertEqual(committedIDs, ["Replacement"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: candidateDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Original.wav").path))
    }

    @concurrent func testReconcileCompletesJournaledDeleteFromAnyMovePoint() async throws {
        let repository = makeRepository()
        try await repository.reconcile()
        let source = try writeSource(named: "source.wav")
        let candidate = try await repository.prepare(
            name: "Delete Me",
            audioURL: source,
            transcript: "delete transcript",
            qualityWarnings: [],
            replacingVoiceID: nil
        )
        _ = try await repository.commit(id: candidate.id)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("voices/Delete Me.clone_prompt"),
            withIntermediateDirectories: true
        )
        let derived = try writeDerivedCloneReference(forVoice: "Delete Me", extension: "wav")

        let transactionDirectory = root.appendingPathComponent(
            "voice-transactions/delete-interrupted",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: transactionDirectory, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "schemaVersion": 1,
            "voiceID": "Delete Me",
        ], options: [.sortedKeys]).write(
            to: transactionDirectory.appendingPathComponent("transaction.json"),
            options: [.atomic]
        )
        // Simulate a stop after only the transcript crossed into the tombstone.
        try FileManager.default.moveItem(
            at: root.appendingPathComponent("voices/Delete Me.txt"),
            to: transactionDirectory.appendingPathComponent("Delete Me.txt")
        )

        let relaunched = makeRepository()
        try await relaunched.reconcile()

        let remaining = try await relaunched.list()
        XCTAssertEqual(remaining, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Delete Me.wav").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("voices/Delete Me.clone_prompt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: transactionDirectory.path))
        XCTAssertFalse(exists(derived), "a resumed delete also removes the derived copy")
        XCTAssertFalse(exists(sidecar(of: derived)))
    }

    @concurrent func testListReadOnlyWorksOnReadOnlyStoreAllowsParallelReadersAndFailsClosedOnPendingTransactions() async throws {
        let voicesDir = root.appendingPathComponent("voices", isDirectory: true)
        let candidatesDir = root.appendingPathComponent("voice-candidates", isDirectory: true)
        let partialCandidate = candidatesDir.appendingPathComponent(".partial-leftover", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: partialCandidate, withIntermediateDirectories: true)
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: voicesDir.appendingPathComponent("ReadOnlyVoice.wav"))
        try "hello".write(to: voicesDir.appendingPathComponent("ReadOnlyVoice.txt"), atomically: true, encoding: .utf8)

        // Lock down directory permissions (0555) with no `.voice-store.lock` present.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path) }

        let repository = makeRepository()
        let records = try await repository.listReadOnly()
        XCTAssertEqual(records.map(\.id), ["ReadOnlyVoice"])
        XCTAssertFalse(exists(root.appendingPathComponent(".voice-store.lock")), "read-only list must not create a lock file")
        XCTAssertFalse(exists(root.appendingPathComponent("voice-transactions")), "read-only list must not create directories")
        XCTAssertTrue(exists(partialCandidate), "read-only list must never delete staged candidates")

        // Restore write bit, create `.voice-store.lock`, and verify parallel shared readers do not contend.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        let lockURL = root.appendingPathComponent(".voice-store.lock")
        FileManager.default.createFile(atPath: lockURL.path, contents: nil)
        guard let dir = root else {
            XCTFail("missing root")
            return
        }
        let parallelResults = try await withThrowingTaskGroup(of: [String].self) { group in
            for _ in 0 ..< 12 {
                group.addTask { @concurrent in
                    let reader = PreparedVoiceRepository(appSupportDirectory: dir, supportedAudioExtensions: ["wav", "mp3", "m4a"])
                    return try await reader.listReadOnly().map(\.id)
                }
            }
            var collected: [[String]] = []
            for try await ids in group {
                collected.append(ids)
            }
            return collected
        }
        XCTAssertEqual(parallelResults.count, 12)
        for ids in parallelResults {
            XCTAssertEqual(ids, ["ReadOnlyVoice"])
        }

        // An active non-empty transaction must fail closed with `.recoveryRequired` instead of mutating.
        let pendingTx = root.appendingPathComponent("voice-transactions/commit-pending", isDirectory: true)
        try FileManager.default.createDirectory(at: pendingTx, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: pendingTx.appendingPathComponent("transaction.json"))
        do {
            _ = try await repository.listReadOnly()
            XCTFail("pending transaction must fail closed during read-only list")
        } catch let error as PreparedVoiceRepositoryError {
            XCTAssertEqual(error, .recoveryRequired)
        }
        XCTAssertTrue(exists(pendingTx), "read-only list must not quarantine or remove pending transactions")
    }

    private func makeRepository() -> PreparedVoiceRepository {
        PreparedVoiceRepository(
            appSupportDirectory: root,
            supportedAudioExtensions: extensions
        )
    }

    /// A repository whose review session is its own but whose process is this
    /// one: to another such session it reads as a process that has ended.
    private func makeRepository(reviewSession: UUID) -> PreparedVoiceRepository {
        PreparedVoiceRepository(
            appSupportDirectory: root,
            supportedAudioExtensions: extensions,
            reviewOwner: .init(
                session: reviewSession,
                processIdentifier: PreparedVoiceRepository.processReviewOwner.processIdentifier,
                startTime: PreparedVoiceRepository.processReviewOwner.startTime
            )
        )
    }

    private func candidateDirectory(_ id: UUID) -> URL {
        root.appendingPathComponent("voice-candidates/\(id.uuidString.lowercased())", isDirectory: true)
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func sidecar(of url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("txt")
    }

    /// Where cloning normalizes a committed voice's audio, named as the clone
    /// cache names it.
    private func derivedCloneReferenceURL(forVoice id: String, extension pathExtension: String = "m4a") throws -> URL {
        let audio = root.appendingPathComponent("voices/\(id).\(pathExtension)")
        return MLXTTSEngine.normalizedCloneReferenceDirectory(in: root).appendingPathComponent(
            try NativePreparedCloneConditioningCache.stableNormalizedCloneReferenceFileName(for: audio)
        )
    }

    /// Stands in for a clone take: the normalized copy and its mirrored transcript.
    private func writeDerivedCloneReference(forVoice id: String, extension pathExtension: String = "m4a") throws -> URL {
        let url = try derivedCloneReferenceURL(forVoice: id, extension: pathExtension)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0x52, 0x49, 0x46, 0x46]).write(to: url)
        try "a private transcript".write(to: sidecar(of: url), atomically: true, encoding: .utf8)
        return url
    }

    private func writeSource(
        named name: String,
        bytes: [UInt8] = [0, 1, 2, 3]
    ) throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func writeTransactionManifest(
        candidateID: UUID,
        newAudioFileName: String,
        newTranscriptFileName: String?,
        to directory: URL
    ) throws {
        let manifest: [String: Any] = [
            "schemaVersion": 1,
            "candidateID": candidateID.uuidString,
            "newVoiceName": "Replacement",
            "newAudioFileName": newAudioFileName,
            "newTranscriptFileName": newTranscriptFileName.map { $0 as Any } ?? NSNull(),
        ]
        try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
            .write(to: directory.appendingPathComponent("transaction.json"), options: [.atomic])
    }
}

@concurrent private func XCTAssertThrowsErrorAsync(
    _ expression: @concurrent () async throws -> Void,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        // Expected.
    }
}
