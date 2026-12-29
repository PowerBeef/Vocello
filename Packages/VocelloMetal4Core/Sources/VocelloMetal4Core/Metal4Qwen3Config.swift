import Foundation

/// Zero-dependency Qwen3-TTS `config.json` parser matching `Qwen3TTSModelConfig`
/// (`Packages/VocelloQwen3Core`) for direct Metal 4 model loading.
public struct Metal4Qwen3Config: Decodable, Sendable, Equatable {
    private enum StringOrBool: Decodable, Sendable {
        case string(String)
        case bool(Bool)

        init(from decoder: Swift.Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let s = try? container.decode(String.self) {
                self = .string(s)
                return
            }
            if let b = try? container.decode(Bool.self) {
                self = .bool(b)
                return
            }
            throw DecodingError.typeMismatch(
                StringOrBool.self,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected a string or bool value."
                )
            )
        }

        var stringValue: String? {
            switch self {
            case .string(let value): return value
            case .bool: return nil
            }
        }
    }

    private struct RopeScaling: Decodable, Sendable {
        let mropeSection: [Int]?

        enum CodingKeys: String, CodingKey {
            case mropeSection = "mrope_section"
        }
    }

    public struct TalkerConfig: Decodable, Sendable, Equatable {
        public let vocabSize: Int
        public let hiddenSize: Int
        public let numCodeGroups: Int
        public let maxPositionEmbeddings: Int
        public let rmsNormEps: Float
        public let ropeTheta: Float
        public let mropeSection: [Int]
        public let codecEosTokenId: Int
        public let codecThinkId: Int
        public let codecNothinkId: Int
        public let codecThinkBosId: Int
        public let codecThinkEosId: Int
        public let codecPadId: Int
        public let codecBosId: Int
        public let codecLanguageId: [String: Int]
        public let spkId: [String: [Int]]
        public let spkIsDialect: [String: String]

        enum CodingKeys: String, CodingKey {
            case vocabSize = "vocab_size"
            case hiddenSize = "hidden_size"
            case numCodeGroups = "num_code_groups"
            case maxPositionEmbeddings = "max_position_embeddings"
            case rmsNormEps = "rms_norm_eps"
            case ropeTheta = "rope_theta"
            case ropeScaling = "rope_scaling"
            case codecEosTokenId = "codec_eos_token_id"
            case codecThinkId = "codec_think_id"
            case codecNothinkId = "codec_nothink_id"
            case codecThinkBosId = "codec_think_bos_id"
            case codecThinkEosId = "codec_think_eos_id"
            case codecPadId = "codec_pad_id"
            case codecBosId = "codec_bos_id"
            case codecLanguageId = "codec_language_id"
            case spkId = "spk_id"
            case spkIsDialect = "spk_is_dialect"
        }

        public init(
            vocabSize: Int = 3_072,
            hiddenSize: Int = 2_048,
            numCodeGroups: Int = 16,
            maxPositionEmbeddings: Int = 32_768,
            rmsNormEps: Float = 1e-6,
            ropeTheta: Float = 1_000_000,
            mropeSection: [Int] = [24, 20, 20],
            codecEosTokenId: Int = 2_150,
            codecThinkId: Int = 2_154,
            codecNothinkId: Int = 2_155,
            codecThinkBosId: Int = 2_156,
            codecThinkEosId: Int = 2_157,
            codecPadId: Int = 2_148,
            codecBosId: Int = 2_149,
            codecLanguageId: [String: Int] = [:],
            spkId: [String: [Int]] = [:],
            spkIsDialect: [String: String] = [:]
        ) {
            self.vocabSize = vocabSize
            self.hiddenSize = hiddenSize
            self.numCodeGroups = numCodeGroups
            self.maxPositionEmbeddings = maxPositionEmbeddings
            self.rmsNormEps = rmsNormEps
            self.ropeTheta = ropeTheta
            self.mropeSection = mropeSection
            self.codecEosTokenId = codecEosTokenId
            self.codecThinkId = codecThinkId
            self.codecNothinkId = codecNothinkId
            self.codecThinkBosId = codecThinkBosId
            self.codecThinkEosId = codecThinkEosId
            self.codecPadId = codecPadId
            self.codecBosId = codecBosId
            self.codecLanguageId = codecLanguageId
            self.spkId = spkId
            self.spkIsDialect = spkIsDialect
        }

        public init(from decoder: Swift.Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            vocabSize = try c.decodeIfPresent(Int.self, forKey: .vocabSize) ?? 3_072
            hiddenSize = try c.decodeIfPresent(Int.self, forKey: .hiddenSize) ?? 2_048
            numCodeGroups = try c.decodeIfPresent(Int.self, forKey: .numCodeGroups) ?? 16
            maxPositionEmbeddings = try c.decodeIfPresent(Int.self, forKey: .maxPositionEmbeddings) ?? 32_768
            rmsNormEps = try c.decodeIfPresent(Float.self, forKey: .rmsNormEps) ?? 1e-6
            ropeTheta = try c.decodeIfPresent(Float.self, forKey: .ropeTheta) ?? 1_000_000
            let scaling = try c.decodeIfPresent(RopeScaling.self, forKey: .ropeScaling)
            if let sec = scaling?.mropeSection {
                guard sec.count == 3 else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .ropeScaling,
                        in: c,
                        debugDescription: "mrope_section must contain 3 integers (got \(sec.count))."
                    )
                }
                mropeSection = sec
            } else {
                mropeSection = [24, 20, 20]
            }
            codecEosTokenId = try c.decodeIfPresent(Int.self, forKey: .codecEosTokenId) ?? 2_150
            codecThinkId = try c.decodeIfPresent(Int.self, forKey: .codecThinkId) ?? 2_154
            codecNothinkId = try c.decodeIfPresent(Int.self, forKey: .codecNothinkId) ?? 2_155
            codecThinkBosId = try c.decodeIfPresent(Int.self, forKey: .codecThinkBosId) ?? 2_156
            codecThinkEosId = try c.decodeIfPresent(Int.self, forKey: .codecThinkEosId) ?? 2_157
            codecPadId = try c.decodeIfPresent(Int.self, forKey: .codecPadId) ?? 2_148
            codecBosId = try c.decodeIfPresent(Int.self, forKey: .codecBosId) ?? 2_149
            codecLanguageId = try c.decodeIfPresent([String: Int].self, forKey: .codecLanguageId) ?? [:]
            do {
                spkId = try c.decodeIfPresent([String: [Int]].self, forKey: .spkId) ?? [:]
            } catch DecodingError.typeMismatch {
                let scalarIDs = try c.decodeIfPresent([String: Int].self, forKey: .spkId) ?? [:]
                spkId = scalarIDs.mapValues { [$0] }
            }
            let rawDialects = try c.decodeIfPresent([String: StringOrBool].self, forKey: .spkIsDialect) ?? [:]
            spkIsDialect = rawDialects.compactMapValues(\.stringValue)
        }
    }

    public let modelType: String
    public let ttsModelSize: String
    public let ttsModelType: String
    public let imStartTokenId: Int
    public let imEndTokenId: Int
    public let ttsPadTokenId: Int
    public let ttsBosTokenId: Int
    public let ttsEosTokenId: Int
    public let sampleRate: Int
    public let talkerConfig: TalkerConfig

    public var supportsCustomInstructionControl: Bool {
        !(ttsModelSize == "0b6" && ttsModelType == "custom_voice")
    }

    enum CodingKeys: String, CodingKey {
        case modelType = "model_type"
        case ttsModelSize = "tts_model_size"
        case ttsModelType = "tts_model_type"
        case imStartTokenId = "im_start_token_id"
        case imEndTokenId = "im_end_token_id"
        case ttsPadTokenId = "tts_pad_token_id"
        case ttsBosTokenId = "tts_bos_token_id"
        case ttsEosTokenId = "tts_eos_token_id"
        case sampleRate = "sample_rate"
        case talkerConfig = "talker_config"
    }

    public init(
        modelType: String = "qwen3_tts",
        ttsModelSize: String = "1b7",
        ttsModelType: String = "custom_voice",
        imStartTokenId: Int = 151_644,
        imEndTokenId: Int = 151_645,
        ttsPadTokenId: Int = 151_671,
        ttsBosTokenId: Int = 151_672,
        ttsEosTokenId: Int = 151_673,
        sampleRate: Int = 24_000,
        talkerConfig: TalkerConfig = TalkerConfig()
    ) {
        self.modelType = modelType
        self.ttsModelSize = ttsModelSize
        self.ttsModelType = ttsModelType
        self.imStartTokenId = imStartTokenId
        self.imEndTokenId = imEndTokenId
        self.ttsPadTokenId = ttsPadTokenId
        self.ttsBosTokenId = ttsBosTokenId
        self.ttsEosTokenId = ttsEosTokenId
        self.sampleRate = sampleRate
        self.talkerConfig = talkerConfig
    }

    public init(from decoder: Swift.Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        modelType = try c.decodeIfPresent(String.self, forKey: .modelType) ?? "qwen3_tts"
        ttsModelSize = try c.decodeIfPresent(String.self, forKey: .ttsModelSize) ?? "0b6"
        ttsModelType = try c.decodeIfPresent(String.self, forKey: .ttsModelType) ?? "base"
        imStartTokenId = try c.decodeIfPresent(Int.self, forKey: .imStartTokenId) ?? 151_644
        imEndTokenId = try c.decodeIfPresent(Int.self, forKey: .imEndTokenId) ?? 151_645
        ttsPadTokenId = try c.decodeIfPresent(Int.self, forKey: .ttsPadTokenId) ?? 151_671
        ttsBosTokenId = try c.decodeIfPresent(Int.self, forKey: .ttsBosTokenId) ?? 151_672
        ttsEosTokenId = try c.decodeIfPresent(Int.self, forKey: .ttsEosTokenId) ?? 151_673
        sampleRate = try c.decodeIfPresent(Int.self, forKey: .sampleRate) ?? 24_000
        talkerConfig = try c.decodeIfPresent(TalkerConfig.self, forKey: .talkerConfig) ?? TalkerConfig()
    }

    public static func load(fromModelDirectory directory: URL) throws -> Metal4Qwen3Config {
        try load(fromConfigURL: directory.appendingPathComponent("config.json"))
    }

    public static func load(fromConfigURL url: URL) throws -> Metal4Qwen3Config {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw Metal4Error.invalidInput("Failed to read Qwen3 config.json (\(url.lastPathComponent)).")
        }
        do {
            return try JSONDecoder().decode(Metal4Qwen3Config.self, from: data)
        } catch {
            throw Metal4Error.invalidInput("Failed to decode Qwen3 config.json (\(url.lastPathComponent)).")
        }
    }
}

extension Metal4Qwen3Config {
    /// The codec token of a language, or nil when the model decides. A Built-in Voice with a
    /// dialect speaks it, unless the request names a language other than Chinese.
    func languageToken(_ language: String, speaker: String? = nil) -> Int? {
        func normalized(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let language = normalized(language)
        if language == "auto" || language == "chinese",
           let speaker, let dialect = talkerConfig.spkIsDialect[normalized(speaker)],
           let token = talkerConfig.codecLanguageId[dialect] {
            return token
        }
        return language == "auto" ? nil : talkerConfig.codecLanguageId[language]
    }

    /// The codec tokens of a Built-in Voice.
    func speakerTokens(_ speaker: String) throws -> [Int] {
        let normalized = speaker.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else {
            throw Metal4Error.invalidInput("Qwen3 Custom Voice requires a non-empty speaker.")
        }
        guard let tokens = talkerConfig.spkId[normalized], !tokens.isEmpty else {
            throw Metal4Error.invalidInput("Unsupported Qwen3 speaker '\(speaker)'.")
        }
        return tokens
    }
}
