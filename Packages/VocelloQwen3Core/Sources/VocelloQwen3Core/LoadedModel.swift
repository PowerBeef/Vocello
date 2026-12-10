import CryptoKit
import Foundation

/// Load-time policy owned by the Vocello facade. Raw loader options do not
/// cross the package boundary.
public struct VocelloQwen3LoadBehavior: Codable, Hashable, Sendable {
    public let trustPreparedCheckpoint: Bool
    public let preparedDirectoryAlreadyValidated: Bool
    public let loadSpeakerEncoder: Bool?
    public let loadSpeechTokenizerEncoder: Bool?
    public let skipSpeechTokenizerEval: Bool
    /// Host-attested content identity for the speech-tokenizer component;
    /// enables in-memory reuse across model switches (nil disables).
    public let speechTokenizerContentIdentity: String?
    /// The product's internal diagnostics build capability, attested by the
    /// host from its own compile condition (the package cannot see it). Only
    /// then may `QWENVOICE_DEBUG` enable package-internal diagnostic overrides;
    /// the default keeps them inert.
    public let internalDiagnosticsAvailable: Bool

    public init(
        trustPreparedCheckpoint: Bool = false,
        preparedDirectoryAlreadyValidated: Bool = false,
        loadSpeakerEncoder: Bool? = nil,
        loadSpeechTokenizerEncoder: Bool? = nil,
        skipSpeechTokenizerEval: Bool = false,
        speechTokenizerContentIdentity: String? = nil,
        internalDiagnosticsAvailable: Bool = false
    ) {
        self.trustPreparedCheckpoint = trustPreparedCheckpoint
        self.preparedDirectoryAlreadyValidated = preparedDirectoryAlreadyValidated
        self.loadSpeakerEncoder = loadSpeakerEncoder
        self.loadSpeechTokenizerEncoder = loadSpeechTokenizerEncoder
        self.skipSpeechTokenizerEval = skipSpeechTokenizerEval
        self.speechTokenizerContentIdentity = speechTokenizerContentIdentity
        self.internalDiagnosticsAvailable = internalDiagnosticsAvailable
    }
}

public enum VocelloQwen3GenerationFinishReason: String, Codable, Hashable, Sendable {
    case endOfSequence = "end_of_sequence"
    case maximumTokens = "maximum_tokens"
    case cancelled
    case failed
}

public struct VocelloQwen3GenerationInfo: Codable, Hashable, Sendable {
    public let promptTokenCount: Int
    public let generationTokenCount: Int
    public let prefillTime: TimeInterval
    public let generateTime: TimeInterval
    public let tokensPerSecond: Double
    public let peakMemoryUsage: Double

    public init(
        promptTokenCount: Int,
        generationTokenCount: Int,
        prefillTime: TimeInterval,
        generateTime: TimeInterval,
        tokensPerSecond: Double,
        peakMemoryUsage: Double
    ) {
        self.promptTokenCount = promptTokenCount
        self.generationTokenCount = generationTokenCount
        self.prefillTime = prefillTime
        self.generateTime = generateTime
        self.tokensPerSecond = tokensPerSecond
        self.peakMemoryUsage = peakMemoryUsage
    }
}

/// Privacy-safe finalized model diagnostics captured while the engine actor
/// still owns the loaded model. Product adapters receive only typed scalar
/// maps; no prompt, transcript, path, tensor, or raw error crosses isolation.
public struct VocelloQwen3GenerationDiagnostics: Codable, Hashable, Sendable {
    public let timingsMilliseconds: [String: Int]
    public let booleanFlags: [String: Bool]
    public let stringFlags: [String: String]
    /// The engine's own signals for this generation (AQ-04). nil when the model
    /// produced none.
    public let introspection: VocelloQwen3GenerationIntrospection?

    public init(
        timingsMilliseconds: [String: Int] = [:],
        booleanFlags: [String: Bool] = [:],
        stringFlags: [String: String] = [:],
        introspection: VocelloQwen3GenerationIntrospection? = nil
    ) {
        self.timingsMilliseconds = timingsMilliseconds
        self.booleanFlags = booleanFlags
        self.stringFlags = stringFlags
        self.introspection = introspection
    }
}

/// Privacy-safe summary of the talker's own signals over one generation
/// (AQ-04, audit 2026-09-25, AQ-F09): codebook-0 token cycles, the per-step
/// entropy and EOS probability of the talker distribution, and the streaming
/// seams. Scalars and codec frame indices only; no token ids, text or tensors
/// cross the boundary.
public struct VocelloQwen3GenerationIntrospection: Codable, Hashable, Sendable {
    public static let currentAlgorithmVersion = 1

