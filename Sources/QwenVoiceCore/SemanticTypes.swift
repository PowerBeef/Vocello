import Foundation

public enum GenerationMode: String, CaseIterable, Codable, Hashable, Sendable {
    case custom
    case design
    case clone

    public var displayName: String {
        switch self {
        case .custom:
            // User-facing rename 2026-08-15: internal identity stays `custom`.
            return "Built-in Voice"
        case .design:
            return "Voice Design"
        case .clone:
            return "Voice Cloning"
        }
    }

    public var iconName: String {
        switch self {
        case .custom:
            return "person.wave.2"
        case .design:
            return "text.bubble"
        case .clone:
            return "waveform.badge.plus"
        }
    }
}

public enum Qwen3SupportedLanguage: String, CaseIterable, Codable, Hashable, Sendable {
    case auto
    case chinese
    case english
    case japanese
    case korean
    case german
    case french
    case russian
    case portuguese
    case spanish
    case italian

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .chinese: return "Chinese"
        case .english: return "English"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .german: return "German"
        case .french: return "French"
        case .russian: return "Russian"
        case .portuguese: return "Portuguese"
        case .spanish: return "Spanish"
        case .italian: return "Italian"
        }
    }

    public static var selectableCases: [Qwen3SupportedLanguage] {
        allCases.filter { $0 != .auto }
    }

    public static func normalized(_ raw: String?) -> Qwen3SupportedLanguage {
        let normalized = (raw ?? "")
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        switch normalized {
        case "", "auto", "automatic":
            return .auto
        case "zh", "zh-cn", "zh-hans", "cn", "mandarin", "chinese":
            return .chinese
        case "en", "en-us", "en-gb", "english":
            return .english
        case "ja", "jp", "japanese":
            return .japanese
        case "ko", "kr", "korean":
            return .korean
        case "de", "de-de", "german":
            return .german
        case "fr", "fr-fr", "french":
            return .french
        case "ru", "ru-ru", "russian":
            return .russian
        case "pt", "pt-br", "pt-pt", "portuguese":
            return .portuguese
        case "es", "es-es", "spanish":
            return .spanish
        case "it", "it-it", "italian":
            return .italian
        default:
            return .auto
        }
    }

    public static func nativeLanguage(_ raw: String?) -> Qwen3SupportedLanguage {
        let normalized = normalized(raw)
        return normalized == .auto ? .english : normalized
    }
}

public enum EngineActivityLabels {
    public static let preparingVoiceReference = "Preparing voice reference…"

    public static func generating(mode: GenerationMode) -> String {
        "Generating \(mode.displayName)…"
    }
}

public enum EngineImplementationKind: String, Codable, Hashable, Sendable {
    case nativeMLX
}

public enum EngineRoutingPolicy: String, Codable, Hashable, Sendable {
    case nativeDefault
    case nativeOnly
}

public enum EngineWarmState: String, Codable, Hashable, Sendable {
    case cold
    case warm
}

public enum GenerationSupportDecision: Hashable, Codable, Sendable {
    case supported(EngineImplementationKind)
    case unsupported(reason: String)

    public var implementationKind: EngineImplementationKind? {
        switch self {
        case .supported(let kind):
            return kind
        case .unsupported:
            return nil
        }
    }

    public var unsupportedReason: String? {
        switch self {
        case .supported:
            return nil
        case .unsupported(let reason):
            return reason
        }
    }

    public var isSupported: Bool {
        implementationKind != nil
    }
}

public struct SpeakerMetadata: Hashable, Codable, Sendable {
    public let displayName: String
    public let nativeLanguage: String
    public let shortDescription: String
    public let isEnglishNative: Bool

    public init(
        displayName: String,
        nativeLanguage: String,
        shortDescription: String,
        isEnglishNative: Bool
    ) {
        self.displayName = displayName
        self.nativeLanguage = nativeLanguage
        self.shortDescription = shortDescription
        self.isEnglishNative = isEnglishNative
    }
}

public struct SpeakerDescriptor: Identifiable, Hashable, Codable, Sendable {
    public let group: String
    public let id: String
    public let metadata: SpeakerMetadata?

    public init(group: String, id: String, metadata: SpeakerMetadata? = nil) {
        self.group = group
        self.id = id
        self.metadata = metadata
    }

    public var displayName: String {
        metadata?.displayName ?? id.capitalized
    }

    public var nativeLanguage: String? {
        metadata?.nativeLanguage
    }

    public var shortDescription: String? {
        metadata?.shortDescription
    }

    public var isEnglishNative: Bool {
        metadata?.isEnglishNative ?? false
    }

    public var annotatedDisplayName: String {
        guard let nativeLanguage,
              !nativeLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return displayName
        }
        return "\(displayName) - \(nativeLanguage) native"
    }
}

public enum ModelArtifactPlatform: String, Codable, Hashable, Sendable {
    case macOS
    case iOS
}

public enum ModelVariantKind: String, Codable, Hashable, Sendable {
    case compactSpeed = "compact_speed"
    case compactQuality = "compact_quality"
    case speed
    case quality
}

public enum Qwen3TTSModelSize: String, Hashable, Sendable {
    case compact0b6 = "compact0b6"
    case pro1b7 = "pro1b7"
}

extension Qwen3TTSModelSize: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        switch rawValue {
        case "compact0b6", "0b6", "0.6b", "600m":
            self = .compact0b6
        case "pro1b7", "1b7", "1.7b":
            self = .pro1b7
        default:
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported Qwen3-TTS model size '\(rawValue)'."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public enum Qwen3TTSFamilyType: String, Codable, Hashable, Sendable {
    case customVoice = "custom_voice"
    case voiceDesign = "voice_design"
    case baseClone = "base_clone"
}

public enum Qwen3TTSArtifactAvailability: String, Codable, Hashable, Sendable {
    case publicArtifact = "public_artifact"
    case researchOnly = "research_only"
    case unsupported
}

public struct Qwen3TTSTokenizerProfile: Hashable, Codable, Sendable {
    public let name: String
    public let sampleRateHz: Int
    public let frameRateHz: Double
    public let decoderQuantizers: Int
    public let encoderValidQuantizers: Int
    public let encoderConfiguredQuantizers: Int?
    public let codebookSize: Int
    public let semanticCodebookSize: Int

    public init(
        name: String,
        sampleRateHz: Int,
        frameRateHz: Double,
        decoderQuantizers: Int,
        encoderValidQuantizers: Int,
        encoderConfiguredQuantizers: Int?,
        codebookSize: Int,
        semanticCodebookSize: Int
    ) {
        self.name = name
        self.sampleRateHz = sampleRateHz
        self.frameRateHz = frameRateHz
        self.decoderQuantizers = decoderQuantizers
        self.encoderValidQuantizers = encoderValidQuantizers
        self.encoderConfiguredQuantizers = encoderConfiguredQuantizers
        self.codebookSize = codebookSize
        self.semanticCodebookSize = semanticCodebookSize
    }
}

public enum Qwen3TTSGenerationDefaultSource: String, Codable, Hashable, Sendable {
    case checkpoint = "checkpoint"
    case wrapperFallback = "wrapper_fallback"
    case appPolicy = "app_policy"
}

public struct Qwen3TTSGenerationDefaultsProfile: Hashable, Codable, Sendable {
    public let checkpointMaxNewTokens: Int?
    public let wrapperFallbackMaxNewTokens: Int
    public let appPolicyMaxNewTokens: Int
    public let temperature: Double
    public let topP: Double
    public let topK: Int
    public let doSample: Bool
    public let repetitionPenalty: Double
    public let source: Qwen3TTSGenerationDefaultSource

    public init(
        checkpointMaxNewTokens: Int?,
        wrapperFallbackMaxNewTokens: Int,
        appPolicyMaxNewTokens: Int,
        temperature: Double,
        topP: Double,
        topK: Int,
        doSample: Bool,
        repetitionPenalty: Double,
        source: Qwen3TTSGenerationDefaultSource
    ) {
        self.checkpointMaxNewTokens = checkpointMaxNewTokens
        self.wrapperFallbackMaxNewTokens = wrapperFallbackMaxNewTokens
        self.appPolicyMaxNewTokens = appPolicyMaxNewTokens
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
        self.doSample = doSample
        self.repetitionPenalty = repetitionPenalty
        self.source = source
    }
}

public struct Qwen3TTSModelCapabilities: Hashable, Codable, Sendable {
    public let modelSize: Qwen3TTSModelSize
    public let familyType: Qwen3TTSFamilyType
    public let supportsInstructionControl: Bool
    public let supportsVoiceClone: Bool
    public let supportsXVectorOnlyClone: Bool
    public let requiresSpeakerEncoder: Bool
    public let tokenizerProfile: Qwen3TTSTokenizerProfile
    public let generationDefaults: Qwen3TTSGenerationDefaultsProfile
    public let artifactAvailability: Qwen3TTSArtifactAvailability

