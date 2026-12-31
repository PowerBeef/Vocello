import AVFoundation
import CryptoKit
import Dispatch
import Foundation
import os
import Synchronization
internal import VocelloMetal4Core
import VocelloQwen3Core

/// `os_signpost` correlation for Metal 4 generation matching the exact
/// subsystem, interval names, and `runID/generationID/takeIndex/cell` payload
/// expected by `scripts/publish_benchmark_history.py` and `trace_intervals.py`.
enum Metal4RuntimeSignposts {
    static let signposter = OSSignposter(
        subsystem: "com.qwenvoice.engine",
        category: "NativeRuntime"
    )

    struct Correlation: Sendable, Equatable {
        let runID: String
        let generationID: String
        let takeIndex: String
        let cell: String

        static func current(
            generationID: UUID,
            benchNotes: [String: String] = BenchRunContext.telemetryNotes()
        ) -> Correlation {
            Correlation(
                runID: benchNotes["benchRunID"] ?? "not-bench",
                generationID: generationID.uuidString,
                takeIndex: benchNotes["benchTakeIndex"] ?? "not-bench",
                cell: benchNotes["benchCell"] ?? "not-bench"
            )
        }

        var nativeCorrelation: NativeSignpostCorrelation {
            NativeSignpostCorrelation(
                runID: runID,
                generationID: generationID,
                takeIndex: takeIndex,
                cell: cell
            )
        }
    }
}

/// The synthesizer calls back synchronously on the dedicated Metal dispatch queue.
/// Only that one producer can wait here. The router and consumer remain suspending.
/// A slot covers the in-flight send as well as queued PCM, even for a stalled UI.
final class Metal4PreviewDelivery: Sendable {
    private let available: DispatchSemaphore
    private let continuation: AsyncStream<GenerationEvent>.Continuation
    private let drain: Task<Void, Never>

    init(
        capacity: Int = 4,
        emit: @escaping @Sendable @concurrent (GenerationEvent, Bool) async -> Void
    ) {
        precondition(capacity > 0)
        // Start at zero because cancellation can retire the queue with unused PCM
        // still buffered. Those slots never need to be returned to a new producer.
        let slots = DispatchSemaphore(value: 0)
        for _ in 0 ..< capacity { slots.signal() }
        let (stream, continuation) = AsyncStream<GenerationEvent>.makeStream(
            bufferingPolicy: .bufferingOldest(capacity)
        )
        self.available = slots
        self.continuation = continuation
        drain = Task { @concurrent in
            var first = true
            for await event in stream {
                guard !Task.isCancelled else { break }
                await emit(event, first)
                first = false
                slots.signal()
            }
        }
    }

    @available(*, noasync, message: "Only call from the synchronous Metal producer")
    func send(_ event: GenerationEvent) throws {
        guard !drain.isCancelled, !Task.isCancelled else { throw CancellationError() }
        available.wait()
        guard !drain.isCancelled, !Task.isCancelled else { throw CancellationError() }
        // A permit is returned only after delivery, so a healthy send always fits.
        guard case .enqueued = continuation.yield(event) else { throw CancellationError() }
    }

    private func cancel() {
        drain.cancel()
        continuation.finish()
        available.signal()
    }

    @concurrent func run<Result: Sendable>(
        ingress: GenerationCancellationIngress,
        _ synthesize: @Sendable @concurrent () async throws -> Result
    ) async throws -> Result {
        ingress.install { [weak self] _ in self?.cancel() }
        return try await withTaskCancellationHandler {
            do {
                try ingress.checkCancellation()
                let result = try await synthesize()
                continuation.finish()
                await drain.value
                try ingress.checkCancellation()
                return result
            } catch {
                cancel()
                await drain.value
                throw error
            }
        } onCancel: {
            self.cancel()
        }
    }
}

#if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
/// Paired synthetic screens compare the exact bits at each handoff. Feed rows
/// by length and content, so neither concatenation nor a cache hit can hide a
/// changed boundary. The buffers never escape their synchronous read.
private struct Metal4ParityDigest {
    private var hash = SHA256()

    init(_ domain: String) {
        hash.update(data: Data("vocello.metal4.parity.v1/\(domain)".utf8))
    }

    mutating func append(_ count: Int) {
        withValueBytes(of: UInt64(count).littleEndian) { unsafe hash.update(bufferPointer: $0) }
    }

    mutating func append<T: BitwiseCopyable>(_ values: [T]) {
        append(values.count)
        values.withBufferPointer { buffer in
            unsafe hash.update(bufferPointer: UnsafeRawBufferPointer(buffer))
        }
    }

    func finish() -> String {
        hash.finalize().map { unsafe String(format: "%02x", $0) }.joined()
    }
}
#endif

/// One observation stream per generation. The model calls from its dedicated
/// queue and the preview consumer calls after handoff. Neither waits on an
/// actor or writes a file on the model queue. Only the opt-in diagnostic
/// comparison retains raw PCM until the decoder hash is collected.
final class Metal4SynthesisDiagnostics: Sendable {
    private struct State: Sendable {
        var marks: [NativeTelemetryStageMark] = []
        var timeline: [GenerationChunkTelemetry] = []
        var eventCount = 0
        var firstEventUptimeNS: UInt64?
        var firstEventMS: Int?
        var generated = false
        var decoded = false
        var rejection: AudioQCReport?
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        var frames: [[Int32]] = []
        var dropped = 0
        var ranges: [StartupReliabilityCodecFrameRange] = []
        var rejectionNotes: [String: String] = [:]
        var promptDigest: String?
        var decoderSamples: [Float] = []
        var historyChanges: [String] = []
        var referencePeakBytes: Int?
        var referenceAllocations = 0
        #endif
    }

    private let state = Mutex(State())
    let timing: Metal4SubmissionProfile?
    private let compareSamples: Bool
    private let clock: NativeTelemetryClock
    private let captureRequested: Bool
    private let runID: String?

    static func forRequest(
        _ request: GenerationRequest, recorder: NativeTelemetryRecorder?, support: DiagnosticAppSupportBox?
    ) -> Metal4SynthesisDiagnostics? {
        recorder.map {
            Metal4SynthesisDiagnostics(
                clock: $0.clock,
                captureRequested: request.captureCodecTrace == true && support != nil,
                captureRejectedAudio: request.captureRejectedAudio == true && support != nil
            )
        }
    }

    init(
        clock: NativeTelemetryClock, captureRequested: Bool, captureRejectedAudio: Bool = false,
        environment: [String: String]? = nil
    ) {
        self.clock = clock
        self.captureRequested = captureRequested
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        let env = environment ?? ProcessInfo.processInfo.environment
        compareSamples = RuntimeDebugGate.value(for: "QWENVOICE_METAL4_PARITY", environment: env) == "1"
        // A frame is one submission, so it has no parts to time.
        timing = RuntimeDebugGate.value(for: "QWENVOICE_METAL4_TIMING", environment: env) == "feedback"
            ? Metal4SubmissionProfile(originUptime: clock.startUptimeSeconds, sampleFrames: false) : nil
        guard captureRequested || captureRejectedAudio else {
            runID = nil
            return
        }
        runID = StartupReliabilityDiagnosticEvidence.captureRunID(
            environment: env, telemetryEnabled: RuntimeDebugGate.isEnabled(environment: env)
        )
        #else
        timing = nil
        compareSamples = false
        runID = nil
        #endif
    }

    func observer(
        tracking stages: Metal4GenerationBridge.AllocatorStageTracker
    ) -> Metal4Qwen3Synthesizer.SynthesisObserver {
        .init(
            allCodeGroups: captureRequested && runID != nil,
            onPrompt: compareSamples ? recordPrompt : nil,
            onHistory: compareSamples ? recordHistory : nil,
            beforeStateRelease: { capacity in
                if capacity > 0 { stages.record("before_state_release") }
            },
            onCodeGroup: generated,
            onDecode: { [self] end, count in decoded(end: end, sampleCount: count, tracking: stages) }
        )
    }

    // Reference extraction precedes synthesis. A brief encoder allocation can
    // fall between sampler ticks. Never add this peak to the marking baseline.
    var referenceObserver: Metal4Runtime.BufferObserver? {
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        guard compareSamples else { return nil }
        return { [self] event, bytes in
            state.withLock {
                $0.referencePeakBytes = max($0.referencePeakBytes ?? 0, bytes)
                if case .created = event { $0.referenceAllocations += 1 }
            }
        }
        #else
        return nil
        #endif
    }

    private func recordHistory(_ stage: String, _ rows: Int, _ capacity: Int) {
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        state.withLock { state in
            let count = state.historyChanges.count
            // Keep three final slots for the Clone cache totals.
            if count < 32 || (count < 35 && ["cacheBytes", "snapshotBytes", "prefixHit"].contains(stage)) {
                state.historyChanges.append("\(stage)/\(rows)/\(capacity)")
            }
        }
        #endif
    }

    func recordPrompt(_ prompt: Metal4Qwen3PromptInputs) {
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        guard compareSamples, prompt.seqLen > 0, prompt.targetTokenCount >= 0, prompt.refFrameCount >= 0,
              !prompt.inputEmbeddings.isEmpty, prompt.inputEmbeddings.allSatisfy(\.isFinite),
              prompt.ttsPadEmbedding.allSatisfy(\.isFinite),
              prompt.trailingTextEmbeddings.allSatisfy({ $0.allSatisfy(\.isFinite) }) else { return }
        var digest = Metal4ParityDigest("prompt")
        digest.append(prompt.seqLen)
        digest.append(prompt.targetTokenCount)
        digest.append(prompt.inputEmbeddings)
        digest.append(prompt.trailingTextEmbeddings.count)
        for row in prompt.trailingTextEmbeddings { digest.append(row) }
        digest.append(prompt.ttsPadEmbedding)
        digest.append(prompt.refFrameCount)
        digest.append(prompt.refCodes ?? [])
        let value = digest.finish()
        state.withLock { $0.promptDigest = value }
        #endif
    }

    /// Only the registered diagnostic screen retains a copy of the streamed
    /// samples, so its raw decoder hash stays comparable with a collected take.
    func observeRawPCM(_ samples: [Float]) {
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        if compareSamples { state.withLock { $0.decoderSamples.append(contentsOf: samples) } }
        #endif
    }

    /// Run once after the staging writer has closed, before AudioSeal or
    /// metadata is added. Missing evidence must hold a comparison, without
    /// changing the product's refusal, cancellation or publication policy.
    func parityNotes(
        result: Metal4Qwen3Synthesizer.SynthesisResult, mode: Metal4Qwen3Synthesizer.SynthesisMode,
        stagingURL: URL
    ) -> [String: String] {
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        guard compareSamples else { return [:] }
        let missing = ["metal4Parity": "incomplete"]
        let raw = result.audio.isEmpty ? state.withLock { current in
            let samples = current.decoderSamples
            current.decoderSamples = []
            return samples
        } : result.audio
        guard let prompt = state.withLock({ $0.promptDigest }),
              result.prefillSeqLen > 0, result.targetTokenCount >= 0,
              !result.codes.isEmpty, result.codes.allSatisfy({ $0.count == 16 }),
              result.finishReason == .endOfSequence,
              result.entropies.count == result.codes.count + 1,
              result.eosProbabilities.count == result.entropies.count,
              result.entropies.allSatisfy(\.isFinite), result.eosProbabilities.allSatisfy(\.isFinite),
              result.eosSuppressionStartFrame.map({ (0...result.codes.count).contains($0) }) ?? true,
              result.sampleRate == 24_000, !raw.isEmpty, raw.count == result.decodedSampleCount, raw.allSatisfy(\.isFinite),
              let unmarked = try? SamplingTakeEvidence.sha256FileDigest(at: stagingURL) else { return missing }
        var codes = Metal4ParityDigest("codes")
        for group in result.codes { codes.append(group) }
        // EOS contributes a distribution but no audio code. Include it even
        // when a change to the probabilities selects the very same tokens.
        var introspection = Metal4ParityDigest("introspection")
        introspection.append(result.entropies)
        introspection.append(result.eosProbabilities)
        introspection.append(result.eosSuppressionStartFrame.map { $0 + 1 } ?? 0)
        var audio = Metal4ParityDigest("decoder")
        audio.append(raw)
        var notes = [
            "metal4Parity": "v1", "metal4PromptSHA256": prompt,
            "metal4PrefillRows": String(result.prefillSeqLen),
            "metal4HistoryRows": state.withLock { $0.historyChanges.joined(separator: ",") },
            "metal4TargetTokens": String(result.targetTokenCount),
            "metal4ReferenceFrames": "0",
            "metal4IntrospectionSHA256": introspection.finish(),
            "metal4CodesSHA256": codes.finish(), "metal4DecoderSHA256": audio.finish(),
            "metal4UnmarkedSHA256": unmarked
        ]
        if case .voiceClone(let reference) = mode {
            let referenceCodes = reference.refCodes ?? []
            guard let embedding = reference.speakerEmbedding, !embedding.isEmpty,
                  embedding.allSatisfy(\.isFinite), referenceCodes.count.isMultiple(of: 16),
                  reference.refFrameCount == referenceCodes.count / 16,
                  !reference.iclMode || reference.refFrameCount > 0 else { return missing }
            var clone = Metal4ParityDigest("reference")
            clone.append(embedding)
            clone.append(reference.refFrameCount)
            clone.append(referenceCodes)
            notes["metal4ReferenceSHA256"] = clone.finish()
            notes["metal4ReferenceFrames"] = String(reference.refFrameCount)
            let extraction = state.withLock { ($0.referencePeakBytes, $0.referenceAllocations) }
            if let peak = extraction.0 {
                notes["metal4ReferenceMetalPeakBytes"] = String(peak)
                notes["metal4ReferenceMetalAllocations"] = String(extraction.1)
            }
        }
        return notes
        #else
        return [:]
        #endif
    }

    func generated(_ group: [Int32]) {
        guard !group.isEmpty else { return }
        state.withLock { state in
            if !state.generated {
                state.generated = true
                // Metal returns the primary token and predictors together.
                let time = clock.now()
                for event in [GenerationStartupBoundary.firstModelToken, .firstAudioCodeGroup] {
                    state.marks.append(.init(tMS: time.ms, tNS: time.ns, stage: event.telemetryStage))
                }
            }
            #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
            if captureRequested, runID != nil {
                if state.frames.count < StartupReliabilityDiagnosticEvidence.maximumCodecFrames {
                    state.frames.append(group)
                } else {
                    state.dropped += 1
                }
            }
            #endif
        }
    }

