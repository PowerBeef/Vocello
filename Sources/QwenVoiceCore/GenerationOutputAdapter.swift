import AVFoundation
import CryptoKit
import Darwin
import Foundation
import VocelloQwen3Core
import QwenVoiceBackendCore
import OSLog

// MARK: - QwenVoiceCore Runtime Ownership
//
// `GenerationOutputAdapter` is now owned by `QwenVoiceCore` and is
// shared by every in-process engine host (macOS app, iOS app, `vocello` CLI).
// Keep behavior changes here aligned with the platform host adapters.

protocol GenerationOutputAdapting {
    @concurrent func run(
        chunkSink: @escaping @Sendable @concurrent (GenerationEvent) async -> Void
    ) async throws -> GenerationResult
}

/// The engine-side operations of one reserved take, in the order
/// `GenerationOutputAdapter.runReservedTake` drives them. `EngineReservedTake`
/// is the only production conformer.
protocol GenerationReservedTake: Sendable {
    associatedtype AudioConsumer: Sendable

    var cancellation: VocelloQwen3CancellationController { get }
    @concurrent func claimAudioConsumer() async throws -> AudioConsumer
    @concurrent func cancelAudio(_ audio: AudioConsumer, reason: VocelloQwen3CancellationReason) async
    @concurrent func open() async throws
    @concurrent func waitForModelTermination() async -> VocelloQwen3TerminalEvent
    @concurrent func cancelGeneration(reason: VocelloQwen3CancellationReason) async throws
    @concurrent func abortReservation(reason: VocelloQwen3CancellationReason) async throws
    @concurrent func acknowledgeProductFinalization(
        _ disposition: VocelloQwen3ProductFinalizationDisposition
    ) async throws
}

/// One actor reservation of the loaded model's runtime.
struct EngineReservedTake: GenerationReservedTake {
    let engine: VocelloQwen3Engine
    let reservation: VocelloQwen3GenerationReservation
    let generationID: UUID

    var cancellation: VocelloQwen3CancellationController {
        reservation.session.cancellation
    }

    @concurrent func claimAudioConsumer() async throws -> VocelloQwen3LosslessAudioSequence {
        try await reservation.session.claimAudioConsumer()
    }

    @concurrent func cancelAudio(
        _ audio: VocelloQwen3LosslessAudioSequence,
        reason: VocelloQwen3CancellationReason
    ) async {
        await audio.cancel(reason: reason)
    }

    @concurrent func open() async throws {
        try await engine.open(reservation.id)
    }

    @concurrent func waitForModelTermination() async -> VocelloQwen3TerminalEvent {
        await reservation.session.waitForModelTermination()
    }

    @concurrent func cancelGeneration(reason: VocelloQwen3CancellationReason) async throws {
        try await engine.cancelGeneration(reservation.id, reason: reason)
    }

    @concurrent func abortReservation(reason: VocelloQwen3CancellationReason) async throws {
        try await engine.abortReservation(reservation.id, reason: reason)
    }

    @concurrent func acknowledgeProductFinalization(
        _ disposition: VocelloQwen3ProductFinalizationDisposition
    ) async throws {
        _ = try await engine.acknowledgeProductFinalization(
            generationID: generationID,
            leaseID: reservation.lease.id,
            token: reservation.session.finalizationToken,
            disposition: disposition
        )
    }
}

private enum NativeStreamingSignposts {
    static let signposter = OSSignposter(
        subsystem: "com.qwenvoice.engine",
        category: "generation"
    )

    /// Used to surface model/runtime instability (NaN/Inf samples) caught
    /// by `PCM16StreamLimiter` before it could poison PCM output or derived
    /// numeric metadata. Anything non-zero indicates the upstream MLX
    /// generation produced unstable samples that the limiter scrubbed.
    static let logger = Logger(
        subsystem: "com.qwenvoice.engine",
        category: "generation"
    )
}

struct NativeSignpostCorrelation: Hashable, Sendable {
    let runID: String
    let generationID: String
    let takeIndex: String
    let cell: String

    static let unscoped = NativeSignpostCorrelation(
        runID: "not-bench",
        generationID: "not-generation",
        takeIndex: "not-bench",
        cell: "not-bench"
    )

    var message: String {
        "runID=\(runID) generationID=\(generationID) takeIndex=\(takeIndex) cell=\(cell)"
    }
}

actor NativeTelemetryTerminalGate {
    private var claimed = false

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

enum NativeTelemetryTerminalBoundary {
    static func name(for finishReason: GenerationFinishReason) -> String {
        switch finishReason {
        case .eos:
            "terminal_success"
        case .cancelled:
            "terminal_cancelled"
        case .maxTokens, .failed:
            "terminal_failure"
        }
    }

    static func name(for terminalReason: GenerationTerminalReason) -> String {
        switch terminalReason {
        case .eos, .completed:
            "terminal_success"
        case .cancelled:
            "terminal_cancelled"
        case .maxTokens, .failed, .superseded, .unknown:
            "terminal_failure"
        }
    }

    static func name(for error: Error) -> String {
        name(for: NativeGenerationTerminalClassifier.reason(for: error))
    }
}

final class GenerationOutputAdapter: GenerationOutputAdapting, @unchecked Sendable {
    private let generationID: UUID
    private let requestID: Int
    private let request: GenerationRequest
    private let model: UnsafeSpeechGenerationModel
    private let actorRequest: VocelloQwen3SynthesisRequest
    private let preparedCloneHandle: VocelloQwen3CloneHandle?
    private let cancellationIngress: GenerationCancellationIngress
    private let streamSessionsDirectory: URL
    private let warmState: EngineWarmState
    private let timingOverridesMS: [String: Int]
    private let booleanFlags: [String: Bool]
    private let stringFlags: [String: String]
    private let wasPrimed: Bool
    private let telemetryRecorder: NativeTelemetryRecorder?
    private let telemetrySampler: NativeTelemetrySampler?
    private let telemetryTerminalPolicy: NativeTelemetryTerminalPolicy
    private let loadCapabilityProfile: NativeLoadCapabilityProfile
    private let memoryPolicy: NativeMemoryPolicy
    private let initialMLXMemorySnapshots: [String: NativeMLXMemorySnapshot]
    private let requestReceipt: GenerationRequestReceipt
    private let pcmScratchBuffer: PCM16ScratchBuffer?
    /// Sendable holder for the engine's app-support directory; read at
    /// telemetry-write time so the rescued `TelemetrySummary` lands under
    /// `diagnostics/engine/generations.jsonl`. `nil` for callers that don't supply it.
    private let diagnosticAppSupportBox: DiagnosticAppSupportBox?
    private let markingConfiguration: AudioMarkingConfiguration?

    /// Engine rows are written only through the work plan: no recorder (telemetry
    /// off, or an off mode) means no sink write, whatever `QWENVOICE_DEBUG` says.
    private var telemetryWorkPlan: NativeTelemetryWorkPlan {
        NativeTelemetryWorkPlan(
            mode: NativeTelemetryMode.current(),
            recorderPresent: telemetryRecorder != nil,
            sampleIntervalAvailable: telemetrySampler != nil
        )
    }

    init(
        generationID: UUID,
        requestID: Int,
        request: GenerationRequest,
        model: UnsafeSpeechGenerationModel,
        actorRequest: VocelloQwen3SynthesisRequest,
        cloneHandle: VocelloQwen3CloneHandle?,
        cancellationIngress: GenerationCancellationIngress,
        streamSessionsDirectory: URL,
        warmState: EngineWarmState,
        timingOverridesMS: [String: Int] = [:],
        booleanFlags: [String: Bool] = [:],
        stringFlags: [String: String] = [:],
        wasPrimed: Bool = false,
        telemetryRecorder: NativeTelemetryRecorder? = nil,
        telemetrySampler: NativeTelemetrySampler? = nil,
        telemetryTerminalPolicy: NativeTelemetryTerminalPolicy = .publish,
        loadCapabilityProfile: NativeLoadCapabilityProfile,
        memoryPolicy: NativeMemoryPolicy,
        mlxMemorySnapshots: [String: NativeMLXMemorySnapshot],
        requestReceipt: GenerationRequestReceipt,
        pcmScratchBuffer: PCM16ScratchBuffer? = nil,
        diagnosticAppSupportBox: DiagnosticAppSupportBox? = nil,
        markingConfiguration: AudioMarkingConfiguration? = nil
    ) {
        self.generationID = generationID
        self.requestID = requestID
        self.request = request
        self.model = model
        self.actorRequest = actorRequest
        self.preparedCloneHandle = cloneHandle
        self.cancellationIngress = cancellationIngress
        self.streamSessionsDirectory = streamSessionsDirectory
        self.warmState = warmState
        self.timingOverridesMS = timingOverridesMS
        self.booleanFlags = booleanFlags
        self.stringFlags = stringFlags
        self.wasPrimed = wasPrimed
        self.telemetryRecorder = telemetryRecorder
        self.telemetrySampler = telemetrySampler
        self.telemetryTerminalPolicy = telemetryTerminalPolicy
        self.loadCapabilityProfile = loadCapabilityProfile
        self.memoryPolicy = memoryPolicy
        self.initialMLXMemorySnapshots = mlxMemorySnapshots
        self.requestReceipt = requestReceipt
        self.pcmScratchBuffer = pcmScratchBuffer
        self.diagnosticAppSupportBox = diagnosticAppSupportBox
        self.markingConfiguration = markingConfiguration
    }

    @concurrent func run(
        chunkSink: @escaping @Sendable @concurrent (GenerationEvent) async -> Void
    ) async throws -> GenerationResult {
        let telemetryTerminalGate = NativeTelemetryTerminalGate()
        let cloneHandle = preparedCloneHandle
        do {
            return try await Self.runReservedTake(
                cancellationIngress: cancellationIngress,
                telemetryRecorder: telemetryRecorder,
                reserve: { @concurrent () async throws -> EngineReservedTake in
                    let chunkCapacity = actorRequest.chunking.pendingFrameLimit * 1_920
                    let reservation = try await model.engine.reserveGeneration(
                        request: actorRequest,
                        cloneHandle: cloneHandle,
                        audioCapacityFrames: chunkCapacity
                    )
                    return EngineReservedTake(
                        engine: model.engine,
                        reservation: reservation,
                        generationID: generationID
                    )
                },
                prepareExecution: { @concurrent () async throws -> StreamingExecutionContext in
                    let sessionDirectory = try makeSessionDirectory()
                    await telemetryRecorder?.mark(
                        stage: GenerationStartupBoundary.sessionDirectoryCreated.telemetryStage
                    )
                    return StreamingExecutionContext(
                        requestID: requestID,
                        generationID: generationID,
                        request: request,
                        model: model,
                        sessionDirectory: sessionDirectory,
                        warmState: warmState,
                        timingOverridesMS: timingOverridesMS,
                        booleanFlags: booleanFlags,
                        stringFlags: stringFlags,
                        wasPrimed: wasPrimed,
                        telemetryRecorder: telemetryRecorder,
                        telemetrySampler: telemetrySampler,
                        telemetryTerminalPolicy: telemetryTerminalPolicy,
                        telemetryTerminalGate: telemetryTerminalGate,
                        loadCapabilityProfile: loadCapabilityProfile,
                        memoryPolicy: memoryPolicy,
                        initialMLXMemorySnapshots: initialMLXMemorySnapshots,
                        requestReceipt: requestReceipt,
                        pcmScratchBuffer: pcmScratchBuffer,
                        diagnosticAppSupportBox: diagnosticAppSupportBox,
                        markingConfiguration: markingConfiguration
                    )
                },
                execute: { @concurrent execution, take, audio, engineOpenClockMS in
                    try await execution.run(
                        audio: audio,
                        session: take.reservation.session,
                        engineOpenClockMS: engineOpenClockMS,
                        chunkSink: chunkSink
                    )
                },
                chunkSink: chunkSink,
                afterFinalization: { @concurrent in
                    if let cloneHandle {
                        _ = await model.engine.releaseCloneHandle(cloneHandle)
                    }
                    await stopSamplerIfNeeded()
                },
                afterFailedModelTermination: { @concurrent in
                    // A take that failed, was refused or was cancelled returns
                    // its MLX buffers here, once its producer has stopped. A
                    // clear made while the producer still runs is refilled at
                    // once and leaves the allocator cache full.
                    NativeMemoryPolicyResolver.clearAllocatorCache()
                }
            )
        } catch {
            if let cloneHandle {
                _ = await model.engine.releaseCloneHandle(cloneHandle)
            }
            await writeUnhandledSessionFailureTelemetryIfNeeded(
                error,
                terminalGate: telemetryTerminalGate
            )
            await stopSamplerIfNeeded()
            throw error
        }
    }

    /// The reserve, claim, open, execute and finalize choreography of one take,
    /// with its catch-path cancel, abort and acknowledge. `run` drives it over
    /// the actor reservation (`EngineReservedTake`); deterministic tests drive
    /// the same code over a fake take, since a real reservation needs weights.
    ///
    /// `afterFailedModelTermination` runs on the catch path of an opened take,
    /// after its model terminated and before its lease is released: the one
    /// point where the take's producer has stopped and nothing else uses MLX.
    @concurrent static func runReservedTake<Take: GenerationReservedTake, Execution>(
        cancellationIngress: GenerationCancellationIngress,
        telemetryRecorder: NativeTelemetryRecorder?,
        reserve: @concurrent () async throws -> Take,
        prepareExecution: @concurrent () async throws -> Execution,
        execute: @concurrent (Execution, Take, Take.AudioConsumer, Int?) async throws -> GenerationResult,
        chunkSink: @Sendable @concurrent (GenerationEvent) async -> Void,
        afterFinalization: @concurrent () async -> Void,
        afterFailedModelTermination: @concurrent () async -> Void
    ) async throws -> GenerationResult {
        try await withTaskCancellationHandler { @concurrent in
            // Cancellation can win after product preparation but before the
            // actor reservation exists. The typed ingress records that
            // decision before Task cancellation reaches this adapter.
            try cancellationIngress.checkCancellation()
            let take = try await reserve()
            await telemetryRecorder?.mark(
                stage: GenerationStartupBoundary.generationReserved.telemetryStage
            )
            cancellationIngress.install { reason in
                take.cancellation.request(
                    Self.runtimeCancellationReason(for: reason)
                )
            }
            var opened = false
            var audio: Take.AudioConsumer?
            do {
                try cancellationIngress.checkCancellation()
                let claimedAudio = try await take.claimAudioConsumer()
                await telemetryRecorder?.mark(
                    stage: GenerationStartupBoundary.audioConsumerClaimed.telemetryStage
                )
                audio = claimedAudio
                try cancellationIngress.checkCancellation()
                let execution = try await prepareExecution()
                // The reservation stays inert until its mandatory consumer
                // and every fallible product-side setup step are complete.
                try cancellationIngress.checkCancellation()
                let engineOpenClockMS = telemetryRecorder?.clock.now().0
                try await take.open()
                await telemetryRecorder?.mark(
                    stage: GenerationStartupBoundary.engineOpened.telemetryStage
                )
                opened = true
                let result = try await execute(execution, take, claimedAudio, engineOpenClockMS)
                let terminal = await take.waitForModelTermination()
                guard case .completed(.endOfSequence) = terminal.outcome else {
                    throw Self.productError(
                        for: terminal.outcome,
                        emittedAudioFrameCount: terminal.emittedAudioFrameCount
                    )
                }

                // Product completion belongs to the operation lease. Do not
                // release actor ownership until the sole public terminal has
                // been accepted by the frontend transport.
                await chunkSink(.completed(result))
                try await take.acknowledgeProductFinalization(.published)
                await afterFinalization()
                return result
            } catch {
                let ingressReason = cancellationIngress.reason.map {
                    Self.runtimeCancellationReason(for: $0)
                }
                let reason = take.cancellation.reason
                    ?? ingressReason
                    ?? .shutdown
                take.cancellation.request(reason)
                if let audio {
                    await take.cancelAudio(audio, reason: reason)
                }
                // The error that ended the take is the one the caller gets. A
                // cleanup step that fails is logged and the remaining steps
                // still run, so the lease is released as far as it can be. A
                // cancel the actor refuses means the reservation is already
                // gone, which only happens once the model has terminated, so
                // the wait that follows returns.
                if opened {
                    do {
                        try await take.cancelGeneration(reason: reason)
                    } catch let cleanupError {
                        Self.logCleanupFailure(step: "cancel_generation", cleanupError)
                    }
                    _ = await take.waitForModelTermination()
                    await afterFailedModelTermination()
                    do {
                        try await take.acknowledgeProductFinalization(.aborted(.runtime))
                    } catch let cleanupError {
                        Self.logCleanupFailure(step: "acknowledge_aborted", cleanupError)
                    }
                } else {
                    do {
                        try await take.abortReservation(reason: reason)
                    } catch let cleanupError {
                        Self.logCleanupFailure(step: "abort_reservation", cleanupError)
                    }
                }
                throw error
            }
        } onCancel: {
            // Direct caller cancellation has no richer reason. A reason
            // already recorded by the admission coordinator wins.
            cancellationIngress.request(.user)
        }
    }

    /// A catch-path cleanup step of `runReservedTake` that threw. Only the
    /// step's code-owned name and the error's type are logged.
    private static func logCleanupFailure(step: String, _ error: any Error) {
        let errorType = String(describing: type(of: error))
        NativeStreamingSignposts.logger.error(
            "Take cleanup step failed; step=\(step, privacy: .public) error=\(errorType, privacy: .public)"
        )
    }

    private static func runtimeCancellationReason(
        for reason: GenerationCancellationReason
    ) -> VocelloQwen3CancellationReason {
        switch reason {
        case .user: .user
        case .memoryPressure: .memoryPressure
        case .superseded: .superseded
        case .shutdown: .shutdown
        }
    }

    static func productError(
        for outcome: VocelloQwen3TerminalOutcome,
        emittedAudioFrameCount: Int
    ) -> Error {
        switch outcome {
        case .cancelled:
            return CancellationError()
        case .completed(.maximumTokens):
            return NativeRuntimeError.maximumTokenLimit()
        case .failed(.memoryPressure):
            // The owned runtime reports a captured MLX allocation failure as
            // memory pressure. It stays typed; it is retryable only when no
            // audio was emitted.
            return NativeRuntimeError.capturedRuntimeFailure(
                .allocation,
                stage: .streamFailed,
                audioPublished: emittedAudioFrameCount > 0
            )
        case .failed, .completed:
            return MLXTTSEngineError.generationFailed(
                "Qwen3-TTS failed before product finalization."
            )
        }
    }

    /// Covers failures that occur before an execution context exists (most
    /// notably session-directory setup). Execution-owned failures normally
    /// claim the same terminal gate first, making this outer fallback a no-op.
    @concurrent private func writeUnhandledSessionFailureTelemetryIfNeeded(
        _ error: Error,
        terminalGate: NativeTelemetryTerminalGate
    ) async {
        guard NativeGenerationTerminalClassifier.shouldPublish(
            error: error,
            policy: telemetryTerminalPolicy
        ), telemetryWorkPlan.writesSink,
           let appSupportDirectory = diagnosticAppSupportBox?.url,
           await terminalGate.claim() else { return }

        let reason = NativeGenerationTerminalClassifier.reason(for: error)
        await telemetrySampler?.captureBoundary(
            NativeTelemetryTerminalBoundary.name(for: reason)
        )
        await telemetryRecorder?.mark(
            metadata: StreamFailureMessageMetadata(message: error.localizedDescription)
        )
        let stageMarks = await telemetryRecorder?.snapshot() ?? []
        let stopped = await telemetrySampler?.stop(stageMarks: stageMarks)
        let summary = stopped?.summary ?? TelemetrySummary.empty(stageMarks: stageMarks)
        let record = GenerationTelemetryRecord(
            generationID: generationID.uuidString,
            layer: .engine,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            mode: request.modeIdentifier,
            modelID: request.modelID,
            finishReason: reason.rawValue,
            stageMarks: stageMarks,
            summary: summary,
            thermalState: summary.thermalState,
            notes: GenerationTelemetryPrivacy.failureNotes(message: error.localizedDescription)
                .merging(BenchRunContext.telemetryNotes()) { current, _ in current },
            requestReceipt: requestReceipt
        )
        await GenerationTelemetryJSONLSink.shared.write(
            record: record,
            appSupportDirectory: appSupportDirectory,
            subdirectory: "engine"
        )
        if NativeTelemetryMode.current().persistsRawSamples,
           let samples = stopped?.samples,
           !samples.isEmpty {
            await GenerationTelemetryJSONLSink.shared.writeRawSamples(
                samples,
                generationID: generationID.uuidString,
                appSupportDirectory: appSupportDirectory,
                subdirectory: "engine"
            )
        }
    }

    @concurrent private func stopSamplerIfNeeded() async {
        let marks = await telemetryRecorder?.snapshot() ?? []
        _ = await telemetrySampler?.stop(stageMarks: marks)
    }

    private var previewTitle: String {
        String(request.text.prefix(40))
    }

    private func makeSessionDirectory() throws -> URL {
        try FileManager.default.createDirectory(
            at: streamSessionsDirectory,
            withIntermediateDirectories: true
        )
        let directory = Self.sessionDirectoryURL(
            in: streamSessionsDirectory,
            requestID: requestID
        )
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        return directory
    }

    nonisolated static func sessionDirectoryURL(in rootDirectory: URL, requestID: Int) -> URL {
        unsafe rootDirectory.appendingPathComponent(
            String(format: "session_%04d", requestID),
            isDirectory: true
        )
    }

    nonisolated static func chunkFileName(for chunkIndex: Int) -> String {
        unsafe String(format: "chunk_%04d.wav", chunkIndex)
    }

    nonisolated static func chunkURL(in sessionDirectory: URL, chunkIndex: Int) -> URL {
        sessionDirectory.appendingPathComponent(chunkFileName(for: chunkIndex))
    }

    /// What the generation exit path may delete. Three terminal states:
    /// a completed streaming take keeps both the final WAV and the chunk
    /// session directory (the player replays chunks from it); a completed
    /// non-streaming take keeps only the final WAV. Unfinished takes remove
    /// their session; the writer alone removes its UUID-owned staging file.
    /// The requested destination may predate this attempt and is NEVER cleanup
    /// authority. The final output is a product artifact, never session
    /// state — CM-7 was this table wrongly coupling its fate to streaming.
    nonisolated static func terminalCleanup(
        didCompleteProduct: Bool,
        usedStreaming: Bool
    ) -> (removeSession: Bool, removeOutput: Bool) {
        guard didCompleteProduct else {
            return (removeSession: true, removeOutput: false)
        }
        return (removeSession: !usedStreaming, removeOutput: false)
    }

}

private enum PCM16WAVWriter {
    static func makeFormat(sampleRate: Int) throws -> AVAudioFormat {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw MLXTTSEngineError.generationFailed("Could not allocate the native PCM output format.")
        }
        return format
    }

    static func pcmSamples(from samples: [Float]) -> [Int16] {
        samples.map { sample in
            // NaN/Inf survive `max/min` comparisons (NaN comparisons always
            // return false), so without an explicit isFinite guard the Int16
            // conversion below would trap or produce undefined output and
            // also taint any derived numeric metadata (RMS, peak, duration)
            // that flows over IPC and breaks JSON-based encoders.
            let finiteSample = sample.isFinite ? sample : 0
            let clamped = max(-1.0, min(1.0, finiteSample))
            return Int16((clamped * Float(Int16.max)).rounded())
        }
    }

    static func makePCMBuffer(
        pcmSamples: [Int16],
        format: AVAudioFormat,
        reusableBuffer: inout AVAudioPCMBuffer?
    ) throws -> AVAudioPCMBuffer {
        let frameCount = AVAudioFrameCount(pcmSamples.count)
        if reusableBuffer?.frameCapacity ?? 0 < frameCount {
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: format,
                frameCapacity: frameCount
            ) else {
                throw MLXTTSEngineError.generationFailed("Could not allocate the native PCM output buffer.")
            }
            reusableBuffer = buffer
        }

        guard let buffer = reusableBuffer,
              let channelData = unsafe buffer.int16ChannelData?[0] else {
            throw MLXTTSEngineError.generationFailed("Could not allocate the native PCM output buffer.")
        }

        buffer.frameLength = frameCount
        pcmSamples.withBufferPointer { pointer in
            unsafe channelData.update(from: pointer.baseAddress!, count: pcmSamples.count)
        }
        return buffer
    }
}

