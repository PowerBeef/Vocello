import CryptoKit
import Foundation

/// Minimal zero-dependency text tokenizer boundary so `VocelloMetal4Core` stays independent of
/// `swift-transformers` / `Hub` while accepting `Tokenizers.Tokenizer` via a 3-line host adapter.
public protocol Metal4TextTokenizer: Sendable {
    func encode(text: String) -> [Int]
}

/// Exact port of `Qwen3ChatTemplateText` (P05-02, A-18) and `Qwen3ICLTargetText` (A-11).
public enum Metal4Qwen3ChatTemplateText {
    public static let controlTokenPattern =
        #"<\|[A-Za-z0-9_]+\|>|<tts_[A-Za-z0-9_]+>|</?(?:think|tool_call|tool_response)>"#

    public static func composed(_ text: String) -> String {
        text.utf8.allSatisfy { $0 < 0x80 } ? text : text.precomposedStringWithCanonicalMapping
    }

    public static func neutralizingControlTokens(_ text: String) -> String {
        guard text.contains("<") else { return text }
        return text.replacingOccurrences(
            of: controlTokenPattern,
            with: " ",
            options: .regularExpression
        )
    }

    public static func preparedForTemplate(_ text: String) -> String {
        neutralizingControlTokens(composed(text))
    }

    /// A-11: prefixes a single leading space before spaced-script ICL clone targets while leaving
    /// Han/kana targets directly joined to the reference transcript.
    public static func iclBoundaryMarked(_ text: String, onlyBeforeSpacedScripts: Bool = true) -> String {
        let target = text.drop(while: { $0.isWhitespace })
        if onlyBeforeSpacedScripts,
           let first = target.first(where: { $0.isLetter }),
           isUnspacedScript(first) {
            return String(target)
        }
        return " " + target
    }

    public static func isUnspacedScript(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else {
            return false
        }
        switch scalar.value {
        case 0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F,
             0x3005 ... 0x3007, 0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF,
             0x20000 ... 0x323AF, 0x2F800 ... 0x2FA1F:
            return true
        default:
            return false
        }
    }
}

/// Exact port of `Qwen3TTSReferenceAudio` (G-07 / RF-52 edge trimming + cosine fade, A-12 padding).
public enum Metal4Qwen3ReferenceAudio {
    public static let sampleRate = 24_000
    public static let defaultCodecEncodeTrailingSilenceSamples = 0

    /// Trims silent edges (-50 dB below loudest 10 ms RMS window and >= -70 dBFS) with a 100 ms
    /// safety margin on both ends, then applies a 10 ms half-raised-cosine fade-in/out.
    public static func edgesTrimmedAndFaded(_ samples: [Float]) -> [Float] {
        let window = sampleRate / 100
        let margin = sampleRate / 10
        let fade = sampleRate / 100
        guard samples.count >= 2 * window else {
            return samples
        }
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / window + 1)
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + window)
            var energy: Float = 0
            for index in start ..< end {
                energy += samples[index] * samples[index]
            }
            levels.append((energy / Float(end - start)).squareRoot())
            start = end
        }
        guard let loudest = levels.max(), loudest > 0 else {
            return samples
        }
        let threshold = max(loudest * Float(pow(10.0, -50.0 / 20.0)), Float(pow(10.0, -70.0 / 20.0)))
        guard let first = levels.firstIndex(where: { $0 >= threshold }),
              let last = levels.lastIndex(where: { $0 >= threshold })
        else {
            return samples
        }
        let lower = max(0, first * window - margin)
        let upper = min(samples.count, (last + 1) * window + margin)
        var kept = Array(samples[lower ..< upper])
        let ramp = min(fade, kept.count / 2)
        for index in 0 ..< ramp {
            let gain = 0.5 - 0.5 * cos(Float.pi * Float(index) / Float(ramp))
            kept[index] *= gain
            kept[kept.count - 1 - index] *= gain
        }
        return kept
    }

    public static func encoderInput(_ samples: [Float], trailingSilenceSamples: Int = 0) -> [Float] {
        guard trailingSilenceSamples > 0 else { return samples }
        var out = samples
        out.append(contentsOf: repeatElement(0.0, count: trailingSilenceSamples))
        return out
    }
}

public enum Metal4Qwen3TextConditioningMode: String, Sendable, Equatable {
    case streamingTrailingText = "streaming_trailing_text"
    case fullTextNonStreaming = "full_text_non_streaming"
}

/// Portable, value-typed voice-clone conditioning prompt (zero MLX dependency).
public struct Metal4Qwen3VoiceClonePrompt: Sendable, Equatable {
    public let speakerEmbedding: [Float]?
    /// Row-major `[refFrameCount, numCodeGroups]` reference Mimi codec tokens (when `iclMode == true`).
    public let refCodes: [Int32]?
    public let refFrameCount: Int
    public let refText: String?
    public let iclMode: Bool

