#if os(macOS)
import Darwin
#endif
import Dispatch
import Foundation
internal import VocelloMetal4Core
#if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
import VocelloQwen3Core
#endif

/// Single-owner Swift 6 actor encapsulating `Metal4Runtime`, the active
/// `Metal4Qwen3Synthesizer`, bounded voice-clone prompt cache, and on-demand
/// `Metal4AudioSealGenerator` for `QwenVoiceCore` (`R400-05`).
///
/// All GPU submissions, weight `mmap` residency attachments, hibernation, and
/// wake transitions run serialized inside this actor on a dedicated serial
/// `DispatchSerialQueue` off the `MainActor` and off Swift's cooperative thread
/// pool, so synchronous GPU waits never starve cooperative tasks.
actor Metal4SpeechEngineActor {
    struct LoadKey: Equatable, Sendable {
        let modelID: String
        let modelDirectory: URL
        let loadsCloneEncoders: Bool
        let slidingWindow: Int?
        let splitHalfRotary: Bool
        let mimiDecoderWeightPrecision: Metal4MimiDecoder.WeightPrecision

        #if os(macOS)
        /// Empty heap regions can stay charged after building the vocabulary
        /// and merge tables. Request the observed 18–22 MiB excess rounded up.
        func relieveTokenizerHeap(
            reused: Bool, admission: ProactiveModelAdmission?, request: (Int) -> Void
        ) throws {
            guard loadsCloneEncoders, !reused else { return }
            request(24 * 1024 * 1024)
            try Task.checkCancellation()
            try admission?.check()
        }
        #endif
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
    private var synthesizer: Metal4Qwen3Synthesizer?
    private var loadedKey: LoadKey?
    private var liveTokenizer: Metal4TokenizerLoader.Loaded?
    private var standaloneAudioSeal: (url: URL, generator: Metal4AudioSealGenerator)?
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
    /// already mapped (including fast `~22 ms` wake from hibernation).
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
            rt = try Metal4Runtime()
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
        #if os(macOS)
        // Ask the default malloc zone once, off the main actor and before
        // loading weights. A nil zone would request relief from all zones.
        try desired.relieveTokenizerHeap(reused: tokenizer.reused, admission: admission) { goal in
            guard let zone = unsafe malloc_default_zone() else { return }
            _ = unsafe malloc_zone_pressure_relief(zone, goal)
        }
        #endif
        let options = Metal4Qwen3Synthesizer.LoadOptions(
            kvCachePrecision: .fp16,
            mimiDecoderSlidingWindow: slidingWindow,
            mimiDecoderWeightPrecision: mimiDecoderWeightPrecision,
            mimiEncoderSplitHalfRotary: splitHalfRotary,
            loadSpeakerEncoder: loadsCloneEncoders,
            loadSpeechTokenizerEncoder: loadsCloneEncoders,
            deferSpeechTokenizerEncoder: loadsCloneEncoders,
            audioSealWeightsURL: nil
        )
        timing?.mark(.weightsBegin)
        let loaded = try rt.observingCompilation(timing) {
            try Metal4Qwen3Synthesizer(
                modelDirectory: desired.modelDirectory,
                tokenizer: tokenizer,
                runtime: rt,
                options: options
            )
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

    /// Fast hibernation (`~5 ms`): boundedly drains any in-flight GPU work,
    /// detaches every `MTLResidencySet`, issues `MADV_DONTNEED` on clean mapped
    /// weight pages, and clears transient prefix/primed-decoder caches while
    /// retaining parsed model metadata for instant `~22 ms` wake on the next take.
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
        synthesizer?.promptAssembler.clearPrefixCache()
        synthesizer?.clearPrimedDecoderCache()
        synthesizer?.trimIdleScratch()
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
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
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
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        let cache: Metal4Qwen3Synthesizer.CloneCacheContext?
        if case .voiceClone = request.mode {
            cache = .init(prompts: clonePromptCache.prompts) {
                #if os(iOS)
                IOSMemoryBudgetPolicy.iPhoneShippingDefault.band(for: .capture()) != .healthy
                #else
                NativeMemoryPolicyResolver.deviceClass() == .floor8GBMac
                #endif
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
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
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

    /// Runs GPU Metal 4 AudioSeal `0x56C0` publication marking (`~21 ms` for
    /// 5 s of speech) and immediately hibernates the standalone generator so
    /// AudioSeal never lingers in GPU residency between takes (CP-2).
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
            rt = try Metal4Runtime()
            runtime = rt
        }
        return try rt.observingBuffers(bufferObserver) {
            try watermark(pcm, weightsURL: weightsURL, runtime: rt)
        }
    }

    private func watermark(_ pcm: [Float], weightsURL: URL, runtime rt: Metal4Runtime) throws -> [Float] {
        let standardized = weightsURL.standardizedFileURL
        let generator: Metal4AudioSealGenerator
        if let cached = standaloneAudioSeal, cached.url == standardized {
            cached.generator.wake()
            generator = cached.generator
        } else {
            standaloneAudioSeal?.generator.hibernate()
            let created = try Metal4AudioSealGenerator(weightsURL: standardized, runtime: rt)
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
    /// encodes 24 kHz mono PCM through `Metal4MimiEncoder` and decodes via the
    /// production non-streaming 25-frame schedule on `Metal4MimiDecoder`,
    /// trimmed to `samples.count`.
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
        let decoded = try decodeProductionNonStreaming25Frame(
            mimiDecoder: synth.mimiDecoder,
            frames: codes
        )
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
        let mimiDecoder = synth.mimiDecoder
        let totalUpsample = max(1, mimiDecoder.configuration.totalUpsample)
        let maxSamples = 24_000 * 60
        let (estimatedSamples, sampleOverflow) = frames.count.multipliedReportingOverflow(by: totalUpsample)
        guard !sampleOverflow, estimatedSamples <= maxSamples else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripInput
        }
        if synth.isHibernated {
            synth.wake()
        }
        defer { drainAndTearDownIfPoisoned(timeoutMS: 100) }
        mimiDecoder.resetStreamingState()
        defer { mimiDecoder.resetStreamingState() }

        var incrementalAudio: [Float] = []
        incrementalAudio.reserveCapacity(estimatedSamples)
        for range in incrementalRanges {
            try Task.checkCancellation()
            let count = range.endExclusive - range.start
            guard count > 0 else { continue }
            let (flatCount, flatOverflow) = count.multipliedReportingOverflow(by: width)
            guard !flatOverflow else {
                throw VocelloQwen3EngineError.invalidCodecRoundTripInput
            }
            var flat: [Int32] = []
            flat.reserveCapacity(flatCount)
            for idx in range.start ..< range.endExclusive {
                flat.append(contentsOf: frames[idx])
            }
            let chunk = try mimiDecoder.streamingStep(codes: flat, frameCount: count)
            incrementalAudio.append(contentsOf: chunk)
        }

        try Task.checkCancellation()
        let fullAudio = try decodeProductionNonStreaming25Frame(
            mimiDecoder: mimiDecoder,
            frames: frames
        )
        return StartupReliabilityCodecReplayResult(
            incrementalAudio: incrementalAudio,
            fullAudio: fullAudio,
            sampleRate: synth.config.sampleRate
        )
    }

    private func decodeProductionNonStreaming25Frame(
        mimiDecoder: Metal4MimiDecoder,
        frames: [[Int32]]
    ) throws -> [Float] {
        guard let width = frames.first?.count, width > 0 else { return [] }
        let totalUpsample = max(1, mimiDecoder.configuration.totalUpsample)
        let maxSamples = 24_000 * 60
        let (estimatedSamples, sampleOverflow) = frames.count.multipliedReportingOverflow(by: totalUpsample)
        guard !sampleOverflow, estimatedSamples <= maxSamples else {
            throw VocelloQwen3EngineError.invalidCodecRoundTripInput
        }
        mimiDecoder.resetStreamingState()
        defer { mimiDecoder.resetStreamingState() }
        var audio: [Float] = []
        audio.reserveCapacity(estimatedSamples)
        let chunkFrames = 25
        var offset = 0
        while offset < frames.count {
            try Task.checkCancellation()
            let end = min(frames.count, offset + chunkFrames)
            let count = end - offset
            let (flatCount, flatOverflow) = count.multipliedReportingOverflow(by: width)
            guard !flatOverflow else {
                throw VocelloQwen3EngineError.invalidCodecRoundTripInput
            }
            var flat: [Int32] = []
            flat.reserveCapacity(flatCount)
            for idx in offset ..< end {
                flat.append(contentsOf: frames[idx])
            }
            let decoded = try mimiDecoder.streamingStep(codes: flat, frameCount: count)
            audio.append(contentsOf: decoded)
            offset = end
        }
        return audio
    }
    #endif

}