/// The final WAV could not be staged because its folder refuses writes or no
/// longer exists (BKL-33). AVAudioFile reports that as a bare OSStatus (-54),
/// which says nothing about storage; this type carries it to the storage copy
/// and the CLI's output-unavailable exit instead of the engine's runtime failure.
enum GenerationOutputStorageError: LocalizedError, Equatable, Sendable {
    case outputFolderNotWritable

    var errorDescription: String? {
        "The output folder cannot be written."
    }

    /// The error to report when a staging file could not be created next to
    /// its destination: this type when the folder refuses writes or is gone,
    /// otherwise the creation error unchanged.
    static func forStagingFailure(_ error: any Error, temporaryURL: URL) -> any Error {
        let directory = temporaryURL.deletingLastPathComponent().path
        guard !FileManager.default.isWritableFile(atPath: directory) else { return error }
        return GenerationOutputStorageError.outputFolderNotWritable
    }
}

private enum AtomicFilePublisher {
    static func temporaryURL(for finalURL: URL) -> URL {
        let extensionName = finalURL.pathExtension
        let stem = finalURL.deletingPathExtension().lastPathComponent
        let temporaryName: String
        if extensionName.isEmpty {
            temporaryName = ".\(stem).\(UUID().uuidString).tmp"
        } else {
            // AVAudioFile chooses its container from the filename extension.
            // Keep `.wav` last so an atomic staging file cannot silently become
            // CAF bytes that are later published under a misleading WAV name.
            temporaryName = ".\(stem).\(UUID().uuidString).tmp.\(extensionName)"
        }
        return finalURL
            .deletingLastPathComponent()
            .appendingPathComponent(temporaryName)
    }

    /// `synchronizingDirectory` also `fsync`s the parent directory so the
    /// directory entry the rename wrote is flushed to OS storage buffers for
    /// app-crash and Jetsam durability (it does not invoke `F_FULLFSYNC` for
    /// hardware power-loss guarantees). The final WAV asks for it; a streaming
    /// preview chunk, written many times a take and replayable from the final
    /// WAV, does not.
    static func publishAtomically(
        temporaryURL: URL,
        finalURL: URL,
        synchronizingDirectory: Bool = false
    ) throws {
        // Same-directory staging guarantees one filesystem. rename is the
        // single commit point: replace-or-create without an existence TOCTOU
        // window. A failed publication leaves the previous destination intact.
        // Concurrent explicit replacements are ordered by this commit point;
        // neither writer may subsequently unlink the other's published file.
        let result = unsafe temporaryURL.withUnsafeFileSystemRepresentation { source in
            unsafe finalURL.withUnsafeFileSystemRepresentation { destination in
                unsafe Darwin.rename(source!, destination!)
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if synchronizingDirectory {
            synchronizeDirectory(containing: finalURL)
        }
    }

    /// Best effort. The rename is the commit point and has already happened,
    /// so a directory that cannot be opened or synchronized never turns a
    /// published file into a failed publication.
    private static func synchronizeDirectory(containing url: URL) {
        let directory = url.deletingLastPathComponent()
        let descriptor = unsafe directory.withUnsafeFileSystemRepresentation { path in
            guard let path = unsafe path else { return Int32(-1) }
            return unsafe Darwin.open(path, O_RDONLY | O_CLOEXEC)
        }
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }
}

/// CORE-15: the hidden staging files `AtomicFilePublisher` writes beside a take
/// (`.<name>.<UUID>.tmp` or `.<name>.<UUID>.tmp.<extension>`) outlive a crash or
/// jetsam kill, and on the iPhone `outputs/` is backed up. Each engine start
/// removes the ones untouched for `age` below the app's own outputs folder; a
/// live writer touches its file with every write, so it is far younger. A
/// user-chosen macOS output folder is not walked.
enum GenerationOutputStagingSweep {
    static func removeAbandonedStagingFiles(
        under root: URL,
        olderThan age: TimeInterval = 3600,
        now: Date = Date(),
        fileManager: FileManager = .default
    ) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey]
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) else {
            return
        }
        for case let url as URL in enumerator where isStagingFileName(url.lastPathComponent) {
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > age else { continue }
            try? fileManager.removeItem(at: url)
        }
    }

    /// The name `AtomicFilePublisher.temporaryURL(for:)` gives: a leading dot, the
    /// final file's stem, a UUID, `tmp`, then the final extension when it has one.
    static func isStagingFileName(_ name: String) -> Bool {
        guard name.hasPrefix(".") else { return false }
        var body = name.dropFirst()
        if body.hasSuffix(".tmp") {
            body = body.dropLast(".tmp".count)
        } else if let marker = body.range(of: ".tmp.", options: .backwards),
                  !body[marker.upperBound...].isEmpty,
                  !body[marker.upperBound...].contains(".") {
            body = body[..<marker.lowerBound]
        } else {
            return false
        }
        guard let dot = body.lastIndex(of: "."), dot > body.startIndex else { return false }
        return UUID(uuidString: String(body[body.index(after: dot)...])) != nil
    }
}

enum AtomicPCM16WAVWriter {
    static func write(
        pcmSamples: [Int16],
        sampleRate: Int,
        outputURL: URL,
        signpostCorrelation: NativeSignpostCorrelation = .unscoped
    ) throws {
        let temporaryURL = AtomicFilePublisher.temporaryURL(for: outputURL)
        try? FileManager.default.removeItem(at: temporaryURL)
        defer {
            try? FileManager.default.removeItem(at: temporaryURL)
        }

        let header: Data = try {
            let headerSignpost = NativeStreamingSignposts.signposter.beginInterval(
                "Native Final WAV Manual Header Build",
                "\(signpostCorrelation.message, privacy: .public)"
            )
            defer {
                NativeStreamingSignposts.signposter.endInterval(
                    "Native Final WAV Manual Header Build",
                    headerSignpost,
                    "\(signpostCorrelation.message, privacy: .public)"
                )
            }
            return try makeHeader(sampleRate: sampleRate, frameCount: pcmSamples.count)
        }()

        try {
            let fileWriteSignpost = NativeStreamingSignposts.signposter.beginInterval(
                "Native Final WAV Manual File Write",
                "\(signpostCorrelation.message, privacy: .public)"
            )
            defer {
                NativeStreamingSignposts.signposter.endInterval(
                    "Native Final WAV Manual File Write",
                    fileWriteSignpost,
                    "\(signpostCorrelation.message, privacy: .public)"
                )
            }
            try write(header: header, pcmSamples: pcmSamples, to: temporaryURL)
        }()

        try {
            let publishSignpost = NativeStreamingSignposts.signposter.beginInterval(
                "Native Final WAV Manual Publish",
                "\(signpostCorrelation.message, privacy: .public)"
            )
            defer {
                NativeStreamingSignposts.signposter.endInterval(
                    "Native Final WAV Manual Publish",
                    publishSignpost,
                    "\(signpostCorrelation.message, privacy: .public)"
                )
            }
            try AtomicFilePublisher.publishAtomically(
                temporaryURL: temporaryURL,
                finalURL: outputURL,
                synchronizingDirectory: true
            )
        }()
    }

    private static func makeHeader(sampleRate: Int, frameCount: Int) throws -> Data {
        guard sampleRate > 0 else {
            throw MLXTTSEngineError.generationFailed("The native WAV writer received an invalid sample rate.")
        }
        let bytesPerSample = 2
        let dataByteCount = frameCount * bytesPerSample
        guard dataByteCount <= Int(UInt32.max) - 36 else {
            throw MLXTTSEngineError.generationFailed("The native WAV writer output is too large for RIFF/WAVE.")
        }

        var data = Data()
        data.reserveCapacity(44)
        appendASCII("RIFF", to: &data)
        appendUInt32LE(UInt32(36 + dataByteCount), to: &data)
        appendASCII("WAVE", to: &data)
        appendASCII("fmt ", to: &data)
        appendUInt32LE(16, to: &data)
        appendUInt16LE(1, to: &data) // PCM
        appendUInt16LE(1, to: &data) // mono
        appendUInt32LE(UInt32(sampleRate), to: &data)
        appendUInt32LE(UInt32(sampleRate * bytesPerSample), to: &data)
        appendUInt16LE(UInt16(bytesPerSample), to: &data)
        appendUInt16LE(16, to: &data)
        appendASCII("data", to: &data)
        appendUInt32LE(UInt32(dataByteCount), to: &data)
        return data
    }

    private static func write(
        header: Data,
        pcmSamples: [Int16],
        to url: URL
    ) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw GenerationOutputStorageError.forStagingFailure(
                MLXTTSEngineError.generationFailed("Could not create the native WAV output file."),
                temporaryURL: url
            )
        }
        let handle = try FileHandle(forWritingTo: url)
        do {
            try handle.write(contentsOf: header)
            let pcmData = pcmSamples.withBufferPointer { pointer -> Data in
                guard let baseAddress = pointer.baseAddress else { return Data() }
                return unsafe Data(
                    bytes: UnsafeRawPointer(baseAddress),
                    count: pointer.count * MemoryLayout<Int16>.stride
                )
            }
            try handle.write(contentsOf: pcmData)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
    }

    private static func appendASCII(_ value: String, to data: inout Data) {
        data.append(contentsOf: value.utf8)
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(contentsOf: [
            UInt8(value & 0xff),
            UInt8((value >> 8) & 0xff),
        ])
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(contentsOf: [
            UInt8(value & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 24) & 0xff),
        ])
    }
}

/// Per-session PCM16 conversion scratch space + limiter state. Lives as a
/// reference type so callers higher up the stack can choose to pool it
/// across generations (the underlying `[Int16]` capacity is the largest
/// per-generation allocation). Within a single session, `convertLimited`
/// reuses `storage` via `removeAll(keepingCapacity: true)`. `reset()` is
/// what pool callers should invoke between leases — it clears storage AND
/// the limiter so two different audio streams don't inherit each other's
/// gain state.
/// `@unchecked Sendable`: this is a reference type with mutable state, but
/// the contract is that a single session/execution owns it at a time —
/// callers serialize access via the session lifecycle. When pooled across
/// sessions, the pool itself (e.g. the engine) is responsible for
/// returning a buffer to the pool only after the lease has finished.
final class PCM16ScratchBuffer: @unchecked Sendable {
    private var storage: [Int16] = []
    private var limiter = PCM16StreamLimiter()
    private var leadingSilenceGate = PCM16LeadingSilenceGate()

    init() {}

    var limiterMetrics: PCM16StreamLimiter.Metrics {
        limiter.metrics
    }

    var leadingSilenceMetrics: PCM16LeadingSilenceGate.Metrics {
        leadingSilenceGate.metrics
    }

    func configureLeadingSilenceGate(
        _ policy: PCM16LeadingSilenceGate.Policy,
        sampleRate: Int
    ) {
        leadingSilenceGate = PCM16LeadingSilenceGate(
            policy: policy,
            sampleRate: sampleRate
        )
    }

    func convertLimited(_ samples: [Float]) -> [Int16] {
        storage.removeAll(keepingCapacity: true)
        storage.reserveCapacity(samples.count)
        let filtered = leadingSilenceGate.filter(samples)
        limiter.append(filtered, into: &storage)
        return storage
    }

    func convertLimited(_ samples: [Float], into destination: inout [Int16]) {
        destination.removeAll(keepingCapacity: true)
        destination.reserveCapacity(samples.count)
        let filtered = leadingSilenceGate.filter(samples)
        limiter.append(filtered, into: &destination)
    }

    func pcm16LittleEndianData(from pcmSamples: [Int16]) -> Data {
        pcmSamples.withBufferPointer { pointer in
            guard let baseAddress = pointer.baseAddress else { return Data() }
            return unsafe Data(
                bytes: UnsafeRawPointer(baseAddress),
                count: pointer.count * MemoryLayout<Int16>.stride
            )
        }
    }

    /// Clear storage length-to-zero (preserving capacity) and rebuild the
    /// limiter from scratch. Callers pooling this buffer across sessions
    /// must call this before each new lease — otherwise the limiter's
    /// `currentGain` / `previousOutput` from the previous generation
    /// would carry into the next, producing audible discontinuities at
    /// the start of the new audio.
    func reset() {
        storage.removeAll(keepingCapacity: true)
        limiter = PCM16StreamLimiter()
        leadingSilenceGate = PCM16LeadingSilenceGate()
    }
}

/// Bounded edge conditioning for Clone output only.
///
/// Qwen Base can deterministically emit seconds of decoder noise before the
/// first voiced frame for a specific reference/transcript/seed tuple. That is
/// model output, not a transport gap, and publishing it makes an otherwise
/// valid take unusable. This gate drops only the leading near-silent edge. It
/// never edits an interior pause, changes a seed, regenerates a take, or turns
/// failed QC into a pass. Three consecutive 20 ms windows must cross this
/// gate's own silence floor (decoupled from Fast QC's dropout floor); at most
/// 80 ms of pre-roll is retained.
/// Memory is bounded by the pre-roll and activation windows, independent of
/// how long the model remains silent.
struct PCM16LeadingSilenceGate: Sendable {
    enum Policy: Sendable {
        case disabled
        case cloneEdgeV1
    }

    struct Metrics: Equatable, Sendable {
        var algorithmVersion: Int?
        var opened = false
        var trimmedSamples = 0
        var retainedPreRollSamples = 0
        var maximumBufferedSamples = 0

        /// The gate was on, received audio and never opened: every frame the
        /// model emitted stayed under the silence floor, so nothing was
        /// passed on to the writer.
        var suppressedAllAudio: Bool {
            algorithmVersion != nil && !opened && maximumBufferedSamples > 0
        }
    }

    static let algorithmVersion = 1
    static let analysisWindowMilliseconds = 20
    static let activationWindowCount = 3
    static let preRollMilliseconds = 80
    /// Own RMS activation floor for Clone leading-edge trimming (~-60 dBFS),
    /// deliberately decoupled from `PCM16StreamLimiter.silenceFloor` so future
    /// Fast QC dropout-threshold tuning cannot alter Clone PCM output (C-05).
    static let silenceFloor: Float = 0.001

    private let policy: Policy
    private let sampleRate: Int
    private let windowSampleCount: Int
    private let preRollWindowCount: Int
    private var pendingWindow: [Float] = []
    private var bufferedWindows: [[Float]] = []
    private var consecutiveActiveWindows = 0
    private(set) var metrics: Metrics

    init(policy: Policy = .disabled, sampleRate: Int = 0) {
        self.policy = policy
        self.sampleRate = max(0, sampleRate)
        windowSampleCount = max(
            1,
            Int((Double(max(1, sampleRate))
                * Double(Self.analysisWindowMilliseconds) / 1_000).rounded())
        )
        preRollWindowCount = max(
            0,
            Self.preRollMilliseconds / Self.analysisWindowMilliseconds
        )
        metrics = Metrics(
            algorithmVersion: policy == .cloneEdgeV1 ? Self.algorithmVersion : nil
        )
    }

    mutating func filter(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        guard policy == .cloneEdgeV1, sampleRate > 0 else { return samples }
        guard !metrics.opened else { return samples }

        var output: [Float] = []
        var sourceIndex = 0
        while sourceIndex < samples.count, !metrics.opened {
            let needed = windowSampleCount - pendingWindow.count
            let copyCount = min(needed, samples.count - sourceIndex)
            pendingWindow.append(contentsOf: samples[sourceIndex ..< sourceIndex + copyCount])
            sourceIndex += copyCount
            guard pendingWindow.count == windowSampleCount else { break }

            let completedWindow = pendingWindow
            pendingWindow.removeAll(keepingCapacity: true)
            bufferedWindows.append(completedWindow)
            metrics.maximumBufferedSamples = max(
                metrics.maximumBufferedSamples,
                bufferedWindows.reduce(0) { $0 + $1.count }
            )

            let meanSquare = completedWindow.reduce(into: 0.0) { partial, sample in
                let finite = sample.isFinite ? Double(sample) : 0
                partial += finite * finite
            } / Double(completedWindow.count)
            if sqrt(meanSquare) >= Double(Self.silenceFloor) {
                consecutiveActiveWindows += 1
            } else {
                consecutiveActiveWindows = 0
            }

            if consecutiveActiveWindows >= Self.activationWindowCount {
                let firstActiveWindow = bufferedWindows.count - Self.activationWindowCount
                let flushStart = max(0, firstActiveWindow - preRollWindowCount)
                for index in 0 ..< flushStart {
                    metrics.trimmedSamples += bufferedWindows[index].count
                }
                for index in flushStart ..< bufferedWindows.count {
                    output.append(contentsOf: bufferedWindows[index])
                }
                metrics.retainedPreRollSamples = max(
                    0,
                    (firstActiveWindow - flushStart) * windowSampleCount
                )
                bufferedWindows.removeAll(keepingCapacity: false)
                metrics.opened = true
            } else {
                let retainedWindowCount = preRollWindowCount + consecutiveActiveWindows
                if bufferedWindows.count > retainedWindowCount {
                    let discardCount = bufferedWindows.count - retainedWindowCount
                    for index in 0 ..< discardCount {
                        metrics.trimmedSamples += bufferedWindows[index].count
                    }
                    bufferedWindows.removeFirst(discardCount)
                }
            }
        }

        if metrics.opened, sourceIndex < samples.count {
            output.append(contentsOf: samples[sourceIndex...])
        }
        metrics.maximumBufferedSamples = max(
            metrics.maximumBufferedSamples,
            bufferedWindows.reduce(0) { $0 + $1.count } + pendingWindow.count
        )
        return output
    }
}

struct PCM16StreamLimiter: Sendable {
    struct Metrics: Equatable, Sendable {
        var rawPeak: Float = 0
        var limitedPeak: Float = 0
        var samplesAboveCeiling = 0
        var samplesOutsideUnitRange = 0
        var slewLimitedSamples = 0
        var processedSamples = 0
        // Count of non-finite (NaN/Inf) samples observed at the limiter's
        // input. These are replaced with `0` before any gain math runs —
        // otherwise NaN propagates through the `max/min` clamps (NaN
        // comparisons always return false) and turns into undefined Int16
        // output plus non-finite derived metadata that breaks JSON-encoded
        // IPC payloads downstream.
        var nonFiniteSamples = 0
        // Absolute sample index (0-based) of the first non-finite input sample.
        // nil when no non-finite sample was observed. Used for defect localization.
        var firstNonFiniteSample: Int? = nil
        var minimumAppliedGain: Float = 1
        // Audio-QC accumulators (observational — do not affect limiting).
        // Sum of squared input magnitudes → whole-clip RMS (dead/near-silent
        // output detection). Longest *interior* near-silent run in samples (a
        // run bracketed by audio = a mid-utterance dropout; trailing/leading
        // silence is excluded). sampleRate-agnostic here; converted to ms at
        // report build.
        var sumOfSquares: Double = 0
        // Statistics for the limited samples actually written to the WAV.
        var outputSum: Double = 0
        var outputSumOfSquares: Double = 0
        var longestInteriorSilentRunSamples = 0
        // Absolute sample index where the longest interior silent run started.
        // nil when no interior silent run has closed. Used for dropout localization.
        var longestInteriorSilentRunStartSample: Int? = nil
        // An open near-silent run after audible speech. Unlike interior runs,
        // this is updated after every append and remains observable when the
        // clip ends before audio resumes.
        var trailingSilentRunSamples = 0
        var trailingSilentRunStartSample: Int? = nil
        // Lengths (samples) of interior near-silent runs at/above the record
        // floor, in close order. Converted to ms and counted against the text's
        // pause budget at report build (punctuation-aware dropout calibration —
        // the model emits a prosodic pause at each sentence/clause boundary, so a
        // single long silence is normal; an EXCESS of them, or one egregious gap,
        // is the real tripwire). Bounded; far more entries than the cap means
        // pathological output, already caught by near_silent.
        var interiorSilentRunSamples: [Int] = []
        // Absolute sample index of the first input sample whose magnitude exceeds
        // the digital unit range (|x| > 1). nil when no clip was observed.
        var firstClipSample: Int? = nil
        // Densest cluster of large sample-to-sample output steps
        // (|Δ| > stepBurstStepThreshold) inside one stepBurstWindowSamples
        // window: its count and the absolute index of the window's first step.
        // Observational (2026-09-13): an onset or seam transient this short
        // moves none of the whole-clip statistics, and the click counter only
        // sees steps the slew limiter had to clamp.
        var stepBurstPeakCount = 0
        var stepBurstPeakStartSample: Int? = nil
        // Clustered click events (audit #85, additive on QC v8; observational): slew-limited
        // samples no more than `clickEventGapSamples` apart are one event, so a
        // seam that clamps a run of samples counts once and the count does not
        // grow with take length the way the per-sample fraction does. The
        // low-energy subcount holds the events that start while the recent input
        // envelope is quiet, where a step is most exposed.
        var clickEventCount = 0
        var lowEnergyClickEventCount = 0