    func decoded(
        end: Int, sampleCount: Int, tracking stages: Metal4GenerationBridge.AllocatorStageTracker? = nil
    ) {
        state.withLock { state in
            if !state.decoded, sampleCount > 0 {
                state.decoded = true
                let time = clock.now()
                state.marks.append(.init(
                    tMS: time.ms, tNS: time.ns, stage: GenerationStartupBoundary.firstDecodedAudioFrame.telemetryStage
                ))
                stages?.record("first_decoded")
            }
            #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
            let start = state.ranges.last?.endExclusive ?? 0
            if captureRequested, runID != nil, end > start, end <= state.frames.count {
                state.ranges.append(.init(start: start, endExclusive: end))
            }
            #endif
        }
    }

    @discardableResult
    func published(_ event: GenerationEvent) -> Bool {
        guard case let .chunk(eventChunk) = event else { return false }
        let handedOffAt = DispatchTime.now().uptimeNanoseconds
        return state.withLock { state in
            // The CLI benchmark intentionally drains metadata without preview PCM.
            if state.eventCount == 0 {
                state.firstEventUptimeNS = handedOffAt
                state.firstEventMS = max(0, clock.now().ms)
            }
            state.eventCount += 1
            guard let audio = eventChunk.previewAudio, audio.frameCount > 0 else { return false }
            let chunk = Metal4GenerationBridge.makeChunkTelemetry(chunkIndex: state.timeline.count, clock: clock)
            if state.timeline.isEmpty {
                state.marks.append(.init(
                    tMS: chunk.arrivalMS, tNS: chunk.arrivalNS,
                    stage: GenerationStartupBoundary.firstPublishedStreamChunk.telemetryStage
                ))
            }
            state.timeline.append(chunk)
            return state.timeline.count == 1
        }
    }

    var eventCount: Int { state.withLock { $0.eventCount } }
    var firstEventMS: Int? { state.withLock { $0.firstEventMS } }
    var firstEventUptimeNS: UInt64? { state.withLock { $0.firstEventUptimeNS } }
    var marks: [NativeTelemetryStageMark] { state.withLock { $0.marks } }
    var timeline: [GenerationChunkTelemetry]? { state.withLock { $0.timeline.isEmpty ? nil : $0.timeline } }
    var rejection: AudioQCReport? { state.withLock { $0.rejection } }

    func rejected(_ report: AudioQCReport, stagedURL: URL, directory: URL?, generationID: UUID) {
        state.withLock { $0.rejection = report }
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        guard let runID, let directory else { return }
        let evidence = try? StartupReliabilityDiagnosticEvidence.persistRejectedAudio(
            from: stagedURL, appSupportDirectory: directory, runID: runID,
            generationID: generationID, durationSeconds: report.durationSeconds
        )
        state.withLock { $0.rejectionNotes = evidence?.telemetryNotes ?? ["rejectedAudioStatus": "unavailable"] }
        #endif
    }

    /// Only the terminal gate owner persists the decoded prefix. A cancelled or
    /// capped trace with missing groups can never qualify for complete replay.
    func persist(directory: URL, generationID: UUID) -> [String: String] {
        var notes = captureRequested ? ["codecTraceStatus": "unavailable"] : [:]
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        guard let runID else { return notes }
        let values = state.withLock { $0 }
        notes.merge(values.rejectionNotes) { _, new in new }
        guard captureRequested, let end = values.ranges.last?.endExclusive else { return notes }
        let trace = VocelloQwen3CodecTrace(
            frames: Array(values.frames.prefix(end)),
            droppedFrameCount: values.dropped + values.frames.count - end
        )
        if let evidence = try? StartupReliabilityDiagnosticEvidence.persistCodecTrace(
            trace, codecChunkRanges: values.ranges, appSupportDirectory: directory,
            runID: runID, generationID: generationID
        ) {
            notes.merge(evidence.telemetryNotes) { _, new in new }
            notes["codecTraceStatus"] = trace.isComplete ? "complete" : "partial"
        }
        #endif
        return notes
    }
}

/// Bridges `GenerationRequest` and the production `QwenVoiceCore` publication
/// pipeline (limiter, runaway-silence stop, atomic hidden staging WAV,
/// pre-marking silence measurement `RF-53`, Metal 4 AudioSeal `0x56C0` +
/// `WAVProvenanceChunk`, Fast QC gate, SHA-256 receipt) onto
/// `Metal4SpeechEngineActor` for single takes and for batches, whose takes the
/// engine speaks one after another.
enum Metal4GenerationBridge {
    /// Reference-parity and experimental A/B options resolved once at the host
    /// boundary. Distribution iOS builds omit every environment read and fix
    /// all options to shipped production defaults (Guideline 2.5.19).
    struct ReferenceParityOptions: Sendable, Equatable {
        let mimiDecoderSlidingWindow: Int?
        let mimiDecoderDerivedFP16Cache: Bool
        let mimiEncoderSplitHalfRotary: Bool
        let trimReferenceEdges: Bool
        let referenceTrailingSilenceSamples: Int
        let primeCloneDecoder: Bool
        let iclTargetSpaceOnlyBeforeSpacedScripts: Bool

        static let production = ReferenceParityOptions(
            mimiDecoderSlidingWindow: nil,
            mimiDecoderDerivedFP16Cache: true,
            mimiEncoderSplitHalfRotary: false,
            trimReferenceEdges: true,
            referenceTrailingSilenceSamples: 0,
            primeCloneDecoder: true,
            iclTargetSpaceOnlyBeforeSpacedScripts: true
        )

        static func resolved(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> ReferenceParityOptions {
            #if os(iOS)
            _ = environment
            return .production
            #else
            func normalized(_ key: String) -> String? {
                RuntimeDebugGate.value(for: key, environment: environment)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            }
            let decoderWindow: Int? = (normalized("QWENVOICE_DECODER_WINDOW") == "on") ? 72 : nil
            let mimiDerivedFP16 = (normalized("QWENVOICE_MIMI_DECODER_WEIGHTS") != "fp32")
            let splitHalfRotary = (normalized("QWENVOICE_ENCODER_ROTARY") == "split-half")
            let trimEdges = (normalized("QWENVOICE_REFERENCE_EDGES") != "as-given")
            let trailingSilence = (normalized("QWENVOICE_REFERENCE_PADDING") == "half-second") ? 12_000 : 0
            let primeHistory = (normalized("QWENVOICE_CLONE_DECODER_HISTORY") != "cold")
            let spaceOnlySpaced = (normalized("QWENVOICE_ICL_TARGET_SPACE") != "every-target")
            return ReferenceParityOptions(
                mimiDecoderSlidingWindow: decoderWindow,
                mimiDecoderDerivedFP16Cache: mimiDerivedFP16,
                mimiEncoderSplitHalfRotary: splitHalfRotary,
                trimReferenceEdges: trimEdges,
                referenceTrailingSilenceSamples: trailingSilence,
                primeCloneDecoder: primeHistory,
                iclTargetSpaceOnlyBeforeSpacedScripts: spaceOnlySpaced
            )
            #endif
        }
    }

    struct TelemetryContext: Sendable {
        let telemetryRecorder: NativeTelemetryRecorder?
        let telemetrySampler: NativeTelemetrySampler?
        let telemetryTerminalPolicy: NativeTelemetryTerminalPolicy
        let diagnosticAppSupportBox: DiagnosticAppSupportBox?
        let memoryPolicy: NativeMemoryPolicy
        let loadCapabilityProfile: NativeLoadCapabilityProfile
        let modelRuntimeIdentity: ModelRuntimeIdentity
        let warmState: EngineWarmState
        let retryAttempt: Int
        let clonePromptCacheHit: Bool?
        let resolvedPromptAssemblyDigest: String?
        var observations: Metal4SynthesisDiagnostics?

        func stageMarks() async -> [NativeTelemetryStageMark] {
            let synthesis = observations?.marks ?? []
            return await telemetryRecorder?.metal4TerminalSnapshot(including: synthesis)
                ?? synthesis.sorted(by: NativeTelemetryStageMark.chronologicallyPrecedes)
        }

        var workPlan: NativeTelemetryWorkPlan {
            NativeTelemetryWorkPlan(
                mode: NativeTelemetryMode.current(),
                recorderPresent: telemetryRecorder != nil,
                sampleIntervalAvailable: telemetrySampler != nil
            )
        }
    }

    struct PreparedSynthesisItem: Sendable {
        let request: GenerationRequest
        let generationID: UUID
        let requestID: Int
        let spokenText: String
        let samplingConfiguration: VocelloQwen3SamplingConfiguration
        let synthesisRequest: Metal4Qwen3Synthesizer.SynthesisRequest
        let markingConfiguration: AudioMarkingConfiguration?
        let requestReceipt: GenerationRequestReceipt
        let telemetry: TelemetryContext
    }

    /// Publication marks the staged WAV. Only an in-synthesizer mark needs
    /// the original waveform retained in addition to the streamed chunks.
    static func retainsSingleTakeAudio(for request: Metal4Qwen3Synthesizer.SynthesisRequest) -> Bool {
        !request.streaming || request.applyWatermark
    }

    struct PrimedClone: Sendable, Equatable {
        let uiIdentityKey: String
        let promptIdentity: Metal4SpeechEngineActor.ClonePromptIdentity
    }

    private struct ResolvedClonePreparation: Sendable {
        let promptIdentity: Metal4SpeechEngineActor.ClonePromptIdentity
        let prompt: Metal4Qwen3VoiceClonePrompt
        let resolvedTranscript: String?
        let transcriptMode: ResolvedCloneTranscriptMode
        let referenceAudioDigest: String?
        let normalizedReferenceAudioDigest: String?
        let cacheHit: Bool
    }

    final class AllocatorStageTracker: Sendable {
        private let enabled: Bool
        let deviceLimits: [String: String]
        private let snapshotProvider: @Sendable () -> NativeMLXMemorySnapshot
        private struct State: Sendable {
            var stages: [String: NativeMLXMemorySnapshot] = [:]
            var observedPeakMB = 0.0
        }
        private let state = Mutex(State())

        init(
            enabled: Bool,
            deviceLimits: [String: String] = [:],
            snapshotProvider: @escaping @Sendable () -> NativeMLXMemorySnapshot = {
                NativeMemoryPolicyResolver.stageSnapshot()
            }
        ) {
            self.enabled = enabled
            self.deviceLimits = enabled ? deviceLimits : [:]
            self.snapshotProvider = snapshotProvider
        }

        func record(_ stage: String) {
            guard enabled else { return }
            store(stage, snapshotProvider())
        }

        // A batch shares synthesis resources. Each row then observes only
        // its own marking call. The process-global high water may include an
        // earlier row's marker and must never raise this row's baseline.
        private func store(_ stage: String, _ captured: NativeMLXMemorySnapshot) {
            state.withLock { state in
                let active = captured.activeMB ?? 0
                state.observedPeakMB = max(state.observedPeakMB, active)
                state.stages[stage] = NativeMLXMemorySnapshot(
                    activeMB: captured.activeMB, cacheMB: captured.cacheMB,
                    peakMB: state.observedPeakMB, stagePeakMB: captured.stagePeakMB
                )
            }
        }

        static func bufferObserver(
            _ trackers: [AllocatorStageTracker], marking: Bool
        ) -> Metal4Runtime.BufferObserver? {
            let active = trackers.filter(\.enabled)
            guard !active.isEmpty else { return nil }
            let phase = marking ? "marking" : "synthesis"
            let entry = phase + "_entry"
            let allocation = phase + "_allocation"
            let completion = phase + "_completed"
            return { event, bytes in
                let stage = switch event {
                case .entry: entry
                case .created: allocation
                case .completed: completion
                @unknown default: allocation
                }
                let snapshot = NativeMLXMemorySnapshot(
                    activeMB: Double(bytes) / 1_048_576, cacheMB: 0, peakMB: nil
                )
                for tracker in active { tracker.store(stage, snapshot) }
            }
        }

        func snapshot() -> [String: NativeMLXMemorySnapshot]? {
            guard enabled else { return nil }
            let captured = state.withLock { $0.stages }
            return captured.isEmpty ? nil : captured
        }
    }

    private struct ChunkStreamState {
        let writer: IncrementalPCM16WAVFileWriter
        let scratchBuffer: PCM16ScratchBuffer
        var runawaySilence = RunawaySilenceTracker()
        var previewRejection: NativeRuntimeError?
        var totalFramesWritten: Int64 = 0
        var receivedSamples = 0
        var chunkSequence: UInt64 = 0
        var seamFrameOffsets: [Int] = []
        var pcmScratch: [Int16] = []
    }

    /// Refuses a one-off clone reference that fails quality checks (too long or
    /// near-silent) before paying to load the model (G-11 / RF-51).
    @concurrent static func validateOneOffCloneReferenceIfNeeded(
        _ reference: CloneReference
    ) async throws {
        guard reference.preparedVoiceID == nil else { return }
        let warnings = await CloneReferenceQuality.measuredWarnings(
            forReferenceAt: reference.audioURL
        )
        guard warnings != [CloneReferenceQuality.unreadableToken] else { return }
        let blocking = PreparedVoiceQualityWarning.blockingTokens(in: warnings)
        guard blocking.isEmpty else {
            throw CloneReferenceQuality.Rejection(tokens: blocking)
        }
    }

    /// Normalizes `reference` and caches its Metal 4 speaker embedding / ICL
    /// speech-tokenizer codes inside `actor` for instant reuse on the next take.
    @concurrent static func primeCloneReference(
        modelID: String,
        reference: CloneReference,
        actor: Metal4SpeechEngineActor,
        audioPreparationService: any AudioPreparationService,
        normalizedCloneReferenceDirectory: URL,
        voicesDirectory: URL?,
        parityOptions: ReferenceParityOptions,
        skipOneOffValidation: Bool = false,
        admission: ProactiveModelAdmission? = nil
    ) async throws -> PrimedClone {
        try admission?.check()
        _ = voicesDirectory
        if !skipOneOffValidation {
            try await validateOneOffCloneReferenceIfNeeded(reference)
        }
        let resolved = try await resolveClonePreparation(
            modelID: modelID,
            reference: reference,
            actor: actor,
            audioPreparationService: audioPreparationService,
            normalizedCloneReferenceDirectory: normalizedCloneReferenceDirectory,
            parityOptions: parityOptions,
            admission: admission
        )
        try admission?.check()
        let requestedTranscript = NativePreparedCloneConditioningCache.normalizedTranscript(
            reference.transcript
        )
        let key = GenerationSemantics.cloneReferenceIdentityKey(
            modelID: modelID,
            refAudio: reference.audioPath,
            refText: requestedTranscript,
            storedTranscriptBypassed: reference.bypassesStoredTranscript
        )
        return PrimedClone(uiIdentityKey: key, promptIdentity: resolved.promptIdentity)
    }