    public init(
        modelSize: Qwen3TTSModelSize,
        familyType: Qwen3TTSFamilyType,
        supportsInstructionControl: Bool,
        supportsVoiceClone: Bool,
        supportsXVectorOnlyClone: Bool,
        requiresSpeakerEncoder: Bool,
        tokenizerProfile: Qwen3TTSTokenizerProfile,
        generationDefaults: Qwen3TTSGenerationDefaultsProfile,
        artifactAvailability: Qwen3TTSArtifactAvailability
    ) {
        self.modelSize = modelSize
        self.familyType = familyType
        self.supportsInstructionControl = supportsInstructionControl
        self.supportsVoiceClone = supportsVoiceClone
        self.supportsXVectorOnlyClone = supportsXVectorOnlyClone
        self.requiresSpeakerEncoder = requiresSpeakerEncoder
        self.tokenizerProfile = tokenizerProfile
        self.generationDefaults = generationDefaults
        self.artifactAvailability = artifactAvailability
    }
}

public struct ModelVariantDescriptor: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let kind: ModelVariantKind
    public let platforms: Set<ModelArtifactPlatform>
    public let folder: String
    public let huggingFaceRepo: String
    public let huggingFaceRevision: String?
    public let artifactVersion: String
    public let iosDownloadEligible: Bool
    public let estimatedDownloadBytes: Int64?
    public let requiredRelativePaths: [String]
    public let qwen3Capabilities: Qwen3TTSModelCapabilities?

    public init(
        id: String,
        name: String,
        kind: ModelVariantKind,
        platforms: Set<ModelArtifactPlatform>,
        folder: String,
        huggingFaceRepo: String,
        huggingFaceRevision: String? = nil,
        artifactVersion: String,
        iosDownloadEligible: Bool,
        estimatedDownloadBytes: Int64?,
        requiredRelativePaths: [String],
        qwen3Capabilities: Qwen3TTSModelCapabilities? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.platforms = platforms
        self.folder = folder
        self.huggingFaceRepo = huggingFaceRepo
        self.huggingFaceRevision = huggingFaceRevision
        self.artifactVersion = artifactVersion
        self.iosDownloadEligible = iosDownloadEligible
        self.estimatedDownloadBytes = estimatedDownloadBytes
        self.requiredRelativePaths = requiredRelativePaths
        self.qwen3Capabilities = qwen3Capabilities
    }
}

public struct ModelDescriptor: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let name: String
    public let tier: String
    public let folder: String
    public let mode: GenerationMode
    public let huggingFaceRepo: String
    public let huggingFaceRevision: String?
    public let artifactVersion: String
    public let iosDownloadEligible: Bool
    public let estimatedDownloadBytes: Int64?
    public let outputSubfolder: String
    public let requiredRelativePaths: [String]
    public let variants: [ModelVariantDescriptor]
    public let qwen3Capabilities: Qwen3TTSModelCapabilities?
    /// Install folders of artifacts this model replaced (RF-59: the Speed and Quality packages
    /// the one hybrid model per mode replaced). Once any model's current artifact is installed and
    /// verified, a host deletes every model's through `RetiredModelReclamation.reclaim` (which records
    /// the model update plan first) and nothing else. Absent in older contracts.
    public let retiredFolders: [String]

    public init(
        id: String,
        name: String,
        tier: String,
        folder: String,
        mode: GenerationMode,
        huggingFaceRepo: String,
        huggingFaceRevision: String? = nil,
        artifactVersion: String,
        iosDownloadEligible: Bool,
        estimatedDownloadBytes: Int64?,
        outputSubfolder: String,
        requiredRelativePaths: [String],
        variants: [ModelVariantDescriptor] = [],
        qwen3Capabilities: Qwen3TTSModelCapabilities? = nil,
        retiredFolders: [String] = []
    ) {
        self.id = id
        self.name = name
        self.tier = tier
        self.folder = folder
        self.mode = mode
        self.huggingFaceRepo = huggingFaceRepo
        self.huggingFaceRevision = huggingFaceRevision
        self.artifactVersion = artifactVersion
        self.iosDownloadEligible = iosDownloadEligible
        self.estimatedDownloadBytes = estimatedDownloadBytes
        self.outputSubfolder = outputSubfolder
        self.requiredRelativePaths = requiredRelativePaths
        self.variants = variants
        self.qwen3Capabilities = qwen3Capabilities
        self.retiredFolders = retiredFolders
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, tier, folder, mode, huggingFaceRepo, huggingFaceRevision, artifactVersion
        case iosDownloadEligible, estimatedDownloadBytes, outputSubfolder, requiredRelativePaths
        case variants, qwen3Capabilities, retiredFolders
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            name: try values.decode(String.self, forKey: .name),
            tier: try values.decode(String.self, forKey: .tier),
            folder: try values.decode(String.self, forKey: .folder),
            mode: try values.decode(GenerationMode.self, forKey: .mode),
            huggingFaceRepo: try values.decode(String.self, forKey: .huggingFaceRepo),
            huggingFaceRevision: try values.decodeIfPresent(String.self, forKey: .huggingFaceRevision),
            artifactVersion: try values.decode(String.self, forKey: .artifactVersion),
            iosDownloadEligible: try values.decode(Bool.self, forKey: .iosDownloadEligible),
            estimatedDownloadBytes: try values.decodeIfPresent(Int64.self, forKey: .estimatedDownloadBytes),
            outputSubfolder: try values.decode(String.self, forKey: .outputSubfolder),
            requiredRelativePaths: try values.decode([String].self, forKey: .requiredRelativePaths),
            variants: try values.decode([ModelVariantDescriptor].self, forKey: .variants),
            qwen3Capabilities: try values.decodeIfPresent(Qwen3TTSModelCapabilities.self, forKey: .qwen3Capabilities),
            retiredFolders: try values.decodeIfPresent([String].self, forKey: .retiredFolders) ?? []
        )
    }

    public func installDirectory(in modelsDirectory: URL) -> URL {
        modelsDirectory.appendingPathComponent(folder, isDirectory: true)
    }

    public func isAvailable(in modelsDirectory: URL, fileManager: FileManager = .default) -> Bool {
        let installDirectory = installDirectory(in: modelsDirectory)
        return requiredRelativePaths.allSatisfy { relativePath in
            fileManager.fileExists(atPath: installDirectory.appendingPathComponent(relativePath).path)
        }
    }

    public var supportsInstructionControl: Bool {
        qwen3Capabilities?.supportsInstructionControl ?? false
    }

    public var supportsVoiceClone: Bool {
        qwen3Capabilities?.supportsVoiceClone ?? (mode == .clone)
    }

    public func platformVariants(for platform: ModelArtifactPlatform) -> [ModelVariantDescriptor] {
        variants.filter { $0.platforms.contains(platform) }
    }

    public func variantScopedID(for variant: ModelVariantDescriptor) -> String {
        "\(id)_\(variant.id)"
    }

    public func preferredVariant(for platform: ModelArtifactPlatform) -> ModelVariantDescriptor? {
        preferredVariant(for: platform, deviceClass: nil)
    }

    public func preferredVariant(
        for platform: ModelArtifactPlatform,
        deviceClass: NativeDeviceMemoryClass?
    ) -> ModelVariantDescriptor? {
        let platformVariants = variants.filter { $0.platforms.contains(platform) }
        guard !platformVariants.isEmpty else { return nil }

        switch platform {
        case .iOS:
            return platformVariants.first(where: { $0.kind == .speed })
                ?? platformVariants.first
        case .macOS:
            if deviceClass == .floor8GBMac {
                return platformVariants.first(where: { $0.kind == .speed })
                    ?? platformVariants.first
            }
            return platformVariants.first(where: { $0.kind == .quality }) ?? platformVariants.first
        }
    }

    public func resolvedForPlatform(_ platform: ModelArtifactPlatform) -> ModelDescriptor {
        resolvedForPlatform(platform, deviceClass: nil)
    }

    public func resolvedForPlatform(
        _ platform: ModelArtifactPlatform,
        deviceClass: NativeDeviceMemoryClass?
    ) -> ModelDescriptor {
        guard let variant = preferredVariant(for: platform, deviceClass: deviceClass) else {
            return self
        }

        return resolved(with: variant, id: id)
    }

    public func resolved(with variant: ModelVariantDescriptor, id resolvedID: String? = nil) -> ModelDescriptor {
        return ModelDescriptor(
            id: resolvedID ?? id,
            name: name,
            tier: tier,
            folder: variant.folder,
            mode: mode,
            huggingFaceRepo: variant.huggingFaceRepo,
            huggingFaceRevision: variant.huggingFaceRevision,
            artifactVersion: variant.artifactVersion,
            iosDownloadEligible: variant.iosDownloadEligible,
            estimatedDownloadBytes: variant.estimatedDownloadBytes,
            outputSubfolder: outputSubfolder,
            requiredRelativePaths: variant.requiredRelativePaths,
            variants: variants,
            qwen3Capabilities: variant.qwen3Capabilities ?? qwen3Capabilities,
            retiredFolders: retiredFolders
        )
    }
}

