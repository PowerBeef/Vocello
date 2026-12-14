import CryptoKit
import Foundation
import os

/// Estimate live numeric-array backing storage, including spare capacity.
/// Only use this within one synchronous visit while all owners remain live.
/// No addresses, reference text or identifiers escape the visit.
struct CloneStorage {
    private var seen = Set<UInt>()
    private(set) var bytes = 0

    mutating func add<T: BitwiseCopyable>(_ array: [T]) {
        guard !array.isEmpty else { return }
        array.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            let identity = UInt(bitPattern: base)
            if seen.insert(identity).inserted {
                bytes += array.capacity * MemoryLayout<T>.stride
            }
        }
    }
}

private enum Metal4Qwen3Signposts {
    static let subsystem = "com.qwenvoice.engine.qwen3"
    static let category = "generation"

    static func makeStepLog() -> OSLog {
        OSLog(subsystem: subsystem, category: category)
    }

    @inline(__always)
    static func measure<T>(_ name: StaticString, log: OSLog, _ body: () throws -> T) rethrows -> T {
        unsafe os_signpost(.begin, log: log, name: name, signpostID: .exclusive)
        defer { unsafe os_signpost(.end, log: log, name: name, signpostID: .exclusive) }
        return try body()
    }
}

/// A hint for the first linear allocation only. Time, EOS and attention bounds never
/// read this value. Large estimates retain the previous default. Only known frames
/// can request more than 512 slots up front (for example a long Clone reference).
struct Metal4HistoryPlan {
    let slots: Int
    let observe: Metal4Qwen3Synthesizer.HistoryObserver?

    init(known: Int, reserve: Int, observe: Metal4Qwen3Synthesizer.HistoryObserver? = nil) {
        let actual = max(0, known)
        let estimate = min(actual, 512) + min(512, max(0, reserve))
        let needed = max(actual, min(512, estimate))
        var capacity = 128
        while capacity < needed, capacity <= Int.max / 2 { capacity *= 2 }
        slots = max(needed, capacity)
        self.observe = observe
    }

    static func reserve(tokens: Int, limit: Int) -> Int {
        // Keep at least 96 frames of runway unless the request itself asks for less.
        // Saturate before multiplying, even for an invalid external token count.
        let target = min(69, max(0, tokens))
        return min(max(0, limit), min(512, max(96, 32 + 7 * target)))
    }

    init(
        referenceFrames: Int, tokens: Int, request: Metal4Qwen3Synthesizer.SynthesisRequest,
        observe: Metal4Qwen3Synthesizer.HistoryObserver? = nil
    ) {
        let prime = request.primeCloneDecoder ? max(0, referenceFrames) : 0
        // The EOS floor is part of the known demand even when the reference
        // alone fills a whole bucket. Never count those frames twice.
        let minimum = min(max(0, request.minimumFramesBeforeEOS), max(0, request.maxNewTokens), Int.max - prime)
        let estimate = Self.reserve(tokens: tokens, limit: request.maxNewTokens)
        self.init(known: prime + minimum, reserve: max(0, estimate - minimum), observe: observe)
    }
}

/// End-to-end native Metal 4 Qwen3-TTS synthesizer coordinating zero-copy shared-mapping weights
/// (`Metal4TalkerEngine`, `Metal4MimiDecoder`, optional `Metal4MimiEncoder` & `Metal4SpeakerEncoder`,
/// and optional `Metal4AudioSealGenerator`), single-stream synthesis, `B = 1..4` continuous-batching
/// synthesis (with Segment 0 immediate live preview and bit-identical per-segment output vs `B = 1`),
/// `A-04`/`A-26` clone decoder priming cache, and unified idle/background hibernation.
///
/// Intentionally non-`Sendable` so hosts hold it inside a single Swift 6 `actor` (zero locks on hot
/// loops, zero `@unchecked Sendable` escapes).
public final class Metal4Qwen3Synthesizer {
    public typealias HistoryObserver = @Sendable (_ stage: String, _ rows: Int, _ capacity: Int) -> Void

    public enum SynthesisMode: Sendable, Equatable {
        case customVoice(speaker: String, instruct: String? = nil)
        case voiceDesign(voiceDescription: String)
        case voiceClone(Metal4Qwen3VoiceClonePrompt)
    }

    public enum FinishReason: String, Sendable, Equatable {
        case endOfSequence = "end_of_sequence"
        case maximumTokens = "maximum_tokens"
        case cancelled
    }

    /// GEN-NOEOS diagnostic watch-and-hold window mirroring `Qwen3EOSSuppressionWindow`:
    /// keeps the invariant production minimum floor separate from post-first-EOS suppression.
    public struct EOSSuppressionWindow: Sendable, Equatable {
        public let frames: Int
        public private(set) var startFrame: Int?

        public init(frames: Int) {
            self.frames = max(0, frames)
        }

        public func allowsEOS(generatedCodeCount: Int, productionMinimum: Int) -> Bool {
            guard generatedCodeCount >= productionMinimum else { return false }
            guard let startFrame else { return true }
            return generatedCodeCount >= startFrame + frames
        }

        public func watchesForFirstEOS(allowsEOS: Bool) -> Bool {
            frames > 0 && startFrame == nil && allowsEOS
        }

        public mutating func open(atGeneratedCodeCount count: Int) {
            guard frames > 0, startFrame == nil else { return }
            startFrame = count
        }
    }

    public struct SynthesisRequest: Sendable, Equatable {
        public let text: String
        public let language: String
        public let mode: SynthesisMode
        public let textConditioningMode: Metal4Qwen3TextConditioningMode
        public let talkerSampling: Metal4TalkerEngine.SamplingConfig
        public let subtalkerSampling: Metal4TalkerEngine.SamplingConfig
        public let maxNewTokens: Int
        public let minimumFramesBeforeEOS: Int
        /// Diagnostics-only post-first-EOS watch-and-hold window (`nil` in production).
        public let eosSuppressionFrames: Int?
        /// When non-nil, uses rotating pinned-prefix Talker KV cache with `keep = prefillSeqLen`
        /// and sliding tail `window = kvWindow` (constrained-memory tiers).
        public let kvWindow: Int?
        public let streaming: Bool
        public let firstChunkFrames: Int
        public let laterChunkFrames: Int
        public let primeCloneDecoder: Bool
        public let iclTargetSpaceOnlyBeforeSpacedScripts: Bool
        public let applyWatermark: Bool

        public init(
            text: String,
            language: String = "auto",
            mode: SynthesisMode,
            textConditioningMode: Metal4Qwen3TextConditioningMode = .fullTextNonStreaming,
            talkerSampling: Metal4TalkerEngine.SamplingConfig = .greedy(),
            subtalkerSampling: Metal4TalkerEngine.SamplingConfig = .greedy(),
            maxNewTokens: Int = 2_048,
            minimumFramesBeforeEOS: Int = 2,
            eosSuppressionFrames: Int? = nil,
            kvWindow: Int? = nil,
            streaming: Bool = true,
            firstChunkFrames: Int = 4,
            laterChunkFrames: Int = 8,
            primeCloneDecoder: Bool = true,
            iclTargetSpaceOnlyBeforeSpacedScripts: Bool = true,
            applyWatermark: Bool = false
        ) {
            self.text = text
            self.language = language
            self.mode = mode
            self.textConditioningMode = textConditioningMode
            self.talkerSampling = talkerSampling
            self.subtalkerSampling = subtalkerSampling
            self.maxNewTokens = maxNewTokens
            self.minimumFramesBeforeEOS = minimumFramesBeforeEOS
            self.eosSuppressionFrames = eosSuppressionFrames
            self.kvWindow = kvWindow
            self.streaming = streaming
            self.firstChunkFrames = firstChunkFrames
            self.laterChunkFrames = laterChunkFrames
            self.primeCloneDecoder = primeCloneDecoder
            self.iclTargetSpaceOnlyBeforeSpacedScripts = iclTargetSpaceOnlyBeforeSpacedScripts
            self.applyWatermark = applyWatermark
        }
    }

    public struct SynthesisResult: Sendable, Equatable {
        /// Full waveform by default. Empty for delivery through a stream-only consumer.
        public let audio: [Float]
        /// Includes every raw frame delivered before any host limiter or leading trim.
        public let decodedSampleCount: Int
        public let sampleRate: Int
        public let codes: [[Int32]]
        public let entropies: [Float]
        public let eosProbabilities: [Float]
        public let finishReason: FinishReason
        public let prefillSeqLen: Int
        public let targetTokenCount: Int
        public let eosSuppressionStartFrame: Int?
        public let prefillMilliseconds: Double
        public let decodeMilliseconds: Double
        public let mimiMilliseconds: Double
        public let watermarkMilliseconds: Double
        public let totalMilliseconds: Double