    public let algorithmVersion: Int
    public let codecFrameCount: Int
    public let longestRepeatedTokenRunFrames: Int
    public let tokenCyclePeriod: Int?
    public let tokenCycleSpanFrames: Int?
    public let tokenCycleRepeats: Int?
    public let tokenCycleStartFrame: Int?
    public let observedStepCount: Int
    public let entropyMeanNats: Double?
    public let entropyP95Nats: Double?
    public let longestHighEntropyRunSteps: Int
    public let eosProbabilityFinal: Double?
    public let eosProbabilityMax: Double?
    public let eosProbabilityMaxStep: Int?
    public let eosFirstLikelyStep: Int?
    public let eosLikelyStepsWithoutStop: Int
    public let seamCodecFrames: [Int]

    public init(
        algorithmVersion: Int = Self.currentAlgorithmVersion,
        codecFrameCount: Int,
        longestRepeatedTokenRunFrames: Int,
        tokenCyclePeriod: Int? = nil,
        tokenCycleSpanFrames: Int? = nil,
        tokenCycleRepeats: Int? = nil,
        tokenCycleStartFrame: Int? = nil,
        observedStepCount: Int,
        entropyMeanNats: Double? = nil,
        entropyP95Nats: Double? = nil,
        longestHighEntropyRunSteps: Int,
        eosProbabilityFinal: Double? = nil,
        eosProbabilityMax: Double? = nil,
        eosProbabilityMaxStep: Int? = nil,
        eosFirstLikelyStep: Int? = nil,
        eosLikelyStepsWithoutStop: Int,
        seamCodecFrames: [Int]
    ) {
        self.algorithmVersion = algorithmVersion
        self.codecFrameCount = codecFrameCount
        self.longestRepeatedTokenRunFrames = longestRepeatedTokenRunFrames
        self.tokenCyclePeriod = tokenCyclePeriod
        self.tokenCycleSpanFrames = tokenCycleSpanFrames
        self.tokenCycleRepeats = tokenCycleRepeats
        self.tokenCycleStartFrame = tokenCycleStartFrame
        self.observedStepCount = observedStepCount
        self.entropyMeanNats = entropyMeanNats
        self.entropyP95Nats = entropyP95Nats
        self.longestHighEntropyRunSteps = longestHighEntropyRunSteps
        self.eosProbabilityFinal = eosProbabilityFinal
        self.eosProbabilityMax = eosProbabilityMax
        self.eosProbabilityMaxStep = eosProbabilityMaxStep
        self.eosFirstLikelyStep = eosFirstLikelyStep
        self.eosLikelyStepsWithoutStop = eosLikelyStepsWithoutStop
        self.seamCodecFrames = seamCodecFrames
    }
}

public struct VocelloQwen3KVCacheDiagnostics: Codable, Hashable, Sendable {
    public let cacheType: String
    public let effectiveSeqLength: Int
    public let layerCount: Int
    public let headCount: Int
    public let kvHeadCount: Int
    public let headDim: Int
    public let dtypeBytes: Int
    public let estimatedFootprintMB: Double

    public init(
        cacheType: String,
        effectiveSeqLength: Int,
        layerCount: Int,
        headCount: Int,
        kvHeadCount: Int,
        headDim: Int,
        dtypeBytes: Int,
        estimatedFootprintMB: Double
    ) {
        self.cacheType = cacheType
        self.effectiveSeqLength = effectiveSeqLength
        self.layerCount = layerCount
        self.headCount = headCount
        self.kvHeadCount = kvHeadCount
        self.headDim = headDim
        self.dtypeBytes = dtypeBytes
        self.estimatedFootprintMB = estimatedFootprintMB
    }
}

public struct VocelloQwen3MimiDecoderTimings: Codable, Hashable, Sendable {
    public let quantizerMS: Double
    public let preConvMS: Double
    public let preTransformerMS: Double
    public let upsampleMS: Double
    public let initConvMS: Double
    public let decoderBlocksMS: Double
    public let outputSnakeMS: Double
    public let outputConvMS: Double
    public let totalMS: Double

    public init(
        quantizerMS: Double,
        preConvMS: Double,
        preTransformerMS: Double,
        upsampleMS: Double,
        initConvMS: Double,
        decoderBlocksMS: Double,
        outputSnakeMS: Double,
        outputConvMS: Double,
        totalMS: Double
    ) {
        self.quantizerMS = quantizerMS
        self.preConvMS = preConvMS
        self.preTransformerMS = preTransformerMS
        self.upsampleMS = upsampleMS
        self.initConvMS = initConvMS
        self.decoderBlocksMS = decoderBlocksMS
        self.outputSnakeMS = outputSnakeMS
        self.outputConvMS = outputConvMS
        self.totalMS = totalMS
    }
}