        private static func partsPerMillion(_ value: Float) -> Int {
            Int((Double(value) * 1_000_000).rounded())
        }
    }

    static let ceiling: Float = 0.965
    static let maxSingleSampleStep: Float = 0.42
    static let releaseStepPerSample: Float = 0.002
    /// A sample-to-sample output step this large counts toward the step-burst
    /// measurement (a quarter of full scale; well below the slew clamp).
    static let stepBurstStepThreshold: Float = 0.25
    /// Step-burst window: 20 ms at the engine's fixed 24 kHz output rate.
    static let stepBurstWindowSamples = 480
    /// Slew-limited samples at most this far apart are one click event: 10 ms
    /// at the engine's fixed 24 kHz output rate.
    static let clickEventGapSamples = 240
    /// Per-sample smoothing of the input envelope a click event is judged
    /// against (about a 10 ms time constant at 24 kHz).
    static let clickEnvelopeCoefficient: Float = 1.0 / 240.0
    /// A click event starting while the envelope sits below this mean absolute
    /// level (about -34 dBFS) counts as low-energy.
    static let lowEnergyClickEnvelope: Float = 0.02
    /// Below this absolute input magnitude a sample counts as silence for
    /// interior-dropout detection.
    static let silenceFloor: Float = 0.001
    /// Don't record interior runs below this length (noise filter; well under any
    /// ms threshold the report applies, even at low sample rates). Recorded only
    /// when a run closes (audio resumes), so leading/trailing silence is excluded.
    static let interiorRunRecordFloorSamples = 2_400
    /// Cap on recorded interior runs — a long clip has a handful; this guards a
    /// pathological all-silence output from unbounded array growth.
    static let interiorRunRecordCap = 256

    private var currentGain: Float = 1
    private var previousOutput: Float?
    // Absolute indices of the large output steps inside the trailing
    // step-burst window (bounded by the window length).
    private var recentLargeStepSamples: [Int] = []
    // Click-event clustering state (audit #85), carried across `append` calls.
    private var lastSlewLimitedSample: Int?
    private var clickEnvelope: Float = 0
    // Cross-`append` silence-run state (a dropout can span chunk boundaries).
    private var sawAudio = false
    private var currentSilentRun = 0
    private var currentSilentRunStartSample: Int?
    private(set) var metrics = Metrics()

    mutating func append(_ samples: [Float], into destination: inout [Int16]) {
        guard !samples.isEmpty else { return }
        destination.reserveCapacity(destination.count + samples.count)

        var localGain = currentGain
        var localPreviousOutput = previousOutput
        var localMetrics = metrics
        var localSawAudio = sawAudio
        var localSilentRun = currentSilentRun
        var localSilentRunStart = currentSilentRunStartSample
        var localRecentSteps = recentLargeStepSamples
        var localLastSlewLimited = lastSlewLimitedSample
        var localEnvelope = clickEnvelope

        samples.withBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let count = buffer.count
            for index in 0 ..< count {
                let absoluteIndex = localMetrics.processedSamples
                let rawSample = unsafe base[index]
                let sample: Float
                if rawSample.isFinite {
                    sample = rawSample
                } else {
                    localMetrics.nonFiniteSamples += 1
                    if localMetrics.firstNonFiniteSample == nil {
                        localMetrics.firstNonFiniteSample = absoluteIndex
                    }
                    sample = 0
                }
                let rawMagnitude = abs(sample)
                localMetrics.rawPeak = max(localMetrics.rawPeak, rawMagnitude)
                localMetrics.processedSamples += 1
                localMetrics.sumOfSquares += Double(rawMagnitude) * Double(rawMagnitude)
                // Interior-dropout tracking: count near-silent runs only after
                // the first audible sample; close a run (recording its length)
                // when audio resumes, so leading/trailing silence is excluded.
                if rawMagnitude < Self.silenceFloor {
                    if localSawAudio {
                        if localSilentRun == 0 {
                            localSilentRunStart = absoluteIndex
                        }
                        localSilentRun += 1
                    }
                } else {
                    if localSilentRun > 0 {
                        if localSilentRun > localMetrics.longestInteriorSilentRunSamples,
                           let start = localSilentRunStart {
                            localMetrics.longestInteriorSilentRunSamples = localSilentRun
                            localMetrics.longestInteriorSilentRunStartSample = start
                        }
                        if localSilentRun >= Self.interiorRunRecordFloorSamples,
                           localMetrics.interiorSilentRunSamples.count < Self.interiorRunRecordCap {
                            localMetrics.interiorSilentRunSamples.append(localSilentRun)
                        }
                        localSilentRun = 0
                        localSilentRunStart = nil
                    }
                    localSawAudio = true
                }
                if rawMagnitude > Self.ceiling {
                    localMetrics.samplesAboveCeiling += 1
                }
                if rawMagnitude > 1 {
                    localMetrics.samplesOutsideUnitRange += 1
                    if localMetrics.firstClipSample == nil {
                        localMetrics.firstClipSample = absoluteIndex
                    }
                }

                let targetGain = rawMagnitude > Self.ceiling
                    ? Self.ceiling / max(rawMagnitude, .leastNonzeroMagnitude)
                    : 1
                if targetGain < localGain {
                    localGain = targetGain
                } else {
                    localGain = min(targetGain, localGain + Self.releaseStepPerSample)
                }
                localMetrics.minimumAppliedGain = min(localMetrics.minimumAppliedGain, localGain)

                var limited = sample * localGain
                if let localPreviousOutput {
                    let delta = limited - localPreviousOutput
                    if abs(delta) > Self.stepBurstStepThreshold {
                        localRecentSteps.append(absoluteIndex)
                        let windowStart = absoluteIndex - Self.stepBurstWindowSamples + 1
                        while let first = localRecentSteps.first, first < windowStart {
                            localRecentSteps.removeFirst()
                        }
                        if localRecentSteps.count > localMetrics.stepBurstPeakCount {
                            localMetrics.stepBurstPeakCount = localRecentSteps.count
                            localMetrics.stepBurstPeakStartSample = localRecentSteps.first
                        }
                    }
                    var slewLimited = false
                    if delta > Self.maxSingleSampleStep {
                        limited = localPreviousOutput + Self.maxSingleSampleStep
                        slewLimited = true
                    } else if delta < -Self.maxSingleSampleStep {
                        limited = localPreviousOutput - Self.maxSingleSampleStep
                        slewLimited = true
                    }
                    if slewLimited {
                        localMetrics.slewLimitedSamples += 1
                        let startsEvent = localLastSlewLimited.map {
                            absoluteIndex - $0 > Self.clickEventGapSamples
                        } ?? true
                        if startsEvent {
                            localMetrics.clickEventCount += 1
                            if localEnvelope < Self.lowEnergyClickEnvelope {
                                localMetrics.lowEnergyClickEventCount += 1
                            }
                        }
                        localLastSlewLimited = absoluteIndex
                    }
                }
                localEnvelope += (rawMagnitude - localEnvelope) * Self.clickEnvelopeCoefficient

                limited = max(-Self.ceiling, min(Self.ceiling, limited))
                localPreviousOutput = limited
                localMetrics.limitedPeak = max(localMetrics.limitedPeak, abs(limited))
                localMetrics.outputSum += Double(limited)
                localMetrics.outputSumOfSquares += Double(limited) * Double(limited)
                destination.append(Int16((limited * Float(Int16.max)).rounded()))
            }
        }

        currentGain = localGain
        previousOutput = localPreviousOutput
        sawAudio = localSawAudio
        currentSilentRun = localSilentRun
        currentSilentRunStartSample = localSilentRunStart
        recentLargeStepSamples = localRecentSteps
        lastSlewLimitedSample = localLastSlewLimited
        clickEnvelope = localEnvelope
        localMetrics.trailingSilentRunSamples = localSilentRun
        localMetrics.trailingSilentRunStartSample = localSilentRunStart
        metrics = localMetrics
    }
}

private final class PCM16ChunkFileWriter {
    private let format: AVAudioFormat
    private var reusableBuffer: AVAudioPCMBuffer?

    init(sampleRate: Int) throws {
        self.format = try PCM16WAVWriter.makeFormat(sampleRate: sampleRate)
    }

    func write(pcmSamples: [Int16], to url: URL) throws {
        let buffer = try PCM16WAVWriter.makePCMBuffer(
            pcmSamples: pcmSamples,
            format: format,
            reusableBuffer: &reusableBuffer
        )
        let temporaryURL = Self.temporaryURL(for: url)
        try? FileManager.default.removeItem(at: temporaryURL)
        defer {
            try? FileManager.default.removeItem(at: temporaryURL)
        }

        // AVAudioFile writes the final WAV/RIFF `data`-chunk size field when
        // the file is closed, not on write(from:). Close it explicitly, so
        // finalization does not depend on when the object is released; the
        // narrow scope still releases it at the closing brace.
        do {
            let file = try AVAudioFile(
                forWriting: temporaryURL,
                settings: format.settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
            defer { file.close() }
            try file.write(from: buffer)
        }
        // Force the kernel to commit the completed WAV so independent
        // readers (the UI's AVAudioFile(forReading:) in
        // AudioPlayerViewModel.loadPCMBuffer) observe a non-zero-length file.
        // Without this, chunk consumers intermittently saw audioFile.length
        // == 0 and the UI surfaced "Live audio preview could not decode the
        // latest chunk." even though the file eventually finalized correctly.
        if let handle = try? FileHandle(forWritingTo: temporaryURL) {
            try? handle.synchronize()
            try? handle.close()
        }
        try Self.publishAtomically(temporaryURL: temporaryURL, finalURL: url)
    }

    private static func temporaryURL(for finalURL: URL) -> URL {
        AtomicFilePublisher.temporaryURL(for: finalURL)
    }

    private static func publishAtomically(temporaryURL: URL, finalURL: URL) throws {
        try AtomicFilePublisher.publishAtomically(
            temporaryURL: temporaryURL,
            finalURL: finalURL
        )
    }
}

final class IncrementalPCM16WAVFileWriter {
    private var file: AVAudioFile?
    private let format: AVAudioFormat
    private var reusableBuffer: AVAudioPCMBuffer?
    private let finalURL: URL
    private let temporaryURL: URL
    private var published = false
    private var stagingFinalized = false
    private let signpostCorrelation: NativeSignpostCorrelation

    init(
        sampleRate: Int,
        outputURL: URL,
        signpostCorrelation: NativeSignpostCorrelation = .unscoped
    ) throws {
        self.signpostCorrelation = signpostCorrelation
        self.format = try PCM16WAVWriter.makeFormat(sampleRate: sampleRate)
        self.finalURL = outputURL
        self.temporaryURL = AtomicFilePublisher.temporaryURL(for: outputURL)
        try? FileManager.default.removeItem(at: temporaryURL)
        let createSignpost = NativeStreamingSignposts.signposter.beginInterval(
            "Native Final WAV Writer Create",
            "\(self.signpostCorrelation.message, privacy: .public)"
        )
        defer {
            NativeStreamingSignposts.signposter.endInterval(
                "Native Final WAV Writer Create",
                createSignpost,
                "\(self.signpostCorrelation.message, privacy: .public)"
            )
        }
        do {
            self.file = try AVAudioFile(
                forWriting: temporaryURL,
                settings: format.settings,
                commonFormat: format.commonFormat,
                interleaved: format.isInterleaved
            )
        } catch {
            throw GenerationOutputStorageError.forStagingFailure(error, temporaryURL: temporaryURL)
        }
    }

    func append(pcmSamples: [Int16]) throws {
        let bufferSignpost = NativeStreamingSignposts.signposter.beginInterval(
            "Native Final WAV Buffer Build",
            "\(self.signpostCorrelation.message, privacy: .public)"
        )
        let buffer = try PCM16WAVWriter.makePCMBuffer(
            pcmSamples: pcmSamples,
            format: format,
            reusableBuffer: &reusableBuffer
        )
        NativeStreamingSignposts.signposter.endInterval(
            "Native Final WAV Buffer Build",
            bufferSignpost,
            "\(self.signpostCorrelation.message, privacy: .public)"
        )

        guard let file else {
            throw MLXTTSEngineError.generationFailed("The native WAV writer was already finalized.")
        }
        let writeSignpost = NativeStreamingSignposts.signposter.beginInterval(
            "Native Final WAV AVAudioFile Write",
            "\(self.signpostCorrelation.message, privacy: .public)"
        )
        try file.write(from: buffer)
        NativeStreamingSignposts.signposter.endInterval(
            "Native Final WAV AVAudioFile Write",
            writeSignpost,
            "\(self.signpostCorrelation.message, privacy: .public)"
        )
    }

    func finish() throws {
        _ = try finishStaging()
        try publish()
    }

    /// Closes and synchronizes the staged WAV without making it visible at the
    /// destination. The converged adapter validates this exact file first.
    ///
    /// The file is closed explicitly, which is when AVAudioFile writes the
    /// RIFF sizes, and a staged file that cannot be reopened or synchronized
    /// throws: the take then fails with the I/O error instead of a Fast QC
    /// refusal of whatever reached the disk.
    @discardableResult
    func finishStaging() throws -> URL {
        if stagingFinalized { return temporaryURL }
        let finalizeSignpost = NativeStreamingSignposts.signposter.beginInterval(
            "Native Final WAV AVAudioFile Finalize",
            "\(self.signpostCorrelation.message, privacy: .public)"
        )
        defer {
            NativeStreamingSignposts.signposter.endInterval(
                "Native Final WAV AVAudioFile Finalize",
                finalizeSignpost,
                "\(self.signpostCorrelation.message, privacy: .public)"
            )
        }
        reusableBuffer = nil
        file?.close()
        file = nil
        let handle = try FileHandle(forWritingTo: temporaryURL)
        do {
            try handle.synchronize()
            // The bytes are on disk; a close that fails after that costs the take nothing.
            try? handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        stagingFinalized = true
        return temporaryURL
    }

    func publish() throws {
        guard stagingFinalized else {
            throw MLXTTSEngineError.generationFailed(
                "The native WAV writer must finalize staging before publication."
            )
        }
        guard !published else { return }
        try Task.checkCancellation()
        try AtomicFilePublisher.publishAtomically(
            temporaryURL: temporaryURL,
            finalURL: finalURL,
            synchronizingDirectory: true
        )
        published = true
    }

    func discard() {
        reusableBuffer = nil
        file?.close()
        file = nil
        stagingFinalized = true
        try? FileManager.default.removeItem(at: temporaryURL)
    }

    deinit {
        if !published {
            try? FileManager.default.removeItem(at: temporaryURL)
        }
    }
}

struct StreamingExecutionContext: Sendable {
    let requestID: Int
    let generationID: UUID
    let request: GenerationRequest
    let model: UnsafeSpeechGenerationModel
    let sessionDirectory: URL
    let warmState: EngineWarmState
    let timingOverridesMS: [String: Int]
    let booleanFlags: [String: Bool]
    let stringFlags: [String: String]
    let wasPrimed: Bool
    let telemetryRecorder: NativeTelemetryRecorder?
    let telemetrySampler: NativeTelemetrySampler?
    let telemetryTerminalPolicy: NativeTelemetryTerminalPolicy
    let telemetryTerminalGate: NativeTelemetryTerminalGate
    let loadCapabilityProfile: NativeLoadCapabilityProfile
    let memoryPolicy: NativeMemoryPolicy
    let initialMLXMemorySnapshots: [String: NativeMLXMemorySnapshot]
    let requestReceipt: GenerationRequestReceipt
    /// Optional pooled scratch buffer shared with the parent session.
    /// When provided, the execution context calls `reset()` and reuses
    /// it instead of allocating a fresh `PCM16ScratchBuffer`. Saves the
    /// per-generation Int16-array allocation (~1-2 MB for a typical
    /// medium-length output) and lets the underlying capacity grow once
    /// to high-water mark and stay there across generations.
    let pcmScratchBuffer: PCM16ScratchBuffer?
    let diagnosticAppSupportBox: DiagnosticAppSupportBox?
    let markingConfiguration: AudioMarkingConfiguration?

    /// The terminal writers' view of the same plan `run` computes once: engine
    /// rows exist only when the plan writes the sink.
    private var telemetryWorkPlan: NativeTelemetryWorkPlan {
        NativeTelemetryWorkPlan(
            mode: NativeTelemetryMode.current(),
            recorderPresent: telemetryRecorder != nil,
            sampleIntervalAvailable: telemetrySampler != nil
        )
    }

    private func scratchBuffer(sampleRate: Int) -> PCM16ScratchBuffer {
        let leadingSilencePolicy: PCM16LeadingSilenceGate.Policy =
            request.mode == .clone ? .cloneEdgeV1 : .disabled
        if let pooled = pcmScratchBuffer {
            pooled.reset()
            pooled.configureLeadingSilenceGate(
                leadingSilencePolicy,
                sampleRate: sampleRate
            )
            return pooled
        }
        let scratch = PCM16ScratchBuffer()
        scratch.configureLeadingSilenceGate(
            leadingSilencePolicy,
            sampleRate: sampleRate
        )
        return scratch
    }

    var previewTitle: String {
        String(request.text.prefix(40))
    }

    /// Merge diagnostics only after the model session has reached its terminal
    /// boundary. Hot-loop timings and token-budget counters are finalized there,
    /// so both success rows and post-generation failure rows must use this view.
    static func finalizedGenerationTimings(
        base: [String: Int],
        modelDiagnostics: VocelloQwen3GenerationDiagnostics,
        signpost: [String: Int],
        includeModelDiagnostics: Bool
    ) -> [String: Int] {
        let withModel = includeModelDiagnostics
            ? base.merging(modelDiagnostics.timingsMilliseconds) { _, terminal in terminal }
            : base
        return withModel.merging(signpost) { _, terminal in terminal }
    }

    /// Persist only the bounded model-terminal vocabulary needed to explain a
    /// failed take. The provider contract says every diagnostic scalar is
    /// privacy-safe, but an explicit allowlist prevents a future string flag from
    /// accidentally becoming durable telemetry without review.
    static func modelTerminalDiagnosticNotes(
        booleanFlags: [String: Bool],
        stringFlags: [String: String]
    ) -> [String: String] {
        let allowedPrefixes = ["generation", "custom_generation", "design_generation", "clone_generation"]
        var notes: [String: String] = [:]
        for (key, value) in stringFlags {
            guard key.hasSuffix("_end_reason"),
                  allowedPrefixes.contains(where: { key == "\($0)_end_reason" }),
                  ["eos", "token_cap", "failed"].contains(value) else { continue }
            notes[key] = value
        }
        for (key, value) in booleanFlags {
            let isTerminalFlag = key.hasSuffix("_ended_by_eos") || key.hasSuffix("_hit_token_cap")
            guard isTerminalFlag,
                  allowedPrefixes.contains(where: {
                      key == "\($0)_ended_by_eos" || key == "\($0)_hit_token_cap"
                  }) else { continue }
            notes[key] = value ? "true" : "false"
        }
        return notes
    }


    /// Logs a warning when the PCM limiter had to scrub NaN/Inf samples
    /// from the model output. Non-zero counts here are a signal that the
    /// upstream MLX runtime produced unstable values — the limiter
    /// replaced them with `0` so they couldn't corrupt the PCM output
    /// or downstream IPC-encoded numeric metadata, but the underlying
    /// instability is worth surfacing.
    private static func warnIfNonFiniteSamplesObserved(
        metrics: PCM16StreamLimiter.Metrics,
        context: String
    ) {
        let nonFinite = metrics.nonFiniteSamples
        guard nonFinite > 0 else { return }
        let total = metrics.processedSamples
        NativeStreamingSignposts.logger.warning(
            "PCM limiter scrubbed \(nonFinite, privacy: .public) non-finite sample(s) out of \(total, privacy: .public) (\(context, privacy: .public)). Upstream MLX generation produced NaN/Inf values."
        )
    }