        public init(
            audio: [Float],
            decodedSampleCount: Int? = nil,
            sampleRate: Int,
            codes: [[Int32]],
            entropies: [Float],
            eosProbabilities: [Float],
            finishReason: FinishReason,
            prefillSeqLen: Int,
            targetTokenCount: Int,
            eosSuppressionStartFrame: Int? = nil,
            prefillMilliseconds: Double,
            decodeMilliseconds: Double,
            mimiMilliseconds: Double,
            watermarkMilliseconds: Double,
            totalMilliseconds: Double
        ) {
            self.audio = audio
            self.decodedSampleCount = decodedSampleCount ?? audio.count
            self.sampleRate = sampleRate
            self.codes = codes
            self.entropies = entropies
            self.eosProbabilities = eosProbabilities
            self.finishReason = finishReason
            self.prefillSeqLen = prefillSeqLen
            self.targetTokenCount = targetTokenCount
            self.eosSuppressionStartFrame = eosSuppressionStartFrame
            self.prefillMilliseconds = prefillMilliseconds
            self.decodeMilliseconds = decodeMilliseconds
            self.mimiMilliseconds = mimiMilliseconds
            self.watermarkMilliseconds = watermarkMilliseconds
            self.totalMilliseconds = totalMilliseconds
        }
    }

    public struct LoadOptions: Sendable, Equatable {
        #if os(iOS)
        public static let defaultMaxPrimedDecoderCacheEntries = 1
        public static let defaultMaxPrimedDecoderCacheBytes = 48 * 1_048_576
        #else
        public static let defaultMaxPrimedDecoderCacheEntries = 4
        public static let defaultMaxPrimedDecoderCacheBytes = 96 * 1_048_576
        #endif

        public let kvCachePrecision: Metal4TalkerEngine.KVCachePrecision
        public let mimiDecoderSlidingWindow: Int?
        public let mimiDecoderWeightPrecision: Metal4MimiDecoder.WeightPrecision
        public let mimiEncoderSplitHalfRotary: Bool
        public let loadSpeakerEncoder: Bool
        public let loadSpeechTokenizerEncoder: Bool
        /// Only request the Mimi encoder mapping while encoding a reference.
        public let deferSpeechTokenizerEncoder: Bool
        public let audioSealWeightsURL: URL?
        public let maxPrimedDecoderCacheEntries: Int
        public let maxPrimedDecoderCacheBytes: Int
        public let maxPrefixCacheEntries: Int

        public init(
            kvCachePrecision: Metal4TalkerEngine.KVCachePrecision = .fp16,
            mimiDecoderSlidingWindow: Int? = nil,
            mimiDecoderWeightPrecision: Metal4MimiDecoder.WeightPrecision = .fp32,
            mimiEncoderSplitHalfRotary: Bool = false,
            loadSpeakerEncoder: Bool = false,
            loadSpeechTokenizerEncoder: Bool = false,
            deferSpeechTokenizerEncoder: Bool = false,
            audioSealWeightsURL: URL? = nil,
            maxPrimedDecoderCacheEntries: Int = LoadOptions.defaultMaxPrimedDecoderCacheEntries,
            maxPrimedDecoderCacheBytes: Int = LoadOptions.defaultMaxPrimedDecoderCacheBytes,
            maxPrefixCacheEntries: Int = Metal4Qwen3PromptAssembler.defaultMaxPrefixCacheEntries
        ) {
            self.kvCachePrecision = kvCachePrecision
            self.mimiDecoderSlidingWindow = mimiDecoderSlidingWindow
            self.mimiDecoderWeightPrecision = mimiDecoderWeightPrecision
            self.mimiEncoderSplitHalfRotary = mimiEncoderSplitHalfRotary
            self.loadSpeakerEncoder = loadSpeakerEncoder
            self.loadSpeechTokenizerEncoder = loadSpeechTokenizerEncoder
            self.deferSpeechTokenizerEncoder = deferSpeechTokenizerEncoder
            self.audioSealWeightsURL = audioSealWeightsURL
            self.maxPrimedDecoderCacheEntries = maxPrimedDecoderCacheEntries
            self.maxPrimedDecoderCacheBytes = maxPrimedDecoderCacheBytes
            self.maxPrefixCacheEntries = maxPrefixCacheEntries
        }
    }

    private static let incrementalDecodeChunkFrames = 25

    public let runtime: Metal4Runtime
    public let config: Metal4Qwen3Config
    public let talker: Metal4TalkerEngine
    public let mimiDecoder: Metal4MimiDecoder
    public let mimiEncoder: Metal4MimiEncoder?
    private var makeReferenceEncoder: (() throws -> Metal4MimiEncoder)?
    private(set) var activeReferenceEncoder: Metal4MimiEncoder?
    public var canEncodeReference: Bool { mimiEncoder != nil || makeReferenceEncoder != nil }
    public let speakerEncoder: Metal4SpeakerEncoder?
    public let audioSeal: Metal4AudioSealGenerator?
    public let promptAssembler: Metal4Qwen3PromptAssembler
    public private(set) var isHibernated: Bool = false
    public private(set) var primedDecoderCacheHitCount: Int = 0

    public var primedDecoderCacheEntryCount: Int { primedDecoderCache.count }
    public var primedDecoderCacheByteCount: Int { primedDecoderCacheTotalBytes }

    /// Supplied only by a host with a separate prompt cache. Consume the
    /// pressure signal on the serial engine executor at the point of priming.
    public struct CloneCacheContext: Sendable {
        let prompts: [Metal4Qwen3VoiceClonePrompt]
        let constrained: @Sendable () -> Bool

        public init(prompts: [Metal4Qwen3VoiceClonePrompt], constrained: @escaping @Sendable () -> Bool) {
            self.prompts = prompts
            self.constrained = constrained
        }
    }

    func cloneStorage(
        _ prompts: [Metal4Qwen3VoiceClonePrompt], keepingCurrentOnly: Bool = false
    ) -> (voices: Int, prefixes: Int, snapshots: Int) {
        var storage = CloneStorage()
        for prompt in prompts {
            if let embedding = prompt.speakerEmbedding { storage.add(embedding) }
            if let codes = prompt.refCodes { storage.add(codes) }
        }
        let voices = storage.bytes
        promptAssembler.measurePrefixes(&storage, keepingCurrentOnly: keepingCurrentOnly)
        let prefixes = storage.bytes - voices
        if !keepingCurrentOnly {
            for entry in primedDecoderCache.values { entry.snapshot.measure(&storage) }
        }
        return (voices, prefixes, storage.bytes - voices - prefixes)
    }

    private let maxPrimedDecoderCacheEntries: Int
    private let maxPrimedDecoderCacheBytes: Int
    private var primedDecoderCache: [String: (snapshot: Metal4MimiDecoder.StreamingSnapshot, byteCount: Int)] = [:]
    private var primedDecoderCacheOrder: [String] = []
    private var primedDecoderCacheTotalBytes: Int = 0

    /// Loads a prepared `PowerBeef02/*-hybrid-attn` model directory zero-copy, sharing one
    /// `MappedSafetensors` for `model.safetensors` across Talker + SpeakerEncoder and one
    /// descriptor for the speech tokenizer. The derived decoder needs no source GPU buffer.
    public convenience init(
        modelDirectory: URL,
        tokenizer: any Metal4TextTokenizer,
        runtime: Metal4Runtime? = nil,
        options: LoadOptions = LoadOptions()
    ) throws {
        let rt = try runtime ?? Metal4Runtime()
        let config = try Metal4Qwen3Config.load(fromModelDirectory: modelDirectory)
        let talkerWeightsURL = modelDirectory.appendingPathComponent("model.safetensors")
        let speechTokWeightsURL = modelDirectory
            .appendingPathComponent("speech_tokenizer", isDirectory: true)
            .appendingPathComponent("model.safetensors")

        let talkerMapped = try MappedSafetensors(url: talkerWeightsURL, device: rt.device)
        let speechFile = try SafetensorsFile(url: speechTokWeightsURL)
        let decoderSource: any SafetensorsSource
        switch options.mimiDecoderWeightPrecision {
        case .derivedFP16Cache:
            decoderSource = speechFile
        case .fp32:
            decoderSource = try MappedSafetensors(file: speechFile, device: rt.device)
        }

        let tc = config.talkerConfig
        let codecVocabSize = tc.vocabSize > 1_024 ? tc.vocabSize - 1_024 : tc.vocabSize
        let talker = try Metal4TalkerEngine(
            mapped: talkerMapped,
            runtime: rt,
            rmsNormEps: tc.rmsNormEps,
            ropeTheta: tc.ropeTheta,
            mropeSection: tc.mropeSection,
            codecEosTokenId: tc.codecEosTokenId,
            codecVocabSize: codecVocabSize,
            maxPositionEmbeddings: tc.maxPositionEmbeddings,
            kvCachePrecision: options.kvCachePrecision
        )
        let mimiDecoder = try Metal4MimiDecoder(
            source: decoderSource,
            runtime: rt,
            slidingWindow: options.mimiDecoderSlidingWindow,
            weightPrecision: options.mimiDecoderWeightPrecision
        )
        let buildEncoder = {
            let speechTokMapped = try (decoderSource as? MappedSafetensors)
                ?? MappedSafetensors(file: speechFile, device: rt.device, tensorPrefix: "encoder.")
            let encHidden = speechFile.tensors["encoder.encoder_transformer.layers.0.self_attn.q_proj.weight"]?.shape.first ?? 64
            let encHeadDim = min(64, max(2, encHidden))
            return try Metal4MimiEncoder(
                mapped: speechTokMapped,
                runtime: rt,
                validNumQuantizers: tc.numCodeGroups,
                splitHalfRotary: options.mimiEncoderSplitHalfRotary,
                headDim: encHeadDim
            )
        }
        let eager = options.loadSpeechTokenizerEncoder && !options.deferSpeechTokenizerEncoder
        let mimiEncoder = eager ? try buildEncoder() : nil
        let speakerEncoder: Metal4SpeakerEncoder?
        if options.loadSpeakerEncoder, talkerMapped.tensors["speaker_encoder.blocks.0.conv.weight"] != nil {
            speakerEncoder = try Metal4SpeakerEncoder(mapped: talkerMapped, runtime: rt)
        } else {
            speakerEncoder = nil
        }
        let audioSeal: Metal4AudioSealGenerator?
        if let asURL = options.audioSealWeightsURL {
            audioSeal = try Metal4AudioSealGenerator(weightsURL: asURL, runtime: rt)
        } else {
            audioSeal = nil
        }

        self.init(
            runtime: rt,
            config: config,
            tokenizer: tokenizer,
            talker: talker,
            mimiDecoder: mimiDecoder,
            mimiEncoder: mimiEncoder,
            speakerEncoder: speakerEncoder,
            audioSeal: audioSeal,
            maxPrimedDecoderCacheEntries: options.maxPrimedDecoderCacheEntries,
            maxPrimedDecoderCacheBytes: options.maxPrimedDecoderCacheBytes,
            maxPrefixCacheEntries: options.maxPrefixCacheEntries
        )
        if options.loadSpeechTokenizerEncoder, options.deferSpeechTokenizerEncoder {
            makeReferenceEncoder = buildEncoder
        }
    }