    public init(
        speakerEmbedding: [Float]?,
        refCodes: [Int32]? = nil,
        refFrameCount: Int = 0,
        refText: String? = nil,
        iclMode: Bool
    ) {
        self.speakerEmbedding = speakerEmbedding
        self.refCodes = refCodes
        self.refFrameCount = refFrameCount
        self.refText = refText
        self.iclMode = iclMode
    }
}

/// Fully assembled Talker prefill and decode-step text embeddings ready for `Metal4TalkerEngine`
/// or `Metal4TalkerBatchSession`.
public struct Metal4Qwen3PromptInputs: Sendable, Equatable {
    public let inputEmbeddings: [Float]
    public let seqLen: Int
    public let trailingTextEmbeddings: [[Float]]
    public let ttsPadEmbedding: [Float]
    public let refCodes: [Int32]?
    public let refFrameCount: Int
    public let targetTokenCount: Int
    public let prefixCacheHit: Bool

    public init(
        inputEmbeddings: [Float],
        seqLen: Int,
        trailingTextEmbeddings: [[Float]],
        ttsPadEmbedding: [Float],
        refCodes: [Int32]?,
        refFrameCount: Int,
        targetTokenCount: Int,
        prefixCacheHit: Bool
    ) {
        self.inputEmbeddings = inputEmbeddings
        self.seqLen = seqLen
        self.trailingTextEmbeddings = trailingTextEmbeddings
        self.ttsPadEmbedding = ttsPadEmbedding
        self.refCodes = refCodes
        self.refFrameCount = refFrameCount
        self.targetTokenCount = targetTokenCount
        self.prefixCacheHit = prefixCacheHit
    }

    /// Returns the text embedding to add to the committed codec embedding at decode step `stepIndex >= 1`.
    public func textEmbedding(forDecodeStep stepIndex: Int) -> [Float] {
        let trailingIndex = stepIndex - 1
        if trailingIndex >= 0 && trailingIndex < trailingTextEmbeddings.count {
            return trailingTextEmbeddings[trailingIndex]
        }
        return ttsPadEmbedding
    }
}

/// Assembles Qwen3-TTS prompt embeddings for Custom Voice, Voice Design, and Voice Clone (ICL and
/// speaker-only) using `Metal4TalkerEngine`'s zero-residency `embedTextProjected`, `embedCodec`,
/// and `sumCodecEmbeddings` GPU kernels.
public final class Metal4Qwen3PromptAssembler {
    public static let minimumChatTemplateTokenCount = 9 // 3 role + >=1 text + 5 tail

    #if os(iOS)
    public static let defaultMaxPrefixCacheEntries = 2
    #else
    public static let defaultMaxPrefixCacheEntries = 16
    #endif

    private struct CachedPrefix {
        let inputPrefixEmbeds: [Float]
        let prefixSeqLen: Int
        let codecPadEmbed: [Float]
        let codecLastEmbed: [Float]
        let ttsEosEmbed: [Float]
        let ttsPadEmbed: [Float]
    }

    private struct PrefixCacheKey: Hashable {
        let mode: String
        let language: String
        let speaker: String?
        let instruct: String?
    }

    private struct ICLPrefixCacheKey: Hashable {
        let language: String
        let refText: String
        let roleIDs: [Int]
        let refFrameCount: Int
        let refCodesDigest: Data
        let speakerDigest: Data?
    }

    private struct CachedICLPrefix {
        let staticHeadEmbeds: [Float]
        let headSeqLen: Int
        let staticTailEmbeds: [Float]
        let tailSeqLen: Int
        let codecPad: [Float]
        let ttsPad: [Float]
    }

    public let config: Metal4Qwen3Config
    private let tokenizer: any Metal4TextTokenizer
    private let talker: Metal4TalkerEngine
    private let maxPrefixCacheEntries: Int
    private var prefixCache: [PrefixCacheKey: CachedPrefix] = [:]
    private var prefixCacheOrder: [PrefixCacheKey] = []
    private var iclPrefixCache: [ICLPrefixCacheKey: CachedICLPrefix] = [:]
    private var iclPrefixCacheOrder: [ICLPrefixCacheKey] = []
    private var cachedSpecialTTSTokens: (bos: [Float], eos: [Float], pad: [Float])?
    private var cachedSpecialCodecTokens: (pad: [Float], bos: [Float])?

    public init(
        config: Metal4Qwen3Config,
        tokenizer: any Metal4TextTokenizer,
        talker: Metal4TalkerEngine,
        maxPrefixCacheEntries: Int = Metal4Qwen3PromptAssembler.defaultMaxPrefixCacheEntries
    ) {
        self.config = config
        self.tokenizer = tokenizer
        self.talker = talker
        self.maxPrefixCacheEntries = max(0, maxPrefixCacheEntries)
    }