public enum CloneConditioningMode: Hashable, Codable, Sendable {
    case transcriptBacked(String)
    case xVectorOnly

    private enum CodingKeys: String, CodingKey {
        case kind
        case transcript
    }

    private enum Kind: String, Codable {
        case transcriptBacked = "transcript_backed"
        case xVectorOnly = "x_vector_only"
    }

    /// The one shape of a reference transcript as conditioning (G-12, A-18):
    /// every run of whitespace is one space, the text is composed to NFC, and
    /// nothing left means no transcript. A transcript of spoken audio has no
    /// line structure, and a newline is a token the model never heard beside
    /// this audio. The Studio's field, a typed `--transcript`, a recognized
    /// transcript and a saved voice's stored one all pass through here, so
    /// the same words give the same prompt and the same prompt identity
    /// whichever surface asked.
    public static func conditioningText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let line = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : line.precomposedStringWithCanonicalMapping
    }

    public init(transcript: String?) {
        if let text = Self.conditioningText(transcript) {
            self = .transcriptBacked(text)
        } else {
            self = .xVectorOnly
        }
    }

    public var transcript: String? {
        switch self {
        case .transcriptBacked(let transcript):
            return Self.conditioningText(transcript)
        case .xVectorOnly:
            return nil
        }
    }

    public var identifier: String {
        switch normalized {
        case .transcriptBacked:
            return Kind.transcriptBacked.rawValue
        case .xVectorOnly:
            return Kind.xVectorOnly.rawValue
        }
    }

    public var usesTranscript: Bool {
        transcript != nil
    }

    public var isXVectorOnly: Bool {
        !usesTranscript
    }

    public var normalized: CloneConditioningMode {
        switch self {
        case .transcriptBacked(let transcript):
            return CloneConditioningMode(transcript: transcript)
        case .xVectorOnly:
            return .xVectorOnly
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .transcriptBacked:
            let transcript = try container.decode(String.self, forKey: .transcript)
            let normalized = CloneConditioningMode(transcript: transcript)
            guard normalized.usesTranscript else {
                throw DecodingError.dataCorruptedError(
                    forKey: .transcript,
                    in: container,
                    debugDescription: "Transcript-backed clone conditioning requires non-empty text."
                )
            }
            self = normalized
        case .xVectorOnly:
            self = .xVectorOnly
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch normalized {
        case .transcriptBacked(let transcript):
            try container.encode(Kind.transcriptBacked, forKey: .kind)
            try container.encode(transcript, forKey: .transcript)
        case .xVectorOnly:
            try container.encode(Kind.xVectorOnly, forKey: .kind)
        }
    }
}

public struct CloneReference: Hashable, Codable, Sendable {
    public let audioPath: String
    public let conditioningMode: CloneConditioningMode
    public let preparedVoiceID: String?
    /// Audio-only as an explicit request (G-02). A saved voice's reference with
    /// no inline transcript otherwise falls back to the transcript stored
    /// beside it, which is what the CLI's `--voice` and the saved-voice
    /// prebuild rely on. A Studio draft is the user's stated intent, so it
    /// sets this: an empty transcript there means the user chose "Use audio
    /// only", and the stored transcript must not come back in its place.
    public let ignoresStoredTranscript: Bool

    public init(
        audioPath: String,
        transcript: String? = nil,
        preparedVoiceID: String? = nil,
        ignoresStoredTranscript: Bool = false
    ) {
        self.audioPath = audioPath
        self.conditioningMode = CloneConditioningMode(transcript: transcript)
        self.preparedVoiceID = preparedVoiceID
        self.ignoresStoredTranscript = ignoresStoredTranscript
    }

    public init(
        audioPath: String,
        conditioningMode: CloneConditioningMode,
        preparedVoiceID: String? = nil,
        ignoresStoredTranscript: Bool = false
    ) {
        self.audioPath = audioPath
        self.conditioningMode = conditioningMode.normalized
        self.preparedVoiceID = preparedVoiceID
        self.ignoresStoredTranscript = ignoresStoredTranscript
    }

    /// True when this request can only condition on the reference audio: it
    /// carries no transcript and may not read a stored one.
    public var isExplicitlyAudioOnly: Bool {
        ignoresStoredTranscript && !conditioningMode.usesTranscript
    }

    /// The one case in which `ignoresStoredTranscript` changes what a request
    /// resolves to: a saved voice with no inline transcript. Identities carry
    /// the flag only here, so every other request keeps the key it always had.
    public var bypassesStoredTranscript: Bool {
        preparedVoiceID != nil && isExplicitlyAudioOnly
    }

    public var transcript: String? {
        conditioningMode.transcript
    }

    public var audioURL: URL {
        URL(fileURLWithPath: audioPath)
    }

    private enum CodingKeys: String, CodingKey {
        case audioPath
        case transcript
        case conditioningMode
        case preparedVoiceID
        case ignoresStoredTranscript
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        audioPath = try container.decode(String.self, forKey: .audioPath)
        preparedVoiceID = try container.decodeIfPresent(String.self, forKey: .preparedVoiceID)
        // Absent in everything written before G-02: the stored transcript applies.
        ignoresStoredTranscript = try container.decodeIfPresent(
            Bool.self, forKey: .ignoresStoredTranscript
        ) ?? false

        if let decodedMode = try container.decodeIfPresent(
            CloneConditioningMode.self,
            forKey: .conditioningMode
        ) {
            let normalizedMode = decodedMode.normalized
            if container.contains(.transcript) {
                let legacyTranscript = try container.decodeIfPresent(String.self, forKey: .transcript)
                guard CloneConditioningMode(transcript: legacyTranscript) == normalizedMode else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .conditioningMode,
                        in: container,
                        debugDescription: "Clone conditioning mode disagrees with the legacy transcript field."
                    )
                }
            }
            conditioningMode = normalizedMode
        } else {
            conditioningMode = CloneConditioningMode(
                transcript: try container.decodeIfPresent(String.self, forKey: .transcript)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(audioPath, forKey: .audioPath)
        try container.encode(conditioningMode.normalized, forKey: .conditioningMode)
        try container.encodeIfPresent(transcript, forKey: .transcript)
        try container.encodeIfPresent(preparedVoiceID, forKey: .preparedVoiceID)
        // Written only when set, so earlier payloads stay byte-identical.
        if ignoresStoredTranscript {
            try container.encode(true, forKey: .ignoresStoredTranscript)
        }
    }
}

public enum PreparedVoiceTranscriptSource: String, Codable, Hashable, Sendable {
    case sidecar
    case automatic
    case manual
    case audioOnly = "audio_only"
    case unknown
}

public struct PreparedVoiceEnrollmentMetadata: Hashable, Codable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let referenceLanguage: Qwen3SupportedLanguage?
    public let transcriptSource: PreparedVoiceTranscriptSource
    public let automaticTranscriptionOutcome: String?
    public let transcriptionEvidenceDigest: String?
    /// Additive provenance for a generated clip enrolled as a reusable voice.
    /// Nil preserves pre-monetization and personal-reference records unchanged.
    public let generatedSourceMode: String?

    public init(
        referenceLanguage: Qwen3SupportedLanguage?,
        transcriptSource: PreparedVoiceTranscriptSource,
        automaticTranscriptionOutcome: String? = nil,
        transcriptionEvidenceDigest: String? = nil,
        generatedSourceMode: String? = nil,
        schemaVersion: Int = Self.currentSchemaVersion
    ) {
        self.schemaVersion = schemaVersion
        self.referenceLanguage = referenceLanguage == .auto ? nil : referenceLanguage
        self.transcriptSource = transcriptSource
        self.automaticTranscriptionOutcome = automaticTranscriptionOutcome
        self.transcriptionEvidenceDigest = transcriptionEvidenceDigest
        self.generatedSourceMode = generatedSourceMode
    }
}