    /// Dependency-injected initializer for synthetic unit tests and custom component composition.
    public init(
        runtime: Metal4Runtime,
        config: Metal4Qwen3Config,
        tokenizer: any Metal4TextTokenizer,
        talker: Metal4TalkerEngine,
        mimiDecoder: Metal4MimiDecoder,
        mimiEncoder: Metal4MimiEncoder? = nil,
        speakerEncoder: Metal4SpeakerEncoder? = nil,
        audioSeal: Metal4AudioSealGenerator? = nil,
        maxPrimedDecoderCacheEntries: Int = LoadOptions.defaultMaxPrimedDecoderCacheEntries,
        maxPrimedDecoderCacheBytes: Int = LoadOptions.defaultMaxPrimedDecoderCacheBytes,
        maxPrefixCacheEntries: Int = Metal4Qwen3PromptAssembler.defaultMaxPrefixCacheEntries
    ) {
        self.runtime = runtime
        self.config = config
        self.talker = talker
        self.mimiDecoder = mimiDecoder
        self.mimiEncoder = mimiEncoder
        self.speakerEncoder = speakerEncoder
        self.audioSeal = audioSeal
        self.promptAssembler = Metal4Qwen3PromptAssembler(
            config: config,
            tokenizer: tokenizer,
            talker: talker,
            maxPrefixCacheEntries: maxPrefixCacheEntries
        )
        self.maxPrimedDecoderCacheEntries = max(0, maxPrimedDecoderCacheEntries)
        self.maxPrimedDecoderCacheBytes = max(0, maxPrimedDecoderCacheBytes)
    }

    // MARK: - Unified Hibernation & Wake

    /// Hibernates every loaded component (Talker + tracked batch sessions, MimiDecoder, MimiEncoder,
    /// SpeakerEncoder, AudioSeal) and clears transient prefix/primed-decoder caches so all GPU
    /// residency sets detach and clean file-backed weight pages receive `MADV_DONTNEED`.
    public func hibernate() {
        promptAssembler.clearPrefixCache()
        clearPrimedDecoderCache()
        talker.hibernate()
        mimiDecoder.hibernate()
        mimiEncoder?.hibernate()
        releaseReferenceEncoderWhenIdle()
        speakerEncoder?.hibernate()
        audioSeal?.hibernate()
        isHibernated = true
    }

    /// Re-attaches GPU weight residency for the core synthesis path (Talker + MimiDecoder).
    /// Auxiliary engines (`mimiEncoder`, `speakerEncoder`, `audioSeal`) wake lazily on demand.
    public func wake() {
        talker.wake()
        mimiDecoder.wake()
        isHibernated = false
    }

    /// Submits a minimal zero-allocation GPU command buffer with Talker and Mimi
    /// `MTLResidencySet`s attached so one-time IOGPU residency table wire-up completes
    /// during model load/prewarm instead of stalling the first synthesis request.
    public func warmResidency() throws {
        if isHibernated {
            wake()
        }
        let retained = [talker.mapped.buffer] + mimiDecoder.residencyRetainedBuffers
        try runtime.submitAndWait(retainedBuffers: retained) { _, _ in }
    }

    public func clearPrimedDecoderCache() {
        primedDecoderCache.removeAll(keepingCapacity: false)
        primedDecoderCacheOrder.removeAll(keepingCapacity: false)
        primedDecoderCacheTotalBytes = 0
    }

    /// Reclaim the retained high-water allocations only at a host trim boundary.
    /// Repeated normal takes continue reusing their existing pools.
    public func trimIdleScratch() {
        talker.trimIdlePrefillScratch()
        mimiDecoder.trimIdleStreamingScratch()
    }

    // MARK: - Voice Clone Conditioning Extraction (G-07 + ECAPA + Mimi Encoder)

    /// Cached and speaker-only requests never enter this method. A successful encode has
    /// waited for the submission. On timeout the runtime retains the in-flight resources.
    public func encodeReference(
        monoPCM: [Float], beforeSubmit: () throws -> Void = {}
    ) throws -> Metal4MimiEncoder.EncodedCodes {
        if let mimiEncoder {
            return try mimiEncoder.encode(monoPCM: monoPCM, beforeSubmit: beforeSubmit)
        }
        guard let makeReferenceEncoder else {
            throw Metal4Error.invalidInput("Speech tokenizer encoder is unavailable.")
        }
        try runtime.requireIdle()
        return try autoreleasepool {
            let encoder = try activeReferenceEncoder ?? makeReferenceEncoder()
            activeReferenceEncoder = encoder
            defer { releaseReferenceEncoderWhenIdle() }
            return try encoder.encode(monoPCM: monoPCM, beforeSubmit: beforeSubmit)
        }
    }

    private func releaseReferenceEncoderWhenIdle() {
        guard activeReferenceEncoder != nil else { return }
        runtime.drainCompletedSubmissions()
        if !runtime.hasInFlightSubmissions {
            activeReferenceEncoder = nil
        }
    }