public struct VocelloQwen3ChunkTimings: Codable, Hashable, Sendable {
    public let talkerForwardMS: Double
    public let codePredictorMS: Double
    public let audioDecoderMS: Double
    public let streamStepEvalMS: Double
    public let streamStepEvalEnqueueMS: Double
    public let streamStepEvalWaitMS: Double
    public let streamStepEOSReadMS: Double
    public let audioChunkEvalMS: Double
    public let kvCacheDiagnostics: VocelloQwen3KVCacheDiagnostics?
    public let mimiDecoderBreakdownMS: VocelloQwen3MimiDecoderTimings?
    public let codecStartFrame: UInt64?
    public let codecEndFrameExclusive: UInt64?

    public init(
        talkerForwardMS: Double,
        codePredictorMS: Double,
        audioDecoderMS: Double,
        streamStepEvalMS: Double,
        streamStepEvalEnqueueMS: Double,
        streamStepEvalWaitMS: Double,
        streamStepEOSReadMS: Double,
        audioChunkEvalMS: Double,
        kvCacheDiagnostics: VocelloQwen3KVCacheDiagnostics? = nil,
        mimiDecoderBreakdownMS: VocelloQwen3MimiDecoderTimings? = nil,
        codecStartFrame: UInt64? = nil,
        codecEndFrameExclusive: UInt64? = nil
    ) {
        self.talkerForwardMS = talkerForwardMS
        self.codePredictorMS = codePredictorMS
        self.audioDecoderMS = audioDecoderMS
        self.streamStepEvalMS = streamStepEvalMS
        self.streamStepEvalEnqueueMS = streamStepEvalEnqueueMS
        self.streamStepEvalWaitMS = streamStepEvalWaitMS
        self.streamStepEOSReadMS = streamStepEOSReadMS
        self.audioChunkEvalMS = audioChunkEvalMS
        self.kvCacheDiagnostics = kvCacheDiagnostics
        self.mimiDecoderBreakdownMS = mimiDecoderBreakdownMS
        self.codecStartFrame = codecStartFrame
        self.codecEndFrameExclusive = codecEndFrameExclusive
    }
}

/// Internal stream signal between backend models and `VocelloQwen3Engine`.
enum VocelloQwen3GenerationSignal: Sendable {
    case prepared
    case token(Int)
    case codecFrame([Int32])
    case info(VocelloQwen3GenerationInfo)
    case audio([Float])
    case chunkTimings(VocelloQwen3ChunkTimings)

    var publishesProgress: Bool {
        switch self {
        case .token, .codecFrame:
            return false
        case .prepared, .info, .audio, .chunkTimings:
            return true
        }
    }
}

struct VocelloQwen3GenerationCompletion: Sendable {
    let audio: [Float]
    let info: VocelloQwen3GenerationInfo?
    let finishReason: VocelloQwen3GenerationFinishReason

    init(
        audio: [Float],
        info: VocelloQwen3GenerationInfo? = nil,
        finishReason: VocelloQwen3GenerationFinishReason
    ) {
        self.audio = audio
        self.info = info
        self.finishReason = finishReason
    }
}

public struct VocelloQwen3CloneArtifactMetadata: Codable, Hashable, Sendable {
    public let modelID: String?
    public let modelRepository: String?
    public let modelRevision: String?
    public let modelArtifactVersion: String?
    public let modelIntegrityManifestDigest: String?
    public let language: String?
    public let sourceAudioFingerprint: String?
    public let transcriptHash: String?
    public let hasTranscript: Bool?
    public let xVectorOnlyMode: Bool?
    public let runtimeProfileSignature: String?
    public let createdAt: String?

    public init(
        modelID: String? = nil,
        modelRepository: String? = nil,
        modelRevision: String? = nil,
        modelArtifactVersion: String? = nil,
        modelIntegrityManifestDigest: String? = nil,
        language: String? = nil,
        sourceAudioFingerprint: String? = nil,
        transcriptHash: String? = nil,
        hasTranscript: Bool? = nil,
        xVectorOnlyMode: Bool? = nil,
        runtimeProfileSignature: String? = nil,
        createdAt: String? = nil
    ) {
        self.modelID = modelID
        self.modelRepository = modelRepository
        self.modelRevision = modelRevision
        self.modelArtifactVersion = modelArtifactVersion
        self.modelIntegrityManifestDigest = modelIntegrityManifestDigest
        self.language = language
        self.sourceAudioFingerprint = sourceAudioFingerprint
        self.transcriptHash = transcriptHash
        self.hasTranscript = hasTranscript
        self.xVectorOnlyMode = xVectorOnlyMode
        self.runtimeProfileSignature = runtimeProfileSignature
        self.createdAt = createdAt
    }