    func measurePrefixes(_ sizes: inout CloneStorage, keepingCurrentOnly: Bool = false) {
        if let special = cachedSpecialTTSTokens {
            sizes.add(special.bos)
            sizes.add(special.eos)
            sizes.add(special.pad)
        }
        if let special = cachedSpecialCodecTokens {
            sizes.add(special.pad)
            sizes.add(special.bos)
        }
        for prefix in prefixCache.values where !keepingCurrentOnly {
            sizes.add(prefix.inputPrefixEmbeds)
            sizes.add(prefix.codecPadEmbed)
            sizes.add(prefix.codecLastEmbed)
            sizes.add(prefix.ttsEosEmbed)
            sizes.add(prefix.ttsPadEmbed)
        }
        for (key, prefix) in iclPrefixCache where !keepingCurrentOnly || key == iclPrefixCacheOrder.last {
            sizes.add(key.roleIDs)
            sizes.add(prefix.staticHeadEmbeds)
            sizes.add(prefix.staticTailEmbeds)
            sizes.add(prefix.codecPad)
            sizes.add(prefix.ttsPad)
        }
    }

    func dropOlderPrefix() -> Bool {
        if !prefixCacheOrder.isEmpty {
            prefixCache.removeValue(forKey: prefixCacheOrder.removeFirst())
        } else if iclPrefixCacheOrder.count > 1 {
            iclPrefixCache.removeValue(forKey: iclPrefixCacheOrder.removeFirst())
        } else {
            return false
        }
        return true
    }

    public func clearPrefixCache() {
        prefixCache.removeAll(keepingCapacity: false)
        prefixCacheOrder.removeAll(keepingCapacity: false)
        iclPrefixCache.removeAll(keepingCapacity: false)
        iclPrefixCacheOrder.removeAll(keepingCapacity: false)
        cachedSpecialTTSTokens = nil
        cachedSpecialCodecTokens = nil
    }

    public func resolvedLanguageIdentifier(language: String, speaker: String? = nil) -> Int? {
        let tc = config.talkerConfig
        let normalizedLanguage = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedSpeaker = speaker?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if (normalizedLanguage == "auto" || normalizedLanguage == "chinese"),
           let normalizedSpeaker,
           let dialect = tc.spkIsDialect[normalizedSpeaker],
           let dialectLanguageID = tc.codecLanguageId[dialect] {
            return dialectLanguageID
        }

        guard normalizedLanguage != "auto" else {
            return nil
        }
        return tc.codecLanguageId[normalizedLanguage]
    }