public struct PreparedVoice: Identifiable, Hashable, Codable, Sendable {
    public let id: String
    public let name: String
    public let audioPath: String
    public let hasTranscript: Bool
    /// Quality observations about the underlying reference audio. Tokens
    /// match the existing `clone_reference_warnings` schema in
    /// `NativeCloneSupport.referenceQualityWarnings(for:)` —
    /// e.g. `reference_duration_short`, `reference_source_rate_low`,
    /// `reference_quality_unreadable` (`CloneReferenceQuality` owns the
    /// list). Empty when nothing was found.
    /// UI surfaces these as soft warnings during enrollment + as inline
    /// badges in the saved-voices list.
    public let qualityWarnings: [String]
    public let enrollmentMetadata: PreparedVoiceEnrollmentMetadata?
    /// The enrollment sidecar exists but could not be read, so `enrollmentMetadata`
    /// is nil without meaning "a recorded reference" (RF-13).
    public let enrollmentMetadataUnreadable: Bool
    /// Read only when the sidecar is unreadable: the generation mode the voice's
    /// audio embeds as Vocello provenance; nil for a recording or import.
    public let audioProvenanceMode: String?

    public init(
        id: String,
        name: String,
        audioPath: String,
        hasTranscript: Bool,
        qualityWarnings: [String] = [],
        enrollmentMetadata: PreparedVoiceEnrollmentMetadata? = nil,
        enrollmentMetadataUnreadable: Bool = false,
        audioProvenanceMode: String? = nil
    ) {
        self.id = id
        self.name = name
        self.audioPath = audioPath
        self.hasTranscript = hasTranscript
        self.qualityWarnings = qualityWarnings
        self.enrollmentMetadata = enrollmentMetadata
        self.enrollmentMetadataUnreadable = enrollmentMetadataUnreadable
        self.audioProvenanceMode = audioProvenanceMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.audioPath = try container.decode(String.self, forKey: .audioPath)
        self.hasTranscript = try container.decode(Bool.self, forKey: .hasTranscript)
        // Backward-compat: older encoded forms (pre-May 2026) lacked
        // `qualityWarnings`; missing key decodes as empty.
        self.qualityWarnings = try container
            .decodeIfPresent([String].self, forKey: .qualityWarnings) ?? []
        self.enrollmentMetadata = try container.decodeIfPresent(
            PreparedVoiceEnrollmentMetadata.self,
            forKey: .enrollmentMetadata
        )
        self.enrollmentMetadataUnreadable = try container
            .decodeIfPresent(Bool.self, forKey: .enrollmentMetadataUnreadable) ?? false
        self.audioProvenanceMode = try container.decodeIfPresent(String.self, forKey: .audioProvenanceMode)
    }

    public var audioURL: URL {
        URL(fileURLWithPath: audioPath)
    }

    /// Cached headline for the first warning token. Avoids re-running
    /// the `PreparedVoiceQualityWarning.headline(for:)` lookup every
    /// time the saved-voices list re-renders. Nil when no warnings
    /// (the common case).
    public var qualityHeadline: String? {
        qualityWarnings.first.flatMap(PreparedVoiceQualityWarning.headline(for:))
    }
}

/// An enrolled reference that is still awaiting the user's review decision.
///
/// Candidates are deliberately opaque: the UI receives the display metadata
/// and quality observations it needs, but never a path into the private
/// staging tree. A candidate is not a saved voice until
/// `commitPreparedVoiceCandidate(id:)` returns a `PreparedVoice`.
public struct PreparedVoiceCandidate: Identifiable, Hashable, Codable, Sendable {
    public let id: UUID
    public let name: String
    public let hasTranscript: Bool
    public let qualityWarnings: [String]
    public let enrollmentMetadata: PreparedVoiceEnrollmentMetadata?

    public init(
        id: UUID,
        name: String,
        hasTranscript: Bool,
        qualityWarnings: [String],
        enrollmentMetadata: PreparedVoiceEnrollmentMetadata? = nil
    ) {
        self.id = id
        self.name = name
        self.hasTranscript = hasTranscript
        self.qualityWarnings = qualityWarnings
        self.enrollmentMetadata = enrollmentMetadata
    }
}

/// Human-readable summaries of `PreparedVoice.qualityWarnings` tokens.
/// Used by enrollment dialogs and library badges across macOS + iOS.
/// Unknown tokens fall through to `nil` so callers can choose whether to
/// display a generic warning line or drop it.
public enum PreparedVoiceQualityWarning {
    /// Tokens that mean the reference cannot condition a take: the enrollment
    /// UI removes "Keep voice", and the engine refuses a one-off reference
    /// that carries one (RF-51, G-08 and G-11).
    ///
    /// - Over 60 seconds: the hosted Qwen-TTS service's cap.
    /// - Unreadable: there is no audio to clone from.
    /// - Near silence: a muted or empty recording has no voice in it.
    ///
    /// Every other token is advice and never blocks.
    public static let hardBlockingTokens: Set<String> = [
        CloneReferenceQuality.excessiveDurationToken,
        CloneReferenceQuality.unreadableToken,
        CloneReferenceQuality.nearSilenceToken,
    ]

    /// True if any token blocks. Enrollment uses it to drop "Keep voice" and
    /// tell the user the reference must be replaced.
    public static func isHardBlocking(_ tokens: [String]) -> Bool {
        !Set(tokens).isDisjoint(with: hardBlockingTokens)
    }

    /// The blocking tokens among `tokens`, in their order.
    public static func blockingTokens(in tokens: [String]) -> [String] {
        tokens.filter(hardBlockingTokens.contains)
    }

    /// True when every warning is about the clip's length, which is what the
    /// "outside recommended range" title says; any other finding needs the
    /// neutral title.
    public static func concernsLengthOnly(_ tokens: [String]) -> Bool {
        let lengthTokens: Set<String> = [
            CloneReferenceQuality.shortDurationToken, CloneReferenceQuality.longDurationToken,
            CloneReferenceQuality.excessiveDurationToken,
        ]
        return Set(tokens).isSubset(of: lengthTokens)
    }

    /// The closing line of a warning summary. A blocked reference says what
    /// to do about it; advice about length says the clip still works. Advice
    /// about the signal needs no closing line: its headline states the effect.
    public enum SummaryClosing: Sendable {
        case shortenToMaximum
        case chooseAnotherClip
        case outsideRecommendedLength
    }

    public static func summaryClosing(for tokens: [String]) -> SummaryClosing? {
        let blocking = blockingTokens(in: tokens)
        if !blocking.isEmpty {
            // Only the duration cap has a remedy other than another clip.
            return blocking == [CloneReferenceQuality.excessiveDurationToken] ? .shortenToMaximum : .chooseAnotherClip
        }
        let lengthAdvice: Set<String> = [
            CloneReferenceQuality.shortDurationToken, CloneReferenceQuality.longDurationToken,
        ]
        return Set(tokens).isDisjoint(with: lengthAdvice) ? nil : .outsideRecommendedLength
    }

    /// Sentence-length explanation. Used in the enrollment alert body
    /// and any place the row has room for full prose.
    public static func headline(for token: String) -> String? {
        switch token {
        case "reference_duration_short":
            return "Reference is shorter than recommended (under 10 seconds)."
        case "reference_duration_long":
            return "Reference is longer than recommended (over 30 seconds)."
        case "reference_duration_excessive":
            return "Reference exceeds the 60 second maximum supported for cloning."
        case "reference_quality_unreadable":
            return "Reference audio could not be read."
        case "reference_near_silence":
            return "Reference is silent or nearly silent."
        case "reference_source_rate_low":
            return "Reference was recorded at a low sample rate (under 16 kHz), so the clone may sound muffled."
        case "reference_possible_clipping":
            return "Reference looks clipped (too loud when it was recorded), so the clone may sound distorted."
        default:
            return nil
        }
    }

    /// Compact 2-3 word label used inside the saved-voice row's
    /// warning chip, where the full sentence wraps awkwardly. Pairs
    /// with `exclamationmark.triangle.fill` + a chevron; the popover
    /// behind the chip carries the full headline + `summary(for:)` body.
    public static func shortLabel(for token: String) -> String? {
        switch token {
        case "reference_duration_short":
            return "Reference too short"
        case "reference_duration_long":
            return "Reference too long"
        case "reference_duration_excessive":
            return "Reference exceeds 60 s"
        case "reference_quality_unreadable":
            return "Reference unreadable"
        case "reference_near_silence":
            return "Reference silent"
        case "reference_source_rate_low":
            return "Low sample rate"
        case "reference_possible_clipping":
            return "Reference clipped"
        default:
            return nil
        }
    }