    @concurrent func run(
        audio: VocelloQwen3LosslessAudioSequence,
        session: VocelloQwen3ClassifiedGenerationSession,
        engineOpenClockMS: Int?,
        chunkSink: @escaping @Sendable @concurrent (GenerationEvent) async -> Void
    ) async throws -> GenerationResult {
        let benchNotes = BenchRunContext.telemetryNotes()
        let benchRunID = benchNotes["benchRunID"] ?? "not-bench"
        let telemetryMode = NativeTelemetryMode.current()
        // The one telemetry decision for this execution: engine rows, v9 chunk
        // observations, audio-channel statistics, codec traces, rejected-audio
        // evidence and the published-WAV digest exist only when it writes the sink.
        let telemetryWorkPlan = NativeTelemetryWorkPlan(
            mode: telemetryMode,
            recorderPresent: telemetryRecorder != nil,
            sampleIntervalAvailable: telemetrySampler != nil
        )
        let diagnosticRunID = StartupReliabilityDiagnosticEvidence.captureRunID(
            environment: ProcessInfo.processInfo.environment,
            telemetryEnabled: telemetryWorkPlan.writesSink
        )
        let benchTakeIndex = benchNotes["benchTakeIndex"] ?? "not-bench"
        let benchCell = benchNotes["benchCell"] ?? "not-bench"
        let signpostCorrelation = NativeSignpostCorrelation(
            runID: benchRunID,
            generationID: generationID.uuidString,
            takeIndex: benchTakeIndex,
            cell: benchCell
        )
        let generationSignpostID = NativeStreamingSignposts.signposter.makeSignpostID()
        let generationSignpost = NativeStreamingSignposts.signposter.beginInterval(
            "Native Generation Stream",
            id: generationSignpostID,
            "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
        )
        let generationStreamStartedAt = ContinuousClock.now
        defer {
            NativeStreamingSignposts.signposter.endInterval(
                "Native Generation Stream",
                generationSignpost,
                "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
            )
        }
        var signpostTimingsMS: [String: Int] = [:]
        let outputURL = URL(fileURLWithPath: request.outputPath)
        let sampleRate = model.sampleRate
        let telemetryClock = telemetryRecorder?.clock
        // Per-chunk decode timeline + final stats. Only populated when telemetry is
        // on (recorder non-nil), so there is zero per-chunk cost when gated off.
        let telemetryActive = telemetryWorkPlan.computesDerivedDiagnostics
        let chunkQCActive = telemetryWorkPlan.computesChunkQC
        var chunkTimeline: [GenerationChunkTelemetry] = []
        var chunkQCReports: [AudioQCChunkReport] = []
        var latestInfo: VocelloQwen3GenerationInfo?
        var finalizedDiagnostics = VocelloQwen3GenerationDiagnostics()
        var diagnosticEvidenceNotes: [String: String] = [:]
        await telemetrySampler?.captureBoundary("session_start")
        await telemetryRecorder?.mark(stage: .streamStartup)
        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            await writeFailureTelemetry(error: error, usedStreaming: request.shouldStream, counters: [:], additionalNotes: diagnosticEvidenceNotes)
            throw error
        }

        // The writer owns its private staging file. The destination is not
        // scratch: a failed attempt must preserve an existing caller-owned WAV.
        // Cleanup here owns only the session directory. A completed take
        // always keeps its final WAV — retention of the *session directory*
        // is a streaming-only concern and must never delete the product
        // output with it (CM-7: every non-streaming success published a
        // path whose file this defer had just removed).
        var terminalCleanup = GenerationOutputAdapter.terminalCleanup(
            didCompleteProduct: false,
            usedStreaming: request.shouldStream
        )
        defer {
            if terminalCleanup.removeSession {
                try? FileManager.default.removeItem(at: sessionDirectory)
            }
        }

        var chunkIndex = 0
        var publishedChunkIndex = 0
        var totalFramesWritten: Int64 = 0
        // Where each published chunk after the first begins in the written WAV:
        // the streaming seams the observational seam measure reads (AQ-04).
        // One entry per chunk, never per sample or token.
        var seamFrameOffsets: [Int] = []
        var nextAudioFrame: UInt64 = 0
        var chunkObservations: [ShippingChunkObservationV9] = []
        var rawCodecReplayRanges: [StartupReliabilityCodecFrameRange] = []
        var modelTerminalAtNS: UInt64?
        var modelOutcomeV9: ModelTerminalOutcomeV9?
        var audioChannelSummary: AudioChannelSummaryV9?
        var mlxMemorySnapshots = initialMLXMemorySnapshots
        mlxMemorySnapshots["before_stream"] = NativeMemoryPolicyResolver.stageSnapshot()
        let streamingOutputPolicy = NativeStreamingOutputPolicy.current()
        let previewDataPolicy = NativeStreamingPreviewDataPolicy.current()
        let chunkWriter: PCM16ChunkFileWriter?
        do {
            chunkWriter = request.shouldStream
                && streamingOutputPolicy == .pcmPreviewAndFileArtifacts
                ? try PCM16ChunkFileWriter(sampleRate: sampleRate)
                : nil
        } catch {
            await writeFailureTelemetry(error: error, usedStreaming: request.shouldStream, counters: [:], additionalNotes: diagnosticEvidenceNotes)
            throw error
        }
        let scratchBuffer = self.scratchBuffer(sampleRate: sampleRate)
        var pcmSamples = [Int16]()
        // RF-53: only a streamed take can still be stopped; a quality-first
        // take arrives whole, and its final Fast QC judges it.
        var runawaySilence = RunawaySilenceTracker()
        let finalWriter: IncrementalPCM16WAVFileWriter
        do {
            finalWriter = try IncrementalPCM16WAVFileWriter(
                sampleRate: sampleRate,
                outputURL: outputURL,
                signpostCorrelation: signpostCorrelation
            )
        } catch {
            await writeFailureTelemetry(error: error, usedStreaming: request.shouldStream, counters: [:], additionalNotes: diagnosticEvidenceNotes)
            throw error
        }
        defer {
            finalWriter.discard()
        }

        do {
            for try await chunk in audio {
                try Task.checkCancellation()
                let chunkSamples = chunk.samples
                guard !chunkSamples.isEmpty else { continue }

                    if chunkQCActive {
                        chunkQCReports.append(
                            Self.makeAudioQCChunkReport(
                                chunkIndex: chunkIndex,
                                frameOffset: Int(totalFramesWritten),
                                samples: chunkSamples,
                                sampleRate: sampleRate
                            )
                        )
                    }

                    if chunkIndex == 0 {
                        if let base = engineOpenClockMS,
                           let observations = chunk.startupObservations {
                            if let tokenMS = observations.firstModelTokenAndAudioCodeMilliseconds {
                                await telemetryRecorder?.mark(
                                    stage: GenerationStartupBoundary.firstModelToken.telemetryStage,
                                    atMilliseconds: base + tokenMS,
                                    metadata: ["coObserved": "first_audio_code_group"]
                                )
                                await telemetryRecorder?.mark(
                                    stage: GenerationStartupBoundary.firstAudioCodeGroup.telemetryStage,
                                    atMilliseconds: base + tokenMS,
                                    metadata: ["coObserved": "first_model_token"]
                                )
                            }
                            await telemetryRecorder?.mark(
                                stage: GenerationStartupBoundary.firstDecodedAudioFrame.telemetryStage,
                                atMilliseconds: base + observations.firstDecodedAudioFrameMilliseconds
                            )
                        }
                        NativeStreamingSignposts.signposter.emitEvent(
                            "Native First Audio Chunk",
                            id: generationSignpostID,
                            "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
                        )
                        await telemetryRecorder?.mark(
                            metadata: FirstChunkMetadata(chunkIndex: chunkIndex)
                        )
                        mlxMemorySnapshots["first_chunk"] = NativeMemoryPolicyResolver.stageSnapshot()
                        await telemetrySampler?.captureBoundary("first_chunk")
                    }

                    let observationIndex = chunkIndex
                    if let start = chunk.codecStartFrame,
                       let end = chunk.codecEndFrameExclusive,
                       start <= UInt64(Int.max), end <= UInt64(Int.max), end > start {
                        rawCodecReplayRanges.append(
                            StartupReliabilityCodecFrameRange(
                                start: Int(start),
                                endExclusive: Int(end)
                            )
                        )
                    }
                    scratchBuffer.convertLimited(chunkSamples, into: &pcmSamples)
                    if let runaway = runawaySilence.observeChunk(
                        pcmSamples, streaming: request.shouldStream, sampleRate: sampleRate
                    ) {
                        diagnosticEvidenceNotes["runaway_silence_stop_ms"] =
                            String(runawaySilence.trailingMilliseconds(sampleRate: sampleRate))
                        throw runaway
                    }
                    if telemetryActive, let timings = chunk.timings {
                        chunkTimeline.append(
                            makeChunkTelemetry(
                                chunkIndex: observationIndex,
                                timings: timings,
                                clock: telemetryClock
                            )
                        )
                    }
                    chunkIndex += 1
                    // Clone edge conditioning may consume one or more raw
                    // decoder chunks before speech onset. Those chunks remain
                    // represented in raw QC and decode telemetry, but an empty
                    // product chunk must never create a zero-frame WAV, preview,
                    // or a gap in transport sequencing.
                    guard !pcmSamples.isEmpty else { continue }

                    let transportSequence = publishedChunkIndex
                    let frameOffset = totalFramesWritten
                    if transportSequence > 0 {
                        seamFrameOffsets.append(Int(frameOffset))
                    }
                    let materializedAtNS = DispatchTime.now().uptimeNanoseconds
                    let previewAudio: StreamingAudioChunk?
                    if !request.shouldStream
                        || previewDataPolicy == .skip
                        || request.suppressStreamingPreview == true {
                        previewAudio = nil
                    } else {
                        previewAudio = StreamingAudioChunk(
                            generationID: generationID,
                            requestID: requestID,
                            sampleRate: sampleRate,
                            frameOffset: frameOffset,
                            frameCount: pcmSamples.count,
                            pcm16LE: scratchBuffer.pcm16LittleEndianData(from: pcmSamples),
                            isFinal: false
                        )
                    }
                    var chunkPath: String?

                    if let chunkWriter {
                        let chunkURL = GenerationOutputAdapter.chunkURL(
                            in: sessionDirectory,
                            chunkIndex: transportSequence
                        )
                        try autoreleasepool {
                            try chunkWriter.write(
                                pcmSamples: pcmSamples,
                                to: chunkURL
                            )
                        }
                        chunkPath = chunkURL.path
                    }

                    try autoreleasepool {
                        try finalWriter.append(pcmSamples: pcmSamples)
                    }
                    let writtenAtNS = DispatchTime.now().uptimeNanoseconds

                    publishedChunkIndex += 1
                    totalFramesWritten += Int64(pcmSamples.count)
                    let audioStartFrame = nextAudioFrame
                    let audioEndFrame = audioStartFrame + UInt64(pcmSamples.count)
                    nextAudioFrame = audioEndFrame

                    let chunkDurationSeconds = Double(pcmSamples.count) / Double(sampleRate)
                    let cumulativeDurationSeconds = Double(totalFramesWritten) / Double(sampleRate)

                    let chunkEvent = GenerationEvent.chunk(
                        GenerationChunk(
                            generationID: generationID,
                            requestID: requestID,
                            mode: request.modeIdentifier,
                            title: previewTitle,
                            chunkPath: chunkPath,
                            isFinal: false,
                            chunkDurationSeconds: chunkDurationSeconds,
                            cumulativeDurationSeconds: cumulativeDurationSeconds,
                            streamSessionDirectory: sessionDirectory.path,
                            previewAudio: previewAudio,
                            // Transport sequencing is zero-based: the first
                            // emitted chunk is index 0, matching the transport
                            // gap-detection contract (`chunkSequence`).
                            chunkSequence: UInt64(transportSequence)
                        )
                    )

                    var transportPublishedAtNS: UInt64?
                    var previewPublishedAtNS: UInt64?
                    let previewDisposition: PreviewPublicationDispositionV9
                    if request.shouldStream {
                        await chunkSink(chunkEvent)
                        // At most one clock read per streamed chunk, never per
                        // token, taken as the sink returns and before any
                        // telemetry mark: the hand-off instant a first-chunk
                        // observer is joined on (audit #48), preview PCM or not.
                        // Both stamps are consumed only by telemetry, so a take
                        // that writes none (the app's streaming path) reads none.
                        let handedOffAtNS: UInt64? = telemetryWorkPlan.writesSink
                            ? DispatchTime.now().uptimeNanoseconds
                            : nil
                        transportPublishedAtNS = handedOffAtNS
                        if transportSequence == 0 {
                            await telemetryRecorder?.mark(
                                stage: GenerationStartupBoundary.firstPublishedStreamChunk.telemetryStage
                            )
                        }
                        if previewAudio == nil {
                            previewDisposition = .notRequested
                        } else {
                            previewPublishedAtNS = handedOffAtNS
                            previewDisposition = .publishedToProductSink
                        }
                    } else {
                        previewDisposition = .notRequested
                    }
                    if telemetryWorkPlan.writesSink {
                        let mlxInstants = Self.mlxChunkInstants(
                            timings: chunk.timings,
                            materializedAtNS: materializedAtNS
                        )
                        chunkObservations.append(
                            ShippingChunkObservationV9(
                                index: observationIndex,
                                transportSequence: UInt64(transportSequence),
                                codecStartFrame: chunk.codecStartFrame,
                                codecEndFrameExclusive: chunk.codecEndFrameExclusive,
                                audioStartFrame: audioStartFrame,
                                audioEndFrameExclusive: audioEndFrame,
                                generatedAtNS: mlxInstants?.generatedAtNS,
                                mlxEvaluationEnqueuedAtNS: mlxInstants?.enqueuedAtNS,
                                mlxEnqueueDurationNS: mlxInstants?.enqueueDurationNS,
                                mlxMaterializationDurationNS: mlxInstants?.materializationDurationNS,
                                materializedAtNS: materializedAtNS,
                                writtenAtNS: writtenAtNS,
                                transportPublishedAtNS: transportPublishedAtNS,
                                previewPublishedAtNS: previewPublishedAtNS,
                                previewDisposition: previewDisposition,
                                mlxInstantProvenance: mlxInstants == nil ? nil : .derivedFromStepDurations
                            )
                        )
                    }
            }
            let terminal = await session.waitForModelTermination()
            modelTerminalAtNS = DispatchTime.now().uptimeNanoseconds
            latestInfo = terminal.generationInfo
            finalizedDiagnostics = terminal.diagnostics ?? finalizedDiagnostics
            if request.captureCodecTrace == true,
               telemetryWorkPlan.writesSink,
               let diagnosticRunID,
               let trace = terminal.codecTrace,
               let appSupportDirectory = diagnosticAppSupportBox?.url,
               let evidence = try? StartupReliabilityDiagnosticEvidence.persistCodecTrace(
                   trace,
                   codecChunkRanges: Self.codecReplayRanges(
                       traceFrameCount: trace.frames.count,
                       observedRanges: rawCodecReplayRanges
                   ),
                   appSupportDirectory: appSupportDirectory,
                   runID: diagnosticRunID,
                   generationID: generationID
               ) {
                diagnosticEvidenceNotes.merge(evidence.telemetryNotes) { _, new in new }
            }
            switch terminal.outcome {
            case .completed(.endOfSequence):
                modelOutcomeV9 = .eos
            case .completed(.maximumTokens):
                modelOutcomeV9 = .tokenLimit
                throw NativeRuntimeError.maximumTokenLimit()
            case .cancelled:
                modelOutcomeV9 = .cancelled
                throw CancellationError()
            case .failed(.memoryPressure):
                // A captured MLX allocation failure stays typed; the catch
                // below decides whether audio was already published.
                modelOutcomeV9 = .failed
                throw VocelloQwen3RuntimeFailure.allocation
            case .failed:
                modelOutcomeV9 = .failed
                throw MLXTTSEngineError.generationFailed(
                    "Qwen3-TTS failed before producing a complete final audio result."
                )
            }
            if telemetryWorkPlan.writesSink {
                let channelStats = await audio.statistics()
                audioChannelSummary = AudioChannelSummaryV9(
                    capacityFrames: UInt64(max(0, channelStats.capacityFrames)),
                    highWaterFrames: UInt64(max(0, channelStats.highWaterFrames)),
                    producerSuspensionNS: channelStats.producerSuspensionNanoseconds,
                    producerSuspensionCount: channelStats.producerSuspensionCount,
                    cancellationWakeups: channelStats.cancellationWakeupCount
                )
            }
        } catch let streamError {
            let error = Self.streamFailureError(
                streamError,
                totalFramesWritten: totalFramesWritten,
                isTaskCancelled: Task.isCancelled
            )
            signpostTimingsMS["native_generation_stream_ms"] = generationStreamStartedAt.elapsedMilliseconds
            await writeFailureTelemetry(
                error: error,
                usedStreaming: request.shouldStream,
                counters: ["chunkCount": chunkIndex],
                additionalNotes: diagnosticEvidenceNotes,
                timingsMS: Self.finalizedGenerationTimings(
                    base: timingOverridesMS,
                    modelDiagnostics: finalizedDiagnostics,
                    signpost: signpostTimingsMS,
                    includeModelDiagnostics: telemetryActive
                ),
                diagnosticBooleanFlags: booleanFlags.merging(finalizedDiagnostics.booleanFlags) { _, terminal in terminal },
                diagnosticStringFlags: stringFlags.merging(finalizedDiagnostics.stringFlags) { _, terminal in terminal },
                mlxMemoryByStage: telemetryActive ? mlxMemorySnapshots : nil,
                chunkTimeline: chunkTimeline.isEmpty ? nil : chunkTimeline,
                streamingChunkObservations: chunkObservations,
                streamingAudioChannel: audioChannelSummary,
                streamingTerminals: GenerationTerminalTimelineV9(
                    modelTerminalAtNS: modelTerminalAtNS,
                    productTerminalAtNS: DispatchTime.now().uptimeNanoseconds,
                    modelOutcome: modelOutcomeV9,
                    productOutcome: Self.productOutcome(forThrown: error)
                ),
                engineIntrospection: finalizedDiagnostics.introspection.map(GenerationEngineIntrospection.init)
            )
            finalWriter.discard()
            try? FileManager.default.removeItem(at: sessionDirectory)
            // No allocator-cache clear here: the producer may still be running.
            // `runReservedTake` clears once it has stopped
            // (`afterFailedModelTermination`).
            throw error
        }

        let leadingSilenceMetrics = scratchBuffer.leadingSilenceMetrics
        if let algorithmVersion = leadingSilenceMetrics.algorithmVersion {
            diagnosticEvidenceNotes.merge([
                "clone_leading_silence_gate_algorithm_version": String(algorithmVersion),
                "clone_leading_silence_gate_opened": leadingSilenceMetrics.opened ? "true" : "false",
                "clone_leading_silence_trimmed_frames": String(leadingSilenceMetrics.trimmedSamples),
                "clone_leading_silence_retained_preroll_frames":
                    String(leadingSilenceMetrics.retainedPreRollSamples),
                "clone_leading_silence_max_buffered_frames":
                    String(leadingSilenceMetrics.maximumBufferedSamples),
            ]) { _, current in current }
        }

        if let terminalError = Self.postStreamTerminalError(
            totalFramesWritten: totalFramesWritten,
            isTaskCancelled: Task.isCancelled,
            leadingSilenceGateSuppressedAllAudio: leadingSilenceMetrics.suppressedAllAudio
        ) {
            signpostTimingsMS["native_generation_stream_ms"] = generationStreamStartedAt.elapsedMilliseconds
            await writeFailureTelemetry(
                error: terminalError,
                usedStreaming: request.shouldStream,
                counters: ["chunkCount": chunkIndex],
                additionalNotes: diagnosticEvidenceNotes,
                timingsMS: Self.finalizedGenerationTimings(
                    base: timingOverridesMS,
                    modelDiagnostics: finalizedDiagnostics,
                    signpost: signpostTimingsMS,
                    includeModelDiagnostics: telemetryActive
                ),
                diagnosticBooleanFlags: booleanFlags.merging(finalizedDiagnostics.booleanFlags) { _, terminal in terminal },
                diagnosticStringFlags: stringFlags.merging(finalizedDiagnostics.stringFlags) { _, terminal in terminal },
                mlxMemoryByStage: telemetryActive ? mlxMemorySnapshots : nil,
                chunkTimeline: chunkTimeline.isEmpty ? nil : chunkTimeline,
                streamingChunkObservations: chunkObservations,
                streamingAudioChannel: audioChannelSummary,
                streamingTerminals: GenerationTerminalTimelineV9(
                    modelTerminalAtNS: modelTerminalAtNS,
                    productTerminalAtNS: DispatchTime.now().uptimeNanoseconds,
                    modelOutcome: modelOutcomeV9,
                    productOutcome: Self.productOutcome(forThrown: terminalError)
                ),
                engineIntrospection: finalizedDiagnostics.introspection.map(GenerationEngineIntrospection.init)
            )
            finalWriter.discard()
            try? FileManager.default.removeItem(at: sessionDirectory)
            // The allocator cache is cleared by `runReservedTake` on its way
            // out (`afterFailedModelTermination`), as for every failed take.
            throw terminalError
        }

        Self.warnIfNonFiniteSamplesObserved(
            metrics: scratchBuffer.limiterMetrics,
            context: "streaming chunks"
        )
        // The model finished: its token loop and the tail after it (timed as
        // `qwen_tail_decode_total`). Post-stream work (WAV finalize, telemetry
        // marks) is tracked separately from decodeWallSeconds.
        await telemetryRecorder?.mark(stage: .streamGenerationEnded)
        await telemetrySampler?.captureBoundary("final_audio_materialized")

