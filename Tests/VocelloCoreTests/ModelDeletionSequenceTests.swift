import Foundation
import QwenVoiceCore
import XCTest

/// MAC-20 (and the iPhone since A5-01): a model deletion never removes files
/// the engine is using. A take, a line batch or long-form project between two
/// takes, or a published load, warm or prime blocks it; unless another model is
/// loaded the engine is unloaded first (a model-only warm publishes nothing, and
/// weights a failure left resident name no model); a refused unload keeps the
/// files; a download that could not be stopped keeps them too; and the engine is
/// read again after every await, so a take or warm that starts meanwhile keeps
/// the files too.
@MainActor
final class ModelDeletionSequenceTests: XCTestCase {
    private struct UnloadRefused: Error {}

    private let modelID = "pro_custom_speed"

    // MARK: - An idle engine

    func testAnIdleEngineWithAnotherModelLoadedDeletesWithoutAnUnload() async {
        let engine = FakeDeletionEngine(loadedModelID: "pro_design_speed")

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(engine.log, ["stopDownloads", "removeFiles"])
        XCTAssertFalse(outcome.showsEngineBusyAlert)
    }

    func testTheLoadedModelIsUnloadedBeforeItsFilesGo() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(engine.log, ["stopDownloads", "unload", "removeFiles"])
    }

    func testAnEngineThatNamesNoModelIsUnloadedBeforeTheFilesGo() async {
        // A model-only warm (`ensureModelLoadedIfNeeded`) publishes no state
        // while it loads, and weights a failure left resident show `.failed`
        // or a dismissed `.idle` (PA-32): both read as no loaded model. The
        // explicit unload waits out the first and releases the second.
        let engine = FakeDeletionEngine(loadedModelID: nil)

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(engine.log, ["stopDownloads", "unload", "removeFiles"])
    }

    func testWithoutAnEngineTheFilesAreRemoved() async {
        var removed = false
        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: nil,
            stopDownloads: { true },
            removeFiles: { removed = true; return true }
        )

        XCTAssertEqual(outcome, .deleted)
        XCTAssertTrue(removed)
    }

    // MARK: - A busy engine changes nothing

    func testARunningTakeBlocksBeforeAnythingChanges() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.hasActiveGeneration = true

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, [], "No unload, no download stop, no removal")
        XCTAssertTrue(outcome.showsEngineBusyAlert)
    }

    func testAMultiTakeRunBetweenTwoTakesBlocks() async {
        // A line batch or long-form project holds the sustained activity while
        // no take is generating (between segments, QC, History saves).
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.hasSustainedPerformanceActivity = true

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, [])
    }

    func testAColdLoadThatNamesNoModelBlocks() async {
        // A cold load publishes `.starting`, whose model ID is nil.
        let engine = FakeDeletionEngine(loadedModelID: nil)
        engine.hasModelOperationInFlight = true

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, [])
    }

    // MARK: - A refused unload keeps the files

    func testARefusedUnloadFailsAndKeepsTheFiles() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.unloadError = UnloadRefused()
        var reported: (any Error)?

        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            stopDownloads: { engine.log.append("stopDownloads"); return true },
            removeFiles: { engine.log.append("removeFiles"); return true },
            unloadFailed: { reported = $0 }
        )

        XCTAssertEqual(outcome, .failed(.engineRelease))
        XCTAssertEqual(engine.log, ["stopDownloads", "unload"], "The files stay")
        XCTAssertNotNil(reported as? UnloadRefused, "The refusal reaches the diagnostics hook")
        XCTAssertTrue(outcome.showsEngineBusyAlert, "The localized busy alert explains the refusal")
    }

    // MARK: - Every await is followed by a fresh read

    func testATakeThatStartsDuringTheUnloadKeepsTheFiles() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.onUnload = { [weak engine] in engine?.hasActiveGeneration = true }

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, ["stopDownloads", "unload"])
    }

    func testAWarmThatStartsWhileDownloadsStopKeepsTheFiles() async {
        let engine = FakeDeletionEngine(loadedModelID: nil)

        let outcome = await run(engine: engine) {
            engine.hasModelOperationInFlight = true
        }

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, ["stopDownloads"], "Nothing is removed after the last read saw a warm")
    }

    func testAModelReloadedDuringTheUnloadKeepsTheFiles() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.onUnload = { [weak engine, modelID] in engine?.loadedModelID = modelID }

        let outcome = await run(engine: engine)

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, ["stopDownloads", "unload"])
    }

    func testAMultiTakeRunThatStartsWhileDownloadsStopKeepsTheFiles() async {
        let engine = FakeDeletionEngine(loadedModelID: nil)

        let outcome = await run(engine: engine) {
            engine.hasSustainedPerformanceActivity = true
        }

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, ["stopDownloads"])
    }

    // MARK: - External engine host TOCTOU gate (RF-69)

    func testExternalHostBusyBeforeDownloadsBlocksWithoutStoppingOrRemoving() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)

        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            externalHostBusy: { true },
            stopDownloads: { engine.log.append("stopDownloads"); return true },
            removeFiles: { engine.log.append("removeFiles"); return true }
        )

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, [], "An external host busy up front leaves downloads and files untouched")
        XCTAssertTrue(outcome.showsEngineBusyAlert)
    }

    func testExternalHostBusyAfterDownloadsBlocksWithoutUnloadingOrRemoving() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)

        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            externalHostBusy: { engine.externalHostBusy },
            stopDownloads: {
                engine.log.append("stopDownloads")
                engine.externalHostBusy = true
                return true
            },
            removeFiles: { engine.log.append("removeFiles"); return true }
        )

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, ["stopDownloads"], "A lease acquired while stopping downloads aborts before unload or removal")
    }

    func testExternalHostBusyAfterUnloadBlocksWithoutRemovingFiles() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.onUnload = { [weak engine] in engine?.externalHostBusy = true }

        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            externalHostBusy: { engine.externalHostBusy },
            stopDownloads: { engine.log.append("stopDownloads"); return true },
            removeFiles: { engine.log.append("removeFiles"); return true }
        )

        XCTAssertEqual(outcome, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, ["stopDownloads", "unload"], "A lease acquired during local unload prevents deleting mmap'd files")
    }

    // MARK: - Removal

    func testARemovalFailureIsReportedOnTheRowNotAsBusy() async {
        let engine = FakeDeletionEngine(loadedModelID: nil)

        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            stopDownloads: { true },
            removeFiles: { false }
        )

        XCTAssertEqual(outcome, .failed(.fileRemoval))
        XCTAssertFalse(outcome.showsEngineBusyAlert)
    }

    /// A5-01: the iPhone stops a model's download by recording its cancellation
    /// first. When that record cannot be written the download keeps running,
    /// so its files stay, the engine is left alone, and the row (not the busy
    /// alert) says why.
    func testADownloadThatCouldNotBeStoppedKeepsTheFilesAndTheEngine() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)

        let outcome = await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            stopDownloads: { engine.log.append("stopDownloads"); return false },
            removeFiles: { engine.log.append("removeFiles"); return true }
        )

        XCTAssertEqual(outcome, .failed(.downloadStop))
        XCTAssertEqual(engine.log, ["stopDownloads"], "No unload and no removal")
        XCTAssertEqual(engine.loadedModelID, modelID)
        XCTAssertFalse(outcome.showsEngineBusyAlert)
    }

    // MARK: - The store's model-operation read

    func testTheStoreReadsLoadingWarmingAndPrimingAsAModelOperation() {
        func reads(_ state: EngineLoadState, _ phase: ClonePreparationPhase = .idle) -> Bool {
            ModelDeletionSequence.showsModelOperation(loadState: state, clonePreparationPhase: phase)
        }
        XCTAssertTrue(reads(.starting), "A cold load names no model")
        XCTAssertTrue(reads(.running(modelID: modelID, label: nil, fraction: nil)))
        XCTAssertTrue(reads(.running(modelID: nil, label: nil, fraction: nil)))
        XCTAssertTrue(reads(.loaded(modelID: modelID), .preparing), "A clone reference being primed")
        XCTAssertFalse(reads(.idle))
        XCTAssertFalse(reads(.loaded(modelID: modelID)))
        XCTAssertFalse(reads(.loaded(modelID: modelID), .primed))
        XCTAssertFalse(reads(.failed(message: "load failed")))
    }

    // MARK: - Overwrite guard for repair / update (R321-09 / H-01)

    func testPrepareForOverwriteProceedsImmediatelyWhenTargetDoesNotExist() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.hasActiveGeneration = true
        let outcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: false,
            engine: engine,
            externalHostBusy: { true }
        )
        XCTAssertEqual(outcome, .proceed)
        XCTAssertEqual(engine.log, [])
    }

    func testPrepareForOverwriteBlocksOnExternalHostAndActiveGeneration() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        let hostBlocked = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: engine,
            externalHostBusy: { true }
        )
        XCTAssertEqual(hostBlocked, .blockedByExternalHost)
        XCTAssertEqual(engine.log, [])

        engine.hasActiveGeneration = true
        let busyBlocked = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: engine,
            externalHostBusy: { false }
        )
        XCTAssertEqual(busyBlocked, .blockedByActiveGeneration)
        XCTAssertEqual(engine.log, [])
    }

    func testPrepareForOverwriteUnloadsResidentModelAndReChecksExternalHost() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        let okOutcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: engine,
            externalHostBusy: { false }
        )
        XCTAssertEqual(okOutcome, .proceed)
        XCTAssertEqual(engine.log, ["unload"])
        XCTAssertNil(engine.loadedModelID)

        let racing = FakeDeletionEngine(loadedModelID: modelID)
        racing.onUnload = { [weak racing] in racing?.externalHostBusy = true }
        let raceOutcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: racing,
            externalHostBusy: { racing.externalHostBusy }
        )
        XCTAssertEqual(raceOutcome, .blockedByExternalHost)
        XCTAssertEqual(racing.log, ["unload"])
    }

    func testPrepareForOverwriteReportsUnloadFailure() async {
        struct UnloadBoom: Error {}
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.unloadError = UnloadBoom()
        var recordedError = false
        let outcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: engine,
            externalHostBusy: { false },
            unloadFailed: { _ in recordedError = true }
        )
        XCTAssertEqual(outcome, .failedEngineRelease)
        XCTAssertTrue(recordedError)
    }

    func testPrepareForOverwriteHandlesCancellationWithoutReportingFailure() async {
        let engine = FakeDeletionEngine(loadedModelID: modelID)
        engine.unloadError = CancellationError()
        var recordedError = false
        let outcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: engine,
            externalHostBusy: { false },
            unloadFailed: { _ in recordedError = true }
        )
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertFalse(recordedError)
    }

    func testPrepareForOverwriteBlocksWhenEngineReloadsOrTurnsBusyAfterUnload() async {
        let reloaded = FakeDeletionEngine(loadedModelID: modelID)
        reloaded.onUnload = { [weak reloaded] in
            reloaded?.loadedModelID = self.modelID
        }
        let reloadedOutcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: reloaded
        )
        XCTAssertEqual(reloadedOutcome, .blockedByActiveGeneration)

        let busy = FakeDeletionEngine(loadedModelID: modelID)
        busy.onUnload = { [weak busy] in
            busy?.hasActiveGeneration = true
        }
        let busyOutcome = await ModelDeletionSequence.prepareForOverwrite(
            modelID: modelID,
            targetExists: true,
            engine: busy
        )
        XCTAssertEqual(busyOutcome, .blockedByActiveGeneration)
    }

    // MARK: - Shared transfer accounting & Mac delivery error copy (R321-09 / M-04)

    func testSharedModelTransferAccountingSubtractsPreverifiedSharedBytes() {
        let accounting = ModelTransferAccounting.compute(
            durableBytes: 680_000_000,
            catalogBytes: 2_225_000_000,
            reusedBytes: 680_000_000
        )
        XCTAssertEqual(accounting?.completedBytes, 0)
        XCTAssertEqual(accounting?.totalBytes, 1_545_000_000)
        XCTAssertEqual(accounting?.reusedBytes, 680_000_000)
        XCTAssertEqual(accounting?.fraction ?? -1, 0, accuracy: 0.0001)

        let halfway = ModelTransferAccounting.compute(
            durableBytes: 680_000_000 + 772_500_000,
            catalogBytes: 2_225_000_000,
            reusedBytes: 680_000_000
        )
        XCTAssertEqual(halfway?.fraction ?? -1, 0.5, accuracy: 0.0001)
    }

    func testMacModelDeliveryErrorsUseDesktopWordingAndStripRawPaths() {
        let privatePath = "/Users/example/Library/Application Support/QwenVoice/models/secret.bin"
        let rawError = NSError(
            domain: NSCocoaErrorDomain,
            code: NSFileReadUnknownError,
            userInfo: [NSLocalizedDescriptionKey: "Failed reading \(privatePath)"]
        )
        let failed = MacInterfaceText.modelDeliveryErrorMessage(rawError)
        XCTAssertFalse(failed.contains(privatePath))
        XCTAssertFalse(failed.localizedCaseInsensitiveContains("tap"))
        let verification = MacInterfaceText.modelDeliveryErrorMessage(rawError, failureClass: .verification)
        XCTAssertFalse(verification.contains(privatePath))
        XCTAssertFalse(verification.localizedCaseInsensitiveContains("tap"))
        XCTAssertFalse(verification.localizedCaseInsensitiveContains("retry"))
        let space = MacInterfaceText.modelDeliveryErrorMessage(
            NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)
        )
        XCTAssertFalse(space.isEmpty)
        XCTAssertFalse(space.localizedCaseInsensitiveContains("tap"))
    }

    // MARK: - Helpers

    private func run(
        engine: FakeDeletionEngine,
        whileStoppingDownloads: () -> Void = {}
    ) async -> ModelDeletionSequence.Outcome {
        await ModelDeletionSequence.run(
            modelID: modelID,
            engine: engine,
            stopDownloads: {
                engine.log.append("stopDownloads")
                whileStoppingDownloads()
                return true
            },
            removeFiles: {
                engine.log.append("removeFiles")
                return true
            }
        )
    }
}

@MainActor
private final class FakeDeletionEngine: ModelDeletionEngineCoordinating {
    var hasActiveGeneration = false
    var hasSustainedPerformanceActivity = false
    var hasModelOperationInFlight = false
    var externalHostBusy = false
    var loadedModelID: String?
    var unloadError: (any Error)?
    /// Runs inside the unload, as a take or warm that starts meanwhile would.
    var onUnload: (() -> Void)?
    var log: [String] = []

    init(loadedModelID: String?) {
        self.loadedModelID = loadedModelID
    }

    func unloadModel() async throws {
        log.append("unload")
        if let unloadError { throw unloadError }
        loadedModelID = nil
        onUnload?()
    }
}