    /// Multi-line summary suitable for a warning dialog body.
    ///
    /// The 10–20 s recommended window is a product heuristic sourced
    /// from Alibaba Cloud Model Studio's hosted Qwen-TTS API guidance.
    /// Qwen3-TTS itself does not publish a documented degradation
    /// threshold for long references, so the soft-warn wording stays
    /// neutral rather than promising a specific quality cliff. The 60 s
    /// hard cap also mirrors that hosted-API limit — and is enforced
    /// in the enrollment UI by `isHardBlocking(_:)`.
    public static func summary(for tokens: [String]) -> String {
        let lines = tokens.compactMap { headline(for: $0) }
        if lines.isEmpty {
            return "Voice cloning works best with 10–20 seconds of clean speech."
        }
        let closing: String?
        switch summaryClosing(for: tokens) {
        case .shortenToMaximum:
            closing = "Pick a clip that is 60 seconds or shorter to use it for cloning."
        case .chooseAnotherClip:
            closing = "Choose another clip to use for cloning."
        case .outsideRecommendedLength:
            closing = "Clones from references outside this range still work, but may sound less consistent."
        case nil:
            closing = nil
        }
        return (["Voice cloning works best with 10–20 seconds of clean speech."]
            + [lines.map { "• \($0)" }.joined(separator: "\n")]
            + [closing].compactMap(\.self)).joined(separator: "\n\n")
    }
}

public struct AudioPreparationRequest: Hashable, Codable, Sendable {
    public let inputPath: String
    public let outputPath: String?
    /// The fingerprint the caller encoded in `outputPath`'s file name. When
    /// set, an existing canonical output carrying it is reused instead of
    /// being matched against the service's own path/size/mtime fingerprint,
    /// so a caller that names outputs by content (clone references) gets the
    /// reuse its name promises.
    public let outputReuseFingerprint: String?

    public init(
        inputPath: String,
        outputPath: String? = nil,
        outputReuseFingerprint: String? = nil
    ) {
        self.inputPath = inputPath
        self.outputPath = outputPath
        self.outputReuseFingerprint = outputReuseFingerprint
    }
}

public struct NativeMLXMemorySnapshot: Hashable, Codable, Sendable {
    public let activeMB: Double?
    public let cacheMB: Double?
    /// Cumulative peak. Metal 4 records the maximum of the request's
    /// allocation events and stage observations. Legacy MLX had a driver peak.
    public let peakMB: Double?
    /// The allocator's peak of the stage this snapshot closes, since the previous
    /// stage snapshot; nil unless `QWENVOICE_MLX_STAGE_PEAKS=1`
    /// (`NativeMemoryPolicyResolver.stageSnapshot()`, audit #3 part 2).
    public let stagePeakMB: Double?

    public init(activeMB: Double?, cacheMB: Double?, peakMB: Double?, stagePeakMB: Double? = nil) {
        self.activeMB = activeMB
        self.cacheMB = cacheMB
        self.peakMB = peakMB
        self.stagePeakMB = stagePeakMB
    }
}


public enum NativeLoadCapabilityProfile: String, Hashable, Codable, Sendable {
    case customOnly = "custom_only"
    case designOnly = "design_only"
    case cloneOnly = "clone_only"
    case fullCapabilities = "full_capabilities"

    public init(for request: GenerationRequest) {
        switch request.payload {
        case .custom:
            self = .customOnly
        case .design:
            self = .designOnly
        case .clone:
            self = .cloneOnly
        }
    }

    public func canServe(_ requested: NativeLoadCapabilityProfile) -> Bool {
        self == requested || self == .fullCapabilities
    }
}

public enum NativeDeviceMemoryClass: String, Hashable, Codable, Sendable {
    case floor8GBMac = "floor_8gb_mac"
    case mid16GBMac = "mid_16gb_mac"
    case highMemoryMac = "high_memory_mac"
    case iPhonePro = "iphone_pro"
}

public struct NativeMemoryPolicy: Hashable, Codable, Sendable {
    public let name: String
    public let deviceClass: NativeDeviceMemoryClass
    public let cacheLimitBytes: Int
    public let memoryLimitBytes: Int?
    public let clearCacheAfterGeneration: Bool
    public let unloadAfterIdleSeconds: Double?

    public init(
        name: String,
        deviceClass: NativeDeviceMemoryClass,
        cacheLimitBytes: Int,
        memoryLimitBytes: Int? = nil,
        clearCacheAfterGeneration: Bool,
        unloadAfterIdleSeconds: Double?
    ) {
        self.name = name
        self.deviceClass = deviceClass
        self.cacheLimitBytes = cacheLimitBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.clearCacheAfterGeneration = clearCacheAfterGeneration
        self.unloadAfterIdleSeconds = unloadAfterIdleSeconds
    }
}

public enum NativeTelemetryMode: String, Hashable, Codable, Sendable {
    case off
    case lightweight
    /// Same cadence as lightweight, but additionally persists the raw per-sample
    /// memory/timing series to a sidecar for deep memory-curve analysis. Opt-in
    /// only (`QWENVOICE_NATIVE_TELEMETRY_MODE=verbose`) — never the default.
    case verbose

    /// Device-tiered memory-sampling cadence. Finer on roomy Macs where the
    /// sampler's per-tick cost is negligible. The floor tiers (8 GB Macs,
    /// iPhone) sampled every 500 ms until 2026-09-25; periodic ticks no longer
    /// enumerate threads, their heaviest call, and the time saved buys them the
    /// 16 GB Mac's 250 ms cadence (audit #3), which halves the window a short
    /// allocation spike can hide in. `off` disables sampling entirely.
    public func sampleIntervalMS(for deviceClass: NativeDeviceMemoryClass) -> Int? {
        switch self {
        case .off:
            return nil
        case .lightweight, .verbose:
            switch deviceClass {
            case .highMemoryMac:
                return 100
            case .mid16GBMac, .floor8GBMac, .iPhonePro:
                return 250
            }
        }
    }

    /// Back-compat fixed cadence used only when the device class is unknown.
    public var sampleIntervalMS: Int? {
        switch self {
        case .off:
            return nil
        case .lightweight, .verbose:
            return 250
        }
    }

    /// Whether the raw `[TelemetrySample]` series should be persisted to a sidecar.
    public var persistsRawSamples: Bool { self == .verbose }

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> NativeTelemetryMode {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = environment
        return .off
        #else
        switch RuntimeDebugGate.observabilityValue(
            for: "QWENVOICE_NATIVE_TELEMETRY_MODE",
            environment: environment
        )?.lowercased() {
        case "off", "disabled":
            return .off
        case "verbose", "full", "deep":
            return .verbose
        case "light", "lightweight":
            return .lightweight
        default:
            // No explicit env mode. A mode latched in-process through
            // `TelemetryGate.applyHandshakeMode` (`vocello bench`) wins so
            // `verbose` reaches the engine. Otherwise follow the master gate.
            if let handshakeMode = TelemetryGate.handshakeResolvedMode {
                return handshakeMode
            }
            return TelemetryGate.resolvedEnabled ? .lightweight : .off
        }
        #endif
    }
}

public enum NativeStreamingOutputPolicy: String, Hashable, Codable, Sendable {
    case pcmPreview = "pcm_preview"
    case pcmPreviewAndFileArtifacts = "pcm_preview_and_file_artifacts"

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> NativeStreamingOutputPolicy {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        _ = environment
        return .pcmPreview
        #else
        switch RuntimeDebugGate.value(
            for: "QWENVOICE_STREAMING_OUTPUT_POLICY",
            environment: environment
        )?.lowercased() {
        case "file", "files", "pcm_and_files", "pcm_preview_and_file_artifacts":
            return .pcmPreviewAndFileArtifacts
        default:
            return .pcmPreview
        }
        #endif
    }
}

/// Opt-out switch for the per-chunk PCM preview Data materialization.
/// Audio files on disk are unaffected; only the in-flight preview data
/// carried by `GenerationEvent.chunk` is controlled here. **Defaults to
/// `.emit` on every platform** — iOS streaming-playback consumes this PCM
/// to play audio live during generation, and every engine runs
/// in-process so the bytes are never serialized (the old `.skip` default
/// was a dead-extension-era artifact). Set `QWENVOICE_STREAMING_PREVIEW_DATA=off`
/// to suppress it (e.g. to isolate memory in a benchmark).
public enum NativeStreamingPreviewDataPolicy: String, Hashable, Codable, Sendable {
    case emit
    case skip

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> NativeStreamingPreviewDataPolicy {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        _ = environment
        return .emit
        #else
        switch RuntimeDebugGate.value(
            for: "QWENVOICE_STREAMING_PREVIEW_DATA",
            environment: environment
        )?.lowercased() {
        case "on", "emit", "true", "1", "yes":
            return .emit
        case "off", "skip", "false", "0", "no":
            return .skip
        default:
            return .emit
        }
        #endif
    }
}