    public func fillingCreatedAtIfNeeded() -> Self {
        guard createdAt == nil else { return self }
        return Self(
            modelID: modelID,
            modelRepository: modelRepository,
            modelRevision: modelRevision,
            modelArtifactVersion: modelArtifactVersion,
            modelIntegrityManifestDigest: modelIntegrityManifestDigest,
            language: language,
            sourceAudioFingerprint: sourceAudioFingerprint,
            transcriptHash: transcriptHash,
            hasTranscript: hasTranscript,
            xVectorOnlyMode: xVectorOnlyMode,
            runtimeProfileSignature: runtimeProfileSignature,
            createdAt: ISO8601DateFormatter().string(from: Date())
        )
    }
}

enum VocelloQwen3CloneArtifactError: Error, Equatable, Sendable {
    case unsupportedSchemaVersion(Int)
    case speakerFeatureVersionMismatch(expected: String, actual: String?)
    case metadataMismatch
    case missingRequiredFile(String)
    case unexpectedFile(String)
    case integrityVerificationFailed(String)
    case nonFiniteSpeakerEmbedding
    case invalidModeRequirements(String)
}

/// Opaque clone conditioning with pure-Swift schema-3 SHA-256 directory
/// persistence (zero MLX tensor dependency).
struct VocelloQwen3ClonePrompt: Sendable, Equatable {
    struct Manifest: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let speakerFeatureVersion: String
        let refText: String?
        let xVectorOnlyMode: Bool
        let iclMode: Bool
        let hasRefCodes: Bool
        let hasSpeakerEmbedding: Bool
        let metadata: VocelloQwen3CloneArtifactMetadata?
    }

    struct IntegrityFileEntry: Codable, Equatable, Sendable {
        let sha256: String
        let byteCount: Int
    }

    struct IntegrityManifest: Codable, Equatable, Sendable {
        let schemaVersion: Int
        let files: [String: IntegrityFileEntry]
    }

    static let schemaVersion = 3
    static let integritySchemaVersion = 1
    static let manifestFilename = "manifest.json"
    static let integrityFilename = "integrity.json"
    static let speakerEmbeddingFilename = "speaker_embedding.bin"
    static let refCodesFilename = "ref_codes.json"

    static let speakerFeatureVersion =
        "\(VocelloQwen3ReferenceAudioConditioning.speakerMelFeatureVersion)"
            + "+\(VocelloQwen3ReferenceAudioConditioning.codecEncodeConditioningVersion)"
            + "+\(VocelloQwen3ReferenceAudioConditioning.backendNumericsVersion)"

    let speakerEmbedding: [Float]?
    let refCodes: [[Int32]]?
    let referenceText: String?
    let xVectorOnlyMode: Bool
    let inContextLearningMode: Bool
    let artifactMetadata: VocelloQwen3CloneArtifactMetadata?

    init(
        speakerEmbedding: [Float]? = nil,
        refCodes: [[Int32]]? = nil,
        referenceText: String?,
        xVectorOnlyMode: Bool,
        artifactMetadata: VocelloQwen3CloneArtifactMetadata? = nil
    ) {
        self.speakerEmbedding = speakerEmbedding
        self.refCodes = refCodes
        self.referenceText = referenceText
        self.xVectorOnlyMode = xVectorOnlyMode
        self.inContextLearningMode = !xVectorOnlyMode
        self.artifactMetadata = artifactMetadata
    }

    func withArtifactMetadata(
        _ metadata: VocelloQwen3CloneArtifactMetadata?
    ) -> Self {
        Self(
            speakerEmbedding: speakerEmbedding,
            refCodes: refCodes,
            referenceText: referenceText,
            xVectorOnlyMode: xVectorOnlyMode,
            artifactMetadata: metadata?.fillingCreatedAtIfNeeded()
        )
    }

    func validateModeRequirements() throws {
        if let speakerEmbedding {
            guard !speakerEmbedding.isEmpty else {
                throw VocelloQwen3CloneArtifactError.invalidModeRequirements("speakerEmbedding must be non-empty when present")
            }
            guard speakerEmbedding.allSatisfy(\.isFinite) else {
                throw VocelloQwen3CloneArtifactError.nonFiniteSpeakerEmbedding
            }
        }
        if xVectorOnlyMode {
            guard speakerEmbedding != nil else {
                throw VocelloQwen3CloneArtifactError.invalidModeRequirements("x-vector-only clone artifacts require a speaker embedding")
            }
        } else {
            guard let trimmedText = referenceText?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmedText.isEmpty else {
                throw VocelloQwen3CloneArtifactError.invalidModeRequirements("ICL clone artifacts require non-empty reference text")
            }
            guard let refCodes,
                  !refCodes.isEmpty,
                  let width = refCodes.first?.count,
                  width > 0,
                  refCodes.allSatisfy({ $0.count == width }) else {
                throw VocelloQwen3CloneArtifactError.invalidModeRequirements("ICL clone artifacts require non-empty rectangular refCodes")
            }
        }
    }

    func writeAtomically(to directory: URL) throws {
        try validateModeRequirements()
        let fm = FileManager.default
        let parent = directory.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".\(directory.lastPathComponent).tmp-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        var files: [String: IntegrityFileEntry] = [:]
        func writeTracked(_ data: Data, filename: String) throws {
            let dest = staging.appendingPathComponent(filename, isDirectory: false)
            try data.write(to: dest, options: .atomic)
            files[filename] = IntegrityFileEntry(
                sha256: Self.sha256Hex(data),
                byteCount: data.count
            )
        }

        let manifest = Manifest(
            schemaVersion: Self.schemaVersion,
            speakerFeatureVersion: Self.speakerFeatureVersion,
            refText: referenceText,
            xVectorOnlyMode: xVectorOnlyMode,
            iclMode: inContextLearningMode,
            hasRefCodes: refCodes != nil,
            hasSpeakerEmbedding: speakerEmbedding != nil,
            metadata: artifactMetadata?.fillingCreatedAtIfNeeded()
        )
        try writeTracked(try encoder.encode(manifest), filename: Self.manifestFilename)

        if let speakerEmbedding {
            var bytes = Data(capacity: speakerEmbedding.count * 4)
            for value in speakerEmbedding {
                let bits = value.bitPattern
                bytes.append(UInt8(truncatingIfNeeded: bits))
                bytes.append(UInt8(truncatingIfNeeded: bits >> 8))
                bytes.append(UInt8(truncatingIfNeeded: bits >> 16))
                bytes.append(UInt8(truncatingIfNeeded: bits >> 24))
            }
            try writeTracked(bytes, filename: Self.speakerEmbeddingFilename)
        }
        if let refCodes {
            try writeTracked(try encoder.encode(refCodes), filename: Self.refCodesFilename)
        }

        let integrity = IntegrityManifest(
            schemaVersion: Self.integritySchemaVersion,
            files: files
        )
        let integrityData = try encoder.encode(integrity)
        try integrityData.write(
            to: staging.appendingPathComponent(Self.integrityFilename, isDirectory: false),
            options: .atomic
        )

        if fm.fileExists(atPath: directory.path) {
            _ = try fm.replaceItemAt(directory, withItemAt: staging)
        } else {
            try fm.moveItem(at: staging, to: directory)
        }
    }

    static func load(
        from directory: URL,
        expectedMetadata: VocelloQwen3CloneArtifactMetadata? = nil
    ) throws -> Self {
        let integrityURL = directory.appendingPathComponent(Self.integrityFilename, isDirectory: false)
        guard FileManager.default.fileExists(atPath: integrityURL.path) else {
            throw VocelloQwen3CloneArtifactError.missingRequiredFile(Self.integrityFilename)
        }
        let integrityData = try Data(contentsOf: integrityURL)
        let integrity = try JSONDecoder().decode(IntegrityManifest.self, from: integrityData)
        guard integrity.schemaVersion == Self.integritySchemaVersion else {
            throw VocelloQwen3CloneArtifactError.integrityVerificationFailed(Self.integrityFilename)
        }

        func readVerified(_ filename: String) throws -> Data {
            guard let entry = integrity.files[filename] else {
                throw VocelloQwen3CloneArtifactError.integrityVerificationFailed(filename)
            }
            let fileURL = directory.appendingPathComponent(filename, isDirectory: false)
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                throw VocelloQwen3CloneArtifactError.missingRequiredFile(filename)
            }
            let data = try Data(contentsOf: fileURL)
            guard data.count == entry.byteCount, Self.sha256Hex(data) == entry.sha256 else {
                throw VocelloQwen3CloneArtifactError.integrityVerificationFailed(filename)
            }
            return data
        }

        let manifestData = try readVerified(Self.manifestFilename)
        let manifest = try JSONDecoder().decode(Manifest.self, from: manifestData)
        guard manifest.schemaVersion == Self.schemaVersion else {
            throw VocelloQwen3CloneArtifactError.unsupportedSchemaVersion(manifest.schemaVersion)
        }
        guard manifest.iclMode == !manifest.xVectorOnlyMode else {
            throw VocelloQwen3CloneArtifactError.invalidModeRequirements("manifest iclMode contradicts xVectorOnlyMode")
        }
        guard manifest.speakerFeatureVersion == Self.speakerFeatureVersion else {
            throw VocelloQwen3CloneArtifactError.speakerFeatureVersionMismatch(
                expected: Self.speakerFeatureVersion,
                actual: manifest.speakerFeatureVersion
            )
        }

        var expectedTrackedFiles: Set<String> = [Self.manifestFilename]
        if manifest.hasSpeakerEmbedding {
            expectedTrackedFiles.insert(Self.speakerEmbeddingFilename)
        }
        if manifest.hasRefCodes {
            expectedTrackedFiles.insert(Self.refCodesFilename)
        }
        guard Set(integrity.files.keys) == expectedTrackedFiles else {
            throw VocelloQwen3CloneArtifactError.integrityVerificationFailed(Self.integrityFilename)
        }
        let directoryEntries = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        let expectedDirectoryEntries = expectedTrackedFiles.union([Self.integrityFilename])
        if let extra = directoryEntries.subtracting(expectedDirectoryEntries).sorted().first {
            throw VocelloQwen3CloneArtifactError.unexpectedFile(extra)
        }
        if let missing = expectedDirectoryEntries.subtracting(directoryEntries).sorted().first {
            throw VocelloQwen3CloneArtifactError.missingRequiredFile(missing)
        }

        if let expected = expectedMetadata {
            let actual = manifest.metadata
            func matches(_ lhs: String?, _ rhs: String?) -> Bool {
                lhs == nil || lhs == rhs
            }
            func matchesBool(_ lhs: Bool?, _ rhs: Bool?) -> Bool {
                lhs == nil || lhs == rhs
            }
            guard matches(expected.modelID, actual?.modelID),
                  matches(expected.modelRepository, actual?.modelRepository),
                  matches(expected.modelRevision, actual?.modelRevision),
                  matches(expected.modelArtifactVersion, actual?.modelArtifactVersion),
                  matches(expected.modelIntegrityManifestDigest, actual?.modelIntegrityManifestDigest),
                  matches(expected.language, actual?.language),
                  matches(expected.sourceAudioFingerprint, actual?.sourceAudioFingerprint),
                  matches(expected.transcriptHash, actual?.transcriptHash),
                  matchesBool(expected.hasTranscript, actual?.hasTranscript),
                  matchesBool(expected.xVectorOnlyMode, actual?.xVectorOnlyMode),
                  matches(expected.runtimeProfileSignature, actual?.runtimeProfileSignature) else {
                throw VocelloQwen3CloneArtifactError.metadataMismatch
            }
        }

        let speakerEmbedding: [Float]?
        if manifest.hasSpeakerEmbedding {
            let raw = try readVerified(Self.speakerEmbeddingFilename)
            guard raw.count % 4 == 0 else {
                throw VocelloQwen3CloneArtifactError.integrityVerificationFailed(Self.speakerEmbeddingFilename)
            }
            let rawBytes = Array(raw)
            var values: [Float] = []
            values.reserveCapacity(rawBytes.count / 4)
            var offset = 0
            while offset + 4 <= rawBytes.count {
                let bits = UInt32(rawBytes[offset])
                    | (UInt32(rawBytes[offset + 1]) << 8)
                    | (UInt32(rawBytes[offset + 2]) << 16)
                    | (UInt32(rawBytes[offset + 3]) << 24)
                values.append(Float(bitPattern: bits))
                offset += 4
            }
            guard values.allSatisfy(\.isFinite) else {
                throw VocelloQwen3CloneArtifactError.nonFiniteSpeakerEmbedding
            }
            speakerEmbedding = values
        } else {
            speakerEmbedding = nil
        }

        let refCodes: [[Int32]]?
        if manifest.hasRefCodes {
            let raw = try readVerified(Self.refCodesFilename)
            refCodes = try JSONDecoder().decode([[Int32]].self, from: raw)
        } else {
            refCodes = nil
        }

        let loaded = Self(
            speakerEmbedding: speakerEmbedding,
            refCodes: refCodes,
            referenceText: manifest.refText,
            xVectorOnlyMode: manifest.xVectorOnlyMode,
            artifactMetadata: manifest.metadata
        )
        try loaded.validateModeRequirements()
        return loaded
    }

    static func sha256HexForTesting(_ data: Data) -> String {
        sha256Hex(data)
    }

    private static func sha256Hex(_ data: Data) -> String {
        let hexChars: [Character] = [
            "0", "1", "2", "3", "4", "5", "6", "7",
            "8", "9", "a", "b", "c", "d", "e", "f",
        ]
        var result = ""
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            result.append(hexChars[Int(byte >> 4)])
            result.append(hexChars[Int(byte & 0x0F)])
        }
        return result
    }
}

