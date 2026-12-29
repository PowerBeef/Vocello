import Dispatch
import Foundation
internal import VocelloMetal4Core
#if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
import VocelloQwen3Core
#endif

#if os(macOS)
/// The Mac app and the CLI speak sample for sample as shipped 3.2.1 did. The iPhone app does not yet.
private typealias SpeechEngine = ExactSynthesizer
private typealias Watermark = ExactAudioSeal
#else
private typealias SpeechEngine = Metal4Qwen3Synthesizer
private typealias Watermark = Metal4AudioSealGenerator
#endif

/// Single-owner Swift 6 actor encapsulating `Metal4Runtime`, the active speech engine,
/// bounded voice-clone prompt cache, and on-demand watermark for `QwenVoiceCore` (`R400-05`).
///
/// All GPU submissions, weight `mmap` residency attachments, hibernation, and
/// wake transitions run serialized inside this actor on a dedicated serial
/// `DispatchSerialQueue` off the `MainActor` and off Swift's cooperative thread
/// pool, so synchronous GPU waits never starve cooperative tasks.
actor Metal4SpeechEngineActor {
    /// Names the engine in the telemetry, because results of different engines cannot be compared.
    #if os(macOS)
    static let engineName = "metal4-exact"
    #else
    static let engineName = "metal4-native"
    #endif

    struct LoadKey: Equatable, Sendable {
        let modelID: String
        let modelDirectory: URL
        let loadsCloneEncoders: Bool
        let slidingWindow: Int?
        let splitHalfRotary: Bool
        let mimiDecoderWeightPrecision: Metal4MimiDecoder.WeightPrecision
    }

    static func defaultDerivedWeightsCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("Vocello/DerivedWeights", isDirectory: true)
    }

    private let gpuQueue = DispatchSerialQueue(
        label: "com.vocello.metal4.speech-engine",
        qos: .userInitiated
    )
    nonisolated var unownedExecutor: UnownedSerialExecutor {
        unsafe gpuQueue.asUnownedSerialExecutor()
    }

    struct ClonePromptIdentity: Sendable, Equatable {
        let conditioningDigest: String
        let epoch: UInt64
        let instance = UUID()
    }

    struct CachedClonePromptEntry: Sendable {
        let identity: ClonePromptIdentity
        let prompt: Metal4Qwen3VoiceClonePrompt
        let referenceAudioDigest: String?
        let normalizedReferenceAudioDigest: String?
    }

    private var runtime: Metal4Runtime?
    /// Previously poisoned runtimes whose GPU work did not finish within the
    /// bounded teardown wait. Retained here until `drainAllInFlightSubmissions(timeoutMS: 0)`
    /// confirms GPU completion so `RetainedInFlightSubmission` keeps mapped
    /// weight and temporary buffers alive (preventing premature `munmap`).
    private var retiringRuntimes: [Metal4Runtime] = []
    /// Monotonically incremented whenever a poisoned `Metal4Runtime` is retired,
    /// allowing callers (such as `Metal4GenerationBridge.runBatch`) to detect a
    /// fatal GPU fault even after `defer` has already torn down the runtime.
    private var runtimeFaultEpoch: UInt64 = 0
    private var synthesizer: SpeechEngine?
    private var loadedKey: LoadKey?
    private var liveTokenizer: Metal4TokenizerLoader.Loaded?
    private var standaloneAudioSeal: (url: URL, generator: Watermark)?
    /// A few device-policy slots, oldest first. A UI check never promotes a slot
    /// and never retains its prompt past eviction or a trim.
    struct ClonePromptCache {
        private var slots: [CachedClonePromptEntry] = []
        private let capacity: Int

        var prompts: [Metal4Qwen3VoiceClonePrompt] { slots.map(\.prompt) }

        init(capacity: Int) {
            self.capacity = max(1, capacity)
        }

        func contains(_ identity: ClonePromptIdentity, epoch: UInt64) -> Bool {
            identity.epoch == epoch && slots.contains { $0.identity == identity }
        }

        mutating func use(_ digest: String) -> CachedClonePromptEntry? {
            guard let index = slots.firstIndex(where: { $0.identity.conditioningDigest == digest }) else {
                return nil
            }
            let hit = slots.remove(at: index)
            slots.append(hit)
            return hit
        }

        mutating func store(_ entry: CachedClonePromptEntry) {
            slots.removeAll { $0.identity.conditioningDigest == entry.identity.conditioningDigest }
            slots.append(entry)
            if slots.count > capacity { slots.removeFirst() }
        }

        mutating func clear() {
            slots.removeAll()
        }
    }

    private var clonePromptCache: ClonePromptCache
    /// Monotonic lifecycle epoch incremented on every cold load, hibernate, and
    /// unload so an `ensureLoaded` suspended across `Metal4TokenizerLoader.load`
    /// never publishes a synthesizer onto a stopped or superseded actor.
    private var lifecycleEpoch: UInt64 = 0

    init(cloneCacheCapacity: Int = NativeMemoryPolicyResolver.cloneCacheCapacity()) {
        self.clonePromptCache = ClonePromptCache(capacity: cloneCacheCapacity)
    }

    func loadedModelID() -> String? {
        loadedKey?.modelID
    }

    func isHibernated() -> Bool {
        synthesizer?.isHibernated ?? false
    }

    func renderContext(captureLimits: Bool) -> (sampleRate: Int, limits: [String: String]) {
        let rate = synthesizer?.config.sampleRate ?? 24_000
        guard captureLimits, let synth = synthesizer else { return (rate, [:]) }
        let runtime = synth.runtime
        let caps = runtime.capabilities
        var notes = [
            "metal4MaxBufferBytes": String(caps.maxBufferLength),
            "metal4RecommendedWorkingSetBytes": String(caps.recommendedMaxWorkingSetBytes),
            "metal4TalkerSourceBytes": String(synth.talker.weightFileBytes),
            "metal4TalkerBufferBytes": String(synth.talker.weightBufferBytes),
            "metal4ValidatedPipelinesAtStart": String(runtime.validatedPipelineCount),
            "metal4MaxThreadgroupBytes": String(caps.maxThreadgroupMemoryLength),
            "metal4StaticThreadgroupPeakAtStart": String(runtime.peakStaticThreadgroupBytes),
            "metal4MatrixBackend": caps.matrixBackend.rawValue,
        ]
        if let family = caps.appleFamily { notes["metal4AppleFamily"] = String(family) }
        if let used = runtime.usesNeuralAccelerators { notes["metal4NeuralAccelerators"] = String(used) }
        return (rate, notes)
    }

    func attachedResidencySetCount() -> Int {
        runtime?.attachedResidencySetCount ?? 0
    }

    func runtimeFaultEpochValue() -> UInt64 {
        runtimeFaultEpoch
    }

    private func pruneRetiringRuntimes() {
        guard !retiringRuntimes.isEmpty else { return }
        retiringRuntimes.removeAll { $0.drainAllInFlightSubmissions(timeoutMS: 0) }
    }

    private func retireRuntime(_ rt: Metal4Runtime, timeoutMS: UInt64 = 100) {
        let drained = rt.drainAllInFlightSubmissions(timeoutMS: timeoutMS)
        if rt.isPoisoned {
            runtimeFaultEpoch &+= 1
        }
        standaloneAudioSeal?.generator.hibernate()
        standaloneAudioSeal = nil
        synthesizer?.hibernate()
        synthesizer = nil
        liveTokenizer = nil
        loadedKey = nil
        clonePromptCache.clear()
        if !drained {
            retiringRuntimes.append(rt)
        }
        if runtime === rt {
            runtime = nil
        }
    }

    private func drainAndTearDownIfPoisoned(timeoutMS: UInt64 = 100) {
        pruneRetiringRuntimes()
        guard let rt = runtime else { return }
        _ = rt.drainAllInFlightSubmissions(timeoutMS: timeoutMS)
        if rt.isPoisoned {
            retireRuntime(rt, timeoutMS: 0)
        }
    }

    /// Ensures the Metal 4 synthesizer for `modelID` at `modelDirectory` is
    /// mapped and awake. Returns `true` if a cold model load ran, `false` if
    /// already mapped, also when it had to wake from hibernation.
    func ensureLoaded(
        modelID: String,
        modelDirectory: URL,
        loadsCloneEncoders: Bool,
        hubCacheDirectory: URL,
        slidingWindow: Int?,
        splitHalfRotary: Bool,
        mimiDecoderWeightPrecision: Metal4MimiDecoder.WeightPrecision = .fp32,
        timing: Metal4SubmissionProfile? = nil,
        admission: ProactiveModelAdmission? = nil
    ) async throws -> Bool {
        try Task.checkCancellation()
        try admission?.check()
        pruneRetiringRuntimes()
        let desired = LoadKey(
            modelID: modelID,
            modelDirectory: modelDirectory.standardizedFileURL,
            loadsCloneEncoders: loadsCloneEncoders,
            slidingWindow: slidingWindow,
            splitHalfRotary: splitHalfRotary,
            mimiDecoderWeightPrecision: mimiDecoderWeightPrecision
        )
        if let current = loadedKey,
           let synth = synthesizer,
           runtime?.isPoisoned != true,
           current.modelID == desired.modelID,
           current.modelDirectory == desired.modelDirectory,
           current.slidingWindow == desired.slidingWindow,
           current.splitHalfRotary == desired.splitHalfRotary,
           current.mimiDecoderWeightPrecision == desired.mimiDecoderWeightPrecision,
           (!desired.loadsCloneEncoders || current.loadsCloneEncoders) {
            if synth.isHibernated {
                try admission?.check()
                timing?.mark(.resumeBegin)
                synth.wake()
                timing?.mark(.resumeEnd)
            }
            return false
        }

        // Release any prior mapped model before opening the new checkpoint so
        // peak footprint never stacks two models simultaneously.
        let reusable = runtime?.isPoisoned == false ? liveTokenizer : nil
        liveTokenizer = nil
        lifecycleEpoch &+= 1
        let loadEpoch = lifecycleEpoch
        if let existing = runtime, existing.isPoisoned {
            retireRuntime(existing, timeoutMS: 100)
        } else {
            synthesizer?.hibernate()
            synthesizer = nil
            loadedKey = nil
            clonePromptCache.clear()
        }

        let rt: Metal4Runtime
        if let existing = runtime, !existing.isPoisoned {
            rt = existing
        } else {
            rt = try Self.makeRuntime()
            runtime = rt
        }

        timing?.mark(.tokenizerBegin)
        let tokenizer = try await Metal4TokenizerLoader.load(
            fromModelDirectory: desired.modelDirectory,
            cacheDirectory: hubCacheDirectory,
            reusing: reusable
        )
        timing?.mark(tokenizer.reused ? .tokenizerReused : .tokenizerOpened)
        timing?.mark(.tokenizerEnd)
        // Guard against reentrant `unload()`, `hibernate()`, or a newer load
        // that occurred while tokenizer loading was suspended.
        guard lifecycleEpoch == loadEpoch, !Task.isCancelled else {
            throw CancellationError()
        }

        try admission?.check()
        timing?.mark(.weightsBegin)
        let loaded = try rt.observingCompilation(timing) {
            try Self.open(desired, tokenizer: tokenizer, runtime: rt)
        }
        timing?.mark(.weightsEnd)
        do {
            try Task.checkCancellation()
            try admission?.check()
            try loaded.warmResidency()
            timing?.mark(.residencyEnd)
        } catch {
            loaded.hibernate()
            drainAndTearDownIfPoisoned(timeoutMS: 100)
            throw error
        }
        synthesizer = loaded
        liveTokenizer = tokenizer
        loadedKey = desired
        return true
    }

    private static func makeRuntime() throws -> Metal4Runtime {
        let runtime = try Metal4Runtime()
        #if os(macOS)
        runtime.allowsNeuralAccelerators = allowsNeuralAccelerators()
        #endif
        return runtime
    }

    #if os(macOS)
    /// A Mac that has the neural accelerators can run the kernels of one that does not, to compare and time
    /// them. The samples must stay the same.
    static func allowsNeuralAccelerators(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        RuntimeDebugGate.value(for: "QWENVOICE_NEURAL_ACCELERATORS", environment: environment) != "off"
    }
    #endif

    private static func open(
        _ key: LoadKey, tokenizer: any Metal4TextTokenizer, runtime: Metal4Runtime
    ) throws -> SpeechEngine {
        #if os(macOS)
        guard key.slidingWindow == nil, !key.splitHalfRotary else {
            throw MLXTTSEngineError.unsupportedRequest(
                "The exact 3.2.1 engine has no other decoder window or encoder rotary."
            )
        }
        return try ExactSynthesizer(
            modelDirectory: key.modelDirectory, tokenizer: tokenizer, runtime: runtime,
            analysesVoices: key.loadsCloneEncoders
        )
        #else
        return try Metal4Qwen3Synthesizer(
            modelDirectory: key.modelDirectory,
            tokenizer: tokenizer,
            runtime: runtime,
            options: .init(
                kvCachePrecision: .fp16,
                mimiDecoderSlidingWindow: key.slidingWindow,
                mimiDecoderWeightPrecision: key.mimiDecoderWeightPrecision,
                mimiEncoderSplitHalfRotary: key.splitHalfRotary,
                loadSpeakerEncoder: key.loadsCloneEncoders,
                loadSpeechTokenizerEncoder: key.loadsCloneEncoders,
                deferSpeechTokenizerEncoder: key.loadsCloneEncoders,
                audioSealWeightsURL: nil
            )
        )
        #endif
    }

    /// Fast hibernation: boundedly drains any in-flight GPU work, detaches every
    /// `MTLResidencySet`, issues `MADV_DONTNEED` on clean mapped weight pages and
    /// drops what a take can build again. The parsed files and the pipelines stay,
    /// so the next take starts without loading the model.
    /// Returns `false` when no synthesizer remains hibernated (including when a
    /// poisoned runtime forced a full teardown).
    @discardableResult
    func hibernate() -> Bool {
        lifecycleEpoch &+= 1
        liveTokenizer = nil
        pruneRetiringRuntimes()
        if let rt = runtime {
            _ = rt.drainAllInFlightSubmissions(timeoutMS: 100)
            if rt.isPoisoned {
                retireRuntime(rt, timeoutMS: 0)
                return false
            }
        }
        standaloneAudioSeal?.generator.hibernate()
        standaloneAudioSeal = nil
        clonePromptCache.clear()
        guard let synth = synthesizer else { return false }
        synth.hibernate()
        return true
    }

    /// Drops the resident synthesizer and cached prompts completely, draining any
    /// in-flight GPU submissions first and retiring a poisoned runtime so the
    /// next request starts on a clean command queue and allocator.
    func unload() {
        lifecycleEpoch &+= 1
        liveTokenizer = nil
        pruneRetiringRuntimes()
        if let rt = runtime {
            _ = rt.drainAllInFlightSubmissions(timeoutMS: 100)
            if rt.isPoisoned {
                retireRuntime(rt, timeoutMS: 0)
                return
            }
        }
        standaloneAudioSeal?.generator.hibernate()
        standaloneAudioSeal = nil
        synthesizer?.hibernate()
        synthesizer = nil
        loadedKey = nil
        clonePromptCache.clear()
    }

    /// Clears transient Clone caches and idle prefill/decoder scratch while keeping weights mapped.
    func clearTransientCaches() {
        synthesizer?.clearTransientCaches()
        clonePromptCache.clear()
    }

    /// Returns a cached voice-clone prompt and its precomputed source/normalized
    /// file digests without normalizing, hashing, or decoding the WAV again (`S-04`).
    func cachedClonePrompt(for conditioningDigest: String) -> CachedClonePromptEntry? {
        clonePromptCache.use(conditioningDigest)
    }

    func hasClonePrompt(_ identity: ClonePromptIdentity) -> Bool {
        loadedKey != nil && clonePromptCache.contains(identity, epoch: lifecycleEpoch)
    }

    /// The loaded engine, awake.
    private func activeSynthesizer() throws -> SpeechEngine {
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
        return synth
    }

    func extractClonePrompt(
        referenceAudio24kHz: [Float],
        refText: String?,
        iclMode: Bool,
        conditioningDigest: String,
        trimAndFadeEdges: Bool,
        trailingSilenceSamples: Int,
        referenceAudioDigest: String? = nil,
        normalizedReferenceAudioDigest: String? = nil,
        admission: ProactiveModelAdmission? = nil,
        bufferObserver: Metal4Runtime.BufferObserver? = nil
    ) throws -> CachedClonePromptEntry {
        try Task.checkCancellation()
        try admission?.check()
        if let cached = cachedClonePrompt(for: conditioningDigest) { return cached }
        let synth = try activeSynthesizer()
        try Task.checkCancellation()
        try admission?.check()
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        let prompt = try synth.runtime.observingBuffers(bufferObserver) {
            try synth.extractVoiceClonePrompt(
                referenceAudio24kHz: referenceAudio24kHz,
                refText: refText,
                iclMode: iclMode,
                trimAndFadeEdges: trimAndFadeEdges,
                trailingSilenceSamples: trailingSilenceSamples,
                beforeSubmit: {
                    try Task.checkCancellation()
                    try admission?.check()
                }
            )
        }
        try Task.checkCancellation()
        try admission?.check()
        let entry = CachedClonePromptEntry(
            identity: ClonePromptIdentity(conditioningDigest: conditioningDigest, epoch: lifecycleEpoch),
            prompt: prompt,
            referenceAudioDigest: referenceAudioDigest,
            normalizedReferenceAudioDigest: normalizedReferenceAudioDigest
        )
        clonePromptCache.store(entry)
        return entry
    }

    func synthesizeSingle(
        _ request: Metal4Qwen3Synthesizer.SynthesisRequest,
        onAudioChunk: (@Sendable ([Float]) throws -> Void)? = nil,
        retainAudio: Bool = true,
        observer: Metal4Qwen3Synthesizer.SynthesisObserver? = nil,
        bufferObserver: Metal4Runtime.BufferObserver? = nil,
        timing: Metal4SubmissionProfile? = nil,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Metal4Qwen3Synthesizer.SynthesisResult {
        if isCancelled() || Task.isCancelled {
            throw CancellationError()
        }
        let synth = try activeSynthesizer()
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        #if os(macOS)
        return try synth.runtime.observingBuffers(bufferObserver, timing: timing) {
            try synth.synthesize(
                request,
                onAudioChunk: onAudioChunk,
                retainAudio: retainAudio,
                observer: observer,
                isCancelled: isCancelled
            )
        }
        #else
        let cache: Metal4Qwen3Synthesizer.CloneCacheContext?
        if case .voiceClone = request.mode {
            cache = .init(prompts: clonePromptCache.prompts) {
                IOSMemoryBudgetPolicy.iPhoneShippingDefault.band(for: .capture()) != .healthy
            }
        } else {
            cache = nil
        }
        return try synth.runtime.observingBuffers(bufferObserver, timing: timing) {
            try synth.synthesize(
                request,
                onAudioChunk: onAudioChunk,
                retainAudio: retainAudio,
                observer: observer,
                cloneCache: cache,
                isCancelled: isCancelled
            )
        }
        #endif
    }

    func synthesizeBatch(
        _ requests: [Metal4Qwen3Synthesizer.SynthesisRequest],
        batchSize: Int,
        onSegment0AudioChunk: (@Sendable ([Float]) throws -> Void)? = nil,
        onSegmentCompleted: (@Sendable (Int, Metal4Qwen3Synthesizer.SynthesisResult) throws -> Void)? = nil,
        observers: [Metal4Qwen3Synthesizer.SynthesisObserver?] = [],
        bufferObserver: Metal4Runtime.BufferObserver? = nil,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [Metal4Qwen3Synthesizer.SynthesisResult] {
        if isCancelled() || Task.isCancelled {
            throw CancellationError()
        }
        let synth = try activeSynthesizer()
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        return try synth.runtime.observingBuffers(bufferObserver) {
            try synth.synthesizeBatch(
                requests,
                batchSize: batchSize,
                onSegment0AudioChunk: onSegment0AudioChunk,
                onSegmentCompleted: onSegmentCompleted,
                observers: observers,
                isCancelled: isCancelled
            )
        }
    }

    /// Runs GPU Metal 4 AudioSeal `0x56C0` publication marking and immediately
    /// hibernates the standalone generator so AudioSeal never lingers in GPU
    /// residency between takes (CP-2).
    func markPCM(
        _ pcm: [Float], weightsURL: URL, bufferObserver: Metal4Runtime.BufferObserver? = nil
    ) throws -> [Float] {
        try Task.checkCancellation()
        pruneRetiringRuntimes()
        if let existing = runtime, existing.isPoisoned {
            retireRuntime(existing, timeoutMS: 100)
        }
        let rt: Metal4Runtime
        if let existing = runtime {
            rt = existing
        } else {
            rt = try Self.makeRuntime()
            runtime = rt
        }
        return try rt.observingBuffers(bufferObserver) {
            try watermark(pcm, weightsURL: weightsURL, runtime: rt)
        }
    }

    private func watermark(_ pcm: [Float], weightsURL: URL, runtime rt: Metal4Runtime) throws -> [Float] {
        let standardized = weightsURL.standardizedFileURL
        let generator: Watermark
        if let cached = standaloneAudioSeal, cached.url == standardized {
            cached.generator.wake()
            generator = cached.generator
        } else {
            standaloneAudioSeal?.generator.hibernate()
            let created = try Watermark(weightsURL: standardized, runtime: rt)
            standaloneAudioSeal = (url: standardized, generator: created)
            generator = created
        }
        defer {
            _ = rt.drainAllInFlightSubmissions(timeoutMS: 100)
            generator.hibernate()
            if rt.isPoisoned {
                retireRuntime(rt, timeoutMS: 0)
            }
        }
        try Task.checkCancellation()
        return try generator.watermark(pcm: pcm)
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
    /// Diagnostics-only Mimi codec round trip (audio QC population N2):
    /// encodes 24 kHz mono PCM and decodes it in the steps of a take that does
    /// not stream, trimmed to `samples.count`.
    func codecRoundTrip(
        samples: [Float],
        trailingSilenceSamples: Int = 0
    ) throws -> (codes: [[Int32]], audio: [Float], sampleRate: Int) {
        try Task.checkCancellation()
        let maxSamples = 24_000 * 60
        guard !samples.isEmpty,
              trailingSilenceSamples >= 0,
              samples.allSatisfy(\.isFinite) else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripInput
        }
        let (totalInputSamples, overflow) = samples.count.addingReportingOverflow(trailingSilenceSamples)
        guard !overflow, totalInputSamples <= maxSamples else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripInput
        }
        guard let synth = synthesizer else {
            throw VocelloQwen3EngineError.noLoadedModel
        }
        guard synth.canEncodeReference else {
            throw VocelloQwen3EngineError.speechTokenizerEncoderUnavailable
        }
        if synth.isHibernated {
            synth.wake()
        }
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        let encInput: [Float]
        if trailingSilenceSamples > 0 {
            encInput = samples + [Float](repeating: 0, count: trailingSilenceSamples)
        } else {
            encInput = samples
        }
        try Task.checkCancellation()
        let encoded = try synth.encodeReference(monoPCM: encInput, beforeSubmit: {
            try Task.checkCancellation()
        })
        try Task.checkCancellation()
        let qCount = encoded.numQuantizers
        guard encoded.frameCount > 0, qCount > 0 else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripOutput
        }
        let (expectedCodeCount, codeOverflow) = encoded.frameCount.multipliedReportingOverflow(by: qCount)
        guard !codeOverflow, encoded.codes.count >= expectedCodeCount else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripOutput
        }
        var codes: [[Int32]] = []
        codes.reserveCapacity(encoded.frameCount)
        for frame in 0 ..< encoded.frameCount {
            let base = frame * qCount
            codes.append(Array(encoded.codes[base ..< (base + qCount)]))
        }
        let decoded = try synth.decode(steps: Self.wholeSteps(codes))
        guard decoded.count >= samples.count else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripOutput
        }
        return (codes, Array(decoded.prefix(samples.count)), synth.config.sampleRate)
    }

    /// Diagnostics-only startup-reliability codec trace replay: decodes
    /// `frames` both incrementally along `incrementalRanges` and via the
    /// production non-streaming 25-frame schedule.
    func replayCodecTrace(
        frames: [[Int32]],
        incrementalRanges: [StartupReliabilityCodecFrameRange]
    ) throws -> StartupReliabilityCodecReplayResult {
        try Task.checkCancellation()
        guard !frames.isEmpty, let width = frames.first?.count, width > 0,
              frames.allSatisfy({ $0.count == width }) else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripInput
        }
        for range in incrementalRanges {
            guard range.start >= 0,
                  range.start <= range.endExclusive,
                  range.endExclusive <= frames.count else {
                throw VocelloQwen3EngineError.invalidCodecRoundTripInput
            }
        }
        guard let synth = synthesizer else {
            throw VocelloQwen3EngineError.noLoadedModel
        }
        // A minute of audio.
        guard frames.count <= 24_000 * 60 / 1_920 else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripInput
        }
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        return StartupReliabilityCodecReplayResult(
            incrementalAudio: try synth.decode(
                steps: incrementalRanges.map { Array(frames[$0.start ..< $0.endExclusive]) }
            ),
            fullAudio: try synth.decode(steps: Self.wholeSteps(frames)),
            sampleRate: synth.config.sampleRate
        )
    }

    /// The steps of a take that does not stream.
    private static func wholeSteps(_ frames: [[Int32]]) -> [[[Int32]]] {
        stride(from: 0, to: frames.count, by: 25).map { Array(frames[$0 ..< min($0 + 25, frames.count)]) }
    }
    #endif

}