    @concurrent private static func resolveClonePreparation(
        modelID: String,
        reference: CloneReference,
        actor: Metal4SpeechEngineActor,
        audioPreparationService: any AudioPreparationService,
        normalizedCloneReferenceDirectory: URL,
        parityOptions: ReferenceParityOptions,
        admission: ProactiveModelAdmission? = nil,
        bufferObserver: Metal4Runtime.BufferObserver? = nil
    ) async throws -> ResolvedClonePreparation {
        try Task.checkCancellation()
        try admission?.check()
        let sourceURL = reference.audioURL
        let referenceFingerprint = try NativePreparedCloneConditioningCache.stableCloneReferenceFingerprint(
            for: sourceURL
        )
        let requestedTranscript = NativePreparedCloneConditioningCache.normalizedTranscript(
            reference.transcript
        )
        let transcriptResolution = try NativePreparedCloneConditioningCache.resolveTranscript(
            requestedTranscript: requestedTranscript,
            normalizedAudioURL: sourceURL,
            readsSavedVoiceSidecar: NativePreparedCloneConditioningCache.readsTranscriptSidecar(
                for: reference
            )
        )
        let effectiveTranscript = transcriptResolution.transcript
        let iclMode = effectiveTranscript != nil
        let digest = Self.cloneConditioningDigest(
            modelID: modelID,
            audioFingerprint: referenceFingerprint,
            transcript: effectiveTranscript,
            iclMode: iclMode,
            parityOptions: parityOptions
        )

        // S-04: check the actor's clone prompt cache BEFORE calling normalizeAudio,
        // re-hashing the files, or decoding PCM from disk.
        if let cached = await actor.cachedClonePrompt(for: digest) {
            return ResolvedClonePreparation(
                promptIdentity: cached.identity,
                prompt: cached.prompt,
                resolvedTranscript: effectiveTranscript,
                transcriptMode: transcriptResolution.mode,
                referenceAudioDigest: cached.referenceAudioDigest,
                normalizedReferenceAudioDigest: cached.normalizedReferenceAudioDigest,
                cacheHit: true
            )
        }

        let normRequest: AudioPreparationRequest
        if NativeAudioPreparationService.isCanonicalWAV(at: sourceURL) {
            normRequest = AudioPreparationRequest(inputURL: sourceURL)
        } else {
            let fileName = NativePreparedCloneConditioningCache.stableNormalizedCloneReferenceFileName(
                for: sourceURL,
                referenceFingerprint: referenceFingerprint
            )
            let outURL = normalizedCloneReferenceDirectory.appendingPathComponent(fileName)
            normRequest = AudioPreparationRequest(
                inputURL: sourceURL,
                outputURL: outURL,
                outputReuseFingerprint: referenceFingerprint
            )
        }
        let normResult = try await audioPreparationService.normalizeAudio(normRequest)
        try Task.checkCancellation()
        try admission?.check()
        let referenceAudioDigest = try? SamplingTakeEvidence.sha256FileDigest(at: normResult.sourceURL)
        let normalizedReferenceAudioDigest = try? SamplingTakeEvidence.sha256FileDigest(
            at: normResult.normalizedURL
        )

        let samples = try loadCanonicalMono24kHzSamples(from: normResult.normalizedURL)
        let entry: Metal4SpeechEngineActor.CachedClonePromptEntry
        do {
            entry = try await actor.extractClonePrompt(
                referenceAudio24kHz: samples,
                refText: effectiveTranscript,
                iclMode: iclMode,
                conditioningDigest: digest,
                trimAndFadeEdges: parityOptions.trimReferenceEdges,
                trailingSilenceSamples: parityOptions.referenceTrailingSilenceSamples,
                referenceAudioDigest: referenceAudioDigest,
                normalizedReferenceAudioDigest: normalizedReferenceAudioDigest,
                admission: admission,
                bufferObserver: bufferObserver
            )
        } catch {
            throw Self.voiceSampleError(error)
        }
        return ResolvedClonePreparation(
            promptIdentity: entry.identity,
            prompt: entry.prompt,
            resolvedTranscript: effectiveTranscript,
            transcriptMode: transcriptResolution.mode,
            referenceAudioDigest: referenceAudioDigest,
            normalizedReferenceAudioDigest: normalizedReferenceAudioDigest,
            cacheHit: false
        )
    }

    /// The engine refuses a clip that it cannot use, for example one that is too short. The clip
    /// is then at fault, so people hear about the clip and not about an engine failure. Every other
    /// error keeps its type.
    static func voiceSampleError(_ error: any Error) -> any Error {
        guard case Metal4Error.unusableVoiceSample(let reason) = error else { return error }
        return NativeRuntimeError(stage: .clonePreparation, message: reason, underlying: error)
    }

    /// Validates that `capabilities` supports the clone conditioning path
    /// required by `request`, matching `NativeEngineRuntime` capability checks.
    static func validateCloneConditioningCapability(
        for request: GenerationRequest,
        capabilities: Qwen3TTSModelCapabilities
    ) throws {
        guard case .clone(let reference) = request.payload else { return }
        guard capabilities.supportsVoiceClone else {
            throw Qwen3TTSRuntimeProfileError.unsupportedCapability(
                "The selected model does not declare Voice Cloning support."
            )
        }
        let conditioningMode = NativePreparedCloneConditioningCache
            .anticipatedConditioningMode(for: reference)
        if conditioningMode.isXVectorOnly, !capabilities.supportsXVectorOnlyClone {
            throw Qwen3TTSRuntimeProfileError.unsupportedCapability(
                "The selected model does not declare audio-only x-vector clone conditioning support."
            )
        }
    }

    /// Where the model finds the script of a take. As in 3.2.1, a take that does not stream always
    /// has all of it up front.
    static func textConditioning(
        _ parity: VocelloQwen3ReferenceParity, streams: Bool
    ) throws -> Metal4Qwen3TextConditioningMode {
        guard parity.float32Sampling else {
            throw MLXTTSEngineError.unsupportedRequest("This engine only samples from Float32 scores.")
        }
        return parity.fullTextConditioning || !streams ? .fullTextNonStreaming : .streamingTrailingText
    }

    /// Resolves a `GenerationRequest` into an immutable `Metal4Qwen3Synthesizer.SynthesisRequest`,
    /// normalizing clone reference audio and extracting clone conditioning through
    /// `actor` when `request.payload` is `.clone`.
    @concurrent static func prepareItem(
        request: GenerationRequest,
        resolvedGenerationID: UUID? = nil,
        modelDescriptor: ModelAssetDescriptor,
        modelDirectory: URL,
        actor: Metal4SpeechEngineActor,
        audioPreparationService: any AudioPreparationService,
        normalizedCloneReferenceDirectory: URL,
        voicesDirectory: URL?,
        speakerNativeLanguages: [String: String],
        samplingConfiguration: VocelloQwen3SamplingConfiguration,
        parityOptions: ReferenceParityOptions,
        warmState: EngineWarmState,
        operationGeneration: UInt64,
        requestID: Int = 1,
        loadCapabilityProfile: NativeLoadCapabilityProfile = .fullCapabilities,
        retryAttempt: Int = 0,
        telemetryRecorder: NativeTelemetryRecorder? = nil,
        telemetrySampler: NativeTelemetrySampler? = nil,
        telemetryTerminalPolicy: NativeTelemetryTerminalPolicy = .publish,
        diagnosticAppSupportBox: DiagnosticAppSupportBox? = nil,
        loadObservations: Metal4SynthesisDiagnostics? = nil,
        streamingOverride: Bool? = nil,
        skipOneOffValidation: Bool = false
    ) async throws -> PreparedSynthesisItem {
        _ = voicesDirectory
        try GenerationSemantics.validateQwenPromptContract(for: request)
        // CORE-19: refuse a script that cannot fit in the single-take codec
        // token budget before running prompt preparation or Talker decode.
        if SingleTakeCodecBudget.certainlyExceeds(
            text: request.text,
            maximumCodecTokens: samplingConfiguration.maxNewTokens
        ) {
            throw NativeRuntimeError.scriptTooLongForTake()
        }
        let generationID = resolvedGenerationID ?? request.generationID ?? UUID()
        let spokenText: String
        do {
            spokenText = try SpokenTextPlanner.plan(originalText: request.text).spokenText
        } catch {
            throw MLXTTSEngineError.unsupportedRequest(
                "Spoken-text planning rejected the script: \(error)"
            )
        }

        guard let capabilities = modelDescriptor.model.qwen3Capabilities else {
            throw Qwen3TTSRuntimeProfileError.invalidMetadata(
                "Model '\(modelDescriptor.id)' is missing Qwen3-TTS capability metadata."
            )
        }
        try Self.validateCloneConditioningCapability(for: request, capabilities: capabilities)
        var resolvedCloneTranscript: String?
        var resolvedTranscriptMode: ResolvedCloneTranscriptMode?
        var referenceAudioDigest: String?
        var normalizedReferenceAudioDigest: String?
        var clonePromptCacheHit: Bool?
        var clonePrompt: Metal4Qwen3VoiceClonePrompt?
        let observations = loadObservations ?? Metal4SynthesisDiagnostics.forRequest(
            request, recorder: telemetryRecorder, support: diagnosticAppSupportBox
        )

        if case .clone(let reference) = request.payload {
            if !skipOneOffValidation {
                do {
                    try await validateOneOffCloneReferenceIfNeeded(reference)
                } catch let rejection as CloneReferenceQuality.Rejection {
                    throw NativeRuntimeError.wrapping(
                        rejection,
                        stage: .clonePreparation,
                        message: rejection.localizedDescription
                    )
                }
            }
            let clonePreparation = try await resolveClonePreparation(
                modelID: request.modelID,
                reference: reference,
                actor: actor,
                audioPreparationService: audioPreparationService,
                normalizedCloneReferenceDirectory: normalizedCloneReferenceDirectory,
                parityOptions: parityOptions,
                bufferObserver: observations?.referenceObserver
            )
            resolvedCloneTranscript = clonePreparation.resolvedTranscript
            resolvedTranscriptMode = clonePreparation.transcriptMode
            referenceAudioDigest = clonePreparation.referenceAudioDigest
            normalizedReferenceAudioDigest = clonePreparation.normalizedReferenceAudioDigest
            clonePromptCacheHit = clonePreparation.cacheHit
            clonePrompt = clonePreparation.prompt
        }

        let speakerNativeLanguage: String? = {
            if case .custom(let speakerID, _) = request.payload {
                return speakerNativeLanguages[speakerID.lowercased()]
            }
            return nil
        }()

        let prompt = GenerationSemantics.qwen3PromptAssembly(
            for: request,
            capabilities: capabilities,
            resolvedCloneTranscript: resolvedCloneTranscript,
            spokenText: spokenText,
            speakerNativeLanguage: speakerNativeLanguage
        )
        // Request-resolved prompt digest (Custom and Design only, matching
        // IOSDeviceDiagnosticsRunner's sentinel and NativeEngineRuntime): proves
        // Auto language resolution matches its pinned twin on macOS and iOS.
        let resolvedPromptAssemblyDigest: String?
        if telemetryRecorder != nil {
            switch request.payload {
            case .custom, .design:
                resolvedPromptAssemblyDigest = GenerationSemantics.promptAssemblyDigest(
                    GenerationSemantics.qwen3PromptAssembly(
                        for: request,
                        capabilities: capabilities
                    )
                )
            case .clone:
                resolvedPromptAssemblyDigest = nil
            }
        } else {
            resolvedPromptAssemblyDigest = nil
        }

        let mode: Metal4Qwen3Synthesizer.SynthesisMode
        let receiptConditioningMode: String
        switch request.payload {
        case .custom:
            mode = .customVoice(
                speaker: prompt.speakerID ?? GenerationSemantics.canonicalCustomWarmSpeaker,
                instruct: prompt.instruct
            )
            receiptConditioningMode = "custom_voice"
        case .design:
            mode = .voiceDesign(voiceDescription: prompt.instruct ?? "")
            receiptConditioningMode = "voice_design"
        case .clone:
            guard let clonePrompt else {
                throw MLXTTSEngineError.unsupportedRequest(
                    "Voice Cloning needs a validated conditioning prompt."
                )
            }
            mode = .voiceClone(clonePrompt)
            receiptConditioningMode = resolvedCloneTranscript == nil
                ? "clone_audio_only"
                : "clone_transcript_backed"
        }

        let shouldStream = streamingOverride ?? request.shouldStream
        let refParity = samplingConfiguration.referenceParity ?? .production
        let textConditioningMode = try Self.textConditioning(refParity, streams: shouldStream)

        let talkerSampling = Metal4TalkerEngine.SamplingConfig(
            temperature: samplingConfiguration.talker.temperature,
            topP: samplingConfiguration.talker.topP,
            topK: samplingConfiguration.talker.topK,
            minP: samplingConfiguration.talker.minP,
            repetitionPenalty: samplingConfiguration.repetitionPenalty,
            seed: samplingConfiguration.effectiveSeed,
            reinsertsEOSAfterFiltering: !refParity.filtersEOS
        )
        let subtalkerSampling = Metal4TalkerEngine.SamplingConfig(
            temperature: samplingConfiguration.subtalker.temperature,
            topP: samplingConfiguration.subtalker.topP,
            topK: samplingConfiguration.subtalker.topK,
            minP: samplingConfiguration.subtalker.minP,
            repetitionPenalty: 1.0,
            seed: samplingConfiguration.effectiveSeed &+ 0x9E37_79B9_7F4A_7C15,
            reinsertsEOSAfterFiltering: false
        )

        let memoryPolicy = NativeMemoryPolicyResolver.policy(
            mode: request.mode,
            isBatch: request.batchTotal != nil
        )
        let effectiveInterval = NativeMemoryPolicyResolver.effectiveStreamingInterval(
            requested: request.streamingInterval,
            request: request
        )
        let chunkPolicy = StreamChunkPolicy.currentShippingDefault(
            for: request.mode,
            effectiveStreamingInterval: effectiveInterval
        )
        let synthesisRequest = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: spokenText,
            language: prompt.language,
            mode: mode,
            textConditioningMode: textConditioningMode,
            talkerSampling: talkerSampling,
            subtalkerSampling: subtalkerSampling,
            maxNewTokens: samplingConfiguration.maxNewTokens,
            minimumFramesBeforeEOS: 2,
            eosSuppressionFrames: samplingConfiguration.eosSuppressionFrames,
            kvWindow: NativeMemoryPolicyResolver.resolvedTalkerKVGeneratedWindow(),
            streaming: shouldStream,
            firstChunkFrames: chunkPolicy.firstCodecFrames,
            laterChunkFrames: chunkPolicy.laterCodecFrames,
            primeCloneDecoder: parityOptions.primeCloneDecoder,
            iclTargetSpaceOnlyBeforeSpacedScripts: parityOptions.iclTargetSpaceOnlyBeforeSpacedScripts,
            applyWatermark: false // Applied at publication seam via AudioPublicationMarker (RF-53)
        )