        await telemetrySampler?.captureBoundary("before_final_wav")
        let finalWriteSignpost = NativeStreamingSignposts.signposter.beginInterval(
            "Native Final WAV Finish",
            "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
        )
        let finalWAVFinishStartedAt = ContinuousClock.now
        let finalAudioQC: AudioQCReport
        let publishedWAVDigest: String?
        var rejectedAudioQC: AudioQCReport?
        do {
            // Finalize the hidden staging file first. Fast QC owns the exact
            // persisted bytes and must pass before atomic destination
            // publication; telemetry mode never weakens this product gate.
            let stagingURL = try finalWriter.finishStaging()
            guard Self.isReadableWAV(at: stagingURL) else {
                throw MLXTTSEngineError.generationFailed(
                    "The staged streaming WAV could not be reopened for verification."
                )
            }
            // Article 50 marking (CP-2): watermark + provenance chunk land on
            // the finalized staging file so Fast QC below judges the exact
            // published bytes. Generation has ended, so the load-and-drop
            // pass sits well under the generation peak — the memory lane's
            // per-take assertion proves the marking interval never moves the
            // take peak. The boundaries are captured only when marking
            // actually executes, so a knob-disabled run can never present
            // marking-shaped telemetry as marking evidence.
            //
            // BG-01 path d: a take cancelled after its last frame (a foreground
            // exit at the end of a segment) stops here, before marking submits
            // its GPU work; the staging file is discarded like any failure's.
            try Task.checkCancellation()
            // Fast QC v10: silence is judged on the take as written, before
            // the watermark, which lifts silent samples over the floor and
            // cuts silent runs apart (RF-53); `judgePublication` owns the order.
            let spokenText = (try? SpokenTextPlanner.plan(originalText: request.text).spokenText)
                ?? request.text
            finalAudioQC = try await Self.judgePublication(
                stagingURL: stagingURL,
                marks: markingConfiguration != nil && AudioMarkingPolicy.resolvedEnabled(),
                mark: {
                    guard let markingConfiguration else { return }
                    await telemetrySampler?.captureBoundary("before_marking")
                    // Zero-peak ordering (the CP-2 gate's design): release the
                    // generation pass's allocator cache BEFORE the marking
                    // weights load, and drop the marking pass's own buffers
                    // after — the resident peak must never stack marking on top
                    // of generation's still-cached working set.
                    NativeMemoryPolicyResolver.clearAllocatorCache()
                    // The MLX peak is cumulative since the request began, so the
                    // marking pass raised the take's exact MLX high-water mark
                    // only if the after-marking peak exceeds this one (audit #67).
                    // Taken after the cache release, which moves neither peak nor
                    // active memory, so this stage never adds the end-of-generation
                    // cache to the take's typed `mlxCachePeakMB` maximum.
                    mlxMemorySnapshots["before_marking"] = NativeMemoryPolicyResolver.stageSnapshot()
                    do {
                        // DW-03: trace-only sub-interval of `Native Final WAV
                        // Finish` (no `timingsMS` key), like its manual-writer
                        // siblings. The marking pass is most of end-of-take time.
                        let markingSignpost = NativeStreamingSignposts.signposter.beginInterval(
                            "Native Final WAV Marking",
                            "\(signpostCorrelation.message, privacy: .public)"
                        )
                        defer {
                            NativeStreamingSignposts.signposter.endInterval(
                                "Native Final WAV Marking",
                                markingSignpost,
                                "\(signpostCorrelation.message, privacy: .public)"
                            )
                        }
                        try AudioPublicationMarker.markStagedWAV(
                            at: stagingURL,
                            configuration: markingConfiguration
                        )
                    } catch {
                        throw Self.publicationMarkingError(error)
                    }
                    NativeMemoryPolicyResolver.clearAllocatorCache()
                    mlxMemorySnapshots["after_marking"] = NativeMemoryPolicyResolver.stageSnapshot()
                    await telemetrySampler?.captureBoundary("after_marking")
                },
                judge: { unmarkedSilence in
                    await telemetrySampler?.captureBoundary("before_audio_qc")
                    return try Self.makePersistedWAVAudioQCReport(
                        at: stagingURL,
                        preWriteMetrics: scratchBuffer.limiterMetrics,
                        unmarkedSilenceMetrics: unmarkedSilence,
                        expectedPauseCount: Self.expectedPauseCount(in: spokenText),
                        chunkQC: chunkQCActive && !chunkQCReports.isEmpty ? chunkQCReports : nil,
                        expectedSampleRate: sampleRate,
                        expectedChannelCount: 1,
                        expectedFrameCount: Int(totalFramesWritten),
                        speakingRateText: spokenText,
                        seamFrameOffsets: seamFrameOffsets
                    )
                }
            )
            await telemetrySampler?.captureBoundary("after_audio_qc")
            guard finalAudioQC.verdict != .fail else {
                rejectedAudioQC = finalAudioQC
                if telemetryWorkPlan.writesSink,
                   let diagnosticRunID,
                   let appSupportDirectory = diagnosticAppSupportBox?.url,
                   let evidence = try? StartupReliabilityDiagnosticEvidence.persistRejectedAudio(
                       from: stagingURL,
                       appSupportDirectory: appSupportDirectory,
                       runID: diagnosticRunID,
                       generationID: generationID,
                       durationSeconds: finalAudioQC.durationSeconds
                   ) {
                    diagnosticEvidenceNotes.merge(evidence.telemetryNotes) { _, new in new }
                }
                throw Self.finalAudioQCRejectionError(flags: finalAudioQC.flags)
            }
            // Bind this generation's validated bytes before the destination
            // can be replaced by another writer after publication.
            publishedWAVDigest = try? SamplingTakeEvidence.sha256FileDigest(at: stagingURL)
            try finalWriter.publish()
            // The exact staged bytes were validated above. Publication commits
            // them; a later destination lookup could observe another writer.
        } catch {
            NativeStreamingSignposts.signposter.endInterval(
                "Native Final WAV Finish",
                finalWriteSignpost,
                "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
            )
            signpostTimingsMS["native_final_wav_finish_ms"] = finalWAVFinishStartedAt.elapsedMilliseconds
            signpostTimingsMS["native_generation_stream_ms"] = generationStreamStartedAt.elapsedMilliseconds
            await writeFailureTelemetry(
                error: error,
                usedStreaming: request.shouldStream,
                counters: ["chunkCount": chunkIndex],
                audioQC: rejectedAudioQC,
                additionalNotes: diagnosticEvidenceNotes,
                timingsMS: Self.finalizedGenerationTimings(
                    base: timingOverridesMS,
                    modelDiagnostics: finalizedDiagnostics,
                    signpost: signpostTimingsMS,
                    includeModelDiagnostics: telemetryActive
                ),
                diagnosticBooleanFlags: booleanFlags.merging(finalizedDiagnostics.booleanFlags) { _, terminal in terminal },
                diagnosticStringFlags: stringFlags.merging(finalizedDiagnostics.stringFlags) { _, terminal in terminal },
                mlxMemoryByStage: telemetryActive ? mlxMemorySnapshots : nil,
                chunkTimeline: chunkTimeline.isEmpty ? nil : chunkTimeline,
                streamingChunkObservations: chunkObservations,
                streamingAudioChannel: audioChannelSummary,
                streamingTerminals: GenerationTerminalTimelineV9(
                    modelTerminalAtNS: modelTerminalAtNS,
                    productTerminalAtNS: DispatchTime.now().uptimeNanoseconds,
                    modelOutcome: modelOutcomeV9,
                    productOutcome: Self.productOutcome(forThrown: error)
                ),
                engineIntrospection: finalizedDiagnostics.introspection.map(GenerationEngineIntrospection.init)
            )
            throw error
        }
        NativeStreamingSignposts.signposter.endInterval(
            "Native Final WAV Finish",
            finalWriteSignpost,
            "runID=\(benchRunID, privacy: .public) generationID=\(generationID.uuidString, privacy: .public) takeIndex=\(benchTakeIndex, privacy: .public) cell=\(benchCell, privacy: .public)"
        )
        signpostTimingsMS["native_final_wav_finish_ms"] = finalWAVFinishStartedAt.elapsedMilliseconds
        await telemetrySampler?.captureBoundary("after_final_wav")
        mlxMemorySnapshots["after_final_write"] = NativeMemoryPolicyResolver.stageSnapshot()

        let durationSeconds = Double(totalFramesWritten) / Double(sampleRate)
        await telemetryRecorder?.mark(stage: .streamCompleted)
        mlxMemorySnapshots["after_stream"] = NativeMemoryPolicyResolver.stageSnapshot()
        let postRequestCacheClearApplied = memoryPolicy.clearCacheAfterGeneration
        if postRequestCacheClearApplied {
            await telemetrySampler?.captureBoundary("before_post_generation_trim")
            await telemetryRecorder?.mark(
                metadata: MemoryTrimMetadata(
                    level: .softTrim,
                    reason: "post_generation_cache_clear",
                    source: .postGeneration
                )
            )
            NativeMemoryPolicyResolver.clearAllocatorCache()
            mlxMemorySnapshots["after_generation_trim"] = NativeMemoryPolicyResolver.stageSnapshot()
            await telemetrySampler?.captureBoundary("post_generation_trim")
        } else {
            await telemetrySampler?.captureBoundary("post_generation")
        }
        await telemetrySampler?.captureBoundary("terminal_success")
        let stageMarks = await telemetryRecorder?.snapshot() ?? []
        let (summary, rawSamples) = await Self.stopTelemetrySampler(
            telemetrySampler,
            stageMarks: stageMarks
        )

        let resolvedFinishReason: GenerationFinishReason = .eos

        // Re-read the model's diagnostics AFTER the decode loop: the MLX hot-loop
        // totals (talker forward, code predictor, decoder, stream-step eval/EOS,
        // token-loop total, generated-code count) are only finalized post-loop, so
        // the pre-loop `timingOverridesMS` snapshot misses them entirely.
        signpostTimingsMS["native_generation_stream_ms"] = generationStreamStartedAt.elapsedMilliseconds
        // No "decoder drain" key: `qwen_token_loop_total` sums in-loop iterations
        // only, while `.info.generateTime` spans from cache setup to the loop's
        // end, so their difference can never isolate a drain (audit #60).
        let finalTimingsMS = Self.finalizedGenerationTimings(
            base: timingOverridesMS,
            modelDiagnostics: finalizedDiagnostics,
            signpost: signpostTimingsMS,
            includeModelDiagnostics: telemetryActive
        )
        let finalBooleanFlags = booleanFlags.merging(finalizedDiagnostics.booleanFlags) { _, new in new }
        let finalStringFlags = stringFlags.merging(finalizedDiagnostics.stringFlags) { _, new in new }

        let derivedMetrics: [String: Double]? = telemetryActive
            ? Self.computeDerivedMetrics(
                audioSeconds: durationSeconds,
                stageMarks: stageMarks,
                info: latestInfo,
                modelTimingsMS: finalTimingsMS
            )
            : nil

        var successNotes: [String: String] = [
            "finalChunkBarrierObserved": "true",
            "outputReadableWAV": "true",
            "outputAtomicallyPublished": "true",
        ]
        // History provenance is always on, even when telemetry is off. The
        // digest remains optional on an I/O failure; missing identity must not
        // be mistaken for complete replay evidence.
        if let wavDigest = publishedWAVDigest {
            let plannedSeed = request.seed
                ?? stringFlags["sampling_effective_seed"].flatMap(UInt64.init)
            let observedSeed = stringFlags["sampling_effective_seed"].flatMap(UInt64.init)
            let evidence = SamplingTakeEvidence(
                algorithmVersion: stringFlags["sampling_algorithm_version"].flatMap(Int.init)
                    ?? SamplingTakeEvidence.currentAlgorithmVersion,
                plannedSeed: plannedSeed,
                observedSeed: observedSeed,
                seedSource: request.seed == nil ? .generated : .requested,
                wavDigest: wavDigest
            )
            // Prefer fail-closed promotion packaging; fall back to observational
            // notes when a side is still incomplete (e.g. missing effective seed).
            if let packaged = try? evidence.packagedTelemetryNotes() {
                successNotes.merge(packaged) { _, evidence in evidence }
            } else {
                successNotes.merge(evidence.telemetryNotes) { _, evidence in evidence }
            }
        }
        successNotes.merge(GenerationStreamingTelemetryV9Publication.shippingIdentityNotes) {
            current, _ in current
        }
        successNotes.merge(diagnosticEvidenceNotes) { _, evidence in evidence }

        // Phase 12: the typed quality registry runs at fast depth on every
        // shipping finalization; the persisted-WAV Fast QC verdict folds into
        // the typed gate and the registry verdict travels in the open
        // telemetry maps (no schema change).
        let hitTokenCap = finalStringFlags.contains { key, value in
            (key == "generation_end_reason" || key.hasSuffix("_generation_end_reason"))
                && value == "token_cap"
        }
        let qualityReport = GenerationQualityReportProducer.fastReport(
            generationID: generationID,
            finishReason: resolvedFinishReason,
            hitTokenCap: hitTokenCap,
            audioQC: finalAudioQC,
            wavDigest: publishedWAVDigest,
            usedStreaming: request.shouldStream,
            chunkCount: chunkIndex,
            audioChannel: audioChannelSummary
        )
        successNotes.merge(
            GenerationQualityReportProducer.telemetryNotes(for: qualityReport)
        ) { _, quality in quality }

        let productTerminalAtNS = DispatchTime.now().uptimeNanoseconds
        await writeEngineTelemetryRecord(
            summary: summary,
            stageMarks: stageMarks,
            usedStreaming: request.shouldStream,
            finishReason: resolvedFinishReason.rawValue,
            counters: ["chunkCount": chunkIndex],
            notes: successNotes,
            timingsMS: finalTimingsMS,
            diagnosticBooleanFlags: finalBooleanFlags,
            diagnosticStringFlags: finalStringFlags,
            derivedMetrics: derivedMetrics,
            mlxMemoryByStage: telemetryActive ? mlxMemorySnapshots : nil,
            chunkTimeline: chunkTimeline.isEmpty ? nil : chunkTimeline,
            audioQC: finalAudioQC,
            rawSamples: telemetryMode.persistsRawSamples ? rawSamples : nil,
            streamingChunkObservations: chunkObservations,
            streamingAudioChannel: audioChannelSummary,
            streamingTerminals: GenerationTerminalTimelineV9(
                modelTerminalAtNS: modelTerminalAtNS,
                productTerminalAtNS: productTerminalAtNS,
                modelOutcome: modelOutcomeV9,
                productOutcome: .completed
            ),
            engineIntrospection: finalizedDiagnostics.introspection.map(GenerationEngineIntrospection.init)
        )

        terminalCleanup = GenerationOutputAdapter.terminalCleanup(
            didCompleteProduct: true,
            usedStreaming: request.shouldStream
        )
        return GenerationResult(
            audioPath: outputURL.path,
            durationSeconds: durationSeconds,
            streamSessionDirectory: request.shouldStream ? sessionDirectory.path : nil,
            usedStreaming: request.shouldStream,
            finishReason: resolvedFinishReason,
            diagnosticTimingsMS: finalTimingsMS,
            diagnosticBooleanFlags: finalBooleanFlags,
            diagnosticStringFlags: finalStringFlags,
            telemetrySummary: summary,
            audioQC: finalAudioQC,
            completionReceipt: GenerationCompletionReceipt(
                request: requestReceipt,
                outputWAVDigest: publishedWAVDigest,
                durationSeconds: durationSeconds,
                finishReason: resolvedFinishReason,
                usedStreaming: request.shouldStream,
                decoderHistoryMode: finalStringFlags["clone_decoder_history_mode"],
                decoderHistoryVersion: finalStringFlags["clone_decoder_history_version"].flatMap(Int.init)
            )
        )
    }

    static func codecReplayRanges(
        traceFrameCount: Int,
        observedRanges: [StartupReliabilityCodecFrameRange]
    ) -> [StartupReliabilityCodecFrameRange] {
        guard traceFrameCount > 0 else { return [] }
        if observedRanges.first?.start == 0,
           observedRanges.last?.endExclusive == traceFrameCount,
           zip(observedRanges, observedRanges.dropFirst()).allSatisfy({
               $0.endExclusive == $1.start
           }) {
            return observedRanges
        }
        // Quality-first generation has no production streaming boundaries.
        // Replay it with the canonical initial 2 s / 12.5 Hz bucket so the
        // incremental arm still exercises repeated decoder state transitions.
        let diagnosticChunkFrames = 25
        return stride(from: 0, to: traceFrameCount, by: diagnosticChunkFrames).map { start in
            StartupReliabilityCodecFrameRange(
                start: start,
                endExclusive: min(start + diagnosticChunkFrames, traceFrameCount)
            )
        }
    }

    /// Maps a failure of the streaming loop. Cancellation wins: a cancelled
    /// task ends typed `.cancelled` even when MLX recorded a failure while it
    /// unwound, so the take is never retried or reported as failed.
    ///
    /// A captured MLX allocation failure is retryable only while no frame was
    /// written, because the retry would replay the take from frame zero under
    /// the same generation ID. Treating every written frame as offered to the
    /// listener is exact for streaming takes and conservative for
    /// non-streaming takes, whose written frames reach no listener before the
    /// final result.
    /// The v9 product outcome of a take that threw: a cancellation is
    /// `.cancelled` at every catch, matching the row's finish reason (L13-09: a
    /// Stop during marking, QC or publication, and a cancelled empty stream,
    /// used to record `.failed` beside finish reason `cancelled`).
    static func productOutcome(forThrown error: Error) -> ProductTerminalOutcomeV9 {
        error is CancellationError ? .cancelled : .failed
    }

    static func streamFailureError(
        _ error: Error,
        totalFramesWritten: Int64,
        isTaskCancelled: Bool
    ) -> Error {
        if isTaskCancelled {
            return CancellationError()
        }
        return NativeRuntimeError.mappingCapturedRuntimeFailure(
            error,
            stage: .streamFailed,
            audioPublished: totalFramesWritten > 0
        )
    }

    /// Marking runs on the finalized take after its audio reached the
    /// listener, so a marking failure (including a captured MLX allocation
    /// failure) is never retried.
    static func publicationMarkingError(_ error: Error) -> Error {
        NativeRuntimeError.mappingCapturedRuntimeFailure(
            error,
            stage: .streamCompleted,
            audioPublished: true
        )
    }

    /// Async streams may finish normally after their producer task is
    /// cancelled. Check the task's cooperative cancellation state before
    /// interpreting an empty stream as an engine failure so memory-pressure
    /// cancellation retains its typed terminal reason and never surfaces a
    /// false "no audio chunks" error in the frontend.
    ///
    /// A Clone take whose every frame stayed under the leading-silence gate's
    /// floor also wrote nothing, but the model did emit audio: it ends as the
    /// no-speech refusal Fast QC gives an empty take, not as an engine that
    /// emitted nothing.
    static func postStreamTerminalError(
        totalFramesWritten: Int64,
        isTaskCancelled: Bool,
        leadingSilenceGateSuppressedAllAudio: Bool = false
    ) -> Error? {
        if isTaskCancelled {
            return CancellationError()
        }
        guard totalFramesWritten > 0 else {
            if leadingSilenceGateSuppressedAllAudio {
                return Self.finalAudioQCRejectionError(flags: ["empty"])
            }
            return MLXTTSEngineError.generationFailed(
                "The native engine did not emit any audio chunks."
            )
        }
        return nil
    }

    private static func adaptiveStreamingInterval(
        for request: GenerationRequest,
        memoryPolicy: NativeMemoryPolicy
    ) -> Double {
        if request.batchTotal != nil {
            return 0.8
        }
        switch memoryPolicy.deviceClass {
        case .floor8GBMac, .iPhonePro:
            return 0.6
        case .mid16GBMac, .highMemoryMac:
            return 0.4
        }
    }

    static func isReadableWAV(at url: URL) -> Bool {
        guard let file = try? AVAudioFile(forReading: url) else { return false }
        return file.fileFormat.sampleRate > 0 && file.length > 0
    }

    /// Close the per-generation session and persist one failure row for setup,
    /// empty-output, token-cap, or finalization failures that occur outside the
    /// producer-loop catch. The sampler itself is idempotent, so an outer cleanup
    /// may safely call stop again without changing this evidence.
    @concurrent private func writeFailureTelemetry(
        error: Error,
        usedStreaming: Bool,
        counters: [String: Int],
        audioQC: AudioQCReport? = nil,
        additionalNotes: [String: String],
        timingsMS: [String: Int]? = nil,
        diagnosticBooleanFlags: [String: Bool]? = nil,
        diagnosticStringFlags: [String: String]? = nil,
        mlxMemoryByStage: [String: NativeMLXMemorySnapshot]? = nil,
        chunkTimeline: [GenerationChunkTelemetry]? = nil,
        streamingChunkObservations: [ShippingChunkObservationV9] = [],
        streamingAudioChannel: AudioChannelSummaryV9? = nil,
        streamingTerminals: GenerationTerminalTimelineV9? = nil,
        engineIntrospection: GenerationEngineIntrospection? = nil
    ) async {
        let reason = NativeGenerationTerminalClassifier.reason(for: error)
        await telemetrySampler?.captureBoundary(
            NativeTelemetryTerminalBoundary.name(for: reason)
        )
        await telemetryRecorder?.mark(
            metadata: StreamFailureMessageMetadata(message: error.localizedDescription)
        )
        let stageMarks = await telemetryRecorder?.snapshot() ?? []
        let (summary, rawSamples) = await Self.stopTelemetrySampler(
            telemetrySampler,
            stageMarks: stageMarks
        )
        guard NativeGenerationTerminalClassifier.shouldPublish(
            error: error,
            policy: telemetryTerminalPolicy
        ) else { return }
        var failureNotes = telemetryWorkPlan.writesSink
            ? GenerationTelemetryPrivacy.failureNotes(message: error.localizedDescription)
            : [:]
        if let runtimeError = error as? NativeRuntimeError {
            failureNotes.merge(runtimeError.telemetryNotes) { current, _ in current }
        }
        failureNotes.merge(additionalNotes) { _, diagnostic in diagnostic }
        await writeEngineTelemetryRecord(
            summary: summary,
            stageMarks: stageMarks,
            usedStreaming: usedStreaming,
            finishReason: reason.rawValue,
            counters: counters,
            notes: failureNotes,
            timingsMS: timingsMS,
            diagnosticBooleanFlags: diagnosticBooleanFlags,
            diagnosticStringFlags: diagnosticStringFlags,
            mlxMemoryByStage: mlxMemoryByStage,
            chunkTimeline: chunkTimeline,
            audioQC: audioQC,
            rawSamples: NativeTelemetryMode.current().persistsRawSamples ? rawSamples : nil,
            streamingChunkObservations: streamingChunkObservations,
            streamingAudioChannel: streamingAudioChannel,
            streamingTerminals: streamingTerminals,
            engineIntrospection: engineIntrospection
        )
    }