public struct StreamingAudioChunk: Hashable, Codable, Sendable {
    public let generationID: UUID?
    public let requestID: Int?
    public let sampleRate: Int
    public let frameOffset: Int64
    public let frameCount: Int
    public let pcm16LE: Data
    public let isFinal: Bool

    public init(
        generationID: UUID? = nil,
        requestID: Int? = nil,
        sampleRate: Int,
        frameOffset: Int64,
        frameCount: Int,
        pcm16LE: Data,
        isFinal: Bool
    ) {
        self.generationID = generationID
        self.requestID = requestID
        self.sampleRate = sampleRate
        self.frameOffset = frameOffset
        self.frameCount = frameCount
        self.pcm16LE = pcm16LE
        self.isFinal = isFinal
    }
}

public struct GenerationSessionKey: Hashable, Codable, Sendable {
    public let modelID: String
    public let variantID: String?
    public let mode: GenerationMode
    public let language: String
    public let speakerOrVoiceDescriptionHash: String?
    public let cloneReferenceHash: String?

    public init(
        modelID: String,
        variantID: String? = nil,
        mode: GenerationMode,
        language: String,
        speakerOrVoiceDescriptionHash: String? = nil,
        cloneReferenceHash: String? = nil
    ) {
        self.modelID = modelID
        self.variantID = variantID
        self.mode = mode
        self.language = language
        self.speakerOrVoiceDescriptionHash = speakerOrVoiceDescriptionHash
        self.cloneReferenceHash = cloneReferenceHash
    }
}

public enum GenerationFinishReason: String, Hashable, Codable, Sendable {
    case eos
    case maxTokens = "max_tokens"
    case cancelled
    case failed
}

/// Why an in-flight generation was asked to stop. This is deliberately
/// separate from failure classification: cancellation is a successful,
/// terminal lifecycle outcome, not an error string that callers must parse.
public enum GenerationCancellationReason: String, Hashable, Codable, Sendable {
    case user
    case memoryPressure = "memory_pressure"
    case superseded
    case shutdown
}

public struct GenerationCancellationSummary: Hashable, Codable, Sendable {
    public let generationID: UUID?
    public let reason: GenerationCancellationReason

    public init(
        generationID: UUID?,
        reason: GenerationCancellationReason
    ) {
        self.generationID = generationID
        self.reason = reason
    }
}

public struct GenerationResult: Hashable, Codable, Sendable {
    public let audioPath: String
    public let durationSeconds: Double
    public let streamSessionDirectory: String?
    public let usedStreaming: Bool
    public let finishReason: GenerationFinishReason?
    public let diagnosticTimingsMS: [String: Int]
    public let diagnosticBooleanFlags: [String: Bool]
    public let diagnosticStringFlags: [String: String]
    /// Headline memory/timing summary rescued from the in-engine telemetry sampler.
    /// Optional + `decodeIfPresent` keeps the IPC wire and persisted history readable
    /// across versions; `nil` when telemetry was off for the run.
    public let telemetrySummary: TelemetrySummary?
    /// Persisted-WAV quality evidence for a normal generation. Optional for
    /// legacy IPC rows and synthetic/assembled results that predate QC v5.
    public let audioQC: AudioQCReport?
    /// Durable take provenance, independent of diagnostics/telemetry opt-in.
    /// Absent for old results and assembled outputs without a single request.
    public let completionReceipt: GenerationCompletionReceipt?

    public init(
        audioPath: String,
        durationSeconds: Double,
        streamSessionDirectory: String?,
        usedStreaming: Bool,
        finishReason: GenerationFinishReason? = nil,
        diagnosticTimingsMS: [String: Int] = [:],
        diagnosticBooleanFlags: [String: Bool] = [:],
        diagnosticStringFlags: [String: String] = [:],
        telemetrySummary: TelemetrySummary? = nil,
        audioQC: AudioQCReport? = nil,
        completionReceipt: GenerationCompletionReceipt? = nil
    ) {
        self.audioPath = audioPath
        self.durationSeconds = durationSeconds
        self.streamSessionDirectory = streamSessionDirectory
        self.usedStreaming = usedStreaming
        self.finishReason = finishReason
        self.diagnosticTimingsMS = diagnosticTimingsMS
        self.diagnosticBooleanFlags = diagnosticBooleanFlags
        self.diagnosticStringFlags = diagnosticStringFlags
        self.telemetrySummary = telemetrySummary
        self.audioQC = audioQC
        self.completionReceipt = completionReceipt
    }

    /// The effective sampling seed the engine actually used for this take
    /// (requested or generated), as reported through the diagnostics wire.
    /// This is what a "pin this take's seed" control persists: replaying it
    /// with the same parameters supports replay comparison. The seed alone
    /// does not promise reproducibility across model/runtime/input changes.
    public var observedSamplingSeed: UInt64? {
        completionReceipt?.request.seed
            ?? diagnosticStringFlags["sampling_effective_seed"].flatMap(UInt64.init)
    }

    private enum CodingKeys: String, CodingKey {
        case audioPath
        case durationSeconds
        case streamSessionDirectory
        case usedStreaming
        case finishReason
        case diagnosticTimingsMS
        case diagnosticBooleanFlags
        case diagnosticStringFlags
        case telemetrySummary
        case audioQC
        case completionReceipt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        audioPath = try container.decode(String.self, forKey: .audioPath)
        durationSeconds = try container.decode(Double.self, forKey: .durationSeconds)
        streamSessionDirectory = try container.decodeIfPresent(String.self, forKey: .streamSessionDirectory)
        usedStreaming = try container.decode(Bool.self, forKey: .usedStreaming)
        finishReason = try container.decodeIfPresent(GenerationFinishReason.self, forKey: .finishReason)
        diagnosticTimingsMS = try container.decodeIfPresent([String: Int].self, forKey: .diagnosticTimingsMS) ?? [:]
        diagnosticBooleanFlags = try container.decodeIfPresent([String: Bool].self, forKey: .diagnosticBooleanFlags) ?? [:]
        diagnosticStringFlags = try container.decodeIfPresent([String: String].self, forKey: .diagnosticStringFlags) ?? [:]
        telemetrySummary = try container.decodeIfPresent(TelemetrySummary.self, forKey: .telemetrySummary)
        audioQC = try container.decodeIfPresent(AudioQCReport.self, forKey: .audioQC)
        completionReceipt = try container.decodeIfPresent(GenerationCompletionReceipt.self, forKey: .completionReceipt)
    }

    public var audioURL: URL {
        URL(fileURLWithPath: audioPath)
    }

    public var streamSessionDirectoryURL: URL? {
        guard let streamSessionDirectory else { return nil }
        return URL(fileURLWithPath: streamSessionDirectory)
    }

}

public enum EngineActivityPresentation: String, Hashable, Codable, Sendable {
    case standaloneCard
    case inlinePlayer
}

public struct EngineActivity: Hashable, Codable, Sendable {
    public let label: String
    public let fraction: Double?
    public let presentation: EngineActivityPresentation

    public init(label: String, fraction: Double?, presentation: EngineActivityPresentation) {
        self.label = label
        self.fraction = fraction
        self.presentation = presentation
    }
}

public enum EngineLoadState: Hashable, Codable, Sendable {
    case idle
    case starting
    case loaded(modelID: String)
    case running(modelID: String?, label: String?, fraction: Double?)
    case failed(message: String)

    public var isReady: Bool {
        switch self {
        case .idle, .loaded, .running, .failed:
            return true
        case .starting:
            return false
        }
    }

    public var currentModelID: String? {
        switch self {
        case .loaded(let modelID):
            return modelID
        case .running(let modelID, _, _):
            return modelID
        case .idle, .starting, .failed:
            return nil
        }
    }
}

public enum ClonePreparationPhase: String, Hashable, Codable, Sendable {
    case idle
    case preparing
    case primed
    case failed
}

public struct ClonePreparationState: Hashable, Codable, Sendable {
    public let phase: ClonePreparationPhase
    public let identityKey: String?
    public let message: String?

    public init(
        phase: ClonePreparationPhase,
        identityKey: String? = nil,
        message: String? = nil
    ) {
        self.phase = phase
        self.identityKey = identityKey
        self.message = message
    }

    public static let idle = ClonePreparationState(phase: .idle)

    public static func preparing(key: String?) -> ClonePreparationState {
        ClonePreparationState(phase: .preparing, identityKey: key)
    }

    public static func primed(key: String?) -> ClonePreparationState {
        ClonePreparationState(phase: .primed, identityKey: key)
    }

    public static func failed(key: String?, message: String?) -> ClonePreparationState {
        ClonePreparationState(phase: .failed, identityKey: key, message: message)
    }

    public var key: String? {
        identityKey
    }

    public var errorMessage: String? {
        phase == .failed ? message : nil
    }