/// Stable clone-artifact schema facts hosts may reference without model or
/// prompt access.
public enum VocelloQwen3CloneArtifactSchema {
    public static var speakerFeatureVersion: String {
        VocelloQwen3ClonePrompt.speakerFeatureVersion
    }
}

struct VocelloQwen3CompatibilityDiagnostics: Sendable {
    let timingsMilliseconds: [String: Int]
    let booleanFlags: [String: Bool]
    let stringFlags: [String: String]

    init(
        timingsMilliseconds: [String: Int] = [:],
        booleanFlags: [String: Bool] = [:],
        stringFlags: [String: String] = [:]
    ) {
        self.timingsMilliseconds = timingsMilliseconds
        self.booleanFlags = booleanFlags
        self.stringFlags = stringFlags
    }
}

/// Pure-Swift backend protocol for `VocelloQwen3Engine` actor orchestration
/// and deterministic package tests (zero MLX or Metal types).
protocol VocelloQwen3BackendModel: AnyObject, Sendable {
    var sampleRate: Int { get }
    var loadDiagnostics: VocelloQwen3CompatibilityDiagnostics { get }
    var latestPreparationDiagnostics: VocelloQwen3CompatibilityDiagnostics { get }
    var finalizedGenerationDiagnostics: VocelloQwen3GenerationDiagnostics { get }
    var hasSpeechTokenizerEncoder: Bool { get }