    static func finalAudioQCRejectionError(flags: [String]) -> NativeRuntimeError {
        let diagnosticDetail = flags.joined(separator: ",")
        let diagnosticError = MLXTTSEngineError.generationFailed(
            "The finalized streaming WAV failed mandatory Fast audio QC "
            + "[\(diagnosticDetail)]."
        )
        let message: String
        switch NativeAudioQualityRejection(flags: flags) {
        case .silentGap:
            message = "The generated audio contained an unusually long silent gap and was not saved. Retry to generate a new take."
        case .noSpeech:
            message = "The generated audio did not contain usable speech and was not saved. Retry to generate a new take."
        case .unstable:
            message = "The generated audio was unstable or distorted and was not saved. Retry to generate a new take."
        case .unclassified:
            message = "The generated audio did not pass its mandatory quality check and was not saved. Retry to generate a new take."
        }
        return NativeRuntimeError(
            stage: .streamFailed,
            message: message,
            underlying: diagnosticError,
            failureCode: .audioQualityRejected,
            diagnosticDetail: diagnosticDetail
        )
    }

    /// Persists the rescued sampler `TelemetrySummary` + stage timeline as the
    /// engine-layer row of the unified telemetry artifact. Runtime-gated and a
    /// no-op when the gate is off or the app-support directory is unknown — so it
    /// is safe to call on every terminal path (success, failure, non-EOS finish).
    @concurrent private func writeEngineTelemetryRecord(
        summary: TelemetrySummary,
        stageMarks: [NativeTelemetryStageMark],
        usedStreaming: Bool,
        finishReason: String?,
        counters: [String: Int],
        notes: [String: String],
        timingsMS: [String: Int]? = nil,
        diagnosticBooleanFlags: [String: Bool]? = nil,
        diagnosticStringFlags: [String: String]? = nil,
        derivedMetrics: [String: Double]? = nil,
        mlxMemoryByStage: [String: NativeMLXMemorySnapshot]? = nil,
        chunkTimeline: [GenerationChunkTelemetry]? = nil,
        audioQC: AudioQCReport? = nil,
        rawSamples: [TelemetrySample]? = nil,
        streamingChunkObservations: [ShippingChunkObservationV9] = [],
        streamingAudioChannel: AudioChannelSummaryV9? = nil,
        streamingTerminals: GenerationTerminalTimelineV9? = nil,
        engineIntrospection: GenerationEngineIntrospection? = nil
    ) async {
        guard telemetryWorkPlan.writesSink else { return }
        guard let appSupportDirectory = diagnosticAppSupportBox?.url else { return }
        guard await telemetryTerminalGate.claim() else { return }
        let effectiveBooleanFlags = booleanFlags.merging(diagnosticBooleanFlags ?? [:]) { _, terminal in terminal }
        let effectiveStringFlags = stringFlags.merging(diagnosticStringFlags ?? [:]) { _, terminal in terminal }
        // Stamp the resolved device-memory tier so each row self-identifies which
        // policy it ran under — confirms a forced-tier benchmark took effect.
        // Reuses the free-form notes field; a caller-supplied key wins on collision.
        // Phase 10: the same deterministic plan the engine spoke from; nil only
        // for scripts the planner rejects (which never reach a success row).
        let spokenTextPlan = try? SpokenTextPlanner.plan(originalText: request.text)
        var tierNotes = [
            "deviceClass": NativeMemoryPolicyResolver.deviceClass().rawValue,
            // Whether the tier was forced (QWENVOICE_FORCE_MEMORY_CLASS) or
            // emulated (QWENVOICE_SIMULATED_PHYSICAL_MEMORY_GB) vs the native,
            // physical-memory-derived tier — so the summarizer doesn't mislabel
            // a real floor_8gb_mac (8 GB Mac) as "forced", and an emulated
            // floor never reads as native evidence.
            "deviceClassForced": NativeDeviceClassGate.resolvedTierIsDiagnostic ? "true" : "false",
            // Input script length (characters) so the benchmark summarizer can
            // break results out by prompt length (short / medium / long) — RTF,
            // decode time, and KV-cache memory all scale with it.
            "promptChars": String(request.text.count),
            // Privacy-safe corpus identity for history/trend equivalence. The
            // script itself is never persisted in telemetry or tracked records.
            "promptDigest": SHA256.hash(data: Data(request.text.utf8))
                .map { unsafe String(format: "%02x", $0) }.joined(),
            // Resolved Qwen3 language for this generation (explicit hint or
            // text-detected) — verifies Auto-language resolution (incl. the
            // Latin-script NLLanguageRecognizer path) and gives delivery
            // benchmarks the language variable. Clone rows may differ when a
            // resolved transcript later refines the detection.
            "languageHint": GenerationSemantics.qwenLanguageHint(
                for: request,
                textOverride: spokenTextPlan?.spokenText
            ),
        ]
        tierNotes.merge(Self.samplingTelemetryNotes(for: request)) { current, _ in current }
        // Delivery-instruction receipt (DP-18): the request-level proof that an
        // instruction entered the engine, as length + digest so the delivery
        // sidecar can fail closed by matching the CLI manifest's echo instead
        // of inferring from prompt length (the script length never includes
        // the instruction, so the old inequality guard could never pass live).
        if let deliveryInstruction = request.payload.deliveryInstructionText,
           !deliveryInstruction.isEmpty {
            tierNotes["instructChars"] = String(deliveryInstruction.count)
            tierNotes["instructDigest"] = SHA256.hash(data: Data(deliveryInstruction.utf8))
                .map { unsafe String(format: "%02x", $0) }.joined()
        }
        // Phase 10: when the spoken script differs from the typed script, the
        // row records the transformation count and the spoken-text digest so
        // the evidence names exactly what was synthesized. Deterministic
        // recomputation of the same plan the engine used; invariant scripts
        // (including the entire bench corpus) add nothing.
        if let spokenTextPlan, spokenTextPlan.transformationCount > 0 {
            tierNotes["spokenTextTransformations"] = String(spokenTextPlan.transformationCount)
            tierNotes["spokenTextDigest"] = spokenTextPlan.spokenTextDigest
        }
        if let algorithmVersion = effectiveStringFlags["sampling_algorithm_version"] {
            tierNotes["samplingAlgorithmVersion"] = algorithmVersion
        }
        if let effectiveSeed = effectiveStringFlags["sampling_effective_seed"] {
            // `samplingSeed` now means the resolved effective seed. This keeps
            // the existing telemetry field while ensuring unseeded requests
            // are reproducible from their evidence.
            tierNotes["samplingSeed"] = effectiveSeed
            tierNotes["samplingSeedSource"] = request.seed == nil ? "generated" : "requested"
            // The benchmark seed policy the process ran under (audit #29); the
            // lane checker recomputes the seed from the take's cell.
            if let seedPolicy = BenchSeedPolicy.activePolicy {
                tierNotes["samplingSeedPolicy"] = seedPolicy
            }
        }
        // The request-resolved prompt digest (Custom and Design), the one the
        // iPhone sentinel records; language publication compares it across a
        // prompt-equivalence group on the Mac.
        if let promptDigest = effectiveStringFlags["resolved_prompt_assembly_digest"] {
            tierNotes["resolvedPromptAssemblyDigest"] = promptDigest
        }
        if let talkerTopK = effectiveStringFlags["sampling_talker_top_k"] {
            tierNotes["samplingTalkerTopK"] = talkerTopK
        }
        if let subtalkerTopK = effectiveStringFlags["sampling_subtalker_top_k"] {
            tierNotes["samplingSubtalkerTopK"] = subtalkerTopK
        }
        #if VOCELLO_INTERNAL_DIAGNOSTICS && os(macOS)
        if effectiveStringFlags["metal4_draw_sequence"] == "mlx321" {
            tierNotes["metal4_draw_sequence"] = "mlx321"
        }
        #endif
        if let simLimit = IOSMemorySnapshot.simulatedProcessLimitBytes {
            // Restriction-simulation rows must self-identify — a simulated
            // iPhone-15-Pro run must never read as a real-device proof.
            tierNotes["simulatedProcessLimitMB"] = String(simLimit / 1_048_576)
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
            if let profile = RuntimeDebugGate.value(for: "QVOICE_IOS_MEMORY_PROFILE") {
                tierNotes["memoryProfile"] = profile
            }
            #endif
        }
        if let emulation = NativeHostMemoryEmulation.current {
            // Emulated-floor rows (audit #11) say which machine policy judged
            // them against, so the publisher keeps them exploratory and a
            // record names the emulated RAM beside its forced tier.
            tierNotes["simulatedPhysicalMemoryMB"] = String(emulation.physicalMemoryMB)
            tierNotes["simulatedMetalWorkingSetMB"] = String(emulation.metalWorkingSetMB)
        }
        // Bench delivery cells (vocello bench --delivery) stamp the preset id so
        // the summarizer can segregate instruct-bearing takes from the plain matrix.
        // Read via getenv (not ProcessInfo) because the in-process CLI updates it per
        // take; only the id is recorded, never user text.
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        if let delivery = RuntimeDebugGate.observabilityValue(for: "QWENVOICE_BENCH_DELIVERY") {
            if !delivery.isEmpty { tierNotes["delivery"] = delivery }
        }
        #endif
        // MLX/Metal memory policy notes so each row self-identifies the substrate
        // it ran under (cache limit, memory limit, clear cadence, KV window).
        let policyNotes = NativeMemoryPolicyResolver.currentPolicyNotes(for: memoryPolicy)
        tierNotes.merge(policyNotes) { _, policy in policy }

        // Nested telemetry-v9 transition identity. These values are the
        // privacy-safe shadow-plan digests already compared with independently
        // resolved shipping inputs; missing values remain explicitly
        // unavailable in the v9 bridge rather than being synthesized here.
        let v9IdentityNotes: [(source: String, digest: String, version: String, versionValue: String)] = [
            ("generation_plan_shadow_complete_digest", "streamingV9PlanDigest", "streamingV9PlanVersion", "1"),
            ("generation_plan_shadow_sampling_digest", "streamingV9SamplingDigest", "streamingV9SamplingVersion", effectiveStringFlags["sampling_algorithm_version"] ?? "1"),
            ("generation_plan_shadow_chunking_digest", "streamingV9ChunkDigest", "streamingV9ChunkVersion", "1"),
            ("generation_plan_shadow_memory_digest", "streamingV9MemoryDigest", "streamingV9MemoryVersion", "1"),
            ("generation_plan_shadow_output_digest", "streamingV9OutputPolicyDigest", "streamingV9OutputPolicyVersion", "1"),
            ("generation_plan_shadow_quality_digest", "streamingV9QualityPolicyDigest", "streamingV9QualityPolicyVersion", "1"),
        ]
        for identity in v9IdentityNotes {
            guard let digest = effectiveStringFlags[identity.source] else { continue }
            tierNotes[identity.digest] = digest
            tierNotes[identity.version] = identity.versionValue
        }

        // On iOS, derive the worst pressure band from the sampler summary using the
        // shipping process-budget thresholds so Jetsam-adjacent runs are visible on
        // the row. macOS retains the raw metrics without inheriting iPhone limits.
        if let worstBand = GenerationMemoryMetrics.worstPressureBand(for: summary) {
            tierNotes["memoryPressureBandWorst"] = worstBand.rawValue
        }

        // Row-level KV-cache footprint (audit P1-2): the per-chunk diagnostics carry
        // an estimated footprint; surface the peak as a headline derived metric so
        // regression tooling doesn't need to walk the chunk timeline.
        var derivedWithKV = derivedMetrics
        if let kvPeakMB = chunkTimeline?
            .compactMap({ $0.kvCacheDiagnostics?.estimatedFootprintMB })
            .max() {
            derivedWithKV = (derivedWithKV ?? [:]).merging(
                ["kvCacheEstimatedPeakMB": kvPeakMB]
            ) { current, _ in current }
        }

        // Adherence ground-truth for bench analysis (dev-gated diagnostics only —
        // this whole writer is behind TelemetryGate; never ships). These notes let
        // post-processing scripts pair instruct/design takes with their expected
        // voice description + delivery instruction; acoustic audioQC can't see adherence.
        switch request.payload {
        case .design(let voiceDescription, let deliveryStyle):
            let desc = voiceDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !desc.isEmpty { tierNotes["voiceDescriptionChars"] = String(desc.count) }
            if let d = deliveryStyle?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                tierNotes["deliveryInstructionChars"] = String(d.count)
            }
        case .custom(let speakerID, let deliveryStyle):
            // The Built-in Voice speaker (a public catalog id), so a lane binds
            // its planned speaker fixture to the row that spoke it (audit #88:
            // the macOS lang-bench used one speaker for every language).
            let speaker = speakerID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !speaker.isEmpty { tierNotes["customSpeakerID"] = speaker }
            if let d = deliveryStyle?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                tierNotes["deliveryInstructionChars"] = String(d.count)
            }
        case .clone:
            break
        }
        var notesWithTier = tierNotes
            .merging(notes) { _, caller in caller }
            .merging(Self.modelTerminalDiagnosticNotes(
                booleanFlags: effectiveBooleanFlags,
                stringFlags: effectiveStringFlags
            )) { current, _ in current }
            .merging(currentTaskQOSNotes()) { current, _ in current }
            .merging(currentProcessSchedulingNotes()) { current, _ in current }
            .merging(BenchRunContext.telemetryNotes(intendedWarmState: warmState.rawValue)) { current, _ in current }
        let fixtureDigest: String? = {
            switch request.payload {
            case .custom:
                return nil
            case .design(let voiceDescription, _):
                return SHA256.hash(data: Data(voiceDescription.utf8))
                    .map { unsafe String(format: "%02x", $0) }.joined()
            case .clone(let reference):
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: reference.audioPath), options: .mappedIfSafe) else {
                    return nil
                }
                return SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined()
            }
        }()
        let nestedStreamingV9 = GenerationStreamingTelemetryV9Bridge.make(
            generationID: generationID.uuidString,
            layer: .engine,
            notes: notesWithTier,
            frontend: nil,
            transport: nil,
            terminals: streamingTerminals,
            chunkObservations: streamingChunkObservations,
            audioChannel: streamingAudioChannel
        )
        if let nestedStreamingV9 {
            let sidecarDirectory = appSupportDirectory
                .appendingPathComponent("diagnostics", isDirectory: true)
                .appendingPathComponent("engine", isDirectory: true)
                .appendingPathComponent("streaming-telemetry-v9", isDirectory: true)
            if let published = try? GenerationStreamingTelemetryV9Publication.publishCompleteSidecarIfReady(
                transition: nestedStreamingV9,
                directory: sidecarDirectory
            ) {
                notesWithTier["streamingTelemetryV9SidecarDigest"] = published.digest
                notesWithTier["streamingTelemetryV9PublicationReady"] = "true"
            } else if GenerationStreamingTelemetryV9Publication.isPublicationReady(nestedStreamingV9) {
                notesWithTier["streamingTelemetryV9PublicationReady"] = "true"
            }
        }
        let record = GenerationTelemetryRecord(
            generationID: generationID.uuidString,
            layer: .engine,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            mode: request.modeIdentifier,
            modelID: request.modelID,
            warmState: warmState,
            usedStreaming: usedStreaming,
            finishReason: finishReason,
            stageMarks: stageMarks,
            summary: summary,
            thermalState: summary.thermalState,
            timingsMS: timingsMS ?? timingOverridesMS,
            counters: counters,
            notes: notesWithTier,
            derivedMetrics: derivedWithKV,
            mlxMemoryByStage: mlxMemoryByStage,
            chunkTimeline: chunkTimeline,
            audioQC: audioQC,
            modelRuntimeIdentity: ModelRuntimeIdentity(
                resolvedModelID: request.modelID,
                modelVariant: effectiveStringFlags["model_identity_variant"],
                modelRepository: effectiveStringFlags["model_identity_repository"],
                huggingFaceRevision: effectiveStringFlags["model_identity_revision"],
                artifactVersion: effectiveStringFlags["model_identity_artifact_version"],
                quantization: effectiveStringFlags["model_identity_quantization"],
                integrityManifestDigest: effectiveStringFlags["model_identity_integrity_manifest_digest"],
                speechTokenizerDigest: effectiveStringFlags["model_identity_speech_tokenizer_digest"],
                runtimeProfileSignature: effectiveStringFlags["qwen3_runtime_profile_signature"],
                nativeLoadCapabilityProfile: loadCapabilityProfile.rawValue,
                fixtureDigest: fixtureDigest
            ),
            streamingTelemetryV9: nestedStreamingV9,
            requestReceipt: requestReceipt,
            engineIntrospection: engineIntrospection
        )
        await GenerationTelemetryJSONLSink.shared.write(
            record: record,
            appSupportDirectory: appSupportDirectory,
            subdirectory: "engine"
        )
        // Opt-in verbose: persist the raw per-sample memory/timing series to a
        // per-generation sidecar for deep memory-curve analysis. Off by default.
        if let rawSamples, !rawSamples.isEmpty {
            await GenerationTelemetryJSONLSink.shared.writeRawSamples(
                rawSamples,
                generationID: generationID.uuidString,
                appSupportDirectory: appSupportDirectory,
                subdirectory: "engine"
            )
        }
    }

    /// Privacy-safe request-origin sampling notes. The writer later replaces
    /// `samplingSeed` with the resolved effective seed from the immutable
    /// runtime policy, including for originally unseeded requests, and may add
    /// the persisted WAV digest plus planned/observed seed agreement fields.
    static func samplingTelemetryNotes(for request: GenerationRequest) -> [String: String] {
        var notes = [
            // Every take samples as Expressive (RF-58); the note stays for older readers.
            "samplingVariation": Qwen3SamplingVariation.expressive.rawValue,
        ]
        if let seed = request.seed {
            notes["samplingPlannedSeed"] = String(seed)
            notes["samplingSeed"] = String(seed)
        }
        return notes
    }

    /// Re-open the atomically published WAV and derive the written-output half
    /// of the QC report from those exact persisted frames. Pre-limiter
    /// instability counters are retained from generation, while energy, DC and
    /// dropout evidence is replaced by the file that downstream consumers read.
    /// - Parameters:
    ///   - expectedSampleRate: the engine's output rate; a file whose header
    ///     says otherwise is self-consistent (duration, silence and level all
    ///     scale together) and would pass every other check, so the format
    ///     itself is a written-output failure.
    ///   - expectedChannelCount: the engine writes mono; a second channel
    ///     would otherwise be judged on its first channel only.
    ///   - expectedFrameCount: frames the writer actually produced; a header
    ///     rewritten to a shorter, consistent length is caught here.
    ///   - speakingRateText: the spoken request text, for the speaking-rate
    ///     checks (v8 slow, v9 fast); nil skips them (no text is known for a
    ///     bare persisted file).
    ///   - seamFrameOffsets: frame offsets in the written file where one
    ///     streamed chunk ends and the next begins, for the observational seam
    ///     measure (AQ-04); empty for a bare persisted file.
    static func makePersistedWAVAudioQCReport(
        at url: URL,
        preWriteMetrics: PCM16StreamLimiter.Metrics? = nil,
        unmarkedSilenceMetrics: PCM16StreamLimiter.Metrics? = nil,
        expectedPauseCount: Int,
        chunkQC: [AudioQCChunkReport]? = nil,
        expectedSampleRate: Int? = nil,
        expectedChannelCount: Int? = nil,
        expectedFrameCount: Int? = nil,
        speakingRateText: String? = nil,
        seamFrameOffsets: [Int] = []
    ) throws -> AudioQCReport {
        let file = try AVAudioFile(forReading: url)
        let frameCount = Int(file.length)
        guard frameCount > 0, file.processingFormat.sampleRate > 0 else {
            throw MLXTTSEngineError.generationFailed(
                "The finalized WAV contains no readable audio frames."
            )
        }
        var formatIssues: [String] = []
        let fileSampleRate = Int(file.processingFormat.sampleRate.rounded())
        if let expectedSampleRate, fileSampleRate != expectedSampleRate {
            formatIssues.append("format:sample_rate:\(fileSampleRate)/\(expectedSampleRate)")
        }
        let channelCount = Int(file.processingFormat.channelCount)
        if let expectedChannelCount, channelCount != expectedChannelCount {
            formatIssues.append("format:channels:\(channelCount)/\(expectedChannelCount)")
        }
        if let expectedFrameCount, frameCount != expectedFrameCount {
            formatIssues.append("format:frames:\(frameCount)/\(expectedFrameCount)")
        }
        // Keep persisted-output verification bounded for long clips. The
        // limiter owns cross-block continuity and silence-run state, so the
        // exact QC result is independent of this block size.
        let blockFrameCount = min(frameCount, 16_384)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(blockFrameCount)
        ) else {
            throw MLXTTSEngineError.generationFailed(
                "The finalized WAV could not allocate a verification buffer."
            )
        }
        var persistedLimiter = PCM16StreamLimiter()
        var discardedPCM: [Int16] = []
        discardedPCM.reserveCapacity(blockFrameCount)
        // AQ-04: the Stage 0 observational measures read the same persisted
        // blocks in order; they change no flag or verdict.
        let signalObserver = AudioQCSignalObserver(
            sampleRate: fileSampleRate,
            seamFrameOffsets: seamFrameOffsets
        )
        var observedFrameCount = 0
        while observedFrameCount < frameCount {
            buffer.frameLength = 0
            let requested = min(blockFrameCount, frameCount - observedFrameCount)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(requested))
            let count = Int(buffer.frameLength)
            guard count > 0 else { break }
            let persistedSamples: [Float]
            if let floats = unsafe buffer.floatChannelData {
                persistedSamples = unsafe Array(UnsafeBufferPointer(start: floats[0], count: count))
            } else if let integers = unsafe buffer.int16ChannelData {
                persistedSamples = unsafe UnsafeBufferPointer(start: integers[0], count: count).map {
                    Float($0) / Float(Int16.max)
                }
            } else {
                throw MLXTTSEngineError.generationFailed(
                    "The finalized WAV uses an unsupported verification format."
                )
            }
            discardedPCM.removeAll(keepingCapacity: true)
            persistedLimiter.append(persistedSamples, into: &discardedPCM)
            signalObserver.append(persistedSamples)
            observedFrameCount += count
        }
        guard observedFrameCount == frameCount else {
            throw MLXTTSEngineError.generationFailed(
                "The finalized WAV ended before every audio frame could be verified."
            )
        }
        let persisted = persistedLimiter.metrics
        var combined = preWriteMetrics ?? persisted
        combined.processedSamples = persisted.processedSamples
        combined.outputSum = persisted.outputSum
        combined.outputSumOfSquares = persisted.outputSumOfSquares
        // v10: the silent runs come from the same file before marking when
        // it was marked; the published bytes keep the level, DC and format.
        let silence = unmarkedSilenceMetrics ?? persisted
        combined.longestInteriorSilentRunSamples = silence.longestInteriorSilentRunSamples
        combined.longestInteriorSilentRunStartSample = silence.longestInteriorSilentRunStartSample
        combined.interiorSilentRunSamples = silence.interiorSilentRunSamples
        combined.trailingSilentRunSamples = silence.trailingSilentRunSamples
        combined.trailingSilentRunStartSample = silence.trailingSilentRunStartSample

        return makeAudioQCReport(
            metrics: combined,
            sampleRate: fileSampleRate,
            durationSeconds: Double(observedFrameCount) / file.processingFormat.sampleRate,
            expectedPauseCount: expectedPauseCount,
            chunkQC: chunkQC,
            formatIssues: formatIssues,
            speakingRateText: speakingRateText,
            signal: signalObserver.finish()
        )
    }

    /// The persisted pass's limiter over a WAV as written, for the silent runs
    /// Fast QC v10 judges before the watermark is laid on the same file. The
    /// same reading as `makePersistedWAVAudioQCReport`, so the two agree on
    /// an unmarked file sample for sample.
    static func persistedLimiterMetrics(at url: URL) throws -> PCM16StreamLimiter.Metrics {
        let file = try AVAudioFile(forReading: url)
        let frameCount = Int(file.length)
        guard frameCount > 0, file.processingFormat.sampleRate > 0 else {
            throw MLXTTSEngineError.generationFailed(
                "The finalized WAV contains no readable audio frames."
            )
        }
        let blockFrameCount = min(frameCount, 16_384)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: AVAudioFrameCount(blockFrameCount)
        ) else {
            throw MLXTTSEngineError.generationFailed(
                "The finalized WAV could not allocate a verification buffer."
            )
        }
        var limiter = PCM16StreamLimiter()
        var discarded: [Int16] = []
        discarded.reserveCapacity(blockFrameCount)
        var read = 0
        while read < frameCount {
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(blockFrameCount, frameCount - read)))
            let count = Int(buffer.frameLength)
            guard count > 0 else { break }
            let samples: [Float]
            if let floats = unsafe buffer.floatChannelData {
                samples = unsafe Array(UnsafeBufferPointer(start: floats[0], count: count))
            } else if let integers = unsafe buffer.int16ChannelData {
                samples = unsafe UnsafeBufferPointer(start: integers[0], count: count).map {
                    Float($0) / Float(Int16.max)
                }
            } else {
                throw MLXTTSEngineError.generationFailed(
                    "The finalized WAV uses an unsupported verification format."
                )
            }
            discarded.removeAll(keepingCapacity: true)
            limiter.append(samples, into: &discarded)
            read += count
        }
        // A short read would cut the silent runs it replaces the full pass's with.
        guard read == frameCount else {
            throw MLXTTSEngineError.generationFailed(
                "The finalized WAV ended before every audio frame could be verified."
            )
        }
        return limiter.metrics
    }

    /// Fast QC v10's order at publication: when the take will be marked, its
    /// silent runs are measured on the file as written, then it is marked,
    /// then it is judged with those runs; unmarked, it is judged as it is.
    static func judgePublication(
        stagingURL: URL,
        marks: Bool,
        mark: () async throws -> Void,
        judge: (_ unmarkedSilence: PCM16StreamLimiter.Metrics?) async throws -> AudioQCReport
    ) async throws -> AudioQCReport {
        guard marks else { return try await judge(nil) }
        let unmarked = try persistedLimiterMetrics(at: stagingURL)
        try await mark()
        return try await judge(unmarked)
    }

    /// The report thresholds of Fast QC v10 (Stage 0). Swift owns them;
    /// `AudioQCStage0CalibrationTests` asserts they equal the v10 calibration
    /// record, `config/audio-qc-stage0-calibration.json` (audit 2026-09-25,
    /// section 5.5), which the Python mirror is pinned to as well. They are
    /// `legacy-unqualified` bounds (A10): changing one is a qualified change
    /// under the threshold-change authority, with a new algorithm version and
    /// record.
    enum AudioQCThresholds {
        static let silentFailDBFS = -60.0
        static let lowLevelWarnDBFS = -45.0
        static let clipFailFraction = 0.001
        static let clickFailFraction = 0.005
        static let clickWarnFraction = 0.0005
        static let hotWarnFraction = 0.02
        static let dcOffsetWarn = 0.05
        static let dcOffsetFail = 0.20
        static let onsetStepBurstMinSteps = 3
        static let onsetStepBurstWindowMS = 50.0
        static let longContentSeconds = 45.0
        static let cadencePauseMS = 350
        static let longContentCadencePauseMS = 600
        static let egregiousNoDeclaredPauseMS = 1_200
        static let egregiousDeclaredPauseOrLongMS = 2_000
        static let suspiciousNoDeclaredPauseMS = 900
        static let suspiciousDeclaredPauseMS = 1_200
        static let suspiciousLongContentMS = 1_500
    }

    /// Build the reference-free `AudioQCReport` from the limiter's per-sample
    /// metrics. The thresholds (`AudioQCThresholds`) are conservative and move
    /// only under the threshold-change authority — they exist to catch
    /// GROSS defects (regression tripwire), not to claim subjective naturalness.
    /// Autonomous promotion combines this evidence with the applicable fixed-seed
    /// ASR, prosody, and delivery gates. Fractions are relative to processed samples.
    static func makeAudioQCReport(
        metrics: PCM16StreamLimiter.Metrics,
        sampleRate: Int,
        durationSeconds: Double,
        expectedPauseCount: Int,
        chunkQC: [AudioQCChunkReport]? = nil,
        formatIssues: [String] = [],
        speakingRateText: String? = nil,
        signal: AudioQCSignalObservations? = nil
    ) -> AudioQCReport {
        let n = metrics.processedSamples
        let rms = n > 0 ? (metrics.outputSumOfSquares / Double(n)).squareRoot() : 0
        let rmsDBFS: Double? = rms > 0 ? 20 * log10(rms) : nil
        let dcOffset: Double? = n > 0 ? metrics.outputSum / Double(n) : nil
        let longestSilenceMS = sampleRate > 0
            ? Int(Double(metrics.longestInteriorSilentRunSamples) * 1000 / Double(sampleRate))
            : 0
        let longestSilenceStartMS: Int? = {
            guard let startSample = metrics.longestInteriorSilentRunStartSample, sampleRate > 0 else { return nil }
            return Int(Double(startSample) * 1000 / Double(sampleRate))
        }()
        let trailingSilenceMS = sampleRate > 0
            ? Int(Double(metrics.trailingSilentRunSamples) * 1000 / Double(sampleRate))
            : 0
        let trailingSilenceStartMS: Int? = {
            guard let startSample = metrics.trailingSilentRunStartSample, sampleRate > 0 else { return nil }
            return Int(Double(startSample) * 1000 / Double(sampleRate))
        }()
        // Every interior silence run (≥ record floor), in ms — for the
        // punctuation-aware dropout check below.
        let interiorSilencesMS: [Int] = sampleRate > 0
            ? metrics.interiorSilentRunSamples.map { Int(Double($0) * 1000 / Double(sampleRate)) }
            : []
        let clipped = metrics.samplesOutsideUnitRange
        let hot = metrics.samplesAboveCeiling
        let clicks = metrics.slewLimitedSamples
        let denom = max(n, 1)
        let clippedFrac = Double(clipped) / Double(denom)
        let clickFrac = Double(clicks) / Double(denom)
        let hotFrac = Double(hot) / Double(denom)
        // Audit #85: clustered click events per second of audio, a rate
        // that does not grow with take length. Observational: the per-sample
        // fraction below stays the only click bound until a calibrated
        // per-second bound is qualified under the threshold-change authority.
        let clickEventsPerSecond: Double? = durationSeconds > 0
            ? Double(metrics.clickEventCount) / durationSeconds
            : nil

        // Conservative thresholds (documented; `AudioQCThresholds` holds the values).
        let silentFailDBFS = AudioQCThresholds.silentFailDBFS
        let lowLevelWarnDBFS = AudioQCThresholds.lowLevelWarnDBFS
        let clipFailFrac = AudioQCThresholds.clipFailFraction
        let clickFailFrac = AudioQCThresholds.clickFailFraction
        let clickWarnFrac = AudioQCThresholds.clickWarnFraction
        let hotWarnFrac = AudioQCThresholds.hotWarnFraction
        let dcOffsetWarn = AudioQCThresholds.dcOffsetWarn
        let dcOffsetFail = AudioQCThresholds.dcOffsetFail
        // v7: a take that opens with a dense burst of quarter-scale steps. The
        // September 13 A/B (28 seeds per codec, clone short) found such bursts
        // inside the first 50 ms in 4 of 28 fp16-codec takes and 0 of 28 fp32
        // takes; the ordinary plosive-onset cluster 150 to 250 ms in is common to
        // both codecs and to release 2.4.0, so the window stays tight. Warn-only
        // until a corpus sets the failing boundary.
        let onsetStepBurstMinSteps = AudioQCThresholds.onsetStepBurstMinSteps
        let onsetStepBurstWindowMS = AudioQCThresholds.onsetStepBurstWindowMS
        // Dropout (punctuation-aware). This fast, amplitude-only tripwire cannot
        // decide that an ordinary cadence pause is missing speech. The 2026-08-22
        // cross-speaker delivery screen proved the old rule could: it rejected 38
        // complete clips for having several >=350 ms pauses, while the independent
        // bounded analyzer found no >=1.2 s gap in any of them. Count those cadence
        // pauses as warnings for downstream inspection. Fail only on an egregious
        // single gap, or repeated suspicious-scale gaps beyond the text's pause
        // budget. Fixed-seed exact-WAV, ASR-consensus, and prosody evidence own the
        // finer missing-speech decision.
        // Long-content calibration (2026-07-23): ~60 s narration segments show
        // sentence/comma pauses up to ~1.45 s (retained failed-qc evidence,
        // gap positions correlated with text boundaries). The short-form
        // thresholds below were calibrated on the ≤341-char canonical corpus
        // (natural max ~810 ms) and misclassified narration pacing as
        // dropouts when extrapolated to minute-scale takes.
        let longContent = durationSeconds >= AudioQCThresholds.longContentSeconds
        let cadencePauseMS = longContent
            ? AudioQCThresholds.longContentCadencePauseMS
            : AudioQCThresholds.cadencePauseMS
        // A delivery instruction can legitimately stretch the one pause the
        // script actually contains. The cross-speaker 2026-08-22 matrix found
        // Vivian's corrected Sad rendering produced one 1.506 s pause at the
        // medium corpus' comma: treating that as an unconditional dropout
        // rejected a complete, audible take. Keep a no-punctuation utterance's
        // 1.2 s hard line, but when the text declares a pause budget classify
        // 1.2–2.0 s as a warning. Excess pauses still fail below, and any gap
        // at or above 2 s remains an unconditional failure.
        let hasDeclaredPause = expectedPauseCount > 0
        let egregiousMS = longContent || hasDeclaredPause
            ? AudioQCThresholds.egregiousDeclaredPauseOrLongMS
            : AudioQCThresholds.egregiousNoDeclaredPauseMS
        let suspiciousSingleMS = longContent
            ? AudioQCThresholds.suspiciousLongContentMS
            : (hasDeclaredPause
                ? AudioQCThresholds.suspiciousDeclaredPauseMS
                : AudioQCThresholds.suspiciousNoDeclaredPauseMS)
        let cadencePauseCount = interiorSilencesMS.filter { $0 >= cadencePauseMS }.count
        let excessCadencePauses = max(0, cadencePauseCount - max(0, expectedPauseCount))
        let suspiciousPauseCount = interiorSilencesMS.filter { $0 >= suspiciousSingleMS }.count
        let excessSuspiciousPauses = max(0, suspiciousPauseCount - max(0, expectedPauseCount))
        let cadencePausesMS = interiorSilencesMS.filter { $0 >= cadencePauseMS }
        let sortedCadencePausesMS = cadencePausesMS.sorted()
        let totalInteriorSilenceMS = interiorSilencesMS.reduce(0, +)
        let totalCadenceSilenceMS = cadencePausesMS.reduce(0, +)
        let cadenceSilenceRatio = durationSeconds > 0
            ? min(1, Double(totalCadenceSilenceMS) / (durationSeconds * 1_000))
            : 0
        func percentile(_ sortedValues: [Int], numerator: Int, denominator: Int) -> Int? {
            guard !sortedValues.isEmpty, denominator > 0 else { return nil }
            let rank = max(0, (sortedValues.count * numerator + denominator - 1) / denominator - 1)
            return sortedValues[min(rank, sortedValues.count - 1)]
        }

        var flags: [String] = []
        var instabilityVerdict: AudioQCReport.Verdict = .pass
        var writtenOutputVerdict: AudioQCReport.Verdict = .pass
        func raise(_ to: AudioQCReport.Verdict, _ verdict: inout AudioQCReport.Verdict) {
            if to == .fail { verdict = .fail }
            else if to == .warn, verdict != .fail { verdict = .warn }
        }
        func worst(
            _ lhs: AudioQCReport.Verdict,
            _ rhs: AudioQCReport.Verdict
        ) -> AudioQCReport.Verdict {
            if lhs == .fail || rhs == .fail { return .fail }
            if lhs == .warn || rhs == .warn { return .warn }
            return .pass
        }

        if metrics.nonFiniteSamples > 0 {
            flags.append("nonfinite"); raise(.fail, &instabilityVerdict)
        }
        // A published file in the wrong format is a written-output failure
        // regardless of its samples (see makePersistedWAVAudioQCReport).
        for issue in formatIssues {
            flags.append(issue); raise(.fail, &writtenOutputVerdict)
        }
        if n == 0 { flags.append("empty"); raise(.fail, &writtenOutputVerdict) }
        if let db = rmsDBFS {
            if db < silentFailDBFS { flags.append("near_silent"); raise(.fail, &writtenOutputVerdict) }
            else if db < lowLevelWarnDBFS { flags.append("low_level"); raise(.warn, &writtenOutputVerdict) }
        } else if n > 0 { flags.append("silent"); raise(.fail, &writtenOutputVerdict) }
        if longestSilenceMS >= egregiousMS {
            flags.append("dropout:\(longestSilenceMS)ms"); raise(.fail, &writtenOutputVerdict)
        } else if excessSuspiciousPauses >= 2 {
            flags.append("dropout:excess\(excessSuspiciousPauses)(\(suspiciousPauseCount)/\(expectedPauseCount))"); raise(.fail, &writtenOutputVerdict)
        } else if longestSilenceMS >= suspiciousSingleMS {
            flags.append("dropout:\(longestSilenceMS)ms"); raise(.warn, &writtenOutputVerdict)
        } else if excessCadencePauses > 0 {
            flags.append("cadence:excess\(excessCadencePauses)(\(cadencePauseCount)/\(expectedPauseCount))"); raise(.warn, &writtenOutputVerdict)
        }
        if trailingSilenceMS >= egregiousMS {
            flags.append("terminal_silence:\(trailingSilenceMS)ms")
            raise(.fail, &writtenOutputVerdict)
        }
        if clippedFrac > clipFailFrac { flags.append("clipping"); raise(.fail, &instabilityVerdict) }
        else if clipped > 0 { flags.append("clipping"); raise(.warn, &instabilityVerdict) }
        if clickFrac > clickFailFrac { flags.append("clicks"); raise(.fail, &instabilityVerdict) }
        else if clickFrac > clickWarnFrac { flags.append("clicks"); raise(.warn, &instabilityVerdict) }
        if hotFrac > hotWarnFrac { flags.append("hot"); raise(.warn, &instabilityVerdict) }
        if metrics.stepBurstPeakCount >= onsetStepBurstMinSteps, sampleRate > 0,
           let burstStart = metrics.stepBurstPeakStartSample,
           Double(burstStart) * 1_000 / Double(sampleRate) < onsetStepBurstWindowMS {
            flags.append("onset_step_burst"); raise(.warn, &instabilityVerdict)
        }
        if let dcOffset {
            if abs(dcOffset) > dcOffsetFail {
                flags.append("dc_offset"); raise(.fail, &writtenOutputVerdict)
            } else if abs(dcOffset) > dcOffsetWarn {
                flags.append("dc_offset"); raise(.warn, &writtenOutputVerdict)
            }
        }
        // v8: a take far longer than its text can hold (a model run-on or a
        // repeated phrase) passes every amplitude check above. Warn-only.
        // v9: one far shorter than its text can hold (speech that ended
        // early) fails, like any other gross failure.
        let speakingRate = speakingRateText.flatMap(AudioSpeakingRateQC.measure)
        let secondsPerTextUnit: Double? = speakingRate.flatMap { measurement -> Double? in
            guard durationSeconds > 0 else { return nil }
            return durationSeconds / Double(measurement.textUnits)
        }
        if let speakingRate, let secondsPerTextUnit,
           AudioSpeakingRateQC.isSlow(secondsPerUnit: secondsPerTextUnit, measurement: speakingRate) {
            flags.append("speaking_rate_slow"); raise(.warn, &instabilityVerdict)
        }
        if let speakingRateText, let speakingRate,
           AudioSpeakingRateQC.isFast(
               durationSeconds: durationSeconds,
               conservativeUnits: AudioSpeakingRateQC.conservativeUnits(in: speakingRateText),
               scriptClass: speakingRate.scriptClass
           ) {
            flags.append("speaking_rate_fast"); raise(.fail, &instabilityVerdict)
        }
        let verdict = worst(instabilityVerdict, writtenOutputVerdict)
        var cadenceReasons: [AudioCadenceQCReport.Reason] = []
        if excessCadencePauses > 0 {
            cadenceReasons.append(.excessCadencePauses)
        }
        if longestSilenceMS >= egregiousMS {
            cadenceReasons.append(.egregiousInteriorSilence)
        } else if excessSuspiciousPauses >= 2 {
            cadenceReasons.append(.repeatedSuspiciousPauses)
        } else if longestSilenceMS >= suspiciousSingleMS {
            cadenceReasons.append(.singleSuspiciousPause)
        }
        if trailingSilenceMS >= egregiousMS {
            cadenceReasons.append(.egregiousTerminalSilence)
        }
        let cadenceClassification: AudioCadenceQCReport.Classification
        if cadenceReasons.contains(.egregiousInteriorSilence)
            || cadenceReasons.contains(.egregiousTerminalSilence)
            || cadenceReasons.contains(.repeatedSuspiciousPauses) {
            cadenceClassification = .severe
        } else if !cadenceReasons.isEmpty {
            cadenceClassification = .unusual
        } else {
            cadenceClassification = .withinFastGate
        }
        let cadence = AudioCadenceQCReport(
            classification: cadenceClassification,
            reasons: cadenceReasons,
            expectedPauseCount: max(0, expectedPauseCount),
            cadencePauseThresholdMS: cadencePauseMS,
            suspiciousPauseThresholdMS: suspiciousSingleMS,
            observedCadencePauseCount: cadencePauseCount,
            excessCadencePauseCount: excessCadencePauses,
            suspiciousPauseCount: suspiciousPauseCount,
            recordedInteriorPausesMS: interiorSilencesMS,
            totalInteriorSilenceMS: totalInteriorSilenceMS,
            totalCadenceSilenceMS: totalCadenceSilenceMS,
            medianCadencePauseMS: percentile(sortedCadencePausesMS, numerator: 1, denominator: 2),
            p90CadencePauseMS: percentile(sortedCadencePausesMS, numerator: 9, denominator: 10),
            cadenceSilenceRatio: cadenceSilenceRatio
        )

        return AudioQCReport(
            instabilityVerdict: instabilityVerdict,
            writtenOutputVerdict: writtenOutputVerdict,
            verdict: verdict,
            flags: flags,
            rmsDBFS: rmsDBFS,
            dcOffset: dcOffset,
            peak: Double(metrics.rawPeak),
            clippedSamples: clipped,
            hotSamples: hot,
            nonFiniteSamples: metrics.nonFiniteSamples,
            clickEvents: clicks,
            longestSilenceMS: longestSilenceMS,
            stepBurstPeakCount: metrics.stepBurstPeakCount,
            stepBurstPeakStartMS: sampleRate > 0
                ? metrics.stepBurstPeakStartSample.map { Int(Double($0) * 1000 / Double(sampleRate)) }
                : nil,
            durationSeconds: durationSeconds,
            firstNonFiniteSample: metrics.firstNonFiniteSample,
            firstClipSample: metrics.firstClipSample,
            longestSilenceStartMS: longestSilenceStartMS,
            trailingSilenceMS: trailingSilenceMS,
            trailingSilenceStartMS: trailingSilenceStartMS,
            cadence: cadence,
            chunkQC: chunkQC,
            speakingRateTextUnits: speakingRate?.textUnits,
            secondsPerTextUnit: secondsPerTextUnit,
            clickEventCount: metrics.clickEventCount,
            lowEnergyClickEventCount: metrics.lowEnergyClickEventCount,
            clickEventsPerSecond: clickEventsPerSecond,
            signal: signal
        )
    }

    /// Build a per-chunk audio-QC snapshot from raw float samples. Uses a private
    /// limiter instance so the global session limiter's state is untouched. Sample
    /// indices in the report are absolute from the start of the generation.
    private static func makeAudioQCChunkReport(
        chunkIndex: Int,
        frameOffset: Int,
        samples: [Float],
        sampleRate: Int
    ) -> AudioQCChunkReport {
        var limiter = PCM16StreamLimiter()
        var destination: [Int16] = []
        limiter.append(samples, into: &destination)
        let metrics = limiter.metrics
        let durationSeconds = sampleRate > 0 ? Double(samples.count) / Double(sampleRate) : 0
        let report = Self.makeAudioQCReport(
            metrics: metrics,
            sampleRate: sampleRate,
            durationSeconds: durationSeconds,
            expectedPauseCount: 0
        )
        let frameOffsetMS = sampleRate > 0
            ? Int(Double(frameOffset) * 1000 / Double(sampleRate))
            : 0
        return AudioQCChunkReport(
            chunkIndex: chunkIndex,
            frameOffset: frameOffset,
            frameCount: samples.count,
            verdict: report.verdict,
            flags: report.flags,
            rmsDBFS: report.rmsDBFS,
            peak: report.peak,
            clippedSamples: report.clippedSamples,
            hotSamples: report.hotSamples,
            nonFiniteSamples: report.nonFiniteSamples,
            clickEvents: report.clickEvents,
            longestSilenceMS: report.longestSilenceMS,
            durationSeconds: durationSeconds,
            firstNonFiniteSample: report.firstNonFiniteSample.map { $0 + frameOffset },
            firstClipSample: report.firstClipSample.map { $0 + frameOffset },
            longestSilenceStartMS: report.longestSilenceStartMS.map { $0 + frameOffsetMS }
        )
    }

    /// The text's *interior* pause budget for the punctuation-aware dropout check:
    /// the number of sentence/clause boundaries (maximal runs of pause punctuation,
    /// so "..." or ", " count once), excluding a trailing terminal — that final
    /// mark ends the clip and produces no interior silence. The model emits a
    /// prosodic pause at each interior boundary, so this is the count of long
    /// interior silences that is *expected* and benign. Short text with no interior
    /// punctuation gets a budget of 0, so any long interior pause there is flagged.
    static func expectedPauseCount(in text: String) -> Int {
        let pausePunctuation: Set<Character> = [
            ".", ",", ";", ":", "!", "?", "…", "—",
            "。", "、", "，", "；", "：", "！", "？",
        ]
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var count = 0
        var inRun = false
        for character in trimmed {
            if pausePunctuation.contains(character) {
                if !inRun { count += 1; inRun = true }
            } else {
                inRun = false
            }
        }
        // Drop the trailing terminal boundary (no interior silence follows it).
        if let last = trimmed.last, pausePunctuation.contains(last), count > 0 {
            count -= 1
        }
        return count
    }

    /// Maps the owned Qwen3 per-chunk timings into the Codable
    /// `GenerationChunkTelemetry`, stamping the chunk index and the wall-clock
    /// arrival (ms and ns since the shared telemetry start clock).
    private func makeChunkTelemetry(
        chunkIndex: Int,
        timings: VocelloQwen3ChunkTimings,
        clock: NativeTelemetryClock?
    ) -> GenerationChunkTelemetry {
        let (arrivalMS, arrivalNS) = clock?.now() ?? (0, 0)
        return GenerationChunkTelemetry(
            chunkIndex: chunkIndex,
            arrivalMS: max(0, arrivalMS),
            arrivalNS: arrivalNS,
            talkerForwardMS: timings.talkerForwardMS,
            codePredictorMS: timings.codePredictorMS,
            audioDecoderMS: timings.audioDecoderMS,
            streamStepEvalMS: timings.streamStepEvalMS,
            streamStepEvalEnqueueMS: timings.streamStepEvalEnqueueMS,
            streamStepEvalWaitMS: timings.streamStepEvalWaitMS,
            streamStepEOSReadMS: timings.streamStepEOSReadMS,
            audioChunkEvalMS: timings.audioChunkEvalMS,
            kvCacheDiagnostics: timings.kvCacheDiagnostics,
            mimiDecoderBreakdownMS: timings.mimiDecoderBreakdownMS
        )
    }

    /// Derive MLX enqueue/materialization instants for one chunk from the
    /// engine's per-chunk step durations, counted back from `materializedAtNS`.
    /// Only `materializedAtNS` is an observed instant, and it is this
    /// consumer's receipt of the chunk, not an MLX event. The other three are
    /// derived: the enqueue duration is the chunk's summed step-eval calls;
    /// the materialization duration is the chunk's summed observed step wait,
    /// the sampled-token read under `.pipelined` (audit #49/#62), and falls
    /// back to the eval-minus-enqueue remainder, which is zero, under a
    /// synchronous eval policy whose wait is not observed separately.
    private static func mlxChunkInstants(
        timings: VocelloQwen3ChunkTimings?,
        materializedAtNS: UInt64
    ) -> (generatedAtNS: UInt64, enqueuedAtNS: UInt64, enqueueDurationNS: UInt64, materializationDurationNS: UInt64)? {
        guard let timings else { return nil }
        let enqueueDurationNS = UInt64(max(0, timings.streamStepEvalEnqueueMS) * 1_000_000.0)
        let waitDurationNS = UInt64(max(0, timings.streamStepEvalWaitMS) * 1_000_000.0)
        let evalDurationNS = UInt64(max(0, timings.streamStepEvalMS) * 1_000_000.0)
        let materializationDurationNS = waitDurationNS > 0
            ? waitDurationNS
            : (evalDurationNS > enqueueDurationNS ? evalDurationNS - enqueueDurationNS : 0)
        let enqueuedAtNS = materializedAtNS >= materializationDurationNS
            ? materializedAtNS - materializationDurationNS
            : materializedAtNS
        let generatedAtNS = enqueuedAtNS >= enqueueDurationNS
            ? enqueuedAtNS - enqueueDurationNS
            : enqueuedAtNS
        return (
            generatedAtNS,
            enqueuedAtNS,
            enqueueDurationNS,
            materializedAtNS >= enqueuedAtNS ? materializedAtNS - enqueuedAtNS : 0
        )
    }

    /// Headline backend throughput KPIs derived from data already gathered:
    /// audio duration, decode wall time (preferring the model's `.info` event,
    /// falling back to the stream stage-mark span), the realtime ratio, and
    /// tokens/sec. Computed once at generation end — no hot-path cost.
    private static func computeDerivedMetrics(
        audioSeconds: Double,
        stageMarks: [NativeTelemetryStageMark],
        info: VocelloQwen3GenerationInfo?,
        modelTimingsMS: [String: Int]
    ) -> [String: Double] {
        var metrics: [String: Double] = ["audioSeconds": audioSeconds]

        // Decode wall time: prefer the model's finalized token-loop total (in-loop
        // iterations only: no cache setup before the loop, no trailing decoder
        // flush after it), else `.info.generateTime` (ContinuousClock, cache setup
        // to the loop's end), else the streamStartup→streamGenerationEnded span
        // (excludes WAV finalize).
        let decodeWallSeconds: Double
        if let tokenLoopMS = modelTimingsMS["qwen_token_loop_total"], tokenLoopMS > 0 {
            decodeWallSeconds = Double(tokenLoopMS) / 1_000
        } else if let info, info.generateTime > 0 {
            decodeWallSeconds = info.generateTime
        } else {
            let startMS = stageMarks.first { $0.stage == NativeRuntimeStage.streamStartup.rawValue }?.tMS
            let endMS = stageMarks.first {
                $0.stage == NativeRuntimeStage.streamGenerationEnded.rawValue
                    || $0.stage == NativeRuntimeStage.streamCompleted.rawValue
            }?.tMS
            if let startMS, let endMS, endMS > startMS {
                decodeWallSeconds = Double(endMS - startMS) / 1_000
            } else {
                decodeWallSeconds = 0
            }
        }
        if decodeWallSeconds > 0 {
            metrics["decodeWallSeconds"] = decodeWallSeconds
            // Decode-loop speedup (audio seconds per decode second, higher is
            // faster). Kept for the optimization ledger; it is NOT the real-time
            // factor, which is `realTimeFactor` below.
            metrics["audioSecondsPerWallSecond"] = audioSeconds / decodeWallSeconds
        }

        // Standard real-time factor: request wall time ÷ generated audio seconds,
        // lower is faster, below 1.0 is faster than real time. The wall side is
        // the whole request on the recorder's monotonic clock (prepare entry to
        // the final WAV write) minus one-time startup stages, so cold and warm
        // takes both measure synthesis rather than loading.
        if let requestWallSeconds = GenerationOutputAdapter.requestWallSeconds(stageMarks: stageMarks) {
            metrics["requestWallSeconds"] = requestWallSeconds
            if audioSeconds > 0 {
                metrics["realTimeFactor"] = requestWallSeconds / audioSeconds
            }
        }

        if let info {
            metrics["generatedTokenCount"] = Double(info.generationTokenCount)
            metrics["tokensPerSecond"] = info.tokensPerSecond
        } else if let codeCount = modelTimingsMS["qwen_generated_code_count"] {
            metrics["generatedTokenCount"] = Double(codeCount)
            if decodeWallSeconds > 0 {
                metrics["tokensPerSecond"] = Double(codeCount) / decodeWallSeconds
            }
        }
        return metrics
    }

    @concurrent private static func stopTelemetrySampler(
        _ telemetrySampler: NativeTelemetrySampler?,
        stageMarks: [NativeTelemetryStageMark]
    ) async -> (summary: TelemetrySummary, samples: [TelemetrySample]) {
        guard let telemetrySampler else {
            return (TelemetrySummary.empty(stageMarks: stageMarks), [])
        }
        return await telemetrySampler.stop(stageMarks: stageMarks)
    }
}