    /// Extracts a portable `Metal4Qwen3VoiceClonePrompt` from mono 24 kHz reference audio.
    ///
    /// Matches shipped `VocelloQwen3Core` G-07 / RF-52: edge silence trim + fade applies ONLY
    /// to transcript-backed (`iclMode == true`) prompts; audio-only (`iclMode == false`) prompts
    /// always keep the reference waveform untouched. All preconditions validate before waking or
    /// dispatching any GPU encoder.
    public func extractVoiceClonePrompt(
        referenceAudio24kHz: [Float],
        refText: String? = nil,
        iclMode: Bool = true,
        trimAndFadeEdges: Bool = true,
        trailingSilenceSamples: Int = Metal4Qwen3ReferenceAudio.defaultCodecEncodeTrailingSilenceSamples,
        beforeSubmit: () throws -> Void = {}
    ) throws -> Metal4Qwen3VoiceClonePrompt {
        guard !referenceAudio24kHz.isEmpty, referenceAudio24kHz.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("Reference audio must be non-empty finite 24 kHz mono PCM.")
        }
        guard trailingSilenceSamples >= 0 else {
            throw Metal4Error.invalidInput("trailingSilenceSamples must be >= 0.")
        }
        if iclMode {
            guard canEncodeReference else {
                throw Metal4Error.invalidInput("Speech tokenizer encoder is not loaded for ICL voice cloning.")
            }
            guard let refText,
                  !Metal4Qwen3ChatTemplateText.preparedForTemplate(refText)
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw Metal4Error.invalidInput("ICL voice cloning requires a non-empty reference transcript.")
            }
        } else {
            guard speakerEncoder != nil else {
                throw Metal4Error.invalidInput("Speaker encoder is not loaded for x-vector-only voice cloning.")
            }
        }

        // G-07 / RF-52 parity: edge trim/fade applies only to transcript-backed ICL prompts.
        let conditioned = (iclMode && trimAndFadeEdges)
            ? Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(referenceAudio24kHz)
            : referenceAudio24kHz

        let speakerEmbedding: [Float]?
        if let speakerEncoder {
            speakerEmbedding = try speakerEncoder.extractEmbedding(monoPCM: conditioned, beforeSubmit: beforeSubmit)
        } else {
            speakerEmbedding = nil
        }

        if iclMode, let refText {
            let encInput = Metal4Qwen3ReferenceAudio.encoderInput(
                conditioned,
                trailingSilenceSamples: trailingSilenceSamples
            )
            let encoded = try encodeReference(monoPCM: encInput, beforeSubmit: beforeSubmit)
            return Metal4Qwen3VoiceClonePrompt(
                speakerEmbedding: speakerEmbedding,
                refCodes: encoded.codes,
                refFrameCount: encoded.frameCount,
                refText: refText,
                iclMode: true
            )
        }

        return Metal4Qwen3VoiceClonePrompt(
            speakerEmbedding: speakerEmbedding,
            refCodes: nil,
            refFrameCount: 0,
            refText: nil,
            iclMode: false
        )
    }

    /// Synchronous host observations on the synthesis queue, after GPU
    /// completion. Frame indices and decoded ranges exclude reference priming.
    public struct SynthesisObserver: Sendable {
        let allCodeGroups: Bool
        let onHistory: HistoryObserver?
        let onPrompt: (@Sendable (Metal4Qwen3PromptInputs) -> Void)?
        let onCodeGroup: @Sendable ([Int32]) -> Void
        let onDecode: @Sendable (_ frameEndExclusive: Int, _ sampleCount: Int) -> Void
        let beforeStateRelease: (@Sendable (_ decoderKVCapacity: Int) -> Void)?

        public init(
            allCodeGroups: Bool = false,
            onPrompt: (@Sendable (Metal4Qwen3PromptInputs) -> Void)? = nil,
            onHistory: HistoryObserver? = nil,
            beforeStateRelease: (@Sendable (_ decoderKVCapacity: Int) -> Void)? = nil,
            onCodeGroup: @escaping @Sendable ([Int32]) -> Void,
            onDecode: @escaping @Sendable (Int, Int) -> Void
        ) {
            self.allCodeGroups = allCodeGroups
            self.onPrompt = onPrompt
            self.onHistory = onHistory
            self.beforeStateRelease = beforeStateRelease
            self.onCodeGroup = onCodeGroup
            self.onDecode = onDecode
        }

        fileprivate func generated(_ group: [Int32], at index: Int) {
            if index == 0 || allCodeGroups { onCodeGroup(group) }
        }
    }

    // MARK: - Single-Stream Synthesis (`B = 1`)

    /// Synthesizes one take end-to-end (prompt assembly -> Talker + 15-pass CodePredictor -> Mimi
    /// decode -> optional AudioSeal marking).
    /// Set `retainAudio` to false only when `onAudioChunk` consumes every decoded
    /// sample, including the tail, and the host handles publication marking.
    /// The result still reports `decodedSampleCount` and all sampling outcomes.
    public func synthesize(
        _ request: SynthesisRequest,
        onAudioChunk: (([Float]) throws -> Void)? = nil,
        retainAudio: Bool = true,
        observer: SynthesisObserver? = nil,
        cloneCache: CloneCacheContext? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> SynthesisResult {
        try validateRequest(request)
        if isCancelled?() == true { throw CancellationError() }
        guard retainAudio || (request.streaming && onAudioChunk != nil && !request.applyWatermark) else {
            throw Metal4Error.invalidInput("A complete stream consumer and host-side marking are required.")
        }

        let totalStart = ContinuousClock.now
        let stepLog = Metal4Qwen3Signposts.makeStepLog()
        runtime.markStartup(.wakeBegin)
        wake()
        runtime.markStartup(.wakeEnd)
        runtime.markStartup(.promptBegin)
        let prompt = try assemblePrompt(for: request)
        runtime.markStartup(.promptEnd)
        observer?.onPrompt?(prompt)
        if let cloneCache, maxPrimedDecoderCacheBytes > 0, case .voiceClone = request.mode,
           (!request.primeCloneDecoder || prompt.refFrameCount == 0 || maxPrimedDecoderCacheEntries == 0),
           cloneCache.constrained() {
            _ = trimCloneStorage(cloneCache, reserving: 0)
        }
        let hits = primedDecoderCacheHitCount
        defer {
            if let record = observer?.onHistory, case .voiceClone = request.mode {
                let storage = cloneStorage(cloneCache?.prompts ?? [])
                record("cacheBytes", storage.voices, storage.prefixes)
                record("snapshotBytes", primedDecoderCacheHitCount - hits, storage.snapshots)
                record("prefixHit", prompt.prefixCacheHit ? 1 : 0, primedDecoderCacheEntryCount)
            }
        }
        if isCancelled?() == true { throw CancellationError() }

        let cacheMode: Metal4TalkerEngine.KVCacheMode = if let w = request.kvWindow {
            .rotating(keep: prompt.seqLen, window: w)
        } else {
            .linear
        }

        talker.resetState()
        defer { talker.resetState() }
        let reserve = Metal4HistoryPlan.reserve(tokens: prompt.targetTokenCount, limit: request.maxNewTokens)
        talker.historyPlan = .init(known: prompt.seqLen, reserve: reserve, observe: observer?.onHistory)

        // Priming can throw after a partial reference. Dispose pending GPU
        // work before resetting the streaming state on every exit.
        var pendingMimi: Metal4MimiDecoder.PendingStreamingStep?
        defer {
            if let pending = pendingMimi {
                mimiDecoder.discardPendingStreamingStep(pending)
                pendingMimi = nil
            }
            if request.streaming {
                mimiDecoder.resetStreamingState()
            }
        }
        var mimiDuration = Duration.zero
        if request.streaming {
            mimiDecoder.resetStreamingState()
            mimiDecoder.historyPlan = .init(
                referenceFrames: prompt.refFrameCount, tokens: prompt.targetTokenCount,
                request: request, observe: observer?.onHistory
            )
            if request.primeCloneDecoder, let refCodes = prompt.refCodes, prompt.refFrameCount > 0 {
                runtime.markStartup(.primeBegin)
                let mimiStart = ContinuousClock.now
                try Metal4Qwen3Signposts.measure("Audio Decoder", log: stepLog) {
                    try primeStreamingDecoderReusingCache(
                        refCodes: refCodes,
                        refFrameCount: prompt.refFrameCount,
                        cloneCache: cloneCache,
                        isCancelled: isCancelled
                    )
                }
                runtime.markStartup(.primeEnd)
                mimiDuration += mimiStart.elapsed
            }
        }

        var codes: [[Int32]] = []
        codes.reserveCapacity(min(request.maxNewTokens, 512))
        var entropies: [Float] = []
        var eosProbs: [Float] = []
        var pendingStreamFlat: [Int32] = []
        var pendingStreamFrames = 0
        var emittedFirstChunk = false
        var audio: [Float] = []
        var decodedSamples = 0
        func collect(_ chunk: [Float]) {
            decodedSamples += chunk.count
            if retainAudio { audio.append(contentsOf: chunk) }
        }
        var prefillDuration = Duration.zero
        var decodeDuration = Duration.zero
        var finishReason: FinishReason = .maximumTokens
        var eosSuppression = request.eosSuppressionFrames.map(EOSSuppressionWindow.init(frames:))

        func finalizePendingMimiIfNeeded() throws {
            guard let pending = pendingMimi else { return }
            pendingMimi = nil
            let mStart = ContinuousClock.now
            let chunk = try Metal4Qwen3Signposts.measure("Audio Decoder", log: stepLog) {
                try mimiDecoder.finishStreamingStep(pending)
            }
            mimiDuration += mStart.elapsed
            observer?.onDecode(codes.count, chunk.count)
            collect(chunk)
            try onAudioChunk?(chunk)
        }

        for step in 0 ..< request.maxNewTokens {
            if isCancelled?() == true { throw CancellationError() }
            let allowsEOS = eosSuppression?.allowsEOS(
                generatedCodeCount: codes.count,
                productionMinimum: request.minimumFramesBeforeEOS
            ) ?? (codes.count >= request.minimumFramesBeforeEOS)
            let watchesForFirstEOS = eosSuppression?.watchesForFirstEOS(allowsEOS: allowsEOS) ?? false
            let stepStart = ContinuousClock.now
            let frame: Metal4TalkerEngine.FrameResult
            if step == 0 {
                runtime.markStartup(.prefillBegin)
                frame = try Metal4Qwen3Signposts.measure("Metal4 Prefill Frame", log: stepLog) {
                    try talker.generateFrame(
                        inputEmbeddings: prompt.inputEmbeddings,
                        seqLen: prompt.seqLen,
                        cacheMode: cacheMode,
                        talkerSampling: request.talkerSampling,
                        subtalkerSampling: request.subtalkerSampling,
                        stepIndex: 0,
                        allowsEOS: allowsEOS,
                        suppressFirstEOS: watchesForFirstEOS
                    )
                }
                prefillDuration = stepStart.elapsed
            } else {
                frame = try Metal4Qwen3Signposts.measure("Metal4 Decode Frame", log: stepLog) {
                    try talker.generateFrame(
                        nextTextEmbed: prompt.textEmbedding(forDecodeStep: step),
                        talkerSampling: request.talkerSampling,
                        subtalkerSampling: request.subtalkerSampling,
                        stepIndex: step,
                        allowsEOS: allowsEOS,
                        suppressFirstEOS: watchesForFirstEOS
                    )
                }
                decodeDuration += stepStart.elapsed
            }
            if frame.didSuppressEOS {
                eosSuppression?.open(atGeneratedCodeCount: codes.count)
            }

            // Collect any steady-state Mimi chunk that ran asynchronously ahead of this Talker step,
            // checking cancellation first so a late cancel never emits an extra preview chunk.
            if isCancelled?() == true { throw CancellationError() }
            try finalizePendingMimiIfNeeded()

            entropies.append(frame.entropy)
            eosProbs.append(frame.eosProbability)
            if frame.isEOS {
                finishReason = .endOfSequence
                break
            }

            if step == 0 { runtime.markStartup(.firstCode) }
            observer?.generated(frame.codes, at: codes.count)
            codes.append(frame.codes)
            if request.streaming {
                pendingStreamFlat.append(contentsOf: frame.codes)
                pendingStreamFrames += 1
                let required = emittedFirstChunk ? request.laterChunkFrames : request.firstChunkFrames
                if pendingStreamFrames >= required {
                    if isCancelled?() == true { throw CancellationError() }
                    let mStart = ContinuousClock.now
                    if emittedFirstChunk && (step + 1) < request.maxNewTokens {
                        // Steady-state chunk: submit asynchronously on the 3-slot command ring so
                        // Talker step `step + 1` encodes and runs right behind Mimi with zero stall.
                        pendingMimi = try Metal4Qwen3Signposts.measure("Audio Decoder", log: stepLog) {
                            try mimiDecoder.beginStreamingStep(codes: pendingStreamFlat, frameCount: pendingStreamFrames)
                        }
                        mimiDuration += mStart.elapsed
                        pendingStreamFlat.removeAll(keepingCapacity: true)
                        pendingStreamFrames = 0
                    } else {
                        // First chunk (preserve minimum TTFA) or final possible step: synchronous decode.
                        let chunk = try Metal4Qwen3Signposts.measure("Audio Decoder", log: stepLog) {
                            try mimiDecoder.streamingStep(codes: pendingStreamFlat, frameCount: pendingStreamFrames)
                        }
                        mimiDuration += mStart.elapsed
                        observer?.onDecode(codes.count, chunk.count)
                        collect(chunk)
                        pendingStreamFlat.removeAll(keepingCapacity: true)
                        pendingStreamFrames = 0
                        emittedFirstChunk = true
                        try onAudioChunk?(chunk)
                    }
                }
            }
        }

        if isCancelled?() == true { throw CancellationError() }
        try finalizePendingMimiIfNeeded()

        if request.streaming {
            if pendingStreamFrames > 0 {
                let mStart = ContinuousClock.now
                let tail = try Metal4Qwen3Signposts.measure("Audio Decoder", log: stepLog) {
                    try mimiDecoder.streamingStep(codes: pendingStreamFlat, frameCount: pendingStreamFrames)
                }
                mimiDuration += mStart.elapsed
                observer?.onDecode(codes.count, tail.count)
                collect(tail)
                try onAudioChunk?(tail)
            }
        } else if !codes.isEmpty {
            let mStart = ContinuousClock.now
            let decoded = try Metal4Qwen3Signposts.measure("Audio Decoder", log: stepLog) {
                try decodeNonStreaming(
                    codes: codes,
                    primeCloneDecoder: request.primeCloneDecoder,
                    refCodes: prompt.refCodes,
                    refFrameCount: prompt.refFrameCount,
                    observer: observer,
                    cloneCache: cloneCache,
                    isCancelled: isCancelled
                )
            }
            mimiDuration += mStart.elapsed
            audio = decoded
            if !audio.isEmpty {
                try onAudioChunk?(audio)
            }
        }

        var watermarkDuration = Duration.zero
        if request.applyWatermark, !audio.isEmpty {
            guard let audioSeal else {
                throw Metal4Error.invalidInput("applyWatermark requested but AudioSeal generator is not loaded.")
            }
            if isCancelled?() == true { throw CancellationError() }
            let wmStart = ContinuousClock.now
            audio = try audioSeal.watermark(pcm: audio)
            watermarkDuration = wmStart.elapsed
        }

        observer?.onHistory?("talkerDone", talker.currentPositionOffset, talker.allocatedKVCapacity)
        if request.streaming {
            mimiDecoder.observeHistory("decoderDone")
            observer?.onHistory?("decoderRetainedBytes", codes.count, mimiDecoder.streamingScratchBytes)
            observer?.beforeStateRelease?(mimiDecoder.allocatedStreamingKVCapacity)
        }
        return SynthesisResult(
            audio: audio,
            decodedSampleCount: request.streaming ? decodedSamples : audio.count,
            sampleRate: config.sampleRate,
            codes: codes,
            entropies: entropies,
            eosProbabilities: eosProbs,
            finishReason: finishReason,
            prefillSeqLen: prompt.seqLen,
            targetTokenCount: prompt.targetTokenCount,
            eosSuppressionStartFrame: eosSuppression?.startFrame,
            prefillMilliseconds: Self.ms(prefillDuration),
            decodeMilliseconds: Self.ms(decodeDuration),
            mimiMilliseconds: Self.ms(mimiDuration),
            watermarkMilliseconds: Self.ms(watermarkDuration),
            totalMilliseconds: Self.ms(totalStart.elapsed)
        )
    }

    // MARK: - Continuous-Batching `B = 1..4` Parallel Synthesis

    /// Synthesizes `requests` in parallel using `Metal4TalkerBatchSession` (`B = 1..4`), streaming
    /// Segment 0's audio chunks immediately via `onSegment0AudioChunk` while recycling finished slots
    /// continuously as earlier segments hit EOS.
    ///
    /// Every segment produces **bit-identical codes and bit-identical audio** to single-stream `B = 1`
    /// `synthesize(_:)` with the same request!
    public func synthesizeBatch(
        _ requests: [SynthesisRequest],
        batchSize: Int = 4,
        onSegment0AudioChunk: (([Float]) throws -> Void)? = nil,
        onSegmentCompleted: ((Int, SynthesisResult) throws -> Void)? = nil,
        observers: [SynthesisObserver?] = [],
        isCancelled: (() -> Bool)? = nil
    ) throws -> [SynthesisResult] {
        try synthesizeBatchTrial(
            requests, batchSize: batchSize, onSegment0AudioChunk: onSegment0AudioChunk,
            onSegmentCompleted: onSegmentCompleted, observers: observers, isCancelled: isCancelled,
            placeLongRowsFirst: false
        )
    }

    // Map logical rows to physical slots once. Slot zero never moves. No live KV is copied.
    // Short rows capable of ending in prefill can recycle a slot immediately, so exclude those
    // queues and any queue larger than this wave from the trial.
    static func physicalSlots(estimates: [Int]) -> [Int] {
        var physical = Array(estimates.indices)
        let order = estimates.indices.dropFirst().sorted { left, right in
            let a = estimates[left]
            let b = estimates[right]
            return a == b ? left < right : a > b
        }
        for (index, logical) in order.enumerated() {
            physical[logical] = index + 1
        }
        return physical
    }

    func synthesizeBatchTrial(
        _ requests: [SynthesisRequest],
        batchSize: Int,
        onSegment0AudioChunk: (([Float]) throws -> Void)? = nil,
        onSegmentCompleted: ((Int, SynthesisResult) throws -> Void)? = nil,
        observers: [SynthesisObserver?] = [],
        isCancelled: (() -> Bool)? = nil,
        placeLongRowsFirst: Bool,
        onRows: ((_ live: Int, _ span: Int) -> Void)? = nil
    ) throws -> [SynthesisResult] {
        guard observers.isEmpty || observers.count == requests.count else {
            throw Metal4Error.invalidInput("Observation count must match the batch request count.")
        }
        func observer(for index: Int) -> SynthesisObserver? { observers.isEmpty ? nil : observers[index] }
        guard !requests.isEmpty else { return [] }
        for req in requests {
            try validateRequest(req)
        }
        guard batchSize >= 1 && batchSize <= 4 else {
            throw Metal4Error.invalidInput("synthesizeBatch batchSize must be in 1...4 (got \(batchSize)).")
        }

        let effectiveBatch = min(batchSize, requests.count)
        let anyRotating = requests.contains { $0.kvWindow != nil }
        let anyEOSSuppression = requests.contains { ($0.eosSuppressionFrames ?? 0) > 0 }
        if effectiveBatch == 1 || anyRotating || anyEOSSuppression {
            var results: [SynthesisResult] = []
            results.reserveCapacity(requests.count)
            for (idx, req) in requests.enumerated() {
                let res = try synthesize(
                    req,
                    onAudioChunk: idx == 0 ? onSegment0AudioChunk : nil,
                    observer: observer(for: idx),
                    isCancelled: isCancelled
                )
                results.append(res)
                try onSegmentCompleted?(idx, res)
            }
            return results
        }

        if isCancelled?() == true { throw CancellationError() }
        wake()

        // 1. Assemble all prompts up front (fast embedding lookups; fails closed before batch compute).
        var prompts: [Metal4Qwen3PromptInputs] = []
        prompts.reserveCapacity(requests.count)
        for (index, request) in requests.enumerated() {
            if isCancelled?() == true { throw CancellationError() }
            let prompt = try assemblePrompt(for: request)
            observer(for: index)?.onPrompt?(prompt)
            prompts.append(prompt)
        }

        struct ActiveSlotState {
            let segmentIndex: Int
            let request: SynthesisRequest
            let prompt: Metal4Qwen3PromptInputs
            let startedAt: ContinuousClock.Instant
            var prefillDuration: Duration = .zero
            var decodeDuration: Duration = .zero
            var mimiDuration: Duration = .zero
            var codes: [[Int32]] = []
            var entropies: [Float] = []
            var eosProbs: [Float] = []
            var stepCount: Int = 0
            // Segment 0 live streaming state
            var seg0PendingFlat: [Int32] = []
            var seg0PendingFrames: Int = 0
            var seg0EmittedFirst: Bool = false
            var seg0Audio: [Float] = []
        }

        let session = try talker.makeBatchSession(batchSize: effectiveBatch, cacheMode: .linear)
        defer { session.resetAll() }
        defer { mimiDecoder.resetStreamingState() }

        var slots = [ActiveSlotState?](repeating: nil, count: effectiveBatch)
        var completed = [SynthesisResult?](repeating: nil, count: requests.count)
        var pendingDeferredFinalizations: [(state: ActiveSlotState, reason: FinishReason)] = []
        var nextQueueIndex = 0
        var seg0StreamingOpen = false

        func finalizeSlot(_ state: inout ActiveSlotState, finishReason: FinishReason) throws {
            if isCancelled?() == true { throw CancellationError() }
            var audio: [Float]
            let mStart = ContinuousClock.now
            if state.segmentIndex == 0 && state.request.streaming && seg0StreamingOpen {
                if state.seg0PendingFrames > 0 {
                    let tail = try mimiDecoder.streamingStep(
                        codes: state.seg0PendingFlat,
                        frameCount: state.seg0PendingFrames
                    )
                    observer(for: state.segmentIndex)?.onDecode(state.codes.count, tail.count)
                    state.seg0Audio.append(contentsOf: tail)
                    state.seg0PendingFlat.removeAll(keepingCapacity: false)
                    state.seg0PendingFrames = 0
                    try onSegment0AudioChunk?(tail)
                }
                mimiDecoder.observeHistory("decoderDone")
                observer(for: state.segmentIndex)?.beforeStateRelease?(mimiDecoder.allocatedStreamingKVCapacity)
                mimiDecoder.resetStreamingState()
                seg0StreamingOpen = false
                audio = state.seg0Audio
            } else if state.codes.isEmpty {
                audio = []
            } else if state.request.streaming {
                // Replays exact streaming chunk schedule so waveform is 100% bit-identical to B=1 streaming!
                audio = try decodeMatchingStreamingSchedule(
                    codes: state.codes,
                    firstChunkFrames: state.request.firstChunkFrames,
                    laterChunkFrames: state.request.laterChunkFrames,
                    primeCloneDecoder: state.request.primeCloneDecoder,
                    refCodes: state.prompt.refCodes,
                    refFrameCount: state.prompt.refFrameCount,
                    observer: observer(for: state.segmentIndex),
                    isCancelled: isCancelled
                )
            } else {
                audio = try decodeNonStreaming(
                    codes: state.codes,
                    primeCloneDecoder: state.request.primeCloneDecoder,
                    refCodes: state.prompt.refCodes,
                    refFrameCount: state.prompt.refFrameCount,
                    observer: observer(for: state.segmentIndex),
                    isCancelled: isCancelled
                )
                if state.segmentIndex == 0 && !audio.isEmpty {
                    try onSegment0AudioChunk?(audio)
                }
            }
            state.mimiDuration += mStart.elapsed

            var wmDuration = Duration.zero
            if state.request.applyWatermark, !audio.isEmpty {
                guard let audioSeal else {
                    throw Metal4Error.invalidInput("applyWatermark requested but AudioSeal generator is not loaded.")
                }
                if isCancelled?() == true { throw CancellationError() }
                let wmStart = ContinuousClock.now
                audio = try audioSeal.watermark(pcm: audio)
                wmDuration = wmStart.elapsed
            }

            let res = SynthesisResult(
                audio: audio,
                sampleRate: config.sampleRate,
                codes: state.codes,
                entropies: state.entropies,
                eosProbabilities: state.eosProbs,
                finishReason: finishReason,
                prefillSeqLen: state.prompt.seqLen,
                targetTokenCount: state.prompt.targetTokenCount,
                prefillMilliseconds: Self.ms(state.prefillDuration),
                decodeMilliseconds: Self.ms(state.decodeDuration),
                mimiMilliseconds: Self.ms(state.mimiDuration),
                watermarkMilliseconds: Self.ms(wmDuration),
                totalMilliseconds: Self.ms(state.startedAt.elapsed)
            )
            completed[state.segmentIndex] = res
            try onSegmentCompleted?(state.segmentIndex, res)
        }

        func fillSlot(_ slot: Int) throws {
            while nextQueueIndex < requests.count {
                if isCancelled?() == true { throw CancellationError() }
                let segIdx = nextQueueIndex
                nextQueueIndex += 1
                let req = requests[segIdx]
                let prompt = prompts[segIdx]

                var state = ActiveSlotState(
                    segmentIndex: segIdx,
                    request: req,
                    prompt: prompt,
                    startedAt: ContinuousClock.now
                )

                if segIdx == 0 && req.streaming {
                    mimiDecoder.resetStreamingState()
                    mimiDecoder.historyPlan = .init(
                        referenceFrames: prompt.refFrameCount, tokens: prompt.targetTokenCount,
                        request: req, observe: observer(for: segIdx)?.onHistory
                    )
                    if req.primeCloneDecoder, let refCodes = prompt.refCodes, prompt.refFrameCount > 0 {
                        let mStart = ContinuousClock.now
                        try primeStreamingDecoderReusingCache(
                            refCodes: refCodes,
                            refFrameCount: prompt.refFrameCount,
                            isCancelled: isCancelled
                        )
                        state.mimiDuration += mStart.elapsed
                    }
                    seg0StreamingOpen = true
                }

                let pfStart = ContinuousClock.now
                let f0 = try session.prefillSlot(
                    slot,
                    inputEmbeddings: prompt.inputEmbeddings,
                    seqLen: prompt.seqLen,
                    talkerSampling: req.talkerSampling,
                    subtalkerSampling: req.subtalkerSampling,
                    stepIndex: 0,
                    allowsEOS: 0 >= req.minimumFramesBeforeEOS
                )
                state.prefillDuration = pfStart.elapsed
                state.entropies.append(f0.entropy)
                state.eosProbs.append(f0.eosProbability)
                state.stepCount = 1

                if f0.isEOS {
                    if segIdx == 0 || !seg0StreamingOpen {
                        try finalizeSlot(&state, finishReason: .endOfSequence)
                    } else {
                        pendingDeferredFinalizations.append((state: state, reason: .endOfSequence))
                    }
                    continue
                }
                observer(for: state.segmentIndex)?.generated(f0.codes, at: state.codes.count)
                state.codes.append(f0.codes)
                if segIdx == 0 && req.streaming && seg0StreamingOpen {
                    state.seg0PendingFlat.append(contentsOf: f0.codes)
                    state.seg0PendingFrames += 1
                    if state.seg0PendingFrames >= req.firstChunkFrames {
                        if isCancelled?() == true { throw CancellationError() }
                        let mStart = ContinuousClock.now
                        let chunk = try mimiDecoder.streamingStep(
                            codes: state.seg0PendingFlat,
                            frameCount: state.seg0PendingFrames
                        )
                        state.mimiDuration += mStart.elapsed
                        observer(for: state.segmentIndex)?.onDecode(state.codes.count, chunk.count)
                        state.seg0Audio.append(contentsOf: chunk)
                        state.seg0PendingFlat.removeAll(keepingCapacity: true)
                        state.seg0PendingFrames = 0
                        state.seg0EmittedFirst = true
                        try onSegment0AudioChunk?(chunk)
                    }
                }
                if state.stepCount >= req.maxNewTokens {
                    if segIdx == 0 || !seg0StreamingOpen {
                        try finalizeSlot(&state, finishReason: .maximumTokens)
                    } else {
                        pendingDeferredFinalizations.append((state: state, reason: .maximumTokens))
                    }
                    continue
                }
                slots[slot] = state
                return
            }
            slots[slot] = nil
        }

        let physicalSlots: [Int]
        if placeLongRowsFirst, effectiveBatch > 2, effectiveBatch == requests.count,
           requests.allSatisfy({ $0.minimumFramesBeforeEOS > 0 && $0.maxNewTokens > 1 }) {
            physicalSlots = Self.physicalSlots(estimates: requests.indices.map { index in
                let predicted = 32 + 6 * min(512, max(0, prompts[index].targetTokenCount))
                return min(requests[index].maxNewTokens, predicted)
            })
        } else {
            physicalSlots = Array(0 ..< effectiveBatch)
        }
        // Prefill and callbacks follow logical order. GPU inputs follow physical slot order.
        for b in physicalSlots {
            try fillSlot(b)
        }

        // Main continuous-batching lockstep decode loop.
        while slots.contains(where: { $0 != nil }) {
            if isCancelled?() == true { throw CancellationError() }

            var inputs: [Metal4TalkerBatchSession.RowDecodeInput] = []
            inputs.reserveCapacity(effectiveBatch)
            for b in 0 ..< effectiveBatch {
                if let st = slots[b] {
                    inputs.append(Metal4TalkerBatchSession.RowDecodeInput(
                        nextTextEmbed: st.prompt.textEmbedding(forDecodeStep: st.stepCount),
                        talkerSampling: st.request.talkerSampling,
                        subtalkerSampling: st.request.subtalkerSampling,
                        stepIndex: st.stepCount,
                        allowsEOS: st.stepCount >= st.request.minimumFramesBeforeEOS,
                        isActive: true
                    ))
                } else {
                    inputs.append(.inactive)
                }
            }

            if let onRows, let last = inputs.lastIndex(where: \.isActive) {
                onRows(inputs.count(where: \.isActive), last + 1)
            }
            let stepStart = ContinuousClock.now
            let frames = try session.decodeBatchStep(inputs: inputs)
            let stepElapsed = stepStart.elapsed

            // Process finished or streaming slots; defer non-seg0 Mimi decodes until seg0 closes its
            // streaming decoder state so we never clobber seg0's live Mimi streaming rings!
            for b in physicalSlots {
                guard var st = slots[b], let fr = frames[b] else { continue }
                st.decodeDuration += stepElapsed
                st.entropies.append(fr.entropy)
                st.eosProbs.append(fr.eosProbability)
                st.stepCount += 1

                if fr.isEOS {
                    slots[b] = nil
                    if st.segmentIndex == 0 || !seg0StreamingOpen {
                        try finalizeSlot(&st, finishReason: .endOfSequence)
                        try fillSlot(b)
                    } else {
                        pendingDeferredFinalizations.append((state: st, reason: .endOfSequence))
                        try fillSlot(b)
                    }
                    continue
                }

                observer(for: st.segmentIndex)?.generated(fr.codes, at: st.codes.count)
                st.codes.append(fr.codes)
                if st.segmentIndex == 0 && st.request.streaming && seg0StreamingOpen {
                    st.seg0PendingFlat.append(contentsOf: fr.codes)
                    st.seg0PendingFrames += 1
                    let required = st.seg0EmittedFirst ? st.request.laterChunkFrames : st.request.firstChunkFrames
                    if st.seg0PendingFrames >= required {
                        if isCancelled?() == true { throw CancellationError() }
                        let mStart = ContinuousClock.now
                        let chunk = try mimiDecoder.streamingStep(
                            codes: st.seg0PendingFlat,
                            frameCount: st.seg0PendingFrames
                        )
                        st.mimiDuration += mStart.elapsed
                        observer(for: st.segmentIndex)?.onDecode(st.codes.count, chunk.count)
                        st.seg0Audio.append(contentsOf: chunk)
                        st.seg0PendingFlat.removeAll(keepingCapacity: true)
                        st.seg0PendingFrames = 0
                        st.seg0EmittedFirst = true
                        try onSegment0AudioChunk?(chunk)
                    }
                }

                if st.stepCount >= st.request.maxNewTokens {
                    slots[b] = nil
                    if st.segmentIndex == 0 || !seg0StreamingOpen {
                        try finalizeSlot(&st, finishReason: .maximumTokens)
                        try fillSlot(b)
                    } else {
                        pendingDeferredFinalizations.append((state: st, reason: .maximumTokens))
                        try fillSlot(b)
                    }
                } else {
                    slots[b] = st
                }
            }

            if !seg0StreamingOpen && !pendingDeferredFinalizations.isEmpty {
                let ready = pendingDeferredFinalizations
                pendingDeferredFinalizations.removeAll(keepingCapacity: false)
                for (var st, reason) in ready {
                    try finalizeSlot(&st, finishReason: reason)
                }
            }
        }

        // Flush any remaining deferred finalizations (e.g. if seg0 finished last).
        if !pendingDeferredFinalizations.isEmpty {
            let ready = pendingDeferredFinalizations
            pendingDeferredFinalizations.removeAll(keepingCapacity: false)
            for (var st, reason) in ready {
                try finalizeSlot(&st, finishReason: reason)
            }
        }

        var ordered: [SynthesisResult] = []
        ordered.reserveCapacity(requests.count)
        for idx in 0 ..< requests.count {
            guard let res = completed[idx] else {
                throw Metal4Error.gpuExecutionFailed("Batch synthesis missing result for segment \(idx).")
            }
            ordered.append(res)
        }
        return ordered
    }

    // MARK: - Internal Helpers

    private func validateRequest(_ request: SynthesisRequest) throws {
        guard request.maxNewTokens > 0 else {
            throw Metal4Error.invalidInput("SynthesisRequest.maxNewTokens must be > 0.")
        }
        guard request.minimumFramesBeforeEOS >= 0 else {
            throw Metal4Error.invalidInput("SynthesisRequest.minimumFramesBeforeEOS must be >= 0.")
        }
        if let suppress = request.eosSuppressionFrames, suppress < 0 {
            throw Metal4Error.invalidInput("SynthesisRequest.eosSuppressionFrames must be >= 0 when set.")
        }
        guard request.firstChunkFrames > 0, request.laterChunkFrames > 0 else {
            throw Metal4Error.invalidInput("Streaming chunk sizes must be > 0.")
        }
        if let w = request.kvWindow, w <= 0 {
            throw Metal4Error.invalidInput("SynthesisRequest.kvWindow must be > 0 when set.")
        }
        if request.applyWatermark && audioSeal == nil {
            throw Metal4Error.invalidInput("applyWatermark requested but AudioSeal generator is not loaded.")
        }
    }

    private func assemblePrompt(for request: SynthesisRequest) throws -> Metal4Qwen3PromptInputs {
        switch request.mode {
        case .customVoice(let speaker, let instruct):
            return try promptAssembler.assembleCustomVoice(
                text: request.text,
                language: request.language,
                speaker: speaker,
                instruct: instruct,
                textConditioningMode: request.textConditioningMode
            )
        case .voiceDesign(let voiceDescription):
            return try promptAssembler.assembleVoiceDesign(
                text: request.text,
                language: request.language,
                voiceDescription: voiceDescription,
                textConditioningMode: request.textConditioningMode
            )
        case .voiceClone(let prompt):
            return try promptAssembler.assembleVoiceClone(
                text: request.text,
                language: request.language,
                prompt: prompt,
                iclTargetSpaceOnlyBeforeSpacedScripts: request.iclTargetSpaceOnlyBeforeSpacedScripts
            )
        }
    }

    private func touchPrimedDecoderKey(_ digest: String) {
        if let idx = primedDecoderCacheOrder.firstIndex(of: digest) {
            primedDecoderCacheOrder.remove(at: idx)
        }
        primedDecoderCacheOrder.append(digest)
    }

    private func storePrimedDecoderSnapshot(_ snapshot: Metal4MimiDecoder.StreamingSnapshot, for digest: String) {
        guard maxPrimedDecoderCacheEntries > 0 else { return }
        let byteCount = snapshot.estimatedByteCount
        if let existing = primedDecoderCache.removeValue(forKey: digest) {
            primedDecoderCacheTotalBytes -= existing.byteCount
            if let idx = primedDecoderCacheOrder.firstIndex(of: digest) {
                primedDecoderCacheOrder.remove(at: idx)
            }
        }
        // Evict LRU entries until both entry count and byte budget permit insertion, while always
        // keeping the newest entry even if it alone exceeds maxPrimedDecoderCacheBytes.
        while !primedDecoderCacheOrder.isEmpty
            && (primedDecoderCacheOrder.count >= maxPrimedDecoderCacheEntries
                || (maxPrimedDecoderCacheBytes > 0 && primedDecoderCacheTotalBytes + byteCount > maxPrimedDecoderCacheBytes)) {
            let evictedKey = primedDecoderCacheOrder.removeFirst()
            if let removed = primedDecoderCache.removeValue(forKey: evictedKey) {
                primedDecoderCacheTotalBytes -= removed.byteCount
            }
        }
        primedDecoderCache[digest] = (snapshot: snapshot, byteCount: byteCount)
        primedDecoderCacheOrder.append(digest)
        primedDecoderCacheTotalBytes += byteCount
    }

    /// A constrained request shares the decoder allowance with the host voice
    /// and embedding caches. Keep an active voice usable even if no snapshot
    /// fits. Eviction never changes the reference, active streaming state or RNG.
    private func trimCloneStorage(_ context: CloneCacheContext, reserving additional: Int) -> Bool {
        func remaining() -> Int {
            let usage = cloneStorage(context.prompts)
            return max(0, maxPrimedDecoderCacheBytes - usage.voices - usage.prefixes - usage.snapshots)
        }
        func evict(_ key: String) {
            if let removed = primedDecoderCache.removeValue(forKey: key) {
                primedDecoderCacheTotalBytes -= removed.byteCount
            }
            primedDecoderCacheOrder.removeAll { $0 == key }
        }
        // Reserve the voice and the newest ICL prefix first. An impossible
        // replacement must not displace a smaller snapshot. Still enforce
        // the current cap even if this miss will not be admitted.
        let base = cloneStorage(context.prompts, keepingCurrentOnly: true)
        let requested = additional <= maxPrimedDecoderCacheBytes - base.voices - base.prefixes ? additional : 0
        func overLimit() -> Bool {
            let usage = cloneStorage(context.prompts)
            return usage.voices + usage.prefixes + usage.snapshots > maxPrimedDecoderCacheBytes - requested
        }
        while overLimit(), primedDecoderCacheOrder.count > 1 {
            let inactive = primedDecoderCacheOrder.dropLast()
            guard let largest = inactive.max(by: {
                (primedDecoderCache[$0]?.byteCount ?? 0) < (primedDecoderCache[$1]?.byteCount ?? 0)
            }) else { break }
            evict(largest)
        }
        while overLimit(), promptAssembler.dropOlderPrefix() {}
        if overLimit(), let last = primedDecoderCacheOrder.last { evict(last) }
        if overLimit(), requested == 0 { promptAssembler.clearPrefixCache() }
        return requested == additional && remaining() >= additional
    }

    private func primeStreamingDecoderReusingCache(
        refCodes: [Int32],
        refFrameCount: Int,
        cloneCache: CloneCacheContext? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws {
        if isCancelled?() == true { throw CancellationError() }
        let digest = maxPrimedDecoderCacheEntries > 0 ? Self.refCodesDigest(refCodes) : nil
        if let digest, let cached = primedDecoderCache[digest] {
            try mimiDecoder.restoreStreamingState(cached.snapshot)
            mimiDecoder.observeHistory("restored")
            mimiDecoder.historyPlan?.observe?("restoredBytes", refFrameCount, mimiDecoder.streamingScratchBytes)
            touchPrimedDecoderKey(digest)
            primedDecoderCacheHitCount += 1
            if let cloneCache, maxPrimedDecoderCacheBytes > 0, cloneCache.constrained() {
                _ = trimCloneStorage(cloneCache, reserving: 0)
            }
            return
        }
        let groups = talker.configuration.numCodeGroups
        let chunkFrames = Self.incrementalDecodeChunkFrames
        var offset = 0
        while offset < refFrameCount {
            if isCancelled?() == true { throw CancellationError() }
            let count = min(chunkFrames, refFrameCount - offset)
            let slice = Array(refCodes[(offset * groups) ..< ((offset + count) * groups)])
            _ = try mimiDecoder.streamingStep(codes: slice, frameCount: count)
            offset += count
        }
        mimiDecoder.observeHistory("primed")
        mimiDecoder.historyPlan?.observe?("primedBytes", refFrameCount, mimiDecoder.streamingScratchBytes)
        guard let digest else { return }
        if isCancelled?() == true { throw CancellationError() }
        let limited = maxPrimedDecoderCacheBytes > 0 && cloneCache?.constrained() == true
        if limited, let cloneCache {
            guard let bytes = mimiDecoder.snapshotPayloadBytes,
                  trimCloneStorage(cloneCache, reserving: bytes) else {
                mimiDecoder.historyPlan?.observe?("snapshotSkipped", refFrameCount, 0)
                return
            }
        }
        if let snapshot = mimiDecoder.snapshotStreamingState() {
            storePrimedDecoderSnapshot(snapshot, for: digest)
            if limited, let cloneCache {
                // Actual array capacity can exceed the preflight payload.
                _ = trimCloneStorage(cloneCache, reserving: 0)
            }
        }
    }

    private func decodeMatchingStreamingSchedule(
        codes: [[Int32]],
        firstChunkFrames: Int,
        laterChunkFrames: Int,
        primeCloneDecoder: Bool,
        refCodes: [Int32]?,
        refFrameCount: Int,
        observer: SynthesisObserver?,
        isCancelled: (() -> Bool)? = nil
    ) throws -> [Float] {
        mimiDecoder.resetStreamingState()
        defer { mimiDecoder.resetStreamingState() }
        let reference = primeCloneDecoder ? max(0, refFrameCount) : 0
        let limit = mimiDecoder.configuration.maxPositionEmbeddings
        mimiDecoder.historyPlan = .init(
            known: min(reference, limit) + min(codes.count, limit), reserve: 0, observe: observer?.onHistory
        )
        if primeCloneDecoder, let refCodes, refFrameCount > 0 {
            try primeStreamingDecoderReusingCache(
                refCodes: refCodes,
                refFrameCount: refFrameCount,
                isCancelled: isCancelled
            )
        }
        var audio: [Float] = []
        audio.reserveCapacity(codes.count * mimiDecoder.configuration.totalUpsample)
        var offset = 0
        var isFirst = true
        while offset < codes.count {
            if isCancelled?() == true { throw CancellationError() }
            let step = isFirst ? firstChunkFrames : laterChunkFrames
            let end = min(codes.count, offset + step)
            var flat: [Int32] = []
            flat.reserveCapacity((end - offset) * talker.configuration.numCodeGroups)
            for idx in offset ..< end {
                flat.append(contentsOf: codes[idx])
            }
            let chunk = try mimiDecoder.streamingStep(codes: flat, frameCount: end - offset)
            observer?.onDecode(end, chunk.count)
            audio.append(contentsOf: chunk)
            offset = end
            isFirst = false
        }
        mimiDecoder.observeHistory("decoderDone")
        observer?.beforeStateRelease?(mimiDecoder.allocatedStreamingKVCapacity)
        return audio
    }

    /// Incremental 25-frame streaming decode matching `Qwen3TTSModel.decodeQualityFirstWindow`:
    /// bounds transient Metal scratch buffers to ~55 MB on iOS (instead of 664 MB at T=300),
    /// keeps chunk-size invariance past 300 frames, reuses the cached primed reference state,
    /// and honors cooperative cancellation between chunks.
    private func decodeNonStreaming(
        codes: [[Int32]],
        primeCloneDecoder: Bool,
        refCodes: [Int32]?,
        refFrameCount: Int,
        observer: SynthesisObserver?,
        cloneCache: CloneCacheContext? = nil,
        isCancelled: (() -> Bool)? = nil
    ) throws -> [Float] {
        mimiDecoder.resetStreamingState()
        defer { mimiDecoder.resetStreamingState() }
        let reference = primeCloneDecoder ? max(0, refFrameCount) : 0
        let limit = mimiDecoder.configuration.maxPositionEmbeddings
        mimiDecoder.historyPlan = .init(
            known: min(reference, limit) + min(codes.count, limit), reserve: 0, observe: observer?.onHistory
        )
        if primeCloneDecoder, let refCodes, refFrameCount > 0 {
            try primeStreamingDecoderReusingCache(
                refCodes: refCodes,
                refFrameCount: refFrameCount,
                cloneCache: cloneCache,
                isCancelled: isCancelled
            )
        }
        let groups = talker.configuration.numCodeGroups
        let chunkFrames = Self.incrementalDecodeChunkFrames
        var audio: [Float] = []
        audio.reserveCapacity(codes.count * mimiDecoder.configuration.totalUpsample)
        var offset = 0
        while offset < codes.count {
            if isCancelled?() == true { throw CancellationError() }
            let end = min(codes.count, offset + chunkFrames)
            var flat: [Int32] = []
            flat.reserveCapacity((end - offset) * groups)
            for idx in offset ..< end {
                flat.append(contentsOf: codes[idx])
            }
            let chunk = try mimiDecoder.streamingStep(codes: flat, frameCount: end - offset)
            observer?.onDecode(end, chunk.count)
            audio.append(contentsOf: chunk)
            offset = end
        }
        mimiDecoder.observeHistory("decoderDone")
        observer?.beforeStateRelease?(mimiDecoder.allocatedStreamingKVCapacity)
        return audio
    }

    private static func refCodesDigest(_ codes: [Int32]) -> String {
        var hasher = SHA256()
        codes.withUnsafeBytes { bytes in
            unsafe hasher.update(bufferPointer: bytes)
        }
        let hexChars: [Character] = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f"]
        var out = ""
        out.reserveCapacity(64)
        for byte in hasher.finalize() {
            out.append(hexChars[Int(byte >> 4)])
            out.append(hexChars[Int(byte & 0x0F)])
        }
        return out
    }

    private static func ms(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) * 1e-15
    }
}

private extension ContinuousClock.Instant {
    var elapsed: Duration {
        duration(to: .now)
    }
}