    func resetPreparationDiagnostics()
    func replayCodecTrace(
        frames: [[Int32]],
        incrementalRanges: [VocelloQwen3CodecFrameRange],
        memory: VocelloQwen3MemoryConfiguration
    ) throws -> VocelloQwen3CodecReplayResult
    func codecRoundTrip(
        samples: [Float],
        memory: VocelloQwen3MemoryConfiguration
    ) throws -> VocelloQwen3CodecRoundTripResult
    func produce(
        request: VocelloQwen3SynthesisRequest,
        clonePrompt: VocelloQwen3ClonePrompt?,
        sink: @escaping @Sendable (VocelloQwen3GenerationSignal) async throws -> Void,
        isolation: isolated (any Actor)?
    ) async throws -> VocelloQwen3GenerationFinishReason
    func produceQualityFirst(
        request: VocelloQwen3SynthesisRequest,
        clonePrompt: VocelloQwen3ClonePrompt?,
        sink: @escaping @Sendable (VocelloQwen3GenerationSignal) async throws -> Void,
        isolation: isolated (any Actor)?
    ) async throws -> VocelloQwen3GenerationFinishReason
    func prewarmCustomVoice(
        text: String,
        language: String,
        speaker: String,
        instruction: String?,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration,
        depth: String?,
        isolation: isolated (any Actor)?
    ) async throws
    func generateCustomVoice(
        text: String,
        language: String,
        speaker: String,
        instruction: String?,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration
    ) async throws -> VocelloQwen3GenerationCompletion
    func prewarmVoiceDesign(
        text: String,
        language: String,
        description: String,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration,
        isolation: isolated (any Actor)?
    ) async throws
    func generateVoiceDesign(
        text: String,
        language: String,
        description: String,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration
    ) async throws -> VocelloQwen3GenerationCompletion
    func makeClonePrompt(
        referenceSamples: [Float],
        referenceText: String?,
        xVectorOnlyMode: Bool
    ) throws -> VocelloQwen3ClonePrompt
    func prewarmVoiceClone(
        text: String,
        language: String,
        prompt: VocelloQwen3ClonePrompt,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration,
        isolation: isolated (any Actor)?
    ) async throws
    func generateVoiceClone(
        text: String,
        language: String,
        prompt: VocelloQwen3ClonePrompt,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration
    ) async throws -> VocelloQwen3GenerationCompletion
}