extension GenerationEngineIntrospection {
    /// The telemetry copy of the facade's introspection summary (AQ-04).
    init(_ value: VocelloQwen3GenerationIntrospection) {
        self.init(
            algorithmVersion: value.algorithmVersion,
            codecFrameCount: value.codecFrameCount,
            longestRepeatedTokenRunFrames: value.longestRepeatedTokenRunFrames,
            tokenCyclePeriod: value.tokenCyclePeriod,
            tokenCycleSpanFrames: value.tokenCycleSpanFrames,
            tokenCycleRepeats: value.tokenCycleRepeats,
            tokenCycleStartFrame: value.tokenCycleStartFrame,
            observedStepCount: value.observedStepCount,
            entropyMeanNats: value.entropyMeanNats,
            entropyP95Nats: value.entropyP95Nats,
            longestHighEntropyRunSteps: value.longestHighEntropyRunSteps,
            eosProbabilityFinal: value.eosProbabilityFinal,
            eosProbabilityMax: value.eosProbabilityMax,
            eosProbabilityMaxStep: value.eosProbabilityMaxStep,
            eosFirstLikelyStep: value.eosFirstLikelyStep,
            eosLikelyStepsWithoutStop: value.eosLikelyStepsWithoutStop,
            seamCodecFrames: value.seamCodecFrames
        )
    }
}

