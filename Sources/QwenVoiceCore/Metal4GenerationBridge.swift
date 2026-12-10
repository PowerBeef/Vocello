import AVFoundation
import CryptoKit
import Foundation
import Synchronization
internal import VocelloMetal4Core
import VocelloQwen3Core

/// Bridges `GenerationRequest` and the production `QwenVoiceCore` publication
/// pipeline (limiter, runaway-silence stop, atomic hidden staging WAV,
/// pre-marking silence measurement `RF-53`, Metal 4 AudioSeal `0x56C0` +
/// `WAVProvenanceChunk`, Fast QC gate, SHA-256 receipt) onto
/// `Metal4SpeechEngineActor` for both single takes (`B = 1`) and Mac `16 GB+`
/// continuous-batching runs (`B = 2..4`, `R400-05`).
enum Metal4GenerationBridge {
    /// Reference-parity and experimental A/B options resolved once at the host
    /// boundary. Distribution iOS builds omit every environment read and fix
    /// all options to shipped production defaults (Guideline 2.5.19).
    struct ReferenceParityOptions: Sendable, Equatable {
        let mimiDecoderSlidingWindow: Int?
        let mimiEncoderSplitHalfRotary: Bool
        let trimReferenceEdges: Bool
        let referenceTrailingSilenceSamples: Int
        let primeCloneDecoder: Bool
        let iclTargetSpaceOnlyBeforeSpacedScripts: Bool

        static let production = ReferenceParityOptions(
            mimiDecoderSlidingWindow: nil,
            mimiEncoderSplitHalfRotary: false,
            trimReferenceEdges: true,
            referenceTrailingSilenceSamples: 0,
            primeCloneDecoder: true,
            iclTargetSpaceOnlyBeforeSpacedScripts: true
        )

        static func resolved(
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> ReferenceParityOptions {
            #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
            _ = environment
            return .production
            #else
            func normalized(_ key: String) -> String? {
                RuntimeDebugGate.value(for: key, environment: environment)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
            }
            let decoderWindow: Int? = (normalized("QWENVOICE_DECODER_WINDOW") == "on") ? 72 : nil
            let splitHalfRotary = (normalized("QWENVOICE_ENCODER_ROTARY") == "split-half")
            let trimEdges = (normalized("QWENVOICE_REFERENCE_EDGES") != "as-given")
            let trailingSilence = (normalized("QWENVOICE_REFERENCE_PADDING") == "half-second") ? 12_000 : 0
            let primeHistory = (normalized("QWENVOICE_CLONE_DECODER_HISTORY") != "cold")
            let spaceOnlySpaced = (normalized("QWENVOICE_ICL_TARGET_SPACE") != "every-target")
            return ReferenceParityOptions(
                mimiDecoderSlidingWindow: decoderWindow,
                mimiEncoderSplitHalfRotary: splitHalfRotary,
                trimReferenceEdges: trimEdges,
                referenceTrailingSilenceSamples: trailingSilence,
                primeCloneDecoder: primeHistory,
                iclTargetSpaceOnlyBeforeSpacedScripts: spaceOnlySpaced
            )
            #endif
        }
    }

    struct PreparedSynthesisItem: Sendable {
        let request: GenerationRequest
        let generationID: UUID
        let spokenText: String
        let samplingConfiguration: VocelloQwen3SamplingConfiguration
        let synthesisRequest: Metal4Qwen3Synthesizer.SynthesisRequest
        let markingConfiguration: AudioMarkingConfiguration?
        let requestReceipt: GenerationRequestReceipt
    }