/// Opaque, single-owner loaded model wrapped by `VocelloQwen3Engine`.
final class VocelloQwen3LoadedModel: Sendable {
    private let backend: any VocelloQwen3BackendModel
    let identity: VocelloQwen3ModelIdentity
    let capabilities: VocelloQwen3CapabilitySet

    init(
        backend: any VocelloQwen3BackendModel,
        identity: VocelloQwen3ModelIdentity,
        capabilities: VocelloQwen3CapabilitySet
    ) {
        self.backend = backend
        self.identity = identity
        self.capabilities = capabilities
    }

    var sampleRate: Int { backend.sampleRate }
    var loadDiagnostics: VocelloQwen3CompatibilityDiagnostics { backend.loadDiagnostics }
    var latestPreparationDiagnostics: VocelloQwen3CompatibilityDiagnostics { backend.latestPreparationDiagnostics }
    var finalizedGenerationDiagnostics: VocelloQwen3GenerationDiagnostics { backend.finalizedGenerationDiagnostics }
    var hasSpeechTokenizerEncoder: Bool { backend.hasSpeechTokenizerEncoder }

    func resetPreparationDiagnostics() {
        backend.resetPreparationDiagnostics()
    }

    func replayCodecTrace(
        frames: [[Int32]],
        incrementalRanges: [VocelloQwen3CodecFrameRange],
        memory: VocelloQwen3MemoryConfiguration
    ) throws -> VocelloQwen3CodecReplayResult {
        _ = try memory.validated()
        return try backend.replayCodecTrace(
            frames: frames,
            incrementalRanges: incrementalRanges,
            memory: memory
        )
    }