/// Canonical persisted-output QC entry point for app-level batch validation and
/// deterministic tests. Generation passes its pre-limiter metrics internally so
/// the same report also retains upstream instability evidence. A file on disk
/// is already marked, so this reads its silent runs on the marked bytes, where
/// the watermark can split them; publication (v10) read them before the mark,
/// so a re-check can see shorter silences than the take was judged on.
public enum PersistedWAVAudioQCAnalyzer {
    public static func evaluate(
        url: URL,
        expectedPauseCount: Int = 0,
        seamFrameOffsets: [Int] = []
    ) throws -> AudioQCReport {
        try StreamingExecutionContext.makePersistedWAVAudioQCReport(
            at: url,
            expectedPauseCount: expectedPauseCount,
            seamFrameOffsets: seamFrameOffsets
        )
    }

    /// Punctuation-derived pause budget for `expectedPauseCount:` — the same
    /// counter the engine's mandatory Fast QC applies to its request text.
    /// Callers validating persisted audio against known source text must pass
    /// this; a zero budget makes every natural sentence pause count as an
    /// excess dropout.
    public static func expectedPauseCount(in text: String) -> Int {
        StreamingExecutionContext.expectedPauseCount(in: text)
    }
}

/// RF-53: the trailing silence a streamed take has already written, judged
/// on the PCM16 Fast QC's persisted pass reads, so a take that keeps running in
/// silence (no end of speech, toward the frame cap) stops as the failure the
/// final check would give it, instead of minutes later on an iPhone.
///
/// A sample is silent when its magnitude is at most 32: below Fast QC's
/// 0.001 floor whether read at 1/32767 or 1/32768. Leading silence never
/// counts, as in Fast QC. Since v10 Fast QC judges silent runs on these same
/// PCM16 samples, before the publication watermark, so the two agree sample
/// for sample. The stop is 3 s, above the larger egregious bound (2,000 ms),
/// so a take that reaches it fails Fast QC whatever follows: as terminal
/// silence if it stays silent, as an interior dropout if speech resumes. No
/// take Fast QC accepts can reach it.
struct RunawaySilenceTracker: Sendable, Equatable {
    static let silentMagnitude = 32
    static let stopSeconds = 3.0

    private(set) var sawAudio = false
    private(set) var trailingSilentSamples = 0

    mutating func observe<Samples: RandomAccessCollection>(_ samples: Samples) where Samples.Element == Int16 {
        // This check runs at chunk boundaries. The last audible sample
        // resets the run regardless of everything before it in this chunk.
        if let last = samples.lastIndex(where: { abs(Int($0)) > Self.silentMagnitude }) {
            sawAudio = true
            trailingSilentSamples = samples.distance(from: samples.index(after: last), to: samples.endIndex)
        } else if sawAudio {
            trailingSilentSamples += samples.count
        }
    }

    func trailingMilliseconds(sampleRate: Int) -> Int {
        sampleRate > 0 ? trailingSilentSamples * 1000 / sampleRate : 0
    }

    func shouldStop(sampleRate: Int) -> Bool {
        sawAudio && sampleRate > 0
            && Double(trailingSilentSamples) >= Self.stopSeconds * Double(sampleRate)
    }

    /// What the streaming loop does with a chunk it has limited: a streamed
    /// take's chunk joins the run, and past the stop the take fails as the
    /// terminal-silence rejection; a quality-first take, which arrives whole,
    /// is left to its final check.
    mutating func observeChunk(_ samples: [Int16], streaming: Bool, sampleRate: Int) -> NativeRuntimeError? {
        guard streaming else { return nil }
        observe(samples)
        guard shouldStop(sampleRate: sampleRate) else { return nil }
        return StreamingExecutionContext.finalAudioQCRejectionError(
            flags: ["terminal_silence:\(trailingMilliseconds(sampleRate: sampleRate))ms"]
        )
    }
}

/// Speaking-rate plausibility for the Fast QC (v8, audit #10). Every other QC
/// measure looks at amplitude or waveform shape, so a take that runs on or
/// repeats itself well past the end of its script passed. This relates the
/// take's duration to its spoken text as seconds per text unit, where a unit is
/// one letter or digit: one character in Chinese or Japanese, one syllable
/// block in Korean. The text's own script picks the band, so it also holds
/// when the request language is Auto.
///
/// The slow band warns; the fast band (v9) fails a take far too short for its
/// script. The bands are Stage 0 constants: a change edits Swift, the Python
/// mirror and config/audio-qc-stage0-calibration.json together.
enum AudioSpeakingRateQC {
    enum ScriptClass: String, Sendable {
        case alphabetic
        case chinese
        case japanese
        case korean
    }

    struct Measurement: Equatable, Sendable {
        let textUnits: Int
        let scriptClass: ScriptClass
    }

    /// Seconds per unit above which a take warns `speaking_rate_slow`. Seeded
    /// offline on 2026-09-25 from 3,724 committed benchmark takes: alphabetic
    /// text runs at a median 0.076 s per unit (p99.5 0.126, the slowest
    /// delivery presets up to 0.12), Chinese at 0.26 s and Japanese at 0.22 s
    /// per character. Each bound sits near twice its median. Replayed on those
    /// takes it flags 8 (0.21%): the four known run-ons (0.164 and 0.166 s per
    /// unit on the medium English cell, 0.150 in German, 0.64 s per character
    /// in Chinese) and four more takes at 1.8x to 2.6x their cell's median.
    /// Korean has no committed take yet and borrows the Japanese bound.
    static func slowSecondsPerUnit(for scriptClass: ScriptClass) -> Double {
        switch scriptClass {
        case .alphabetic: return 0.145
        case .chinese: return 0.45
        case .japanese, .korean: return 0.40
        }
    }

    /// Seconds per unit below which a take fails `speaking_rate_fast` (v9,
    /// RF-53): speech that ended early, such as a full German sentence in
    /// 0.32 s that ended by end of speech and passed every other check.
    /// Calibrated on 2026-11-11 on human speech, the pinned QC corpora's clips
    /// judged on `conservativeUnits` under the same minimum-units rule: the
    /// fastest of 13,310 alphabetic clips (LibriTTS-R, MLS, Emozionalmente)
    /// runs at 0.046 s per unit, of 1,191 Chinese clips (AISHELL-3) at 0.170 s
    /// per character and of 2,279 Korean clips (Zeroth-Korean) at 0.136 s per
    /// syllable; each bound is half its fastest clip. Japanese has no human clip yet and is not
    /// judged. Replayed on the quality screens' 1,496 distinct judged takes it
    /// fails only that truncated one; the fastest accepted take (0.041 s per
    /// unit, both recognizers exact) sits 1.8 times above its bound. Silence
    /// at the edges only lengthens a take, so it never pushes one below. The
    /// bound is judged on `conservativeUnits`, never more than `textUnits`, so
    /// text that costs little time to say cannot make a take look fast.
    static func fastSecondsPerUnit(for scriptClass: ScriptClass) -> Double? {
        switch scriptClass {
        case .alphabetic: return 0.023
        case .chinese: return 0.085
        case .korean: return 0.068
        case .japanese: return nil
        }
    }

    /// Below this many units the fixed leading and trailing silence dominates
    /// the duration, so the rate is reported but not judged.
    static func minimumJudgedUnits(for scriptClass: ScriptClass) -> Int {
        scriptClass == .alphabetic ? 20 : 8
    }

    /// Units and script class of a spoken text, or nil when it has no letters
    /// or digits. CJK characters decide the class only when they are at least
    /// half of the units.
    static func measure(_ text: String) -> Measurement? {
        var units = 0
        var han = 0
        var kana = 0
        var hangul = 0
        for character in text where character.isLetter || character.isNumber {
            units += 1
            guard let scalar = character.unicodeScalars.first else { continue }
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F:
                kana += 1
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                han += 1
            case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF:
                hangul += 1
            default:
                break
            }
        }
        guard units > 0 else { return nil }
        let scriptClass: ScriptClass
        if (han + kana + hangul) * 2 < units {
            scriptClass = .alphabetic
        } else if kana > 0 {
            scriptClass = .japanese
        } else if hangul > han {
            scriptClass = .korean
        } else {
            scriptClass = .chinese
        }
        return Measurement(textUnits: units, scriptClass: scriptClass)
    }

    static func isSlow(secondsPerUnit: Double, measurement: Measurement) -> Bool {
        measurement.textUnits >= minimumJudgedUnits(for: measurement.scriptClass)
            && secondsPerUnit > slowSecondsPerUnit(for: measurement.scriptClass)
    }

    /// Units of a text that each take real time to say, for the fast bound:
    /// the letters and digits of `measure`, except that a run of decimal
    /// digits counts once (a long round number is read in one to three
    /// syllables, 一百亿 or
    /// 백억), a run of one repeated letter counts at most twice ("ㅋㅋㅋㅋ",
    /// "Zzzz") and a lone Hangul compatibility letter (U+3130 to U+318F, the
    /// ㅋ of a laugh) counts not at all. It never exceeds `textUnits`, so a
    /// human clip judged on it runs no faster than the calibration measured.
    static func conservativeUnits(in text: String) -> Int {
        var units = 0
        var previous: Character?
        var repeatRun = 0
        var inDigitRun = false
        for character in text {
            guard character.isLetter || character.isNumber else {
                previous = nil
                repeatRun = 0
                inDigitRun = false
                continue
            }
            if character.unicodeScalars.count == 1,
               character.unicodeScalars.first?.properties.generalCategory == .decimalNumber {
                if !inDigitRun { units += 1 }
                inDigitRun = true
                previous = nil
                repeatRun = 0
                continue
            }
            inDigitRun = false
            if let scalar = character.unicodeScalars.first, (0x3130...0x318F).contains(scalar.value),
               character.unicodeScalars.count == 1 {
                previous = nil
                repeatRun = 0
                continue
            }
            repeatRun = character == previous ? repeatRun + 1 : 1
            previous = character
            if repeatRun <= 2 { units += 1 }
        }
        return units
    }

    static func isFast(durationSeconds: Double, conservativeUnits: Int, scriptClass: ScriptClass) -> Bool {
        guard let bound = fastSecondsPerUnit(for: scriptClass), durationSeconds > 0,
              conservativeUnits >= minimumJudgedUnits(for: scriptClass) else { return false }
        return durationSeconds / Double(conservativeUnits) < bound
    }
}

extension GenerationOutputAdapter {
    /// Request span in seconds from the per-generation stage recorder, whose
    /// clock starts at prepare entry: the terminal mark (`streamCompleted`,
    /// recorded after the final WAV write; `streamGenerationEnded` as the
    /// fallback) minus load and mode preparation (legacy prewarm).
    /// nil when no terminal mark exists or the span is not positive.
    static func requestWallSeconds(stageMarks: [NativeTelemetryStageMark]) -> Double? {
        func firstMS(_ stage: String) -> Int? {
            stageMarks.first { $0.stage == stage }?.tMS
        }
        guard let terminalMS = firstMS(NativeRuntimeStage.streamCompleted.rawValue)
            ?? firstMS(NativeRuntimeStage.streamGenerationEnded.rawValue)
        else { return nil }
        let startupIntervals: [(GenerationStartupBoundary, GenerationStartupBoundary)] = [
            (.modelLoadStarted, .modelLoaded),
            firstMS(GenerationStartupBoundary.modePreparationStarted.telemetryStage) == nil
                ? (.prewarmStarted, .prewarmCompleted)
                : (.modePreparationStarted, .modePreparationCompleted),
        ]
        var excludedMS = 0
        for (start, end) in startupIntervals {
            if let startMS = firstMS(start.telemetryStage),
               let endMS = firstMS(end.telemetryStage),
               endMS > startMS {
                excludedMS += endMS - startMS
            }
        }
        let wallMS = terminalMS - excludedMS
        return wallMS > 0 ? Double(wallMS) / 1_000 : nil
    }
}