    public func speakerTokenIDs(for speaker: String) throws -> [Int] {
        let normalized = speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            throw Metal4Error.invalidInput("Qwen3 Custom Voice requires a non-empty speaker.")
        }
        guard let ids = config.talkerConfig.spkId[normalized], !ids.isEmpty else {
            throw Metal4Error.invalidInput("Unsupported Qwen3 speaker '\(speaker)'.")
        }
        return ids
    }

    public func assembleCustomVoice(
        text: String,
        language: String,
        speaker: String,
        instruct: String?,
        textConditioningMode: Metal4Qwen3TextConditioningMode = .fullTextNonStreaming
    ) throws -> Metal4Qwen3PromptInputs {
        let resolvedInstruct = config.supportsCustomInstructionControl ? trimmedInstruction(instruct) : nil
        let key = PrefixCacheKey(
            mode: "custom_voice",
            language: language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            speaker: speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            instruct: resolvedInstruct
        )
        let (prefix, cacheHit) = try buildConditioningPrefix(
            language: language,
            speaker: speaker,
            instruct: resolvedInstruct,
            cacheKey: key
        )
        return try assembleTextWithPrefix(
            text: text,
            prefix: prefix,
            textConditioningMode: textConditioningMode,
            prefixCacheHit: cacheHit
        )
    }

    public func assembleVoiceDesign(
        text: String,
        language: String,
        voiceDescription: String,
        textConditioningMode: Metal4Qwen3TextConditioningMode = .fullTextNonStreaming
    ) throws -> Metal4Qwen3PromptInputs {
        let resolvedInstruct = trimmedInstruction(voiceDescription)
        let key = PrefixCacheKey(
            mode: "voice_design",
            language: language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            speaker: nil,
            instruct: resolvedInstruct
        )
        let (prefix, cacheHit) = try buildConditioningPrefix(
            language: language,
            speaker: nil,
            instruct: resolvedInstruct,
            cacheKey: key
        )
        return try assembleTextWithPrefix(
            text: text,
            prefix: prefix,
            textConditioningMode: textConditioningMode,
            prefixCacheHit: cacheHit
        )
    }

    public func assembleVoiceClone(
        text: String,
        language: String,
        prompt: Metal4Qwen3VoiceClonePrompt,
        iclTargetSpaceOnlyBeforeSpacedScripts: Bool = true,
        deferCloneTarget: Bool = false
    ) throws -> Metal4Qwen3PromptInputs {
        if prompt.iclMode {
            guard let refCodes = prompt.refCodes,
                  prompt.refFrameCount > 0,
                  let refText = prompt.refText,
                  !refText.isEmpty else {
                throw Metal4Error.invalidInput(
                    "Qwen3 clone prompt in ICL mode requires non-empty refCodes and refText."
                )
            }
            return try assembleICL(
                text: text,
                refCodes: refCodes,
                refFrameCount: prompt.refFrameCount,
                refText: refText,
                speakerEmbedding: prompt.speakerEmbedding,
                language: language,
                iclTargetSpaceOnlyBeforeSpacedScripts: iclTargetSpaceOnlyBeforeSpacedScripts,
                deferCloneTarget: deferCloneTarget
            )
        }
        guard let speakerEmbedding = prompt.speakerEmbedding else {
            throw Metal4Error.invalidInput(
                "Qwen3 speaker-only clone prompt requires a speakerEmbedding."
            )
        }
        let prefix = try buildSpeakerConditioningPrefix(language: language, speakerEmbedding: speakerEmbedding)
        return try assembleTextWithPrefix(
            text: text,
            prefix: prefix,
            textConditioningMode: .streamingTrailingText,
            prefixCacheHit: false
        )
    }

    // MARK: - Internal Assembly Helpers

    private func tokenize(_ text: String) -> [Int] {
        talker.runtime.markStartup(.tokenizeBegin)
        defer { talker.runtime.markStartup(.tokenizeEnd) }
        return tokenizer.encode(text: text)
    }

    private func trimmedInstruction(_ instruct: String?) -> String? {
        guard let instruct else { return nil }
        let trimmed = Metal4Qwen3ChatTemplateText.preparedForTemplate(instruct)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func validateSpeakerEmbedding(_ embedding: [Float]) throws {
        let hidden = talker.configuration.hiddenSize
        guard embedding.count == hidden, embedding.allSatisfy(\.isFinite) else {
            throw Metal4Error.shapeMismatch(
                "Speaker embedding must contain \(hidden) finite floats (got \(embedding.count))."
            )
        }
    }

    private func checkedInt32(_ value: Int, label: String) throws -> Int32 {
        guard let converted = Int32(exactly: value) else {
            throw Metal4Error.invalidInput("\(label) token ID \(value) exceeds Int32 range.")
        }
        return converted
    }

    private func checkedInt32Array<S: Sequence>(_ values: S, label: String) throws -> [Int32] where S.Element == Int {
        var out: [Int32] = []
        for value in values {
            out.append(try checkedInt32(value, label: label))
        }
        return out
    }

    private func embedTTSSpecialTokens() throws -> (bos: [Float], eos: [Float], pad: [Float]) {
        if let cached = cachedSpecialTTSTokens {
            return cached
        }
        let hidden = talker.configuration.hiddenSize
        let flat = try talker.embedTextProjected(tokenIDs: [
            try checkedInt32(config.ttsBosTokenId, label: "tts_bos_token_id"),
            try checkedInt32(config.ttsEosTokenId, label: "tts_eos_token_id"),
            try checkedInt32(config.ttsPadTokenId, label: "tts_pad_token_id"),
        ])
        let result = (
            bos: Array(flat[0 ..< hidden]),
            eos: Array(flat[hidden ..< (2 * hidden)]),
            pad: Array(flat[(2 * hidden) ..< (3 * hidden)])
        )
        if maxPrefixCacheEntries > 0 {
            cachedSpecialTTSTokens = result
        }
        return result
    }

    private func embedSpecialCodecTokens() throws -> (pad: [Float], bos: [Float]) {
        if let cached = cachedSpecialCodecTokens {
            return cached
        }
        let hidden = talker.configuration.hiddenSize
        let tc = config.talkerConfig
        let flat = try talker.embedCodec(tokenIDs: [
            try checkedInt32(tc.codecPadId, label: "codec_pad_id"),
            try checkedInt32(tc.codecBosId, label: "codec_bos_id"),
        ])
        let result = (
            pad: Array(flat[0 ..< hidden]),
            bos: Array(flat[hidden ..< (2 * hidden)])
        )
        if maxPrefixCacheEntries > 0 {
            cachedSpecialCodecTokens = result
        }
        return result
    }

    private func codecPrefillTokens(languageId: Int?) throws -> [Int32] {
        let tc = config.talkerConfig
        if let langId = languageId {
            return [
                try checkedInt32(tc.codecThinkId, label: "codec_think_id"),
                try checkedInt32(tc.codecThinkBosId, label: "codec_think_bos_id"),
                try checkedInt32(langId, label: "codec_language_id"),
                try checkedInt32(tc.codecThinkEosId, label: "codec_think_eos_id"),
            ]
        }
        return [
            try checkedInt32(tc.codecNothinkId, label: "codec_nothink_id"),
            try checkedInt32(tc.codecThinkBosId, label: "codec_think_bos_id"),
            try checkedInt32(tc.codecThinkEosId, label: "codec_think_eos_id"),
        ]
    }

    private func projectAssistant(_ codec: [Int32]) throws -> (text: [Float], codec: [Float]) {
        let assistantTokens = tokenize("<|im_start|>assistant\n")
        guard assistantTokens.count == 3 else {
            throw Metal4Error.invalidInput(
                "Qwen assistant prefix tokenization produced \(assistantTokens.count) tokens (expected 3)."
            )
        }
        return try talker.projectPrefix(
            tokenIDs: checkedInt32Array(assistantTokens, label: "assistant_prefix"), codecIDs: codec
        )
    }

    private func buildConditioningPrefix(
        language: String,
        speaker: String?,
        instruct: String?,
        cacheKey: PrefixCacheKey
    ) throws -> (CachedPrefix, Bool) {
        if let cached = prefixCache[cacheKey] {
            touchPrefixCacheKey(cacheKey)
            return (cached, true)
        }

        let hidden = talker.configuration.hiddenSize
        let tc = config.talkerConfig
        let (ttsBos, ttsEos, ttsPad) = try embedTTSSpecialTokens()
        let langId = resolvedLanguageIdentifier(language: language, speaker: speaker)

        var codecTokens = try codecPrefillTokens(languageId: langId)
        if let speaker {
            let speakerIDs = try speakerTokenIDs(for: speaker)
            codecTokens.append(contentsOf: try checkedInt32Array(speakerIDs, label: "spk_id"))
        }
        codecTokens.append(try checkedInt32(tc.codecPadId, label: "codec_pad_id"))
        codecTokens.append(try checkedInt32(tc.codecBosId, label: "codec_bos_id"))
        let (roleEmbed, codecPrefixFlat) = try projectAssistant(codecTokens)
        let codecLen = codecTokens.count

        let instructEmbed: [Float]?
        let instructLen: Int
        if let instruct {
            let instructTokens = tokenize("<|im_start|>user\n\(instruct)<|im_end|>\n")
            instructEmbed = try talker.embedTextProjected(
                tokenIDs: try checkedInt32Array(instructTokens, label: "instruct")
            )
            instructLen = instructTokens.count
        } else {
            instructEmbed = nil
            instructLen = 0
        }

        let combinedLen = codecLen - 1
        let padCount = codecLen - 2
        var inputPrefix: [Float] = []
        inputPrefix.reserveCapacity((instructLen + 3 + combinedLen) * hidden)
        if let instructEmbed {
            inputPrefix.append(contentsOf: instructEmbed)
        }
        inputPrefix.append(contentsOf: roleEmbed)
        for row in 0 ..< combinedLen {
            let textRow = (row < padCount) ? ttsPad : ttsBos
            let codecBase = row * hidden
            for d in 0 ..< hidden {
                inputPrefix.append(textRow[d] + codecPrefixFlat[codecBase + d])
            }
        }
        let codecPad = Array(codecPrefixFlat[((codecLen - 2) * hidden) ..< ((codecLen - 1) * hidden)])
        let codecLast = Array(codecPrefixFlat[((codecLen - 1) * hidden) ..< (codecLen * hidden)])
        let prefix = CachedPrefix(
            inputPrefixEmbeds: inputPrefix,
            prefixSeqLen: instructLen + 3 + combinedLen,
            codecPadEmbed: codecPad,
            codecLastEmbed: codecLast,
            ttsEosEmbed: ttsEos,
            ttsPadEmbed: ttsPad
        )
        storeCachedPrefix(prefix, for: cacheKey)
        return (prefix, false)
    }

    private func buildSpeakerConditioningPrefix(
        language: String,
        speakerEmbedding: [Float]
    ) throws -> CachedPrefix {
        try validateSpeakerEmbedding(speakerEmbedding)
        let hidden = talker.configuration.hiddenSize
        let (ttsBos, ttsEos, ttsPad) = try embedTTSSpecialTokens()
        let langId = resolvedLanguageIdentifier(language: language, speaker: nil)

        let prefillTokens = try codecPrefillTokens(languageId: langId)
        let (roleEmbed, prefillEmbed) = try projectAssistant(prefillTokens)
        let (codecPad, codecLast) = try embedSpecialCodecTokens()

        let codecLen = prefillTokens.count + 1 + 2
        var codecPrefixFlat: [Float] = []
        codecPrefixFlat.reserveCapacity(codecLen * hidden)
        codecPrefixFlat.append(contentsOf: prefillEmbed)
        codecPrefixFlat.append(contentsOf: speakerEmbedding)
        codecPrefixFlat.append(contentsOf: codecPad)
        codecPrefixFlat.append(contentsOf: codecLast)

        let combinedLen = codecLen - 1
        let padCount = codecLen - 2
        var inputPrefix: [Float] = []
        inputPrefix.reserveCapacity((3 + combinedLen) * hidden)
        inputPrefix.append(contentsOf: roleEmbed)
        for row in 0 ..< combinedLen {
            let textRow = (row < padCount) ? ttsPad : ttsBos
            let codecBase = row * hidden
            for d in 0 ..< hidden {
                inputPrefix.append(textRow[d] + codecPrefixFlat[codecBase + d])
            }
        }
        return CachedPrefix(
            inputPrefixEmbeds: inputPrefix,
            prefixSeqLen: 3 + combinedLen,
            codecPadEmbed: codecPad,
            codecLastEmbed: codecLast,
            ttsEosEmbed: ttsEos,
            ttsPadEmbed: ttsPad
        )
    }

    private func assembleTextWithPrefix(
        text: String,
        prefix: CachedPrefix,
        textConditioningMode: Metal4Qwen3TextConditioningMode,
        prefixCacheHit: Bool
    ) throws -> Metal4Qwen3PromptInputs {
        let hidden = talker.configuration.hiddenSize
        let preparedText = Metal4Qwen3ChatTemplateText.preparedForTemplate(text)
        let targetTokenCount = tokenize(preparedText).count
        let chatText = "<|im_start|>assistant\n\(preparedText)<|im_end|>\n<|im_start|>assistant\n"
        let inputIDs = tokenize(chatText)
        guard inputIDs.count >= Self.minimumChatTemplateTokenCount else {
            throw Metal4Error.invalidInput(
                "The script has no text to speak: produced \(inputIDs.count) chat tokens (minimum \(Self.minimumChatTemplateTokenCount))."
            )
        }
        let textFlat = try talker.embedTextProjected(
            tokenIDs: try checkedInt32Array(inputIDs, label: "chat_text")
        )
        let totalTextTokens = inputIDs.count

        switch textConditioningMode {
        case .streamingTrailingText:
            var inputEmbeds = prefix.inputPrefixEmbeds
            inputEmbeds.reserveCapacity((prefix.prefixSeqLen + 1) * hidden)
            let firstBase = 3 * hidden
            for d in 0 ..< hidden {
                inputEmbeds.append(textFlat[firstBase + d] + prefix.codecLastEmbed[d])
            }
            var trailing: [[Float]] = []
            let trailEnd = totalTextTokens - 5
            if trailEnd > 4 {
                trailing.reserveCapacity((trailEnd - 4) + 1)
                for row in 4 ..< trailEnd {
                    trailing.append(Array(textFlat[(row * hidden) ..< ((row + 1) * hidden)]))
                }
            }
            trailing.append(prefix.ttsEosEmbed)
            return Metal4Qwen3PromptInputs(
                inputEmbeddings: inputEmbeds,
                seqLen: prefix.prefixSeqLen + 1,
                trailingTextEmbeddings: trailing,
                ttsPadEmbedding: prefix.ttsPadEmbed,
                refCodes: nil,
                refFrameCount: 0,
                targetTokenCount: targetTokenCount,
                prefixCacheHit: prefixCacheHit
            )

        case .fullTextNonStreaming:
            let codecPadEmbed = prefix.codecPadEmbed
            let textEnd = totalTextTokens - 5
            let targetRows = textEnd - 3
            let seqLen = prefix.prefixSeqLen + targetRows + 2
            var inputEmbeds = prefix.inputPrefixEmbeds
            inputEmbeds.reserveCapacity(seqLen * hidden)
            for row in 3 ..< textEnd {
                let base = row * hidden
                for d in 0 ..< hidden {
                    inputEmbeds.append(textFlat[base + d] + codecPadEmbed[d])
                }
            }
            for d in 0 ..< hidden {
                inputEmbeds.append(prefix.ttsEosEmbed[d] + codecPadEmbed[d])
            }
            for d in 0 ..< hidden {
                inputEmbeds.append(prefix.ttsPadEmbed[d] + prefix.codecLastEmbed[d])
            }
            return Metal4Qwen3PromptInputs(
                inputEmbeddings: inputEmbeds,
                seqLen: seqLen,
                trailingTextEmbeddings: [prefix.ttsPadEmbed],
                ttsPadEmbedding: prefix.ttsPadEmbed,
                refCodes: nil,
                refFrameCount: 0,
                targetTokenCount: targetTokenCount,
                prefixCacheHit: prefixCacheHit
            )
        }
    }

    private func assembleICL(
        text: String,
        refCodes: [Int32],
        refFrameCount: Int,
        refText: String,
        speakerEmbedding: [Float]?,
        language: String,
        iclTargetSpaceOnlyBeforeSpacedScripts: Bool,
        deferCloneTarget: Bool
    ) throws -> Metal4Qwen3PromptInputs {
        let hidden = talker.configuration.hiddenSize
        let tc = config.talkerConfig
        if let speakerEmbedding {
            try validateSpeakerEmbedding(speakerEmbedding)
        }

        let preparedText = Metal4Qwen3ChatTemplateText.preparedForTemplate(text)
        let preparedRefText = Metal4Qwen3ChatTemplateText.preparedForTemplate(refText)
        guard !preparedRefText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Metal4Error.invalidInput("The clone reference transcript has no speakable text.")
        }
        guard !preparedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw Metal4Error.invalidInput("The script has no text to speak.")
        }

        let targetTokenCount = tokenize(preparedText).count
        let boundaryMarked = Metal4Qwen3ChatTemplateText.iclBoundaryMarked(
            preparedText,
            onlyBeforeSpacedScripts: iclTargetSpaceOnlyBeforeSpacedScripts
        )
        let targetIDs = tokenize("<|im_start|>assistant\n\(boundaryMarked)<|im_end|>\n<|im_start|>assistant\n")
        guard targetIDs.count >= Self.minimumChatTemplateTokenCount else {
            throw Metal4Error.invalidInput(
                "The script has no text to speak: produced \(targetIDs.count) chat tokens (minimum \(Self.minimumChatTemplateTokenCount))."
            )
        }
        let roleIDs = Array(targetIDs[0 ..< 3])
        let targetTextIDs = Array(targetIDs[3 ..< (targetIDs.count - 5)])
        let targetTextInt32 = try checkedInt32Array(targetTextIDs, label: "icl_target_text")

        let normLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cacheKey = ICLPrefixCacheKey(
            language: normLang,
            refText: preparedRefText,
            roleIDs: roleIDs,
            refFrameCount: refFrameCount,
            refCodesDigest: Self.sha256Data(refCodes),
            speakerDigest: speakerEmbedding.map(Self.sha256Data)
        )

        let cachedPrefix: CachedICLPrefix
        let prefixCacheHit: Bool
        if !deferCloneTarget, let hit = iclPrefixCache[cacheKey] {
            touchICLPrefixCacheKey(cacheKey)
            cachedPrefix = hit
            prefixCacheHit = true
        } else {
            let refIDs = tokenize("<|im_start|>assistant\n\(preparedRefText)<|im_end|>\n")
            guard refIDs.count >= 6 else {
                throw Metal4Error.invalidInput(
                    "The clone reference transcript produced \(refIDs.count) chat tokens (minimum 6)."
                )
            }
            let refTextIDs = Array(refIDs[3 ..< (refIDs.count - 2)])
            let refTextInt32 = try checkedInt32Array(refTextIDs, label: "icl_ref_text")

            let (ttsBos, ttsEos, ttsPad) = try embedTTSSpecialTokens()
            let (codecPad, codecBos) = try embedSpecialCodecTokens()
            let refTextFlat = try talker.embedTextProjected(tokenIDs: refTextInt32)
            let refCodecSumFlat = try talker.sumCodecEmbeddings(codes: refCodes, frameCount: refFrameCount)

            // Language ID (ICL looks up language directly without speaker dialect table).
            let langId: Int? = (normLang != "auto") ? tc.codecLanguageId[normLang] : nil
            let prefillTokens = try codecPrefillTokens(languageId: langId)
            let (roleEmbed, prefillCodecFlat) = try talker.projectPrefix(
                tokenIDs: checkedInt32Array(roleIDs, label: "icl_role"), codecIDs: prefillTokens
            )

            let codecPrefixLen = prefillTokens.count + (speakerEmbedding != nil ? 1 : 0) + 2
            var codecPrefixFlat: [Float] = []
            codecPrefixFlat.reserveCapacity(codecPrefixLen * hidden)
            codecPrefixFlat.append(contentsOf: prefillCodecFlat)
            if let speakerEmbedding {
                codecPrefixFlat.append(contentsOf: speakerEmbedding)
            }
            codecPrefixFlat.append(contentsOf: codecPad)
            codecPrefixFlat.append(contentsOf: codecBos)

            let combinedPrefixLen = codecPrefixLen - 1
            let padCount = codecPrefixLen - 2
            let headSeqLen = 3 + combinedPrefixLen + refTextInt32.count
            var staticHead: [Float] = []
            staticHead.reserveCapacity(headSeqLen * hidden)
            // 1. Role (3 rows)
            staticHead.append(contentsOf: roleEmbed)
            // 2. Combined prefix (codecPrefixLen - 1 rows)
            for row in 0 ..< combinedPrefixLen {
                let textRow = (row < padCount) ? ttsPad : ttsBos
                let base = row * hidden
                for d in 0 ..< hidden {
                    staticHead.append(textRow[d] + codecPrefixFlat[base + d])
                }
            }
            if deferCloneTarget {
                #if os(macOS)
                // Isolated Mac study. Keep target text out of the early reference rows.
                // This prefix depends on the target and must never enter the shared ICL cache.
                let target = try talker.embedTextProjected(tokenIDs: targetTextInt32)
                let trailing = try Self.deferredCloneRows(
                    into: &staticHead, reference: refTextFlat, target: target + ttsEos,
                    codec: codecBos + refCodecSumFlat, pad: ttsPad
                )
                return Metal4Qwen3PromptInputs(
                    inputEmbeddings: staticHead,
                    seqLen: staticHead.count / hidden,
                    trailingTextEmbeddings: trailing,
                    ttsPadEmbedding: ttsPad,
                    refCodes: refCodes,
                    refFrameCount: refFrameCount,
                    targetTokenCount: targetTokenCount,
                    prefixCacheHit: false
                )
                #else
                throw Metal4Error.invalidInput("The alternate Clone layout requires macOS.")
                #endif
            }
            // 3a. Reference text overlay with codec_pad
            for row in 0 ..< refTextInt32.count {
                let base = row * hidden
                for d in 0 ..< hidden {
                    staticHead.append(refTextFlat[base + d] + codecPad[d])
                }
            }

            // 3c + 4. Static tail: (tts_eos + codec_pad), (codec_bos + tts_pad), (refCodecSum + tts_pad)
            let tailSeqLen = 2 + refFrameCount
            var staticTail: [Float] = []
            staticTail.reserveCapacity(tailSeqLen * hidden)
            for d in 0 ..< hidden {
                staticTail.append(ttsEos[d] + codecPad[d])
            }
            for d in 0 ..< hidden {
                staticTail.append(codecBos[d] + ttsPad[d])
            }
            for row in 0 ..< refFrameCount {
                let base = row * hidden
                for d in 0 ..< hidden {
                    staticTail.append(refCodecSumFlat[base + d] + ttsPad[d])
                }
            }

            let built = CachedICLPrefix(
                staticHeadEmbeds: staticHead,
                headSeqLen: headSeqLen,
                staticTailEmbeds: staticTail,
                tailSeqLen: tailSeqLen,
                codecPad: codecPad,
                ttsPad: ttsPad
            )
            storeCachedICLPrefix(built, for: cacheKey)
            cachedPrefix = built
            prefixCacheHit = false
        }

        // Only 1 GPU call on cache hit: project target script tokens and sandwich between static head & tail.
        let targetTextFlat = try talker.embedTextProjected(tokenIDs: targetTextInt32)
        let totalSeqLen = cachedPrefix.headSeqLen + targetTextInt32.count + cachedPrefix.tailSeqLen
        var inputEmbeds: [Float] = []
        inputEmbeds.reserveCapacity(totalSeqLen * hidden)
        inputEmbeds.append(contentsOf: cachedPrefix.staticHeadEmbeds)
        let codecPad = cachedPrefix.codecPad
        for row in 0 ..< targetTextInt32.count {
            let base = row * hidden
            for d in 0 ..< hidden {
                inputEmbeds.append(targetTextFlat[base + d] + codecPad[d])
            }
        }
        inputEmbeds.append(contentsOf: cachedPrefix.staticTailEmbeds)

        return Metal4Qwen3PromptInputs(
            inputEmbeddings: inputEmbeds,
            seqLen: totalSeqLen,
            trailingTextEmbeddings: [cachedPrefix.ttsPad],
            ttsPadEmbedding: cachedPrefix.ttsPad,
            refCodes: refCodes,
            refFrameCount: refFrameCount,
            targetTokenCount: targetTokenCount,
            prefixCacheHit: prefixCacheHit
        )
    }

    private static func sha256Data<T: BitwiseCopyable>(_ array: [T]) -> Data {
        array.withUnsafeBytes { bytes in
            unsafe Data(SHA256.hash(data: bytes))
        }
    }

    #if os(macOS)
    /// Start the target on the last reference frame or after the last reference
    /// token, whichever comes later. Preserve every text row exactly once.
    static func deferredCloneRows(
        into head: inout [Float], reference: [Float], target: [Float], codec: [Float], pad: [Float]
    ) throws -> [[Float]] {
        let width = pad.count
        guard width > 0, !reference.isEmpty, !target.isEmpty, codec.count > width,
              head.count.isMultiple(of: width), reference.count.isMultiple(of: width),
              target.count.isMultiple(of: width), codec.count.isMultiple(of: width) else {
            throw Metal4Error.invalidInput("The reference and text must contain complete prompt rows.")
        }
        var text = reference
        while text.count < codec.count - width {
            text.append(contentsOf: pad)
        }
        text.append(contentsOf: target)
        for i in codec.indices {
            head.append(codec[i] + text[i])
        }
        guard text.count > codec.count else { return [pad] }
        return stride(from: codec.count, to: text.count, by: width).map { start in
            Array(text[start ..< (start + width)])
        }
    }
    #endif

    private func touchICLPrefixCacheKey(_ key: ICLPrefixCacheKey) {
        if let idx = iclPrefixCacheOrder.firstIndex(of: key) {
            iclPrefixCacheOrder.remove(at: idx)
        }
        iclPrefixCacheOrder.append(key)
    }

    private func storeCachedICLPrefix(_ prefix: CachedICLPrefix, for key: ICLPrefixCacheKey) {
        guard maxPrefixCacheEntries > 0 else { return }
        if iclPrefixCache[key] != nil {
            iclPrefixCache[key] = prefix
            touchICLPrefixCacheKey(key)
            return
        }
        while iclPrefixCacheOrder.count >= maxPrefixCacheEntries {
            let evicted = iclPrefixCacheOrder.removeFirst()
            iclPrefixCache.removeValue(forKey: evicted)
        }
        iclPrefixCache[key] = prefix
        iclPrefixCacheOrder.append(key)
    }

    private func touchPrefixCacheKey(_ key: PrefixCacheKey) {
        if let idx = prefixCacheOrder.firstIndex(of: key) {
            prefixCacheOrder.remove(at: idx)
        }
        prefixCacheOrder.append(key)
    }

    private func storeCachedPrefix(_ prefix: CachedPrefix, for key: PrefixCacheKey) {
        guard maxPrefixCacheEntries > 0 else { return }
        if prefixCache[key] != nil {
            prefixCache[key] = prefix
            touchPrefixCacheKey(key)
            return
        }
        while prefixCacheOrder.count >= maxPrefixCacheEntries {
            let evicted = prefixCacheOrder.removeFirst()
            prefixCache.removeValue(forKey: evicted)
        }
        prefixCache[key] = prefix
        prefixCacheOrder.append(key)
    }
}