        let markingConfig = AudioMarkingConfiguration.resolve(
            modelDirectory: modelDirectory,
            modelID: request.modelID,
            mode: request.mode.rawValue
        )
        let modelRuntimeIdentity = Self.makeModelRuntimeIdentity(
            for: modelDescriptor,
            modelDirectory: modelDirectory,
            capabilityProfile: loadCapabilityProfile,
            request: request,
            referenceAudioDigest: referenceAudioDigest
        )
        let receipt = GenerationRequestReceipt(
            request: request,
            resolvedInstruction: prompt.instruct,
            instructionLanguage: prompt.instructionLanguage,
            modelFacingText: spokenText,
            modelFacingLanguage: prompt.language,
            conditioningMode: receiptConditioningMode,
            referenceTranscript: resolvedCloneTranscript,
            referenceAudioDigest: referenceAudioDigest,
            normalizedReferenceAudioDigest: normalizedReferenceAudioDigest,
            referenceTranscriptSource: resolvedTranscriptMode?.rawValue,
            modelRuntimeIdentity: modelRuntimeIdentity,
            samplingPolicy: GenerationAttemptEvidence.samplingPolicy(samplingConfiguration),
            samplingEOSSuppressionFrames: samplingConfiguration.eosSuppressionFrames,
            generationID: generationID,
            effectiveSeed: samplingConfiguration.effectiveSeed,
            warmState: warmState,
            predecessorIdentityDigest: BenchRunContext.telemetryNotes()["startupPredecessorIdentityDigest"],
            retryAttempt: retryAttempt,
            operationGeneration: operationGeneration
        )
        let telemetryContext = TelemetryContext(
            telemetryRecorder: telemetryRecorder,
            telemetrySampler: telemetrySampler,
            telemetryTerminalPolicy: telemetryTerminalPolicy,
            diagnosticAppSupportBox: diagnosticAppSupportBox,
            memoryPolicy: memoryPolicy,
            loadCapabilityProfile: loadCapabilityProfile,
            modelRuntimeIdentity: modelRuntimeIdentity,
            warmState: warmState,
            retryAttempt: retryAttempt,
            clonePromptCacheHit: clonePromptCacheHit,
            resolvedPromptAssemblyDigest: resolvedPromptAssemblyDigest,
            observations: observations
        )
        return PreparedSynthesisItem(
            request: request,
            generationID: generationID,
            requestID: requestID,
            spokenText: spokenText,
            samplingConfiguration: samplingConfiguration,
            synthesisRequest: synthesisRequest,
            markingConfiguration: markingConfig,
            requestReceipt: receipt,
            telemetry: telemetryContext
        )
    }

    /// Executes a single Metal 4 take end-to-end with live chunk streaming,
    /// `PCM16StreamLimiter`, runaway-silence stop, atomic hidden staging WAV,
    /// `RF-53` pre-marking silence measurement, Metal 4 AudioSeal `0x56C0` +
    /// `WAVProvenanceChunk`, Fast QC gate, and atomic publication. A test passes
    /// `synthesizeOverride` in place of the actor's synthesis.
    @concurrent static func runSingle(
        item: PreparedSynthesisItem,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress,
        emitEvent: @escaping @Sendable @concurrent (UUID, GenerationEvent) async -> Bool,
        synthesizeOverride: (
            @Sendable (@Sendable ([Float]) throws -> Void) async throws -> Metal4Qwen3Synthesizer.SynthesisResult
        )? = nil
    ) async throws -> GenerationResult {
        NativeMemoryPolicyResolver.resetPeakMemory()
        let signpostCorrelation = Metal4RuntimeSignposts.Correlation.current(
            generationID: item.generationID
        )
        let generationSignpostID = Metal4RuntimeSignposts.signposter.makeSignpostID()
        let generationSignpost = Metal4RuntimeSignposts.signposter.beginInterval(
            "Native Generation Stream",
            id: generationSignpostID,
            "runID=\(signpostCorrelation.runID, privacy: .public) generationID=\(signpostCorrelation.generationID, privacy: .public) takeIndex=\(signpostCorrelation.takeIndex, privacy: .public) cell=\(signpostCorrelation.cell, privacy: .public)"
        )
        defer {
            Metal4RuntimeSignposts.signposter.endInterval(
                "Native Generation Stream",
                generationSignpost,
                "runID=\(signpostCorrelation.runID, privacy: .public) generationID=\(signpostCorrelation.generationID, privacy: .public) takeIndex=\(signpostCorrelation.takeIndex, privacy: .public) cell=\(signpostCorrelation.cell, privacy: .public)"
            )
        }
        let (sampleRate, limits) = await actor.renderContext(captureLimits: item.telemetry.workPlan.writesSink)
        let outputURL = URL(fileURLWithPath: item.request.outputPath)
        let previewDataPolicy = NativeStreamingPreviewDataPolicy.current()
        let itemStreams = item.synthesisRequest.streaming
        let suppressesPreview = !itemStreams
            || previewDataPolicy == .skip
            || item.request.suppressStreamingPreview == true
        let telemetryTerminalGate = NativeTelemetryTerminalGate()
        let allocatorStages = AllocatorStageTracker(enabled: item.telemetry.workPlan.writesSink, deviceLimits: limits)

        do {
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            let writer = try IncrementalPCM16WAVFileWriter(
                sampleRate: sampleRate,
                outputURL: outputURL,
                signpostCorrelation: signpostCorrelation.nativeCorrelation
            )
            let scratch = PCM16ScratchBuffer()
            if item.request.mode == .clone {
                scratch.configureLeadingSilenceGate(.cloneEdgeV1, sampleRate: sampleRate)
            }
            let streamStateLock = Mutex<ChunkStreamState?>(
                ChunkStreamState(writer: writer, scratchBuffer: scratch)
            )
            defer {
                streamStateLock.withLock { state in
                    state?.writer.discard()
                    state = nil
                }
            }

            let preview = Metal4PreviewDelivery { @concurrent event, _ in
                guard await emitEvent(item.generationID, event) else { return }
                if item.telemetry.observations?.published(event) == true {
                    await item.telemetry.telemetrySampler?.captureBoundary("first_chunk")
                    allocatorStages.record("first_chunk")
                }
            }

            await item.telemetry.telemetryRecorder?.mark(stage: .streamStartup)
            await item.telemetry.telemetrySampler?.captureBoundary("session_start")
            allocatorStages.record("before_stream")
            await item.telemetry.telemetryRecorder?.mark(
                stage: GenerationStartupBoundary.engineOpened.telemetryStage
            )
            let retainAudio = retainsSingleTakeAudio(for: item.synthesisRequest)
            let synthResult = try await preview.run(ingress: cancellationIngress) { @concurrent in
                let onAudioChunk: @Sendable ([Float]) throws -> Void = { rawChunk in
                    guard !rawChunk.isEmpty else { return }
                    if !retainAudio { item.telemetry.observations?.observeRawPCM(rawChunk) }
                    let emittedChunk: GenerationChunk? = try streamStateLock.withLock { state in
                        guard var current = state else { return nil }
                        // Give the callback sole ownership of the scratch
                        // arrays, including when the writer throws.
                        state = nil
                        defer { state = current }
                        current.receivedSamples += rawChunk.count
                        current.scratchBuffer.convertLimited(rawChunk, into: &current.pcmScratch)
                        if let runaway = current.runawaySilence.observeChunk(
                            current.pcmScratch,
                            streaming: itemStreams,
                            sampleRate: sampleRate
                        ) {
                            throw runaway
                        }
                        guard !current.pcmScratch.isEmpty else { return nil }
                        if current.totalFramesWritten > 0 {
                            current.seamFrameOffsets.append(Int(current.totalFramesWritten))
                        }
                        let frameOffset = current.totalFramesWritten
                        try current.writer.append(pcmSamples: current.pcmScratch)
                        current.totalFramesWritten += Int64(current.pcmScratch.count)
                        let seq = current.chunkSequence
                        current.chunkSequence &+= 1
                        return Self.makeStreamingChunk(
                            generationID: item.generationID,
                            requestID: item.requestID,
                            mode: item.request.mode.rawValue,
                            spokenText: item.spokenText,
                            sampleRate: sampleRate,
                            frameOffset: frameOffset,
                            totalFramesWritten: current.totalFramesWritten,
                            pcmSamples: current.pcmScratch,
                            scratchBuffer: current.scratchBuffer,
                            chunkSequence: seq,
                            itemStreams: itemStreams,
                            suppressesPreview: suppressesPreview
                        )
                    }
                    if let emittedChunk {
                        try preview.send(.chunk(emittedChunk))
                    }
                }
                if let synthesizeOverride { return try await synthesizeOverride(onAudioChunk) }
                return try await actor.synthesizeSingle(
                    item.synthesisRequest,
                    onAudioChunk: onAudioChunk,
                    retainAudio: retainAudio,
                    observer: item.telemetry.observations?.observer(tracking: allocatorStages),
                    bufferObserver: AllocatorStageTracker.bufferObserver([allocatorStages], marking: false),
                    timing: item.telemetry.observations?.timing,
                    isCancelled: { cancellationIngress.reason != nil || Task.isCancelled }
                )
            }

            if synthResult.finishReason == .cancelled {
                throw CancellationError()
            }
            guard synthResult.finishReason == .endOfSequence else {
                throw NativeRuntimeError.maximumTokenLimit()
            }

            let finalizedState = streamStateLock.withLock { state -> ChunkStreamState? in
                let taken = state
                state = nil
                return taken
            }
            guard let finalState = finalizedState else {
                throw MLXTTSEngineError.generationFailed("Metal 4 output writer state missing.")
            }
            defer { finalState.writer.discard() }

            guard finalState.receivedSamples == synthResult.decodedSampleCount else {
                throw MLXTTSEngineError.generationFailed("Decoded and received audio lengths differ.")
            }

            guard finalState.totalFramesWritten > 0 else {
                if finalState.scratchBuffer.leadingSilenceMetrics.suppressedAllAudio {
                    throw StreamingExecutionContext.finalAudioQCRejectionError(flags: ["empty"])
                }
                throw VocelloQwen3GenerationOutputFailure.noAudioProduced
            }

            await item.telemetry.telemetryRecorder?.mark(stage: .streamGenerationEnded)
            await item.telemetry.telemetrySampler?.captureBoundary("final_audio_materialized")
            if !suppressesPreview {
                let end = Self.makeStreamEnd(
                    for: item, frames: finalState.totalFramesWritten, sampleRate: sampleRate
                )
                _ = await emitEvent(item.generationID, .chunk(end))
            }
            let result = try await finalizeAndPublishStagedWAV(
                item: item,
                writer: finalState.writer,
                limiterMetrics: finalState.scratchBuffer.limiterMetrics,
                totalFramesWritten: finalState.totalFramesWritten,
                seamFrameOffsets: finalState.seamFrameOffsets,
                emittedChunkCount: itemStreams ? Int(finalState.chunkSequence) : 0,
                sampleRate: sampleRate,
                synthResult: synthResult,
                actor: actor,
                cancellationIngress: cancellationIngress,
                telemetryTerminalGate: telemetryTerminalGate,
                allocatorStages: allocatorStages,
                signpostCorrelation: signpostCorrelation
            )
            _ = await emitEvent(item.generationID, .completed(result))
            return result
        } catch {
            let isCancelled = NativeGenerationTerminalClassifier.reason(for: error) == .cancelled
                || cancellationIngress.reason != nil
                || Task.isCancelled
            await writeFailureTelemetry(
                for: item,
                error: error,
                isCancelled: isCancelled,
                usedStreaming: itemStreams,
                counters: [:],
                terminalGate: telemetryTerminalGate,
                allocatorStages: allocatorStages
            )
            throw error
        }
    }