    private struct ChunkStreamState {
        let writer: IncrementalPCM16WAVFileWriter
        let scratchBuffer: PCM16ScratchBuffer
        var runawaySilence = RunawaySilenceTracker()
        var totalFramesWritten: Int64 = 0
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
        skipOneOffValidation: Bool = false
    ) async throws -> String {
        if !skipOneOffValidation {
            try await validateOneOffCloneReferenceIfNeeded(reference)
        }
        let storedTranscript = Self.resolveStoredTranscriptIfNeeded(
            for: reference,
            voicesDirectory: voicesDirectory
        )
        let effectiveTranscript = reference.bypassesStoredTranscript
            ? NativePreparedCloneConditioningCache.normalizedTranscript(reference.transcript)
            : (NativePreparedCloneConditioningCache.normalizedTranscript(reference.transcript) ?? storedTranscript)
        let sourceURL = reference.audioURL
        let normRequest: AudioPreparationRequest
        if NativeAudioPreparationService.isCanonicalWAV(at: sourceURL) {
            normRequest = AudioPreparationRequest(inputURL: sourceURL)
        } else {
            let fileFingerprint = NativeAudioPreparationService.fileFingerprint(for: sourceURL)
            let stem = sourceURL.deletingPathExtension().lastPathComponent
            let outURL = normalizedCloneReferenceDirectory.appendingPathComponent("\(stem)_\(fileFingerprint).wav")
            normRequest = AudioPreparationRequest(
                inputURL: sourceURL,
                outputURL: outURL,
                outputReuseFingerprint: fileFingerprint
            )
        }
        let normResult = try await audioPreparationService.normalizeAudio(normRequest)
        let samples = try loadCanonicalMono24kHzSamples(from: normResult.normalizedURL)
        let iclMode = effectiveTranscript != nil
        let digest = Self.cloneConditioningDigest(
            modelID: modelID,
            audioFingerprint: normResult.fingerprint,
            transcript: effectiveTranscript,
            iclMode: iclMode,
            parityOptions: parityOptions
        )
        _ = try await actor.extractClonePrompt(
            referenceAudio24kHz: samples,
            refText: effectiveTranscript,
            iclMode: iclMode,
            conditioningDigest: digest,
            trimAndFadeEdges: parityOptions.trimReferenceEdges,
            trailingSilenceSamples: parityOptions.referenceTrailingSilenceSamples
        )
        let requestedTranscript = NativePreparedCloneConditioningCache.normalizedTranscript(
            reference.transcript
        )
        return GenerationSemantics.cloneReferenceIdentityKey(
            modelID: modelID,
            refAudio: reference.audioPath,
            refText: requestedTranscript,
            storedTranscriptBypassed: reference.bypassesStoredTranscript
        )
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

    /// Resolves a `GenerationRequest` into an immutable `Metal4Qwen3Synthesizer.SynthesisRequest`,
    /// normalizing clone reference audio and extracting clone conditioning through
    /// `actor` when `request.payload` is `.clone`.
    @concurrent static func prepareItem(
        request: GenerationRequest,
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
        streamingOverride: Bool? = nil,
        skipOneOffValidation: Bool = false
    ) async throws -> PreparedSynthesisItem {
        try GenerationSemantics.validateQwenPromptContract(for: request)
        // CORE-19: refuse a script that cannot fit in the single-take codec
        // token budget before running prompt preparation or Talker decode.
        if SingleTakeCodecBudget.certainlyExceeds(
            text: request.text,
            maximumCodecTokens: samplingConfiguration.maxNewTokens
        ) {
            throw NativeRuntimeError.scriptTooLongForTake()
        }
        let generationID = request.generationID ?? UUID()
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
        var clonePrompt: Metal4Qwen3VoiceClonePrompt?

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
            let storedTranscript = Self.resolveStoredTranscriptIfNeeded(
                for: reference,
                voicesDirectory: voicesDirectory
            )
            let effectiveTranscript = reference.bypassesStoredTranscript
                ? NativePreparedCloneConditioningCache.normalizedTranscript(reference.transcript)
                : (NativePreparedCloneConditioningCache.normalizedTranscript(reference.transcript) ?? storedTranscript)
            resolvedCloneTranscript = effectiveTranscript

            let sourceURL = reference.audioURL
            let normRequest: AudioPreparationRequest
            if NativeAudioPreparationService.isCanonicalWAV(at: sourceURL) {
                normRequest = AudioPreparationRequest(inputURL: sourceURL)
            } else {
                let fileFingerprint = NativeAudioPreparationService.fileFingerprint(for: sourceURL)
                let stem = sourceURL.deletingPathExtension().lastPathComponent
                let outURL = normalizedCloneReferenceDirectory.appendingPathComponent("\(stem)_\(fileFingerprint).wav")
                normRequest = AudioPreparationRequest(
                    inputURL: sourceURL,
                    outputURL: outURL,
                    outputReuseFingerprint: fileFingerprint
                )
            }
            let normResult = try await audioPreparationService.normalizeAudio(normRequest)
            let samples = try loadCanonicalMono24kHzSamples(from: normResult.normalizedURL)
            let iclMode = effectiveTranscript != nil
            let digest = Self.cloneConditioningDigest(
                modelID: request.modelID,
                audioFingerprint: normResult.fingerprint,
                transcript: effectiveTranscript,
                iclMode: iclMode,
                parityOptions: parityOptions
            )
            clonePrompt = try await actor.extractClonePrompt(
                referenceAudio24kHz: samples,
                refText: effectiveTranscript,
                iclMode: iclMode,
                conditioningDigest: digest,
                trimAndFadeEdges: parityOptions.trimReferenceEdges,
                trailingSilenceSamples: parityOptions.referenceTrailingSilenceSamples
            )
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

        let mode: Metal4Qwen3Synthesizer.SynthesisMode
        switch request.payload {
        case .custom:
            mode = .customVoice(
                speaker: prompt.speakerID ?? GenerationSemantics.canonicalCustomWarmSpeaker,
                instruct: prompt.instruct
            )
        case .design:
            mode = .voiceDesign(voiceDescription: prompt.instruct ?? "")
        case .clone:
            guard let clonePrompt else {
                throw MLXTTSEngineError.unsupportedRequest(
                    "Voice Cloning needs a validated conditioning prompt."
                )
            }
            mode = .voiceClone(clonePrompt)
        }

        let refParity = samplingConfiguration.referenceParity ?? .production
        let textConditioningMode: Metal4Qwen3TextConditioningMode = refParity.fullTextConditioning
            ? .fullTextNonStreaming
            : .streamingTrailingText

        // Metal 4 Talker/CodePredictor sampling uses Philox4x32-10 GPU RNG:
        // deterministic per seed and bit-identical between B = 1 and B = 2..4
        // (verified by `VocelloMetal4CoreTests` batch-identity and greedy
        // parity suites). The intentional seed-sequence transition from 3.x
        // MLX Threefry2x32 is gated by the pre-registered RF-57 screen in R400-06.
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
            request: request,
            policy: memoryPolicy
        )
        let chunkPolicy = StreamChunkPolicy.currentShippingDefault(
            for: request.mode,
            effectiveStreamingInterval: effectiveInterval
        )
        let shouldStream = streamingOverride ?? request.shouldStream
        let synthesisRequest = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: spokenText,
            language: prompt.language,
            mode: mode,
            textConditioningMode: textConditioningMode,
            talkerSampling: talkerSampling,
            subtalkerSampling: subtalkerSampling,
            maxNewTokens: samplingConfiguration.maxNewTokens,
            minimumFramesBeforeEOS: samplingConfiguration.eosSuppressionFrames ?? 2,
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
        let receipt = GenerationRequestReceipt(
            request: request,
            generationID: generationID,
            effectiveSeed: samplingConfiguration.effectiveSeed,
            warmState: warmState,
            predecessorIdentityDigest: BenchRunContext.telemetryNotes()["startupPredecessorIdentityDigest"],
            retryAttempt: 0,
            operationGeneration: operationGeneration
        )
        return PreparedSynthesisItem(
            request: request,
            generationID: generationID,
            spokenText: spokenText,
            samplingConfiguration: samplingConfiguration,
            synthesisRequest: synthesisRequest,
            markingConfiguration: markingConfig,
            requestReceipt: receipt
        )
    }

