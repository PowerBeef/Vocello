import Foundation
internal import VocelloMetal4Core

/// Single-owner Swift 6 actor encapsulating `Metal4Runtime`, the active
/// `Metal4Qwen3Synthesizer`, bounded voice-clone prompt cache, and on-demand
/// `Metal4AudioSealGenerator` for `QwenVoiceCore` (`R400-05`).
///
/// All GPU submissions, weight `mmap` residency attachments, hibernation, and
/// wake transitions run serialized inside this actor off the `MainActor`.
/// Note (`R400-06`): synchronous GPU waits inside `synthesizeSingle` /
/// `synthesizeBatch` occupy one cooperative pool thread while active; moving to
/// a dedicated serial executor or async `MTLSharedEventListener` is tracked for
/// the `R400-06` latency qualification pass.
actor Metal4SpeechEngineActor {
    struct LoadKey: Equatable, Sendable {
        let modelID: String
        let modelDirectory: URL
        let loadsCloneEncoders: Bool
        let slidingWindow: Int?
        let splitHalfRotary: Bool
    }

    private var runtime: Metal4Runtime?
    private var synthesizer: Metal4Qwen3Synthesizer?
    private var loadedKey: LoadKey?
    private var standaloneAudioSeal: (url: URL, generator: Metal4AudioSealGenerator)?
    private var clonePromptCache: [String: Metal4Qwen3VoiceClonePrompt] = [:]
    private var clonePromptLRUOrder: [String] = []
    private let cloneCacheCapacity: Int
    /// Monotonic lifecycle epoch incremented on every cold load, hibernate, and
    /// unload so an `ensureLoaded` suspended across `Metal4TokenizerLoader.load`
    /// never publishes a synthesizer onto a stopped or superseded actor.
    private var lifecycleEpoch: UInt64 = 0

    init(cloneCacheCapacity: Int = NativeMemoryPolicyResolver.cloneCacheCapacity()) {
        self.cloneCacheCapacity = max(1, cloneCacheCapacity)
    }

    func loadedModelID() -> String? {
        loadedKey?.modelID
    }

    func isHibernated() -> Bool {
        synthesizer?.isHibernated ?? false
    }

    func sampleRate() -> Int {
        synthesizer?.config.sampleRate ?? 24_000
    }

    func attachedResidencySetCount() -> Int {
        runtime?.attachedResidencySetCount ?? 0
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
        splitHalfRotary: Bool
    ) async throws -> Bool {
        let desired = LoadKey(
            modelID: modelID,
            modelDirectory: modelDirectory.standardizedFileURL,
            loadsCloneEncoders: loadsCloneEncoders,
            slidingWindow: slidingWindow,
            splitHalfRotary: splitHalfRotary
        )
        if let current = loadedKey,
           let synth = synthesizer,
           current.modelID == desired.modelID,
           current.modelDirectory == desired.modelDirectory,
           current.slidingWindow == desired.slidingWindow,
           current.splitHalfRotary == desired.splitHalfRotary,
           (!desired.loadsCloneEncoders || current.loadsCloneEncoders) {
            if synth.isHibernated {
                synth.wake()
            }
            return false
        }

        // Release any prior mapped model before opening the new checkpoint so
        // peak footprint never stacks two models simultaneously.
        lifecycleEpoch &+= 1
        let loadEpoch = lifecycleEpoch
        synthesizer?.hibernate()
        synthesizer = nil
        loadedKey = nil
        clonePromptCache.removeAll(keepingCapacity: false)
        clonePromptLRUOrder.removeAll(keepingCapacity: false)

        let rt: Metal4Runtime
        if let existing = runtime {
            rt = existing
        } else {
            rt = try Metal4Runtime()
            runtime = rt
        }

        let tokenizer = try await Metal4TokenizerLoader.load(
            fromModelDirectory: desired.modelDirectory,
            cacheDirectory: hubCacheDirectory
        )
        // Guard against reentrant `unload()`, `hibernate()`, or a newer load
        // that occurred while tokenizer loading was suspended.
        guard lifecycleEpoch == loadEpoch, !Task.isCancelled else {
            throw CancellationError()
        }

        let options = Metal4Qwen3Synthesizer.LoadOptions(
            kvCachePrecision: .fp16,
            mimiDecoderSlidingWindow: slidingWindow,
            mimiEncoderSplitHalfRotary: splitHalfRotary,
            loadSpeakerEncoder: loadsCloneEncoders,
            loadSpeechTokenizerEncoder: loadsCloneEncoders,
            audioSealWeightsURL: nil
        )
        let loaded = try Metal4Qwen3Synthesizer(
            modelDirectory: desired.modelDirectory,
            tokenizer: tokenizer,
            runtime: rt,
            options: options
        )
        synthesizer = loaded
        loadedKey = desired
        return true
    }

    /// Fast hibernation (`~5 ms`): detaches every `MTLResidencySet`, issues
    /// `MADV_DONTNEED` on clean mapped weight pages, and clears transient
    /// prefix/primed-decoder caches while retaining parsed model metadata for
    /// instant `~22 ms` wake on the next take.
    @discardableResult
    func hibernate() -> Bool {
        lifecycleEpoch &+= 1
        standaloneAudioSeal?.generator.hibernate()
        standaloneAudioSeal = nil
        clonePromptCache.removeAll(keepingCapacity: false)
        clonePromptLRUOrder.removeAll(keepingCapacity: false)
        guard let synth = synthesizer else { return false }
        synth.hibernate()
        return true
    }

    /// Drops the resident synthesizer and cached prompts completely.
    func unload() {
        lifecycleEpoch &+= 1
        standaloneAudioSeal?.generator.hibernate()
        standaloneAudioSeal = nil
        synthesizer?.hibernate()
        synthesizer = nil
        loadedKey = nil
        clonePromptCache.removeAll(keepingCapacity: false)
        clonePromptLRUOrder.removeAll(keepingCapacity: false)
    }

    /// Clears only transient clone caches while keeping weights mapped.
    func clearTransientCaches() {
        synthesizer?.promptAssembler.clearPrefixCache()
        synthesizer?.clearPrimedDecoderCache()
        clonePromptCache.removeAll(keepingCapacity: false)
        clonePromptLRUOrder.removeAll(keepingCapacity: false)
    }

    func extractClonePrompt(
        referenceAudio24kHz: [Float],
        refText: String?,
        iclMode: Bool,
        conditioningDigest: String,
        trimAndFadeEdges: Bool,
        trailingSilenceSamples: Int
    ) throws -> Metal4Qwen3VoiceClonePrompt {
        if let cached = clonePromptCache[conditioningDigest] {
            touchClonePromptKey(conditioningDigest)
            return cached
        }
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
        let prompt = try synth.extractVoiceClonePrompt(
            referenceAudio24kHz: referenceAudio24kHz,
            refText: refText,
            iclMode: iclMode,
            trimAndFadeEdges: trimAndFadeEdges,
            trailingSilenceSamples: trailingSilenceSamples
        )
        storeClonePrompt(prompt, for: conditioningDigest)
        return prompt
    }

    func synthesizeSingle(
        _ request: Metal4Qwen3Synthesizer.SynthesisRequest,
        onAudioChunk: (@Sendable ([Float]) throws -> Void)? = nil,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> Metal4Qwen3Synthesizer.SynthesisResult {
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
        return try synth.synthesize(
            request,
            onAudioChunk: onAudioChunk,
            isCancelled: isCancelled
        )
    }

    func synthesizeBatch(
        _ requests: [Metal4Qwen3Synthesizer.SynthesisRequest],
        batchSize: Int,
        onSegment0AudioChunk: (@Sendable ([Float]) throws -> Void)? = nil,
        onSegmentCompleted: (@Sendable (Int, Metal4Qwen3Synthesizer.SynthesisResult) throws -> Void)? = nil,
        isCancelled: @escaping @Sendable () -> Bool
    ) throws -> [Metal4Qwen3Synthesizer.SynthesisResult] {
        guard let synth = synthesizer else {
            throw MLXTTSEngineError.notInitialized
        }
        if synth.isHibernated {
            synth.wake()
        }
        return try synth.synthesizeBatch(
            requests,
            batchSize: batchSize,
            onSegment0AudioChunk: onSegment0AudioChunk,
            onSegmentCompleted: onSegmentCompleted,
            isCancelled: isCancelled
        )
    }

    /// Runs GPU Metal 4 AudioSeal `0x56C0` publication marking (`~21 ms` for
    /// 5 s of speech) and immediately hibernates the standalone generator so
    /// AudioSeal never lingers in GPU residency between takes (CP-2).
    func markPCM(_ pcm: [Float], weightsURL: URL) throws -> [Float] {
        let rt: Metal4Runtime
        if let existing = runtime {
            rt = existing
        } else {
            rt = try Metal4Runtime()
            runtime = rt
        }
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
        defer { generator.hibernate() }
        return try generator.watermark(pcm: pcm)
    }

    private func touchClonePromptKey(_ key: String) {
        clonePromptLRUOrder.removeAll { $0 == key }
        clonePromptLRUOrder.append(key)
    }

    private func storeClonePrompt(_ prompt: Metal4Qwen3VoiceClonePrompt, for key: String) {
        clonePromptCache[key] = prompt
        touchClonePromptKey(key)
        while clonePromptLRUOrder.count > cloneCacheCapacity {
            let evicted = clonePromptLRUOrder.removeFirst()
            clonePromptCache.removeValue(forKey: evicted)
        }
    }
}