    func codecRoundTrip(
        samples: [Float],
        memory: VocelloQwen3MemoryConfiguration
    ) throws -> VocelloQwen3CodecRoundTripResult {
        _ = try memory.validated()
        guard backend.hasSpeechTokenizerEncoder else {
            throw VocelloQwen3EngineError.speechTokenizerEncoderUnavailable
        }
        let result = try backend.codecRoundTrip(samples: samples, memory: memory)
        return try VocelloQwen3CodecRoundTripResult.trimmed(
            codes: result.codes,
            decodedAudio: result.audio,
            inputSampleCount: samples.count,
            sampleRate: result.sampleRate
        )
    }

    func produce(
        request: VocelloQwen3SynthesisRequest,
        clonePrompt: VocelloQwen3ClonePrompt?,
        sink: @escaping @Sendable (VocelloQwen3GenerationSignal) async throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> VocelloQwen3GenerationFinishReason {
        _ = try request.sampling.validatedForCompatibilityAdapter()
        _ = try request.memory.validated()
        return try await backend.produce(
            request: request,
            clonePrompt: clonePrompt,
            sink: sink,
            isolation: isolation
        )
    }

    func produceQualityFirst(
        request: VocelloQwen3SynthesisRequest,
        clonePrompt: VocelloQwen3ClonePrompt?,
        sink: @escaping @Sendable (VocelloQwen3GenerationSignal) async throws -> Void,
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> VocelloQwen3GenerationFinishReason {
        _ = try request.sampling.validatedForCompatibilityAdapter()
        _ = try request.memory.validated()
        return try await backend.produceQualityFirst(
            request: request,
            clonePrompt: clonePrompt,
            sink: sink,
            isolation: isolation
        )
    }

    func prewarmCustomVoice(
        text: String,
        language: String,
        speaker: String,
        instruction: String?,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration = .compatibilityDefault,
        depth: String?,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        _ = try sampling.validatedForCompatibilityAdapter()
        _ = try memory.validated()
        try await backend.prewarmCustomVoice(
            text: text,
            language: language,
            speaker: speaker,
            instruction: instruction,
            sampling: sampling,
            memory: memory,
            depth: depth,
            isolation: isolation
        )
    }

    func generateCustomVoice(
        text: String,
        language: String,
        speaker: String,
        instruction: String?,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration = .compatibilityDefault
    ) async throws -> VocelloQwen3GenerationCompletion {
        _ = try sampling.validatedForCompatibilityAdapter()
        _ = try memory.validated()
        return try await backend.generateCustomVoice(
            text: text,
            language: language,
            speaker: speaker,
            instruction: instruction,
            sampling: sampling,
            memory: memory
        )
    }

    func prewarmVoiceDesign(
        text: String,
        language: String,
        description: String,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration = .compatibilityDefault,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        _ = try sampling.validatedForCompatibilityAdapter()
        _ = try memory.validated()
        try await backend.prewarmVoiceDesign(
            text: text,
            language: language,
            description: description,
            sampling: sampling,
            memory: memory,
            isolation: isolation
        )
    }

    func generateVoiceDesign(
        text: String,
        language: String,
        description: String,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration = .compatibilityDefault
    ) async throws -> VocelloQwen3GenerationCompletion {
        _ = try sampling.validatedForCompatibilityAdapter()
        _ = try memory.validated()
        return try await backend.generateVoiceDesign(
            text: text,
            language: language,
            description: description,
            sampling: sampling,
            memory: memory
        )
    }

    func makeClonePrompt(
        referenceSamples: [Float],
        referenceText: String?,
        xVectorOnlyMode: Bool
    ) throws -> VocelloQwen3ClonePrompt {
        try backend.makeClonePrompt(
            referenceSamples: referenceSamples,
            referenceText: referenceText,
            xVectorOnlyMode: xVectorOnlyMode
        )
    }

    func prewarmVoiceClone(
        text: String,
        language: String,
        prompt: VocelloQwen3ClonePrompt,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration = .compatibilityDefault,
        isolation: isolated (any Actor)? = #isolation
    ) async throws {
        _ = try sampling.validatedForCompatibilityAdapter()
        _ = try memory.validated()
        try await backend.prewarmVoiceClone(
            text: text,
            language: language,
            prompt: prompt,
            sampling: sampling,
            memory: memory,
            isolation: isolation
        )
    }

    func generateVoiceClone(
        text: String,
        language: String,
        prompt: VocelloQwen3ClonePrompt,
        sampling: VocelloQwen3SamplingConfiguration,
        memory: VocelloQwen3MemoryConfiguration = .compatibilityDefault
    ) async throws -> VocelloQwen3GenerationCompletion {
        _ = try sampling.validatedForCompatibilityAdapter()
        _ = try memory.validated()
        return try await backend.generateVoiceClone(
            text: text,
            language: language,
            prompt: prompt,
            sampling: sampling,
            memory: memory
        )
    }
}