    /// Executes a single Metal 4 take end-to-end with live chunk streaming,
    /// `PCM16StreamLimiter`, runaway-silence stop, atomic hidden staging WAV,
    /// `RF-53` pre-marking silence measurement, Metal 4 AudioSeal `0x56C0` +
    /// `WAVProvenanceChunk`, Fast QC gate, and atomic publication.
    @concurrent static func runSingle(
        item: PreparedSynthesisItem,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress,
        emitEvent: @escaping @Sendable @concurrent (UUID, GenerationEvent) async -> Void
    ) async throws -> GenerationResult {
        NativeMemoryPolicyResolver.resetPeakMemory()
        let sampleRate = await actor.sampleRate()
        let outputURL = URL(fileURLWithPath: item.request.outputPath)
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let writer = try IncrementalPCM16WAVFileWriter(sampleRate: sampleRate, outputURL: outputURL)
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

        // Strict FIFO async bridge: synchronous GPU audio callbacks enqueue
        // chunks without blocking Metal, and every chunk finishes draining to
        // `eventRouter` before any terminal event is yielded.
        let (chunkStream, chunkContinuation) = AsyncStream<GenerationEvent>.makeStream()
        let chunkDrainTask = Task { @concurrent in
            for await event in chunkStream {
                await emitEvent(item.generationID, event)
            }
        }

        let synthResult: Metal4Qwen3Synthesizer.SynthesisResult
        do {
            synthResult = try await actor.synthesizeSingle(
                item.synthesisRequest,
                onAudioChunk: { rawChunk in
                    guard !rawChunk.isEmpty else { return }
                    let emittedChunk: GenerationChunk? = try streamStateLock.withLock { state in
                        guard var current = state else { return nil }
                        current.scratchBuffer.convertLimited(rawChunk, into: &current.pcmScratch)
                        if let runaway = current.runawaySilence.observeChunk(
                            current.pcmScratch,
                            streaming: item.request.shouldStream,
                            sampleRate: sampleRate
                        ) {
                            state = current
                            throw runaway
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
                        let chunkDuration = Double(current.pcmScratch.count) / Double(sampleRate)
                        let cumulative = Double(current.totalFramesWritten) / Double(sampleRate)
                        let previewData = item.request.shouldStream
                            ? current.scratchBuffer.pcm16LittleEndianData(from: current.pcmScratch)
                            : Data()
                        let seq = current.chunkSequence
                        current.chunkSequence &+= 1
                        state = current
                        guard item.request.shouldStream else { return nil }
                        return GenerationChunk(
                            generationID: item.generationID,
                            requestID: nil,
                            mode: item.request.mode.rawValue,
                            title: String(item.spokenText.prefix(40)),
                            chunkPath: nil,
                            isFinal: false,
                            chunkDurationSeconds: chunkDuration,
                            cumulativeDurationSeconds: cumulative,
                            streamSessionDirectory: nil,
                            previewAudio: StreamingAudioChunk(
                                generationID: item.generationID,
                                requestID: nil,
                                sampleRate: sampleRate,
                                frameOffset: frameOffset,
                                frameCount: current.pcmScratch.count,
                                pcm16LE: previewData,
                                isFinal: false
                            ),
                            chunkSequence: seq
                        )
                    }
                    if let emittedChunk {
                        chunkContinuation.yield(.chunk(emittedChunk))
                    }
                },
                isCancelled: { cancellationIngress.reason != nil || Task.isCancelled }
            )
            chunkContinuation.finish()
            await chunkDrainTask.value
        } catch {
            chunkContinuation.finish()
            await chunkDrainTask.value
            throw error
        }

        try cancellationIngress.checkCancellation()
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

        guard finalState.totalFramesWritten > 0 else {
            if finalState.scratchBuffer.leadingSilenceMetrics.suppressedAllAudio {
                throw StreamingExecutionContext.finalAudioQCRejectionError(flags: ["empty"])
            }
            throw VocelloQwen3GenerationOutputFailure.noAudioProduced
        }

        let result = try await finalizeAndPublishStagedWAV(
            item: item,
            writer: finalState.writer,
            limiterMetrics: finalState.scratchBuffer.limiterMetrics,
            totalFramesWritten: finalState.totalFramesWritten,
            seamFrameOffsets: finalState.seamFrameOffsets,
            sampleRate: sampleRate,
            synthResult: synthResult,
            actor: actor,
            cancellationIngress: cancellationIngress
        )
        await emitEvent(item.generationID, .completed(result))
        return result
    }

    /// Executes `items` (`count >= 2`) via `Metal4SpeechEngineActor.synthesizeBatch`
    /// (`B = 2..4` on 16 GB+ Macs), streaming Segment 0's live chunks immediately
    /// via `emitEvent`, publishing each finished segment atomically through
    /// Metal 4 AudioSeal + Fast QC, and invoking `onSegmentPublished` in order.
    @concurrent static func runBatch(
        items: [PreparedSynthesisItem],
        batchSize: Int,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress,
        emitEvent: @escaping @Sendable @concurrent (UUID, GenerationEvent) async -> Void,
        onSegmentPublished: (@Sendable @concurrent (Int, GenerationResult) async throws -> Void)?
    ) async throws -> [GenerationResult] {
        guard !items.isEmpty else { return [] }
        NativeMemoryPolicyResolver.resetPeakMemory()
        let sampleRate = await actor.sampleRate()

        for item in items {
            let outputURL = URL(fileURLWithPath: item.request.outputPath)
            try FileManager.default.createDirectory(
                at: outputURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        }

        // Segment 0 streams live chunks into its staging WAV and preview sink
        // while segments 1..<N run concurrently in the same GPU command buffer.
        let seg0Item = items[0]
        let seg0Writer = try IncrementalPCM16WAVFileWriter(
            sampleRate: sampleRate,
            outputURL: URL(fileURLWithPath: seg0Item.request.outputPath)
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

        let (seg0ChunkStream, seg0ChunkContinuation) = AsyncStream<GenerationEvent>.makeStream()
        let seg0DrainTask = Task { @concurrent in
            for await event in seg0ChunkStream {
                await emitEvent(seg0Item.generationID, event)
            }
        }

        let synthRequests = items.map(\.synthesisRequest)
        let synthResults: [Metal4Qwen3Synthesizer.SynthesisResult]
        do {
            synthResults = try await actor.synthesizeBatch(
                synthRequests,
                batchSize: batchSize,
                onSegment0AudioChunk: { rawChunk in
                    guard !rawChunk.isEmpty else { return }
                    let emittedChunk: GenerationChunk? = try seg0Lock.withLock { state in
                        guard var current = state else { return nil }
                        current.scratchBuffer.convertLimited(rawChunk, into: &current.pcmScratch)
                        if let runaway = current.runawaySilence.observeChunk(
                            current.pcmScratch,
                            streaming: seg0Item.request.shouldStream,
                            sampleRate: sampleRate
                        ) {
                            state = current
                            throw runaway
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
                        let chunkDuration = Double(current.pcmScratch.count) / Double(sampleRate)
                        let cumulative = Double(current.totalFramesWritten) / Double(sampleRate)
                        let previewData = seg0Item.request.shouldStream
                            ? current.scratchBuffer.pcm16LittleEndianData(from: current.pcmScratch)
                            : Data()
                        let seq = current.chunkSequence
                        current.chunkSequence &+= 1
                        state = current
                        guard seg0Item.request.shouldStream else { return nil }
                        return GenerationChunk(
                            generationID: seg0Item.generationID,
                            requestID: nil,
                            mode: seg0Item.request.mode.rawValue,
                            title: String(seg0Item.spokenText.prefix(40)),
                            chunkPath: nil,
                            isFinal: false,
                            chunkDurationSeconds: chunkDuration,
                            cumulativeDurationSeconds: cumulative,
                            streamSessionDirectory: nil,
                            previewAudio: StreamingAudioChunk(
                                generationID: seg0Item.generationID,
                                requestID: nil,
                                sampleRate: sampleRate,
                                frameOffset: frameOffset,
                                frameCount: current.pcmScratch.count,
                                pcm16LE: previewData,
                                isFinal: false
                            ),
                            chunkSequence: seq
                        )
                    }
                    if let emittedChunk {
                        seg0ChunkContinuation.yield(.chunk(emittedChunk))
                    }
                },
                onSegmentCompleted: nil,
                isCancelled: { cancellationIngress.reason != nil || Task.isCancelled }
            )
            seg0ChunkContinuation.finish()
            await seg0DrainTask.value
        } catch {
            seg0ChunkContinuation.finish()
            await seg0DrainTask.value
            throw error
        }

        try cancellationIngress.checkCancellation()
        guard synthResults.count == items.count else {
            throw MLXTTSEngineError.generationFailed(
                "Metal 4 batch produced \(synthResults.count) results for \(items.count) requests."
            )
        }

        // Publish every segment in strict original order 0..<N through the
        // exact same AudioSeal + Fast QC + atomic publish pipeline.
        var publishedResults: [GenerationResult] = []
        publishedResults.reserveCapacity(items.count)

        for idx in 0 ..< items.count {
            try cancellationIngress.checkCancellation()
            let item = items[idx]
            let synthResult = synthResults[idx]

            let result: GenerationResult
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
                result = try await finalizeAndPublishStagedWAV(
                    item: item,
                    writer: seg0State.writer,
                    limiterMetrics: seg0State.scratchBuffer.limiterMetrics,
                    totalFramesWritten: seg0State.totalFramesWritten,
                    seamFrameOffsets: seg0State.seamFrameOffsets,
                    sampleRate: sampleRate,
                    synthResult: synthResult,
                    actor: actor,
                    cancellationIngress: cancellationIngress
                )
            } else {
                let outputURL = URL(fileURLWithPath: item.request.outputPath)
                let segWriter = try IncrementalPCM16WAVFileWriter(sampleRate: sampleRate, outputURL: outputURL)
                defer { segWriter.discard() }
                let segScratch = PCM16ScratchBuffer()
                if item.request.mode == .clone {
                    segScratch.configureLeadingSilenceGate(.cloneEdgeV1, sampleRate: sampleRate)
                }
                var pcm: [Int16] = []
                segScratch.convertLimited(synthResult.audio, into: &pcm)
                guard !pcm.isEmpty else {
                    if segScratch.leadingSilenceMetrics.suppressedAllAudio {
                        throw StreamingExecutionContext.finalAudioQCRejectionError(flags: ["empty"])
                    }
                    throw VocelloQwen3GenerationOutputFailure.noAudioProduced
                }
                try segWriter.append(pcmSamples: pcm)
                result = try await finalizeAndPublishStagedWAV(
                    item: item,
                    writer: segWriter,
                    limiterMetrics: segScratch.limiterMetrics,
                    totalFramesWritten: Int64(pcm.count),
                    seamFrameOffsets: [],
                    sampleRate: sampleRate,
                    synthResult: synthResult,
                    actor: actor,
                    cancellationIngress: cancellationIngress
                )
            }
            await emitEvent(item.generationID, .completed(result))
            publishedResults.append(result)
            if let onSegmentPublished {
                try await onSegmentPublished(idx, result)
            }
        }

        return publishedResults
    }

    // MARK: - Internal Helpers

    @concurrent private static func finalizeAndPublishStagedWAV(
        item: PreparedSynthesisItem,
        writer: IncrementalPCM16WAVFileWriter,
        limiterMetrics: PCM16StreamLimiter.Metrics,
        totalFramesWritten: Int64,
        seamFrameOffsets: [Int],
        sampleRate: Int,
        synthResult: Metal4Qwen3Synthesizer.SynthesisResult,
        actor: Metal4SpeechEngineActor,
        cancellationIngress: GenerationCancellationIngress
    ) async throws -> GenerationResult {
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

        // Article 50 fail-closed marking contract (matches GenerationOutputAdapter):
        // when marking is required, missing/corrupt weights or GPU failures must
        // fail closed through `publicationMarkingError`, never silently emit an
        // unmarked WAV.
        let markingEnabled = item.markingConfiguration != nil
            && AudioMarkingPolicy.resolvedEnabled()

        let audioQC = try await StreamingExecutionContext.judgePublication(
            stagingURL: stagingURL,
            marks: markingEnabled,
            mark: {
                do {
                    guard let config = item.markingConfiguration else { return }
                    let layout = try WAVDataLayout(contentsOf: stagingURL)
                    let rawPCM = try layout.readSamples(from: stagingURL)
                    let markedPCM = try await actor.markPCM(rawPCM, weightsURL: config.weightsURL)
                    try AudioPublicationMarker.markStagedWAV(
                        at: stagingURL,
                        configuration: config,
                        transform: { _ in markedPCM }
                    )
                } catch {
                    throw StreamingExecutionContext.publicationMarkingError(error)
                }
            },
            judge: { unmarkedSilence in
                try StreamingExecutionContext.makePersistedWAVAudioQCReport(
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

        guard audioQC.verdict != .fail else {
            throw StreamingExecutionContext.finalAudioQCRejectionError(flags: audioQC.flags)
        }

        let publishedWAVDigest = try? SamplingTakeEvidence.sha256FileDigest(at: stagingURL)
        try writer.publish()

        let durationSeconds = Double(totalFramesWritten) / Double(sampleRate)
        let finishReason: GenerationFinishReason
        switch synthResult.finishReason {
        case .endOfSequence:
            finishReason = .eos
        case .maximumTokens:
            finishReason = .maxTokens
        case .cancelled:
            throw CancellationError()
        }

        let timingsMS: [String: Int] = [
            "metal4_prefill_ms": Int(synthResult.prefillMilliseconds.rounded()),
            "metal4_decode_ms": Int(synthResult.decodeMilliseconds.rounded()),
            "metal4_mimi_ms": Int(synthResult.mimiMilliseconds.rounded()),
            "metal4_total_ms": Int(synthResult.totalMilliseconds.rounded()),
        ]
        let stringFlags: [String: String] = [
            "inference_backend": NativeInferenceBackend.metal4.rawValue,
            "generation_end_reason": finishReason == .eos ? "eos" : "token_cap",
            "sampling_effective_seed": String(item.samplingConfiguration.effectiveSeed),
            "sampling_algorithm_version": String(item.samplingConfiguration.algorithmVersion),
        ]
        let booleanFlags: [String: Bool] = [
            "generation_ended_by_eos": finishReason == .eos,
            "generation_hit_token_cap": finishReason == .maxTokens,
            "metal4_native_backend": true,
        ]

        return GenerationResult(
            audioPath: item.request.outputPath,
            durationSeconds: durationSeconds,
            streamSessionDirectory: nil,
            usedStreaming: item.request.shouldStream,
            finishReason: finishReason,
            diagnosticTimingsMS: timingsMS,
            diagnosticBooleanFlags: booleanFlags,
            diagnosticStringFlags: stringFlags,
            telemetrySummary: nil,
            audioQC: audioQC,
            completionReceipt: GenerationCompletionReceipt(
                request: item.requestReceipt,
                outputWAVDigest: publishedWAVDigest,
                durationSeconds: durationSeconds,
                finishReason: finishReason,
                usedStreaming: item.request.shouldStream
            )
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

    private static func resolveStoredTranscriptIfNeeded(
        for reference: CloneReference,
        voicesDirectory: URL?
    ) -> String? {
        guard !reference.bypassesStoredTranscript,
              let voicesDirectory,
              let preparedID = reference.preparedVoiceID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !preparedID.isEmpty else {
            return nil
        }
        let transcriptURL = voicesDirectory.appendingPathComponent("\(preparedID).txt")
        guard let text = try? String(contentsOf: transcriptURL, encoding: .utf8) else {
            return nil
        }
        return NativePreparedCloneConditioningCache.normalizedTranscript(text)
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