    public var isPreparingOrPrimed: Bool {
        phase == .preparing || phase == .primed
    }

    public var isPrimed: Bool {
        phase == .primed
    }
}

public enum CloneReferenceContextResolution: Hashable, Sendable {
    case waitingForHydration
    case preparing
    case primed
    case usableWithoutPriming
    case degraded(String)
}

public enum CloneReferenceContextResolver {
    public static let defaultDegradedMessage =
        "Reference prep didn't finish. Generation is still available, but the first generation may be slower."

    public static func resolve(
        hasReference: Bool,
        selectedSavedVoiceID: String?,
        hydratedSavedVoiceID: String?,
        transcriptLoadError: String?,
        expectedPreparationKey: String?,
        preparationState: ClonePreparationState
    ) -> CloneReferenceContextResolution? {
        guard hasReference else { return nil }

        if let selectedSavedVoiceID,
           hydratedSavedVoiceID != selectedSavedVoiceID,
           transcriptLoadError == nil {
            return .waitingForHydration
        }

        guard let expectedPreparationKey else {
            return .usableWithoutPriming
        }

        guard preparationState.key == expectedPreparationKey else {
            return .usableWithoutPriming
        }

        switch preparationState.phase {
        case .idle:
            return .usableWithoutPriming
        case .preparing:
            return .preparing
        case .primed:
            return .primed
        case .failed:
            return .degraded(preparationState.errorMessage ?? defaultDegradedMessage)
        }
    }
}

/// The take variation a generation once chose (GitHub #47): `expressive`, the
/// model's reference sampling, or a lower talker temperature (`balanced` 0.8 /
/// 0.95, `consistent` 0.7 / 0.9). Retired by RF-58 (maintainer decision
/// 2026-11-12): every take samples as the reference does, because the lower
/// settings refused far more long-form projects and no measurement showed a
/// benefit. The enum stays so the CLI's `--variation`, device plans and
/// receipts can still name the retired values; nothing maps it to sampling.
public enum Qwen3SamplingVariation: String, Codable, Hashable, Sendable, CaseIterable {
    case expressive
    case balanced
    case consistent
}

public struct GenerationRequest: Hashable, Codable, Sendable {
    /// Resolve the parent independently of the unpublished leaf. macOS and
    /// iOS normally compare filenames without regard to case.
    public static func validateBatchDestinations(_ requests: [Self]) throws {
        guard requests.count > 1 else { return }
        var destinations = Set<String>()
        var identities = Set<UUID>()
        for request in requests {
            if let id = request.generationID, !identities.insert(id).inserted {
                throw TTSEngineError.unsupportedRequest("Each batch request needs a distinct generation ID.")
            }
            let url = URL(fileURLWithPath: request.outputPath, isDirectory: false)
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            let key = parent.appendingPathComponent(url.lastPathComponent, isDirectory: false).path.lowercased()
            guard destinations.insert(key).inserted else {
                throw TTSEngineError.unsupportedRequest("Each batch output needs a distinct destination.")
            }
        }
    }

    public enum Payload: Hashable, Codable, Sendable {
        case custom(speakerID: String, deliveryStyle: String?)
        case design(voiceDescription: String, deliveryStyle: String?)
        case clone(reference: CloneReference)

        /// The delivery instruction this payload carries into the engine, if
        /// any. Clone has no instruction channel. Telemetry records this as a
        /// length + digest receipt so delivery harnesses can prove end to end
        /// that an instructed take's instruction actually entered the request.
        public var deliveryInstructionText: String? {
            switch self {
            case .custom(_, let deliveryStyle), .design(_, let deliveryStyle):
                return deliveryStyle
            case .clone:
                return nil
            }
        }
    }

    public let mode: GenerationMode
    public let modelID: String
    public let text: String
    public let outputPath: String
    public let shouldStream: Bool
    public let streamingInterval: Double?
    public let batchIndex: Int?
    public let batchTotal: Int?
    public let streamingTitle: String?
    public let languageHint: String?
    public let payload: Payload
    /// App-minted correlation key. Threaded down so the engine reuses it
    /// (`NativeEngineRuntime`) and app/middle/engine telemetry rows join.
    /// Optional + synthesized `Codable` keeps the IPC wire back-compatible.
    public let generationID: UUID?
    /// Deterministic-sampling seed. When set, the engine creates a request-local
    /// random stream before decoding, so the same request + sampling-policy
    /// version + seed reproduces the same take ("regenerate exactly";
    /// stabilizes batches). Unseeded requests receive a recorded effective seed.
    /// Optional + synthesized `Codable` keeps the IPC wire back-compatible.
    /// (GitHub #47/#30)
    public let seed: UInt64?
    /// Long-form v4 segments stream for flat memory but must not publish live
    /// preview audio to the frontend. `true` keeps streaming execution while
    /// suppressing preview-chunk publication. Optional + synthesized `Codable`
    /// keeps the IPC wire back-compatible.
    public let suppressStreamingPreview: Bool?
    /// Diagnostics-only request for a bounded, privacy-sensitive codec trace.
    /// Shipping callers leave this false. The physical-device startup runner
    /// enables it only behind the existing telemetry/debug gate so identical
    /// sampled code groups can be replayed through both decoder paths.
    public let captureCodecTrace: Bool?
    /// Internal bench continuation can retain a rejected WAV without tracing
    /// successful takes. Requires diagnostic telemetry and a valid run identity.
    public let captureRejectedAudio: Bool?
    /// Optional context proving that `payload.deliveryStyle` came from a
    /// repository-owned preset cell. Missing means custom or legacy verbatim
    /// text. Optional synthesized Codable preserves older IPC payloads.
    public let deliveryInstructionCellID: String?
    /// One segment of a long-form project. A segment keeps the streaming
    /// trailing-text layout, which RF-18 qualified for long segments; every
    /// other streamed take sees its whole text up front (RF-21). Optional
    /// synthesized Codable preserves older IPC payloads.
    public let longFormSegment: Bool?

    public init(
        mode: GenerationMode,
        modelID: String,
        text: String,
        outputPath: String,
        shouldStream: Bool,
        streamingInterval: Double? = nil,
        batchIndex: Int? = nil,
        batchTotal: Int? = nil,
        streamingTitle: String? = nil,
        languageHint: String? = nil,
        payload: Payload,
        generationID: UUID? = nil,
        seed: UInt64? = nil,
        suppressStreamingPreview: Bool? = nil,
        captureCodecTrace: Bool? = nil,
        captureRejectedAudio: Bool? = nil,
        deliveryInstructionCellID: String? = nil,
        longFormSegment: Bool? = nil
    ) {
        self.mode = mode
        self.modelID = modelID
        self.text = text
        self.outputPath = outputPath
        self.shouldStream = shouldStream
        self.streamingInterval = streamingInterval
        self.batchIndex = batchIndex
        self.batchTotal = batchTotal
        self.streamingTitle = streamingTitle
        self.languageHint = languageHint
        self.payload = payload
        self.generationID = generationID
        self.seed = seed
        self.suppressStreamingPreview = suppressStreamingPreview
        self.captureCodecTrace = captureCodecTrace
        self.captureRejectedAudio = captureRejectedAudio
        self.deliveryInstructionCellID = deliveryInstructionCellID
        self.longFormSegment = longFormSegment
    }

    public init(
        modelID: String,
        text: String,
        outputPath: String,
        shouldStream: Bool = false,
        streamingInterval: Double? = nil,
        batchIndex: Int? = nil,
        batchTotal: Int? = nil,
        streamingTitle: String? = nil,
        languageHint: String? = nil,
        payload: Payload,
        generationID: UUID? = nil,
        seed: UInt64? = nil,
        suppressStreamingPreview: Bool? = nil,
        captureCodecTrace: Bool? = nil,
        captureRejectedAudio: Bool? = nil,
        deliveryInstructionCellID: String? = nil,
        longFormSegment: Bool? = nil
    ) {
        let resolvedMode: GenerationMode
        switch payload {
        case .custom:
            resolvedMode = .custom
        case .design:
            resolvedMode = .design
        case .clone:
            resolvedMode = .clone
        }

        self.init(
            mode: resolvedMode,
            modelID: modelID,
            text: text,
            outputPath: outputPath,
            shouldStream: shouldStream,
            streamingInterval: streamingInterval,
            batchIndex: batchIndex,
            batchTotal: batchTotal,
            streamingTitle: streamingTitle,
            languageHint: languageHint,
            payload: payload,
            generationID: generationID,
            seed: seed,
            suppressStreamingPreview: suppressStreamingPreview,
            captureCodecTrace: captureCodecTrace,
            captureRejectedAudio: captureRejectedAudio,
            deliveryInstructionCellID: deliveryInstructionCellID,
            longFormSegment: longFormSegment
        )
    }