    /// Executes `items` (`count >= 2`) via `Metal4SpeechEngineActor.synthesizeBatch`
    /// for multi-slot tests, streaming Segment 0's live chunks immediately
    /// via `emitEvent`, publishing each finished segment atomically through
    /// Metal 4 AudioSeal + Fast QC, and invoking `onSegmentPublished` in order.
    @concurrent static func runBatch(
        items: [PreparedSynthesisItem],
        batchSize: Int,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress,
        emitEvent: @escaping @Sendable @concurrent (UUID, GenerationEvent) async -> Bool,
        onSegmentPublished: (@Sendable @concurrent (Int, GenerationResult) async throws -> Void)?,
        synthesizeBatchOverride: (
            @Sendable (
                [Metal4Qwen3Synthesizer.SynthesisRequest],
                Int,
                (@Sendable ([Float]) throws -> Void)?,
                @escaping @Sendable () -> Bool
            ) async throws -> [Metal4Qwen3Synthesizer.SynthesisResult]
        )? = nil
    ) async throws -> [GenerationResult] {
        guard !items.isEmpty else { return [] }
        NativeMemoryPolicyResolver.resetPeakMemory()
        let batchSignpostCorrelations = items.map {
            Metal4RuntimeSignposts.Correlation.current(generationID: $0.generationID)
        }
        // Note: `trace_intervals.py` decode-loop completeness applies to single-take
        // `B = 1` profiles. For `B = 2..4` parallel batches, each segment's stream
        // signpost closes as soon as that segment finishes publishing (or on exit).
        var batchSignpostStates: [OSSignpostIntervalState?] = batchSignpostCorrelations.map { correlation in
            let id = Metal4RuntimeSignposts.signposter.makeSignpostID()
            return Metal4RuntimeSignposts.signposter.beginInterval(
                "Native Generation Stream",
                id: id,
                "runID=\(correlation.runID, privacy: .public) generationID=\(correlation.generationID, privacy: .public) takeIndex=\(correlation.takeIndex, privacy: .public) cell=\(correlation.cell, privacy: .public)"
            )
        }
        func closeBatchStreamSignpost(at index: Int) {
            guard let state = batchSignpostStates[index] else { return }
            batchSignpostStates[index] = nil
            let correlation = batchSignpostCorrelations[index]
            Metal4RuntimeSignposts.signposter.endInterval(
                "Native Generation Stream",
                state,
                "runID=\(correlation.runID, privacy: .public) generationID=\(correlation.generationID, privacy: .public) takeIndex=\(correlation.takeIndex, privacy: .public) cell=\(correlation.cell, privacy: .public)"
            )
        }
        defer {
            for idx in batchSignpostStates.indices {
                closeBatchStreamSignpost(at: idx)
            }
        }
        let (sampleRate, limits) = await actor.renderContext(
            captureLimits: items.contains { $0.telemetry.workPlan.writesSink }
        )
        let previewDataPolicy = NativeStreamingPreviewDataPolicy.current()
        let terminalGates = items.map { _ in NativeTelemetryTerminalGate() }
        let allocatorStageTrackers = items.map {
            AllocatorStageTracker(enabled: $0.telemetry.workPlan.writesSink, deviceLimits: limits)
        }
        var handledIndices: Set<Int> = []
        var slotErrors: [Int: any Error] = [:]

        do {
            for item in items {
                let outputURL = URL(fileURLWithPath: item.request.outputPath)
                try FileManager.default.createDirectory(
                    at: outputURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
            }

            // Segment 0 streams live chunks into its staging WAV and preview sink.
            // The engine speaks the others after it, without a preview.
            let seg0Item = items[0]
            let seg0Streams = seg0Item.synthesisRequest.streaming
            let seg0SuppressesPreview = !seg0Streams
                || previewDataPolicy == .skip
                || seg0Item.request.suppressStreamingPreview == true
            let seg0Writer = try IncrementalPCM16WAVFileWriter(
                sampleRate: sampleRate,
                outputURL: URL(fileURLWithPath: seg0Item.request.outputPath),
                signpostCorrelation: batchSignpostCorrelations[0].nativeCorrelation
            )
            let seg0Scratch = PCM16ScratchBuffer()
            if seg0Item.request.mode == .clone {
                seg0Scratch.configureLeadingSilenceGate(.cloneEdgeV1, sampleRate: sampleRate)
            }
            let seg0Lock = Mutex<ChunkStreamState?>(
                ChunkStreamState(writer: seg0Writer, scratchBuffer: seg0Scratch)
            )
            defer {
                seg0Lock.withLock { state in
                    state?.writer.discard()
                    state = nil
                }
            }

            let preview = Metal4PreviewDelivery { @concurrent event, _ in
                guard await emitEvent(seg0Item.generationID, event) else { return }
                if seg0Item.telemetry.observations?.published(event) == true {
                    await seg0Item.telemetry.telemetrySampler?.captureBoundary("first_chunk")
                    allocatorStageTrackers[0].record("first_chunk")
                }
            }

            for (idx, item) in items.enumerated() {
                await item.telemetry.telemetryRecorder?.mark(stage: .streamStartup)
                await item.telemetry.telemetrySampler?.captureBoundary("session_start")
                allocatorStageTrackers[idx].record("before_stream")
                await item.telemetry.telemetryRecorder?.mark(
                    stage: GenerationStartupBoundary.engineOpened.telemetryStage
                )
            }

            let synthRequests = items.map(\.synthesisRequest)
            let onSeg0Chunk: @Sendable ([Float]) throws -> Void = { rawChunk in
                guard !rawChunk.isEmpty else { return }
                let emittedChunk: GenerationChunk? = try seg0Lock.withLock { state in
                    guard var current = state, current.previewRejection == nil else { return nil }
                    current.scratchBuffer.convertLimited(rawChunk, into: &current.pcmScratch)
                    if let runaway = current.runawaySilence.observeChunk(
                        current.pcmScratch,
                        streaming: true,
                        sampleRate: sampleRate
                    ) {
                        // Reject just the preview lead. Other requests share the
                        // decode call and must still get their own terminal result.
                        current.previewRejection = runaway
                        state = current
                        return nil
                    }
                    guard !current.pcmScratch.isEmpty else {
                        state = current
                        return nil
                    }
                    if current.totalFramesWritten > 0 {
                        current.seamFrameOffsets.append(Int(current.totalFramesWritten))
                    }
                    let frameOffset = current.totalFramesWritten
                    try current.writer.append(pcmSamples: current.pcmScratch)
                    current.totalFramesWritten += Int64(current.pcmScratch.count)
                    let seq = current.chunkSequence
                    current.chunkSequence &+= 1
                    let chunk = Self.makeStreamingChunk(
                        generationID: seg0Item.generationID,
                        requestID: seg0Item.requestID,
                        mode: seg0Item.request.mode.rawValue,
                        spokenText: seg0Item.spokenText,
                        sampleRate: sampleRate,
                        frameOffset: frameOffset,
                        totalFramesWritten: current.totalFramesWritten,
                        pcmSamples: current.pcmScratch,
                        scratchBuffer: current.scratchBuffer,
                        chunkSequence: seq,
                        itemStreams: seg0Streams,
                        suppressesPreview: seg0SuppressesPreview
                    )
                    state = current
                    return chunk
                }
                if let emittedChunk {
                    try preview.send(.chunk(emittedChunk))
                }
            }
            let isBatchCancelled: @Sendable () -> Bool = { cancellationIngress.reason != nil || Task.isCancelled }
            let synthResults = try await preview.run(ingress: cancellationIngress) { @concurrent in
                if let synthesizeBatchOverride {
                    return try await synthesizeBatchOverride(
                        synthRequests,
                        batchSize,
                        onSeg0Chunk,
                        isBatchCancelled
                    )
                } else {
                    return try await actor.synthesizeBatch(
                        synthRequests,
                        batchSize: batchSize,
                        onSegment0AudioChunk: onSeg0Chunk,
                        onSegmentCompleted: nil,
                        observers: items.indices.map { index in
                            items[index].telemetry.observations?.observer(tracking: allocatorStageTrackers[index])
                        },
                        bufferObserver: AllocatorStageTracker.bufferObserver(allocatorStageTrackers, marking: false),
                        isCancelled: isBatchCancelled
                    )
                }
            }

            guard synthResults.count == items.count else {
                throw MLXTTSEngineError.generationFailed(
                    "Metal 4 batch produced \(synthResults.count) results for \(items.count) requests."
                )
            }

            // Publish every segment in strict original order 0..<N through the
            // exact same AudioSeal + Fast QC + atomic publish pipeline.
            // Isolate slot-scoped failures (such as one slot hitting maxNewTokens
            // or failing Fast QC) so completed sibling segments still publish
            // cleanly before reporting the indexed slot errors.
            var publishedResults: [GenerationResult] = []
            publishedResults.reserveCapacity(items.count)
            let initialRuntimeFaultEpoch = await actor.runtimeFaultEpochValue()

            for idx in 0 ..< items.count {
                try cancellationIngress.checkCancellation()
                let item = items[idx]
                let synthResult = synthResults[idx]

                // B-02: classify cancellation BEFORE per-slot handling (cancellation
                // aborts the entire batch immediately).
                if synthResult.finishReason == .cancelled {
                    throw CancellationError()
                }

                let publishedResult: GenerationResult
                do {
                    if idx == 0, let rejection = seg0Lock.withLock({ $0?.previewRejection }) {
                        throw rejection
                    }
                    guard synthResult.finishReason == .endOfSequence else {
                        throw NativeRuntimeError.maximumTokenLimit()
                    }
                    await item.telemetry.telemetryRecorder?.mark(stage: .streamGenerationEnded)
                    await item.telemetry.telemetrySampler?.captureBoundary("final_audio_materialized")

                    if idx == 0 {
                        let taken = seg0Lock.withLock { state -> ChunkStreamState? in
                            let cur = state
                            state = nil
                            return cur
                        }
                        guard let seg0State = taken else {
                            throw MLXTTSEngineError.generationFailed("Segment 0 writer missing.")
                        }
                        defer { seg0State.writer.discard() }
                        guard seg0State.totalFramesWritten > 0 else {
                            if seg0State.scratchBuffer.leadingSilenceMetrics.suppressedAllAudio {
                                throw StreamingExecutionContext.finalAudioQCRejectionError(flags: ["empty"])
                            }
                            throw VocelloQwen3GenerationOutputFailure.noAudioProduced
                        }
                        if !seg0SuppressesPreview {
                            let end = Self.makeStreamEnd(
                                for: item, frames: seg0State.totalFramesWritten, sampleRate: sampleRate
                            )
                            _ = await emitEvent(item.generationID, .chunk(end))
                        }
                        publishedResult = try await finalizeAndPublishStagedWAV(
                            item: item,
                            writer: seg0State.writer,
                            limiterMetrics: seg0State.scratchBuffer.limiterMetrics,
                            totalFramesWritten: seg0State.totalFramesWritten,
                            seamFrameOffsets: seg0State.seamFrameOffsets,
                            emittedChunkCount: seg0Streams ? Int(seg0State.chunkSequence) : 0,
                            sampleRate: sampleRate,
                            synthResult: synthResult,
                            actor: actor,
                            cancellationIngress: cancellationIngress,
                            telemetryTerminalGate: terminalGates[idx],
                            allocatorStages: allocatorStageTrackers[idx],
                            signpostCorrelation: batchSignpostCorrelations[idx]
                        )
                    } else {
                        let segScratch = PCM16ScratchBuffer()
                        if item.request.mode == .clone {
                            segScratch.configureLeadingSilenceGate(.cloneEdgeV1, sampleRate: sampleRate)
                        }
                        var pcm: [Int16] = []
                        segScratch.convertLimited(synthResult.audio, into: &pcm)
                        // S-03: enforce the same runaway-silence rejection on batch
                        // segments 1..<N before writing any staged WAV to disk.
                        var segRunaway = RunawaySilenceTracker()
                        if let runaway = segRunaway.observeChunk(
                            pcm,
                            streaming: true,
                            sampleRate: sampleRate
                        ) {
                            throw runaway
                        }
                        guard !pcm.isEmpty else {
                            if segScratch.leadingSilenceMetrics.suppressedAllAudio {
                                throw StreamingExecutionContext.finalAudioQCRejectionError(flags: ["empty"])
                            }
                            throw VocelloQwen3GenerationOutputFailure.noAudioProduced
                        }
                        let outputURL = URL(fileURLWithPath: item.request.outputPath)
                        let segWriter = try IncrementalPCM16WAVFileWriter(
                            sampleRate: sampleRate,
                            outputURL: outputURL,
                            signpostCorrelation: batchSignpostCorrelations[idx].nativeCorrelation
                        )
                        defer { segWriter.discard() }
                        try segWriter.append(pcmSamples: pcm)
                        publishedResult = try await finalizeAndPublishStagedWAV(
                            item: item,
                            writer: segWriter,
                            limiterMetrics: segScratch.limiterMetrics,
                            totalFramesWritten: Int64(pcm.count),
                            seamFrameOffsets: [],
                            emittedChunkCount: 0,
                            sampleRate: sampleRate,
                            synthResult: synthResult,
                            actor: actor,
                            cancellationIngress: cancellationIngress,
                            telemetryTerminalGate: terminalGates[idx],
                            allocatorStages: allocatorStageTrackers[idx],
                            signpostCorrelation: batchSignpostCorrelations[idx]
                        )
                    }
                } catch {
                    if idx == 0 {
                        seg0Lock.withLock { state in
                            state?.writer.discard()
                            state = nil
                        }
                    }
                    let runtimeFaulted = await actor.runtimeFaultEpochValue() != initialRuntimeFaultEpoch
                    try Self.recordSlotFailure(
                        error, at: idx, failures: &slotErrors, runtimeFaulted: runtimeFaulted,
                        cancelled: cancellationIngress.reason != nil || Task.isCancelled
                    )
                    closeBatchStreamSignpost(at: idx)
                    GenerationFailureDiagnosticLogger.shared.log(
                        surfacedMessage: "Metal 4 batch segment failed",
                        stage: NativeRuntimeStage.streamFailed.description,
                        underlyingError: error,
                        request: item.request,
                        receipt: item.requestReceipt,
                        appSupportDirectory: item.telemetry.diagnosticAppSupportBox?.url
                    )
                    await writeFailureTelemetry(
                        for: item,
                        error: error,
                        isCancelled: false,
                        usedStreaming: item.synthesisRequest.streaming,
                        counters: [:],
                        terminalGate: terminalGates[idx],
                        allocatorStages: allocatorStageTrackers[idx]
                    )
                    handledIndices.insert(idx)
                    continue
                }

                closeBatchStreamSignpost(at: idx)
                _ = await emitEvent(item.generationID, .completed(publishedResult))
                publishedResults.append(publishedResult)
                handledIndices.insert(idx)
                if let onSegmentPublished {
                    do {
                        try await onSegmentPublished(idx, publishedResult)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw GenerationBatchFailure(
                            failures: slotErrors, consumerError: error, consumerIndex: idx
                        )
                    }
                }
            }

            if !slotErrors.isEmpty {
                throw GenerationBatchFailure(failures: slotErrors)
            }

            return publishedResults
        } catch {
            let isCancelled = NativeGenerationTerminalClassifier.reason(for: error) == .cancelled
                || cancellationIngress.reason != nil
                || Task.isCancelled
            let batch = error as? GenerationBatchFailure
            // A batch-wide stop ends every outstanding slot before the first
            // asynchronous write. Sibling sink latency cannot admit later marks.
            for idx in items.indices where !handledIndices.contains(idx) {
                items[idx].telemetry.telemetryRecorder?.sealMetal4Memory()
            }
            for idx in 0 ..< items.count where !handledIndices.contains(idx) {
                let item = items[idx]
                let reason = batch?.reason(at: idx, cancelled: isCancelled) ?? (isCancelled ? .cancelled : .failed)
                let cause = batch?.failures[idx] ?? error
                if reason == .failed {
                    GenerationFailureDiagnosticLogger.shared.log(
                        surfacedMessage: "Metal 4 batch execution failed",
                        stage: NativeRuntimeStage.streamFailed.description,
                        underlyingError: cause,
                        request: item.request,
                        receipt: item.requestReceipt,
                        appSupportDirectory: item.telemetry.diagnosticAppSupportBox?.url
                    )
                }
                await writeFailureTelemetry(
                    for: item,
                    error: cause,
                    isCancelled: reason == .cancelled,
                    superseded: reason == .superseded,
                    usedStreaming: item.synthesisRequest.streaming,
                    counters: [:],
                    terminalGate: terminalGates[idx],
                    allocatorStages: allocatorStageTrackers[idx]
                )
            }
            if isCancelled, batch?.fatalIndex == nil, !Self.isFatalBatchError(error) {
                if !slotErrors.isEmpty {
                    throw GenerationBatchFailure(failures: slotErrors, stopped: true)
                }
                throw CancellationError()
            }
            throw error
        }
    }

    /// The actor may retire a poisoned runtime during a marking call that
    /// also observes cancellation. The engine must still unload its host state.
    static func recordSlotFailure(
        _ error: any Error, at index: Int, failures: inout [Int: any Error],
        runtimeFaulted: Bool, cancelled: Bool
    ) throws {
        if runtimeFaulted || isFatalBatchError(error) {
            failures[index] = error
            throw GenerationBatchFailure(failures: failures, fatalIndex: index)
        }
        if cancelled || NativeGenerationTerminalClassifier.reason(for: error) == .cancelled {
            throw CancellationError()
        }
        failures[index] = error
    }

    /// Fatal Metal 4 hardware/runtime failures must abort the entire batch immediately
    /// instead of continuing to publish remaining slots.
    private static func isFatalBatchError(_ error: any Error) -> Bool {
        guard let metalError = error as? Metal4Error else { return false }
        switch metalError {
        case .noMetalDevice,
             .metal4Unsupported,
             .resourceCreationFailed,
             .shaderLibraryUnavailable,
             .shaderCompilationFailed,
             .missingShaderFunction,
             .pipelineCreationFailed,
             .gpuExecutionTimeout,
             .gpuStillBusy,
             .gpuExecutionFailed:
            return true
        case .ioFailed, .invalidSafetensors, .missingTensor, .shapeMismatch, .invalidInput, .unusableVoiceSample:
            return false
        }
    }

    // MARK: - Internal Helpers

    @concurrent private static func finalizeAndPublishStagedWAV(
        item: PreparedSynthesisItem,
        writer: IncrementalPCM16WAVFileWriter,
        limiterMetrics: PCM16StreamLimiter.Metrics,
        totalFramesWritten: Int64,
        seamFrameOffsets: [Int],
        emittedChunkCount: Int,
        sampleRate: Int,
        synthResult: Metal4Qwen3Synthesizer.SynthesisResult,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress,
        telemetryTerminalGate: NativeTelemetryTerminalGate,
        allocatorStages: AllocatorStageTracker,
        signpostCorrelation: Metal4RuntimeSignposts.Correlation
    ) async throws -> GenerationResult {
        await item.telemetry.telemetrySampler?.captureBoundary("before_final_wav")
        let finalWriteSignpostID = Metal4RuntimeSignposts.signposter.makeSignpostID()
        let finalWriteSignpost = Metal4RuntimeSignposts.signposter.beginInterval(
            "Native Final WAV Finish",
            id: finalWriteSignpostID,
            "runID=\(signpostCorrelation.runID, privacy: .public) generationID=\(signpostCorrelation.generationID, privacy: .public) takeIndex=\(signpostCorrelation.takeIndex, privacy: .public) cell=\(signpostCorrelation.cell, privacy: .public)"
        )
        var finalWriteSignpostClosed = false
        func closeFinalWriteSignpost() {
            guard !finalWriteSignpostClosed else { return }
            finalWriteSignpostClosed = true
            Metal4RuntimeSignposts.signposter.endInterval(
                "Native Final WAV Finish",
                finalWriteSignpost,
                "runID=\(signpostCorrelation.runID, privacy: .public) generationID=\(signpostCorrelation.generationID, privacy: .public) takeIndex=\(signpostCorrelation.takeIndex, privacy: .public) cell=\(signpostCorrelation.cell, privacy: .public)"
            )
        }
        defer { closeFinalWriteSignpost() }
        let stagingURL = try writer.finishStaging()
        guard StreamingExecutionContext.isReadableWAV(at: stagingURL) else {
            throw MLXTTSEngineError.generationFailed(
                "The staged Metal 4 WAV could not be reopened for verification."
            )
        }
        try cancellationIngress.checkCancellation()
        if synthResult.finishReason == .cancelled {
            throw CancellationError()
        }
        guard synthResult.finishReason == .endOfSequence else {
            throw NativeRuntimeError.maximumTokenLimit()
        }

        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        let parity = item.telemetry.observations?.parityNotes(
            result: synthResult, mode: item.synthesisRequest.mode, stagingURL: stagingURL
        )
        #endif

        // Article 50 fail-closed marking contract (matches GenerationOutputAdapter):
        // when marking is required, missing/corrupt weights or GPU failures must
        // fail closed through `publicationMarkingError`, never silently emit an
        // unmarked WAV. Cancellation stays CancellationError (B-08).
        let markingEnabled = item.markingConfiguration != nil
            && AudioMarkingPolicy.resolvedEnabled()

        let audioQC = try await StreamingExecutionContext.judgePublication(
            stagingURL: stagingURL,
            marks: markingEnabled,
            mark: {
                do {
                    try cancellationIngress.checkCancellation()
                    guard let config = item.markingConfiguration else { return }
                    await item.telemetry.telemetrySampler?.captureBoundary("before_marking")
                    NativeMemoryPolicyResolver.clearAllocatorCache()
                    allocatorStages.record("before_marking")
                    do {
                        let markingSignpostID = Metal4RuntimeSignposts.signposter.makeSignpostID()
                        let markingSignpost = Metal4RuntimeSignposts.signposter.beginInterval(
                            "Native Final WAV Marking",
                            id: markingSignpostID,
                            "runID=\(signpostCorrelation.runID, privacy: .public) generationID=\(signpostCorrelation.generationID, privacy: .public) takeIndex=\(signpostCorrelation.takeIndex, privacy: .public) cell=\(signpostCorrelation.cell, privacy: .public)"
                        )
                        defer {
                            Metal4RuntimeSignposts.signposter.endInterval(
                                "Native Final WAV Marking",
                                markingSignpost,
                                "runID=\(signpostCorrelation.runID, privacy: .public) generationID=\(signpostCorrelation.generationID, privacy: .public) takeIndex=\(signpostCorrelation.takeIndex, privacy: .public) cell=\(signpostCorrelation.cell, privacy: .public)"
                            )
                        }
                        try await AudioPublicationMarker.markWithActor(
                            at: stagingURL, configuration: config,
                            checkCancellation: { try cancellationIngress.checkCancellation() }
                        ) { rawPCM in
                            try await actor.markPCM(
                                rawPCM, weightsURL: config.weightsURL,
                                bufferObserver: AllocatorStageTracker.bufferObserver([allocatorStages], marking: true)
                            )
                        }
                    }
                    NativeMemoryPolicyResolver.clearAllocatorCache()
                    allocatorStages.record("after_marking")
                    await item.telemetry.telemetrySampler?.captureBoundary("after_marking")
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw StreamingExecutionContext.publicationMarkingError(error)
                }
            },
            judge: { unmarkedSilence in
                await item.telemetry.telemetrySampler?.captureBoundary("before_audio_qc")
                return try StreamingExecutionContext.makePersistedWAVAudioQCReport(
                    at: stagingURL,
                    preWriteMetrics: limiterMetrics,
                    unmarkedSilenceMetrics: unmarkedSilence,
                    expectedPauseCount: PersistedWAVAudioQCAnalyzer.expectedPauseCount(in: item.spokenText),
                    chunkQC: nil,
                    expectedSampleRate: sampleRate,
                    expectedChannelCount: 1,
                    expectedFrameCount: Int(totalFramesWritten),
                    speakingRateText: item.spokenText,
                    seamFrameOffsets: seamFrameOffsets
                )
            }
        )
        await item.telemetry.telemetrySampler?.captureBoundary("after_audio_qc")

        guard audioQC.verdict != .fail else {
            item.telemetry.observations?.rejected(
                audioQC, stagedURL: stagingURL, directory: item.telemetry.diagnosticAppSupportBox?.url,
                generationID: item.generationID
            )
            throw StreamingExecutionContext.finalAudioQCRejectionError(flags: audioQC.flags)
        }

        let publishedWAVDigest = try? SamplingTakeEvidence.sha256FileDigest(at: stagingURL)
        // B-08: final cancellation barrier immediately before atomic publication.
        try cancellationIngress.checkCancellation()
        try writer.publish()
        closeFinalWriteSignpost()
        allocatorStages.record("after_final_write")
        await item.telemetry.telemetrySampler?.captureBoundary("after_final_wav")
        await item.telemetry.telemetryRecorder?.mark(stage: .streamCompleted)
        allocatorStages.record("after_stream")

        let durationSeconds = Double(totalFramesWritten) / Double(sampleRate)
        let usedStreaming = item.synthesisRequest.streaming
        let finishReason: GenerationFinishReason
        switch synthResult.finishReason {
        case .endOfSequence:
            finishReason = .eos
        case .maximumTokens:
            finishReason = .maxTokens
        case .cancelled:
            throw CancellationError()
        }

        let telemetryMetadata = Self.makeSuccessTelemetryMetadata(
            prefillMilliseconds: synthResult.prefillMilliseconds,
            decodeMilliseconds: synthResult.decodeMilliseconds,
            mimiMilliseconds: synthResult.mimiMilliseconds,
            totalMilliseconds: synthResult.totalMilliseconds,
            generatedCodeCount: synthResult.codes.count,
            finishReason: finishReason,
            eosSuppressionFrames: item.samplingConfiguration.eosSuppressionFrames,
            eosSuppressionStartFrame: synthResult.eosSuppressionStartFrame
        )
        let timingsMS = telemetryMetadata.timingsMS

        var stringFlags: [String: String] = [
            "inference_backend": NativeInferenceBackend.metal4.rawValue,
            "generation_end_reason": telemetryMetadata.endReasonNote,
            "sampling_effective_seed": String(item.samplingConfiguration.effectiveSeed),
            "sampling_algorithm_version": String(item.samplingConfiguration.algorithmVersion),
            "sampling_talker_top_k": String(item.samplingConfiguration.talker.topK),
            "sampling_subtalker_top_k": String(item.samplingConfiguration.subtalker.topK),
        ]
        stringFlags.merge(Self.makeRequestReceiptStringFlags(from: item.requestReceipt)) { _, receipt in receipt }
        if let promptDigest = item.telemetry.resolvedPromptAssemblyDigest {
            stringFlags["resolved_prompt_assembly_digest"] = promptDigest
        }
        var booleanFlags: [String: Bool] = [
            "generation_ended_by_eos": finishReason == .eos,
            "generation_hit_token_cap": finishReason == .maxTokens,
            "metal4_native_backend": true,
        ]
        if let cacheHit = item.telemetry.clonePromptCacheHit {
            booleanFlags["clone_prompt_memory_hit"] = cacheHit
            booleanFlags["clone_prompt_built"] = !cacheHit
        }

        let decoderHistoryMode: String?
        let decoderHistoryVersion: Int?
        if case .voiceClone(let prompt) = item.synthesisRequest.mode {
            let primed = item.synthesisRequest.primeCloneDecoder && prompt.refFrameCount > 0
            decoderHistoryMode = primed ? "reference_primed" : "generated_only"
            decoderHistoryVersion = 1
            stringFlags["clone_decoder_history_mode"] = decoderHistoryMode
            stringFlags["clone_decoder_history_version"] = "1"
            booleanFlags["clone_decoder_primed"] = primed
        } else {
            decoderHistoryMode = nil
            decoderHistoryVersion = nil
        }

        await item.telemetry.telemetrySampler?.captureBoundary("post_generation")
        if item.telemetry.memoryPolicy.clearCacheAfterGeneration {
            NativeMemoryPolicyResolver.clearAllocatorCache()
            allocatorStages.record("after_generation_trim")
        }
        await item.telemetry.telemetrySampler?.captureBoundary("terminal_success")
        let stageMarks = await item.telemetry.stageMarks()
        let (summary, rawSamples) = await Self.stopTelemetrySampler(
            item.telemetry.telemetrySampler,
            stageMarks: stageMarks
        )

        var successNotes = telemetryMetadata.baseSuccessNotes
        successNotes.merge(allocatorStages.deviceLimits) { _, actual in actual }
        #if VOCELLO_INTERNAL_DIAGNOSTICS && (!os(iOS) || QVOICE_DEVICE_DIAGNOSTICS)
        if let parity { successNotes.merge(parity) { _, new in new } }
        #endif
        if let wavDigest = publishedWAVDigest {
            let evidence = SamplingTakeEvidence(
                algorithmVersion: item.samplingConfiguration.algorithmVersion,
                plannedSeed: item.request.seed ?? item.samplingConfiguration.effectiveSeed,
                observedSeed: item.samplingConfiguration.effectiveSeed,
                seedSource: item.request.seed == nil ? .generated : .requested,
                wavDigest: wavDigest
            )
            if let packaged = try? evidence.packagedTelemetryNotes() {
                successNotes.merge(packaged) { _, new in new }
            } else {
                successNotes.merge(evidence.telemetryNotes) { _, new in new }
            }
        }
        let qualityReport = GenerationQualityReportProducer.fastReport(
            generationID: item.generationID,
            finishReason: finishReason,
            hitTokenCap: finishReason == .maxTokens,
            audioQC: audioQC,
            wavDigest: publishedWAVDigest,
            usedStreaming: usedStreaming,
            // Fast QC checks stream production even when the CLI suppresses preview PCM.
            chunkCount: emittedChunkCount,
            audioChannel: nil
        )
        successNotes.merge(
            GenerationQualityReportProducer.telemetryNotes(for: qualityReport)
        ) { _, new in new }

        let derivedMetrics: [String: Double]? = item.telemetry.telemetryRecorder != nil
            ? Self.computeDerivedMetrics(
                audioSeconds: durationSeconds,
                stageMarks: stageMarks,
                synthResult: synthResult
            )
            : nil

        await writeEngineTelemetryRecord(
            for: item,
            summary: summary,
            stageMarks: stageMarks,
            usedStreaming: usedStreaming,
            finishReason: finishReason.rawValue,
            counters: ["codecFrames": synthResult.codes.count],
            notes: successNotes,
            timingsMS: timingsMS,
            derivedMetrics: derivedMetrics,
            audioQC: audioQC,
            mlxMemoryByStage: allocatorStages.snapshot(),
            rawSamples: NativeTelemetryMode.current().persistsRawSamples ? rawSamples : nil,
            terminalGate: telemetryTerminalGate
        )

        return GenerationResult(
            audioPath: item.request.outputPath,
            durationSeconds: durationSeconds,
            streamSessionDirectory: nil,
            usedStreaming: usedStreaming,
            finishReason: finishReason,
            diagnosticTimingsMS: timingsMS,
            diagnosticBooleanFlags: booleanFlags,
            diagnosticStringFlags: stringFlags,
            telemetrySummary: summary,
            audioQC: audioQC,
            completionReceipt: GenerationCompletionReceipt(
                request: item.requestReceipt,
                outputWAVDigest: publishedWAVDigest,
                durationSeconds: durationSeconds,
                finishReason: finishReason,
                usedStreaming: usedStreaming,
                decoderHistoryMode: decoderHistoryMode,
                decoderHistoryVersion: decoderHistoryVersion
            )
        )
    }

    @concurrent static func writePreparationFailureTelemetry(
        request: GenerationRequest,
        generationID: UUID,
        samplingConfiguration: VocelloQwen3SamplingConfiguration,
        warmState: EngineWarmState,
        retryAttempt: Int,
        operationGeneration: UInt64,
        telemetryRecorder: NativeTelemetryRecorder?,
        telemetrySampler: NativeTelemetrySampler?,
        telemetryTerminalPolicy: NativeTelemetryTerminalPolicy,
        diagnosticAppSupportBox: DiagnosticAppSupportBox?,
        error: Error,
        isCancelled: Bool,
        superseded: Bool = false
    ) async {
        let reason: GenerationTerminalReason = superseded ? .superseded
            : (isCancelled ? .cancelled : NativeGenerationTerminalClassifier.reason(for: error))
        await telemetrySampler?.captureBoundary(
            reason == .failed ? "preparation_failed" : NativeTelemetryTerminalBoundary.name(for: reason)
        )
        let stageMarks = await telemetryRecorder?.metal4TerminalSnapshot() ?? []
        let (summary, rawSamples) = await Self.stopTelemetrySampler(
            telemetrySampler,
            stageMarks: stageMarks
        )
        let workPlan = NativeTelemetryWorkPlan(
            mode: NativeTelemetryMode.current(),
            recorderPresent: telemetryRecorder != nil,
            sampleIntervalAvailable: telemetrySampler != nil
        )
        let effectiveError: Error = isCancelled ? CancellationError() : error
        guard workPlan.writesSink,
              let appSupportDirectory = diagnosticAppSupportBox?.url,
              NativeGenerationTerminalClassifier.shouldPublish(
                  error: effectiveError,
                  policy: telemetryTerminalPolicy
              ) else {
            return
        }
        let failure = reason == .failed ? GenerationTelemetryPrivacy.failureNotes(message: error.localizedDescription) : [:]
        var failureNotes = failure.merging(
            BenchRunContext.telemetryNotes(intendedWarmState: warmState.rawValue)
        ) { current, _ in current }
        failureNotes["inferenceBackend"] = NativeInferenceBackend.metal4.rawValue
        failureNotes.merge(measurementNotes) { _, value in value }
        failureNotes["samplingVariation"] = Qwen3SamplingVariation.expressive.rawValue
        failureNotes["samplingAlgorithmVersion"] = String(samplingConfiguration.algorithmVersion)
        failureNotes["samplingSeed"] = String(samplingConfiguration.effectiveSeed)
        failureNotes["samplingSeedSource"] = request.seed == nil ? "generated" : "requested"
        let requestReceipt = GenerationAttemptEvidence(warmState: warmState).failureReceipt(
            request: request,
            generationID: generationID,
            samplingConfiguration: samplingConfiguration,
            retryAttempt: retryAttempt,
            operationGeneration: operationGeneration
        )
        let record = GenerationTelemetryRecord(
            generationID: generationID.uuidString,
            layer: .engine,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            mode: request.modeIdentifier,
            modelID: request.modelID,
            warmState: warmState,
            usedStreaming: request.shouldStream,
            finishReason: reason.rawValue,
            stageMarks: stageMarks,
            summary: summary,
            thermalState: summary.thermalState,
            timingsMS: [:],
            counters: [:],
            notes: failureNotes,
            requestReceipt: requestReceipt
        )
        await GenerationTelemetryJSONLSink.shared.write(
            record: record,
            appSupportDirectory: appSupportDirectory,
            subdirectory: "engine"
        )
        if NativeTelemetryMode.current().persistsRawSamples, !rawSamples.isEmpty {
            await GenerationTelemetryJSONLSink.shared.writeRawSamples(
                rawSamples,
                generationID: generationID.uuidString,
                appSupportDirectory: appSupportDirectory,
                subdirectory: "engine"
            )
        }
    }

    static func makeStreamingChunk(
        generationID: UUID,
        requestID: Int,
        mode: String,
        spokenText: String,
        sampleRate: Int,
        frameOffset: Int64,
        totalFramesWritten: Int64,
        pcmSamples: [Int16],
        scratchBuffer: PCM16ScratchBuffer,
        chunkSequence: UInt64,
        itemStreams: Bool,
        suppressesPreview: Bool
    ) -> GenerationChunk? {
        guard itemStreams else { return nil }
        let chunkDuration = Double(pcmSamples.count) / Double(sampleRate)
        let cumulative = Double(totalFramesWritten) / Double(sampleRate)
        let previewAudio: StreamingAudioChunk? = suppressesPreview
            ? nil
            : StreamingAudioChunk(
                generationID: generationID,
                requestID: requestID,
                sampleRate: sampleRate,
                frameOffset: frameOffset,
                frameCount: pcmSamples.count,
                pcm16LE: scratchBuffer.pcm16LittleEndianData(from: pcmSamples),
                isFinal: false
            )
        return GenerationChunk(
            generationID: generationID,
            requestID: requestID,
            mode: mode,
            title: String(spokenText.prefix(40)),
            chunkPath: nil,
            isFinal: false,
            chunkDurationSeconds: chunkDuration,
            cumulativeDurationSeconds: cumulative,
            streamSessionDirectory: nil,
            previewAudio: previewAudio,
            chunkSequence: chunkSequence
        )
    }

    /// Follows the last chunk with audio. Marking and checking the file take seconds on a slow
    /// device, and a live preview that keeps audio back has to know that no more will come.
    static func makeStreamEnd(
        for item: PreparedSynthesisItem, frames: Int64, sampleRate: Int
    ) -> GenerationChunk {
        GenerationChunk(
            generationID: item.generationID,
            requestID: item.requestID,
            mode: item.request.mode.rawValue,
            title: String(item.spokenText.prefix(40)),
            chunkPath: nil,
            isFinal: true,
            chunkDurationSeconds: 0,
            cumulativeDurationSeconds: Double(frames) / Double(sampleRate),
            streamSessionDirectory: nil
        )
    }

    struct SuccessTelemetryMetadata: Equatable, Sendable {
        let timingsMS: [String: Int]
        let endReasonNote: String
        let baseSuccessNotes: [String: String]
    }

    static func makeSuccessTelemetryMetadata(
        prefillMilliseconds: Double,
        decodeMilliseconds: Double,
        mimiMilliseconds: Double,
        totalMilliseconds: Double,
        generatedCodeCount: Int,
        finishReason: GenerationFinishReason,
        eosSuppressionFrames: Int?,
        eosSuppressionStartFrame: Int?
    ) -> SuccessTelemetryMetadata {
        var timingsMS: [String: Int] = [
            "metal4_prefill_ms": Int(prefillMilliseconds.rounded()),
            "metal4_decode_ms": Int(decodeMilliseconds.rounded()),
            "metal4_mimi_ms": Int(mimiMilliseconds.rounded()),
            "metal4_total_ms": Int(totalMilliseconds.rounded()),
            "qwen_generated_code_count": generatedCodeCount,
        ]
        if let eosSuppressionFrames {
            timingsMS["talker_eos_suppression_frames"] = eosSuppressionFrames
            if let eosSuppressionStartFrame {
                timingsMS["talker_eos_suppression_start_frame"] = eosSuppressionStartFrame
            }
        }
        let endReasonNote = finishReason == .eos ? "eos" : "token_cap"
        let baseSuccessNotes: [String: String] = [
            "inferenceBackend": NativeInferenceBackend.metal4.rawValue,
            "generation_end_reason": endReasonNote,
            "outputReadableWAV": "true",
            "outputAtomicallyPublished": "true",
        ]
        return SuccessTelemetryMetadata(
            timingsMS: timingsMS,
            endReasonNote: endReasonNote,
            baseSuccessNotes: baseSuccessNotes
        )
    }

    private static func computeDerivedMetrics(
        audioSeconds: Double,
        stageMarks: [NativeTelemetryStageMark],
        synthResult: Metal4Qwen3Synthesizer.SynthesisResult
    ) -> [String: Double] {
        var metrics: [String: Double] = ["audioSeconds": audioSeconds]
        let decodeWallSeconds = max(0, synthResult.decodeMilliseconds / 1_000.0)
        if decodeWallSeconds > 0 {
            metrics["decodeWallSeconds"] = decodeWallSeconds
            metrics["audioSecondsPerWallSecond"] = audioSeconds / decodeWallSeconds
        }
        let requestWallSeconds = GenerationOutputAdapter.requestWallSeconds(stageMarks: stageMarks)
            ?? max(0, synthResult.totalMilliseconds / 1_000.0)
        if requestWallSeconds > 0 {
            metrics["requestWallSeconds"] = requestWallSeconds
            if audioSeconds > 0 {
                metrics["realTimeFactor"] = requestWallSeconds / audioSeconds
            }
        }
        let generatedTokens = Double(synthResult.codes.count)
        metrics["generatedTokenCount"] = generatedTokens
        if decodeWallSeconds > 0 {
            metrics["tokensPerSecond"] = generatedTokens / decodeWallSeconds
        }
        return metrics
    }

    @concurrent private static func stopTelemetrySampler(
        _ sampler: NativeTelemetrySampler?,
        stageMarks: [NativeTelemetryStageMark]
    ) async -> (TelemetrySummary, [TelemetrySample]) {
        guard let sampler else {
            return (TelemetrySummary.empty(stageMarks: stageMarks), [])
        }
        let result = await sampler.stop(stageMarks: stageMarks)
        return (result.summary, result.samples)
    }

    @concurrent private static func writeFailureTelemetry(
        for item: PreparedSynthesisItem,
        error: Error,
        isCancelled: Bool = false,
        superseded: Bool = false,
        usedStreaming: Bool,
        counters: [String: Int],
        terminalGate: NativeTelemetryTerminalGate,
        allocatorStages: AllocatorStageTracker
    ) async {
        let reason: GenerationTerminalReason = superseded ? .superseded
            : (isCancelled ? .cancelled : NativeGenerationTerminalClassifier.reason(for: error))
        await item.telemetry.telemetrySampler?.captureBoundary(
            NativeTelemetryTerminalBoundary.name(for: reason)
        )
        let stageMarks = await item.telemetry.stageMarks()
        let (summary, rawSamples) = await Self.stopTelemetrySampler(
            item.telemetry.telemetrySampler,
            stageMarks: stageMarks
        )
        let effectiveError: Error = isCancelled ? CancellationError() : error
        guard NativeGenerationTerminalClassifier.shouldPublish(
            error: effectiveError,
            policy: item.telemetry.telemetryTerminalPolicy
        ) else { return }
        var failureNotes = item.telemetry.workPlan.writesSink && reason == .failed
            ? GenerationTelemetryPrivacy.failureNotes(message: error.localizedDescription)
            : [:]
        failureNotes.merge(allocatorStages.deviceLimits) { _, actual in actual }
        failureNotes["inferenceBackend"] = NativeInferenceBackend.metal4.rawValue
        if reason == .failed, let runtimeError = error as? NativeRuntimeError {
            failureNotes.merge(runtimeError.telemetryNotes) { current, _ in current }
        }
        await writeEngineTelemetryRecord(
            for: item,
            summary: summary,
            stageMarks: stageMarks,
            usedStreaming: usedStreaming,
            finishReason: reason.rawValue,
            counters: counters,
            notes: failureNotes,
            timingsMS: [:],
            derivedMetrics: nil,
            audioQC: item.telemetry.observations?.rejection,
            mlxMemoryByStage: allocatorStages.snapshot(),
            rawSamples: NativeTelemetryMode.current().persistsRawSamples ? rawSamples : nil,
            terminalGate: terminalGate
        )
    }

    static func makeRequestReceiptStringFlags(
        from requestReceipt: GenerationRequestReceipt
    ) -> [String: String] {
        var flags: [String: String] = [
            "request_receipt_schema_version": String(requestReceipt.schemaVersion),
        ]
        if let language = requestReceipt.instructionLanguage {
            flags["delivery_instruction_language"] = language
        }
        if let language = requestReceipt.modelFacingInstructionLanguage {
            flags["request_receipt_model_facing_instruction_language"] = language
        }
        if let digest = requestReceipt.instructionDigest {
            flags["delivery_instruction_digest"] = digest
        }
        if let deliveryID = requestReceipt.deliveryID {
            flags["delivery_instruction_cell_id"] = deliveryID
        }
        if let value = requestReceipt.storedLanguageSelection {
            flags["request_receipt_stored_language_selection"] = value
        }
        if let value = requestReceipt.detectedTargetLanguage {
            flags["request_receipt_detected_target_language"] = value
        }
        if let value = requestReceipt.finalModelLanguage {
            flags["request_receipt_final_model_language"] = value
        }
        if let value = requestReceipt.languageTokenMode {
            flags["request_receipt_language_token_mode"] = value
        }
        if let value = requestReceipt.conditioningMode {
            flags["request_receipt_conditioning_mode"] = value
        }
        if let value = requestReceipt.normalizedTargetTextDigest {
            flags["request_receipt_target_text_digest"] = value
        }
        if let value = requestReceipt.normalizedTargetTextCharacters {
            flags["request_receipt_target_text_characters"] = String(value)
        }
        if let value = requestReceipt.modelArtifactVersion {
            flags["request_receipt_model_artifact_version"] = value
        }
        if let value = requestReceipt.modelIntegrityManifestDigest {
            flags["request_receipt_model_integrity_manifest_digest"] = value
        }
        if let value = requestReceipt.speechTokenizerDigest {
            flags["request_receipt_speech_tokenizer_digest"] = value
        }
        if let value = requestReceipt.referenceTranscriptLanguage {
            flags["request_receipt_reference_transcript_language"] = value
        }
        if let value = requestReceipt.referenceTranscriptDigest {
            flags["request_receipt_reference_transcript_digest"] = value
        }
        if let value = requestReceipt.referenceTranscriptCharacters {
            flags["request_receipt_reference_transcript_characters"] = String(value)
        }
        if let value = requestReceipt.referenceAudioDigest {
            flags["request_receipt_reference_audio_digest"] = value
        }
        return flags
    }

    static func makeTierTelemetryNotes(
        request: GenerationRequest,
        spokenText: String,
        samplingConfiguration: VocelloQwen3SamplingConfiguration,
        memoryPolicy: NativeMemoryPolicy,
        summary: TelemetrySummary,
        resolvedPromptAssemblyDigest: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        simulatedProcessLimitBytes: UInt64? = IOSMemorySnapshot.simulatedProcessLimitBytes,
        hostMemoryEmulation: NativeHostMemoryEmulation? = NativeHostMemoryEmulation.current
    ) -> [String: String] {
        var tierNotes: [String: String] = [
            "deviceClass": NativeMemoryPolicyResolver.deviceClass().rawValue,
            "deviceClassForced": NativeDeviceClassGate.resolvedTierIsDiagnostic ? "true" : "false",
            "promptChars": String(request.text.count),
            "promptDigest": SHA256.hash(data: Data(request.text.utf8))
                .map { unsafe String(format: "%02x", $0) }.joined(),
            "languageHint": GenerationSemantics.qwenLanguageHint(
                for: request,
                textOverride: spokenText
            ),
            "samplingVariation": Qwen3SamplingVariation.expressive.rawValue,
            "samplingAlgorithmVersion": String(samplingConfiguration.algorithmVersion),
            "samplingSeed": String(samplingConfiguration.effectiveSeed),
            "samplingSeedSource": request.seed == nil ? "generated" : "requested",
            "samplingTalkerTopK": String(samplingConfiguration.talker.topK),
            "samplingSubtalkerTopK": String(samplingConfiguration.subtalker.topK),
        ]
        if let deliveryInstruction = request.payload.deliveryInstructionText,
           !deliveryInstruction.isEmpty {
            tierNotes["instructChars"] = String(deliveryInstruction.count)
            tierNotes["instructDigest"] = SHA256.hash(data: Data(deliveryInstruction.utf8))
                .map { unsafe String(format: "%02x", $0) }.joined()
        }
        if let spokenTextPlan = try? SpokenTextPlanner.plan(originalText: request.text),
           spokenTextPlan.transformationCount > 0 {
            tierNotes["spokenTextTransformations"] = String(spokenTextPlan.transformationCount)
            tierNotes["spokenTextDigest"] = spokenTextPlan.spokenTextDigest
        }
        if let seedPolicy = BenchSeedPolicy.activePolicy {
            tierNotes["samplingSeedPolicy"] = seedPolicy
        }
        if let resolvedPromptAssemblyDigest {
            tierNotes["resolvedPromptAssemblyDigest"] = resolvedPromptAssemblyDigest
        }
        if let simLimit = simulatedProcessLimitBytes {
            tierNotes["simulatedProcessLimitMB"] = String(simLimit / 1_048_576)
            #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
            if let profile = RuntimeDebugGate.value(
                for: "QVOICE_IOS_MEMORY_PROFILE",
                environment: environment
            ) {
                tierNotes["memoryProfile"] = profile
            }
            #endif
        }
        if let emulation = hostMemoryEmulation {
            tierNotes["simulatedPhysicalMemoryMB"] = String(emulation.physicalMemoryMB)
            tierNotes["simulatedMetalWorkingSetMB"] = String(emulation.metalWorkingSetMB)
        }
        #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
        if let delivery = RuntimeDebugGate.observabilityValue(
            for: "QWENVOICE_BENCH_DELIVERY",
            environment: environment
        ), !delivery.isEmpty {
            tierNotes["delivery"] = delivery
        }
        #endif
        let policyNotes = NativeMemoryPolicyResolver.currentPolicyNotes(for: memoryPolicy)
        tierNotes.merge(policyNotes) { _, policy in policy }
        if let worstBand = GenerationMemoryMetrics.worstPressureBand(for: summary) {
            tierNotes["memoryPressureBandWorst"] = worstBand.rawValue
        }
        switch request.payload {
        case .design(let voiceDescription, let deliveryStyle):
            let desc = voiceDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !desc.isEmpty { tierNotes["voiceDescriptionChars"] = String(desc.count) }
            if let d = deliveryStyle?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                tierNotes["deliveryInstructionChars"] = String(d.count)
            }
        case .custom(let speakerID, let deliveryStyle):
            let speaker = speakerID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !speaker.isEmpty { tierNotes["customSpeakerID"] = speaker }
            if let d = deliveryStyle?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
                tierNotes["deliveryInstructionChars"] = String(d.count)
            }
        case .clone:
            break
        }
        return tierNotes
    }

    static func makeChunkTelemetry(
        chunkIndex: Int,
        clock: NativeTelemetryClock
    ) -> GenerationChunkTelemetry {
        let (arrivalMS, arrivalNS) = clock.now()
        return GenerationChunkTelemetry(
            chunkIndex: chunkIndex,
            arrivalMS: max(0, arrivalMS),
            arrivalNS: arrivalNS,
            talkerForwardMS: nil,
            codePredictorMS: nil,
            audioDecoderMS: nil,
            streamStepEvalMS: nil,
            streamStepEvalEnqueueMS: nil,
            streamStepEvalWaitMS: nil,
            streamStepEOSReadMS: nil,
            audioChunkEvalMS: nil
        )
    }

    static let measurementNotes = [
        "startupMeasurementVersion": "3", "streamDeliveryMeasurement": "metal4-published-v2",
        "metal4AllocationMeasurement": "runtime-buffer-events-v1",
        "chunkComponentMeasurement": "unavailable"
    ]

    @concurrent private static func writeEngineTelemetryRecord(
        for item: PreparedSynthesisItem,
        summary: TelemetrySummary,
        stageMarks: [NativeTelemetryStageMark],
        usedStreaming: Bool,
        finishReason: String?,
        counters: [String: Int],
        notes: [String: String],
        timingsMS: [String: Int],
        derivedMetrics: [String: Double]?,
        audioQC: AudioQCReport?,
        mlxMemoryByStage: [String: NativeMLXMemorySnapshot]?,
        rawSamples: [TelemetrySample]?,
        terminalGate: NativeTelemetryTerminalGate
    ) async {
        guard item.telemetry.workPlan.writesSink else { return }
        guard let appSupportDirectory = item.telemetry.diagnosticAppSupportBox?.url else { return }
        guard await terminalGate.claim() else { return }
        let tierNotes = Self.makeTierTelemetryNotes(
            request: item.request,
            spokenText: item.spokenText,
            samplingConfiguration: item.samplingConfiguration,
            memoryPolicy: item.telemetry.memoryPolicy,
            summary: summary,
            resolvedPromptAssemblyDigest: item.telemetry.resolvedPromptAssemblyDigest
        )
        let timeline = item.telemetry.observations?.timeline
        let evidence = item.telemetry.observations?.persist(directory: appSupportDirectory, generationID: item.generationID)
        var recordCounters = counters
        if recordCounters["codecFrames"] == nil, evidence?["codecTraceStatus"] == "complete",
           let total = evidence?["codecTraceFrameCount"].flatMap(Int.init) {
            recordCounters["codecFrames"] = total
        }
        recordCounters["chunkCount"] = timeline?.count ?? 0
        recordCounters["chunkEventCount"] = item.telemetry.observations?.eventCount ?? 0
        recordCounters["firstStreamEventMS"] = item.telemetry.observations?.firstEventMS
        var notesWithTier = tierNotes
            .merging(notes) { _, caller in caller }
            .merging(evidence ?? [:]) { _, value in value }
            .merging(measurementNotes) { _, value in value }
            .merging(GenerationPreparationReceipt.metal4Loaded(requested: .modelLoad).telemetryNotes) { _, value in value }
            .merging(currentTaskQOSNotes()) { current, _ in current }
            .merging(currentProcessSchedulingNotes()) { current, _ in current }
            .merging(BenchRunContext.telemetryNotes(intendedWarmState: item.telemetry.warmState.rawValue)) { current, _ in current }

        if let uptime = item.telemetry.observations?.firstEventUptimeNS {
            notesWithTier["firstStreamEventUptimeNS"] = String(uptime)
        }
        var record = GenerationTelemetryRecord(
            generationID: item.generationID.uuidString,
            layer: .engine,
            recordedAt: ISO8601DateFormatter().string(from: Date()),
            mode: item.request.modeIdentifier,
            modelID: item.request.modelID,
            warmState: item.telemetry.warmState,
            usedStreaming: usedStreaming,
            finishReason: finishReason,
            stageMarks: stageMarks,
            summary: summary,
            thermalState: summary.thermalState,
            timingsMS: timingsMS,
            counters: recordCounters,
            notes: notesWithTier,
            derivedMetrics: derivedMetrics,
            mlxMemoryByStage: mlxMemoryByStage,
            chunkTimeline: timeline,
            audioQC: audioQC,
            modelRuntimeIdentity: item.telemetry.modelRuntimeIdentity,
            streamingTelemetryV9: nil,
            requestReceipt: item.requestReceipt,
            engineIntrospection: nil
        )
        if let measured = item.telemetry.observations?.timing?.snapshot(), measured.attempted > 0 {
            record.metal4SubmissionProfile = measured
        }
        await GenerationTelemetryJSONLSink.shared.write(
            record: record,
            appSupportDirectory: appSupportDirectory,
            subdirectory: "engine"
        )
        if let rawSamples, !rawSamples.isEmpty {
            await GenerationTelemetryJSONLSink.shared.writeRawSamples(
                rawSamples,
                generationID: item.generationID.uuidString,
                appSupportDirectory: appSupportDirectory,
                subdirectory: "engine"
            )
        }
    }

    static func makeModelRuntimeIdentity(
        for descriptor: ModelAssetDescriptor,
        modelDirectory: URL,
        capabilityProfile: NativeLoadCapabilityProfile,
        request: GenerationRequest? = nil,
        referenceAudioDigest: String? = nil
    ) -> ModelRuntimeIdentity {
        let model = descriptor.model
        let variant = model.variants.first(where: {
            $0.folder == model.folder
                && $0.huggingFaceRepo == model.huggingFaceRepo
                && $0.huggingFaceRevision == model.huggingFaceRevision
                && $0.artifactVersion == model.artifactVersion
        })
        let manifestURL = modelDirectory.appendingPathComponent(
            ModelAssetIntegrityManifest.filename,
            isDirectory: false
        )
        let manifestData = try? Data(contentsOf: manifestURL, options: .mappedIfSafe)
        let integrityManifestDigest = manifestData.map { data in
            SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined()
        }
        let speechTokenizerDigest = manifestData.flatMap { data in
            (try? JSONDecoder().decode(ModelAssetIntegrityManifest.self, from: data))?
                .files
                .first(where: { $0.path == "speech_tokenizer/model.safetensors" })?
                .sha256
        }
        let configObject: [String: Any] = {
            let configURL = modelDirectory.appendingPathComponent("config.json", isDirectory: false)
            guard let data = try? Data(contentsOf: configURL),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return [:]
            }
            return object
        }()
        let quantizationTier = Qwen3TTSRuntimeProfile.quantizationTier(
            descriptor: model,
            config: configObject
        )
        let quantization = MLXModelLoadCoordinator.telemetryQuantization(for: quantizationTier)
        let fixtureDigest: String? = {
            guard let request else { return nil }
            switch request.payload {
            case .custom:
                return nil
            case .design(let voiceDescription, _):
                return SHA256.hash(data: Data(voiceDescription.utf8))
                    .map { unsafe String(format: "%02x", $0) }.joined()
            case .clone(let reference):
                if let referenceAudioDigest {
                    return referenceAudioDigest
                }
                guard let data = try? Data(
                    contentsOf: URL(fileURLWithPath: reference.audioPath),
                    options: .mappedIfSafe
                ) else {
                    return nil
                }
                return SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined()
            }
        }()
        return ModelRuntimeIdentity(
            resolvedModelID: descriptor.id,
            modelVariant: variant?.id,
            modelRepository: model.huggingFaceRepo,
            huggingFaceRevision: model.huggingFaceRevision,
            artifactVersion: model.artifactVersion.isEmpty ? nil : model.artifactVersion,
            quantization: quantization,
            integrityManifestDigest: integrityManifestDigest,
            speechTokenizerDigest: speechTokenizerDigest,
            runtimeProfileSignature: Metal4SpeechEngineActor.engineName,
            nativeLoadCapabilityProfile: capabilityProfile.rawValue,
            fixtureDigest: fixtureDigest
        )
    }

    private static func loadCanonicalMono24kHzSamples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard Int(format.sampleRate.rounded()) == 24_000, format.channelCount == 1 else {
            throw AudioPreparationError.conversionFailed(
                "Normalized clone reference must be 24 kHz mono PCM."
            )
        }
        let frameCount = AVAudioFrameCount(file.length)
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw AudioPreparationError.conversionFailed(
                "Could not allocate normalized clone reference buffer."
            )
        }
        try file.read(into: buffer)
        guard let channel = unsafe buffer.floatChannelData?[0] else {
            throw AudioPreparationError.conversionFailed(
                "Could not decode normalized clone reference samples."
            )
        }
        return unsafe Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    private static func cloneConditioningDigest(
        modelID: String,
        audioFingerprint: String,
        transcript: String?,
        iclMode: Bool,
        parityOptions: ReferenceParityOptions
    ) -> String {
        var hasher = SHA256()
        let key = [
            modelID,
            audioFingerprint,
            transcript ?? "",
            iclMode ? "icl" : "xvec",
            parityOptions.mimiEncoderSplitHalfRotary ? "split-half" : "adjacent",
            parityOptions.trimReferenceEdges ? "trimmed" : "as-given",
            String(parityOptions.referenceTrailingSilenceSamples),
        ].joined(separator: "\u{1F}")
        hasher.update(data: Data(key.utf8))
        let hexChars: [Character] = [
            "0", "1", "2", "3", "4", "5", "6", "7",
            "8", "9", "a", "b", "c", "d", "e", "f",
        ]
        var out = ""
        out.reserveCapacity(64)
        for byte in hasher.finalize() {
            out.append(hexChars[Int(byte >> 4)])
            out.append(hexChars[Int(byte & 0x0F)])
        }
        return out
    }
}