    public var modeIdentifier: String {
        mode.rawValue
    }

    public var engineActivityLabel: String {
        EngineActivityLabels.generating(mode: mode)
    }

    public func withGenerationID(_ generationID: UUID) -> GenerationRequest {
        GenerationRequest(
            mode: mode,
            modelID: modelID,
            text: text,
            outputPath: outputPath,
            shouldStream: shouldStream,
            streamingInterval: streamingInterval,
            batchIndex: batchIndex,
            batchTotal: batchTotal,
            streamingTitle: streamingTitle,
            languageHint: languageHint,
            payload: payload,
            generationID: generationID,
            seed: seed,
            suppressStreamingPreview: suppressStreamingPreview,
            captureCodecTrace: captureCodecTrace,
            captureRejectedAudio: captureRejectedAudio,
            deliveryInstructionCellID: deliveryInstructionCellID,
            longFormSegment: longFormSegment
        )
    }

    /// The same request sampling with an explicit seed (the internal benchmark
    /// seed policy, `BenchSeedPolicy`, audit #29).
    public func withSeed(_ seed: UInt64) -> GenerationRequest {
        GenerationRequest(
            mode: mode,
            modelID: modelID,
            text: text,
            outputPath: outputPath,
            shouldStream: shouldStream,
            streamingInterval: streamingInterval,
            batchIndex: batchIndex,
            batchTotal: batchTotal,
            streamingTitle: streamingTitle,
            languageHint: languageHint,
            payload: payload,
            generationID: generationID,
            seed: seed,
            suppressStreamingPreview: suppressStreamingPreview,
            captureCodecTrace: captureCodecTrace,
            captureRejectedAudio: captureRejectedAudio,
            deliveryInstructionCellID: deliveryInstructionCellID,
            longFormSegment: longFormSegment
        )
    }
}

public struct GenerationProgress: Hashable, Codable, Sendable {
    public let percent: Int
    public let message: String

    public init(percent: Int, message: String) {
        self.percent = percent
        self.message = message
    }
}

public struct GenerationChunk: Hashable, Codable, Sendable {
    public let generationID: UUID?
    public let requestID: Int?
    public let mode: String
    public let title: String
    public let chunkPath: String?
    /// The end of the stream: every chunk with audio came before it. It has no audio itself.
    public let isFinal: Bool
    public let chunkDurationSeconds: Double?
    public let cumulativeDurationSeconds: Double?
    public let streamSessionDirectory: String?
    public let previewAudio: StreamingAudioChunk?
    /// Monotonic per-generation chunk index for transport gap detection.
    public let chunkSequence: UInt64?

    public init(
        generationID: UUID? = nil,
        requestID: Int? = nil,
        mode: String,
        title: String,
        chunkPath: String?,
        isFinal: Bool,
        chunkDurationSeconds: Double?,
        cumulativeDurationSeconds: Double?,
        streamSessionDirectory: String?,
        previewAudio: StreamingAudioChunk? = nil,
        chunkSequence: UInt64? = nil
    ) {
        self.generationID = generationID
        self.requestID = requestID
        self.mode = mode
        self.title = title
        self.chunkPath = chunkPath
        self.isFinal = isFinal
        self.chunkDurationSeconds = chunkDurationSeconds
        self.cumulativeDurationSeconds = cumulativeDurationSeconds
        self.streamSessionDirectory = streamSessionDirectory
        self.previewAudio = previewAudio
        self.chunkSequence = chunkSequence
    }

    public func withoutPreviewAudioPayload() -> GenerationChunk {
        GenerationChunk(
            generationID: generationID,
            requestID: requestID,
            mode: mode,
            title: title,
            chunkPath: chunkPath,
            isFinal: isFinal,
            chunkDurationSeconds: chunkDurationSeconds,
            cumulativeDurationSeconds: cumulativeDurationSeconds,
            streamSessionDirectory: streamSessionDirectory,
            previewAudio: nil,
            chunkSequence: chunkSequence
        )
    }

    public var deliveryIdentity: GenerationChunkDeliveryIdentity {
        GenerationChunkDeliveryIdentity(
            generationID: generationID,
            requestID: requestID,
            mode: mode,
            title: title,
            chunkPath: chunkPath,
            isFinal: isFinal,
            chunkDurationSeconds: chunkDurationSeconds,
            cumulativeDurationSeconds: cumulativeDurationSeconds,
            streamSessionDirectory: streamSessionDirectory,
            previewAudioGenerationID: previewAudio?.generationID,
            previewAudioRequestID: previewAudio?.requestID,
            previewAudioSampleRate: previewAudio?.sampleRate,
            previewAudioFrameOffset: previewAudio?.frameOffset,
            previewAudioFrameCount: previewAudio?.frameCount,
            previewAudioIsFinal: previewAudio?.isFinal
        )
    }
}

public struct GenerationChunkDeliveryIdentity: Hashable, Sendable {
    public let generationID: UUID?
    public let requestID: Int?
    public let mode: String
    public let title: String
    public let chunkPath: String?
    public let isFinal: Bool
    public let chunkDurationSeconds: Double?
    public let cumulativeDurationSeconds: Double?
    public let streamSessionDirectory: String?
    public let previewAudioGenerationID: UUID?
    public let previewAudioRequestID: Int?
    public let previewAudioSampleRate: Int?
    public let previewAudioFrameOffset: Int64?
    public let previewAudioFrameCount: Int?
    public let previewAudioIsFinal: Bool?
}

public enum GenerationEvent: Hashable, Codable, Sendable {
    public enum Kind: String, Hashable, Codable, Sendable {
        case streamChunk
        case progress
        case completed
        case cancelled
        case failed
    }

    case progress(GenerationProgress)
    case chunk(GenerationChunk)
    case completed(GenerationResult)
    case cancelled(GenerationCancellationSummary)
    case failed(String)

    public init(
        kind: Kind,
        generationID: UUID? = nil,
        requestID: Int,
        mode: String,
        title: String,
        chunkPath: String? = nil,
        isFinal: Bool,
        chunkDurationSeconds: Double? = nil,
        cumulativeDurationSeconds: Double? = nil,
        streamSessionDirectory: String? = nil,
        previewAudio: StreamingAudioChunk? = nil
    ) {
        precondition(kind == .streamChunk, "This initializer only supports chunk events.")
        self = .chunk(
            GenerationChunk(
                generationID: generationID,
                requestID: requestID,
                mode: mode,
                title: title,
                chunkPath: chunkPath,
                isFinal: isFinal,
                chunkDurationSeconds: chunkDurationSeconds,
                cumulativeDurationSeconds: cumulativeDurationSeconds,
                streamSessionDirectory: streamSessionDirectory,
                previewAudio: previewAudio
            )
        )
    }

    public var kind: Kind {
        switch self {
        case .progress:
            return .progress
        case .chunk:
            return .streamChunk
        case .completed:
            return .completed
        case .cancelled:
            return .cancelled
        case .failed:
            return .failed
        }
    }

    public var requestID: Int? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.requestID
    }

    public var generationID: UUID? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.generationID
    }

    public var mode: String? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.mode
    }

    public var title: String? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.title
    }

    public var chunkPath: String? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.chunkPath
    }

    public var previewAudio: StreamingAudioChunk? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.previewAudio
    }

    public var isFinal: Bool? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.isFinal
    }

    public var chunkDurationSeconds: Double? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.chunkDurationSeconds
    }

    public var cumulativeDurationSeconds: Double? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.cumulativeDurationSeconds
    }

    public var streamSessionDirectory: String? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.streamSessionDirectory
    }

    public func withoutPreviewAudioPayload() -> GenerationEvent {
        switch self {
        case .chunk(let chunk):
            return .chunk(chunk.withoutPreviewAudioPayload())
        case .progress, .completed, .cancelled, .failed:
            return self
        }
    }

    public var chunkDeliveryIdentity: GenerationChunkDeliveryIdentity? {
        guard case .chunk(let chunk) = self else { return nil }
        return chunk.deliveryIdentity
    }
}

public struct TTSEngineSnapshot: Hashable, Codable, Sendable {
    public let isReady: Bool
    public let loadState: EngineLoadState
    public let clonePreparationState: ClonePreparationState
    public let visibleErrorMessage: String?

    public init(
        isReady: Bool,
        loadState: EngineLoadState,
        clonePreparationState: ClonePreparationState,
        visibleErrorMessage: String?
    ) {
        self.isReady = isReady
        self.loadState = loadState
        self.clonePreparationState = clonePreparationState
        self.visibleErrorMessage = visibleErrorMessage
    }
}
