import CryptoKit
import Foundation
import VocelloQwen3Core

/// Privacy-safe description of one untracked startup-reliability artifact.
/// The local path and artifact bytes never enter telemetry or retained JSON.
public struct StartupReliabilityArtifactEvidence: Hashable, Codable, Sendable {
    public enum Kind: String, Hashable, Codable, Sendable {
        case rejectedAudio = "rejected_audio"
        case codecTrace = "codec_trace"
        case incrementalReplayAudio = "incremental_replay_audio"
        case fullReplayAudio = "full_replay_audio"
    }

    public struct CodeGroupRange: Hashable, Codable, Sendable {
        public let minimum: Int
        public let maximum: Int

        public init(minimum: Int, maximum: Int) {
            self.minimum = minimum
            self.maximum = maximum
        }
    }

    public let schemaVersion: Int
    public let kind: Kind
    public let sha256: String
    public let byteCount: Int
    public let durationSeconds: Double?
    public let codecFrameCount: Int?
    public let codeGroupRange: CodeGroupRange?
    public let codecChunkRanges: [StartupReliabilityCodecFrameRange]?
    public let complete: Bool?

    public init(
        kind: Kind,
        sha256: String,
        byteCount: Int,
        durationSeconds: Double? = nil,
        codecFrameCount: Int? = nil,
        codeGroupRange: CodeGroupRange? = nil,
        codecChunkRanges: [StartupReliabilityCodecFrameRange]? = nil,
        complete: Bool? = nil
    ) {
        self.schemaVersion = 1
        self.kind = kind
        self.sha256 = sha256
        self.byteCount = byteCount
        self.durationSeconds = durationSeconds
        self.codecFrameCount = codecFrameCount
        self.codeGroupRange = codeGroupRange
        self.codecChunkRanges = codecChunkRanges
        self.complete = complete
    }

    public var telemetryNotes: [String: String] {
        let prefix: String = switch kind {
        case .rejectedAudio: "rejectedAudio"
        case .codecTrace: "codecTrace"
        case .incrementalReplayAudio: "incrementalReplayAudio"
        case .fullReplayAudio: "fullReplayAudio"
        }
        var notes = [
            "\(prefix)SchemaVersion": String(schemaVersion),
            "\(prefix)SHA256": sha256,
            "\(prefix)ByteCount": String(byteCount),
        ]
        if let durationSeconds {
            notes["\(prefix)DurationSeconds"] = unsafe String(format: "%.6f", durationSeconds)
        }
        if let codecFrameCount {
            notes["\(prefix)FrameCount"] = String(codecFrameCount)
        }
        if let codeGroupRange {
            notes["\(prefix)CodeGroupsMinimum"] = String(codeGroupRange.minimum)
            notes["\(prefix)CodeGroupsMaximum"] = String(codeGroupRange.maximum)
        }
        if let codecChunkRanges {
            notes["\(prefix)ChunkRanges"] = codecChunkRanges
                .map { "\($0.start):\($0.endExclusive)" }
                .joined(separator: ",")
        }
        if let complete {
            notes["\(prefix)Complete"] = complete ? "true" : "false"
        }
        return notes
    }
}

/// Generation-scoped, bounded persistence for internal device/UI/CLI diagnostics.
/// Callers must additionally enforce TelemetryGate.
public enum StartupReliabilityDiagnosticEvidence {
    public static let maximumCodecFrames = 8_192

    /// Replay diagnoses captured codes, including a model that stopped at its cap
    /// before a final WAV/QC existed. It never turns an incomplete take into PASS.
    public static func requiresCodecReplay(_ report: AudioQCReport?, failureCode: String? = nil) -> Bool {
        if failureCode == "generation.incomplete" { return true }
        guard let report else { return false }
        return report.verdict != .pass || report.instabilityVerdict != .pass
            || report.writtenOutputVerdict != .pass
            || report.chunkQC?.contains(where: { $0.verdict == .fail }) == true
    }

    /// Old QC-bearing takes retain their recorded expectation. A no-QC token-limit
    /// take requires exact model-facing text, checked against the original receipt;
    /// no default pause count or invented QC can grant replay eligibility.
    public static func replayExpectedPauseCount(
        report: AudioQCReport?, failureCode: String?, receipt: GenerationRequestReceipt,
        script: String?
    ) throws -> Int {
        if let count = report?.cadence?.expectedPauseCount, count >= 0, script == nil { return count }
        guard (2...3).contains(receipt.schemaVersion), let script else { throw EvidenceError.invalidIdentity }
        let normalized = script.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty, normalized.count == receipt.normalizedTargetTextCharacters,
              sha256(Data(normalized.utf8)) == receipt.normalizedTargetTextDigest else {
            throw EvidenceError.invalidIdentity
        }
        let count = PersistedWAVAudioQCAnalyzer.expectedPauseCount(in: normalized)
        if let report {
            guard report.cadence?.expectedPauseCount == count else { throw EvidenceError.invalidIdentity }
        } else if failureCode != "generation.incomplete" {
            throw EvidenceError.invalidIdentity
        }
        return count
    }

    /// Holds generated codec tokens and their partitions fixed while supplying
    /// reference history to the same reset-per-arm decoder. Reference chunks
    /// use the production 25-frame schedule; no reference PCM is published.
    public static func referencePrimedReplayInput(
        referenceFrames: [[Int32]], generatedFrames: [[Int32]],
        generatedRanges: [StartupReliabilityCodecFrameRange]
    ) throws -> (frames: [[Int32]], ranges: [StartupReliabilityCodecFrameRange]) {
        guard !referenceFrames.isEmpty, !generatedFrames.isEmpty,
              referenceFrames.count <= maximumCodecFrames - generatedFrames.count else {
            throw EvidenceError.traceOutOfBounds
        }
        _ = try CodecRoundTripEvidence.codesData(referenceFrames)
        _ = try CodecRoundTripEvidence.codesData(generatedFrames)
        var next = 0
        for range in generatedRanges {
            guard range.start == next, range.endExclusive > next,
                  range.endExclusive <= generatedFrames.count else { throw EvidenceError.invalidRanges }
            next = range.endExclusive
        }
        guard next == generatedFrames.count else { throw EvidenceError.invalidRanges }
        let prefixCount = referenceFrames.count
        let prefix = stride(from: 0, to: prefixCount, by: 25).map {
            StartupReliabilityCodecFrameRange(start: $0, endExclusive: min(prefixCount, $0 + 25))
        }
        let suffix = generatedRanges.map {
            StartupReliabilityCodecFrameRange(
                start: prefixCount + $0.start, endExclusive: prefixCount + $0.endExclusive
            )
        }
        return (referenceFrames + generatedFrames, prefix + suffix)
    }

    /// The catalog tokenizer contract fixes 1,920 samples per frame at 24 kHz.
    /// Refuse partial, non-finite or differently shaped diagnostic output rather
    /// than silently trimming it into a seemingly successful comparison.
    public static func generatedReplayWindow(
        samples: [Float], referenceFrameCount: Int, generatedFrameCount: Int, sampleRate: Int
    ) throws -> [Float] {
        guard referenceFrameCount > 0, generatedFrameCount > 0,
              referenceFrameCount <= maximumCodecFrames - generatedFrameCount,
              sampleRate == 24_000,
              samples.count == (referenceFrameCount + generatedFrameCount) * 1_920,
              samples.allSatisfy(\.isFinite) else { throw EvidenceError.invalidReplay }
        return Array(samples[(referenceFrameCount * 1_920)...])
    }

    public static func failureClassification(
        metadata: GenerationFailureDiagnosticLogger.ErrorMetadata,
        hasDecodedAudio: Bool, hasStartupBoundary: Bool, audioQC: AudioQCReport?
    ) -> String {
        if metadata.classification == .cancelled { return "cancelled" }
        if metadata.classification == .memory { return "memory_failure" }
        if metadata.code.contains("timeout") { return "timeout" }
        let stages = hasDecodedAudio ? [GenerationStartupBoundary.firstDecodedAudioFrame.telemetryStage]
            : (hasStartupBoundary ? [GenerationStartupBoundary.requestValidated.telemetryStage] : [])
        return GenerationTerminalDiagnosticEvidence(
            requestReceipt: nil, audioQC: audioQC, notes: [:], stageNames: stages
        ).classification.rawValue
    }

    public static func isValidRunID(_ value: String) -> Bool {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        false
        #else
        value != "not-bench" && isSafeIdentifier(value)
        #endif
    }

    /// The writer and pullable mirror must use one registered run identity.
    /// UI-only runs need no benchmark metadata. Conflicting or missing identities
    /// cannot fall back to a shared anonymous directory containing unrelated takes.
    public static func captureRunID(
        environment: [String: String],
        telemetryEnabled: Bool
    ) -> String? {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (environment, telemetryEnabled)
        return nil
        #else
        guard telemetryEnabled else { return nil }
        var identity: String?
        for key in ["QVOICE_IOS_DEVICE_RUN_ID", "QVOICE_MAC_BENCH_RUN_ID"] {
            guard let raw = environment[key] else { continue }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard isValidRunID(value),
                  identity == nil || identity == value else { return nil }
            identity = value
        }
        return identity
        #endif
    }

    public static func evidenceDirectory(
        appSupportDirectory: URL,
        runID: String,
        generationID: UUID
    ) throws -> URL {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (appSupportDirectory, runID, generationID)
        throw EvidenceError.invalidIdentity
        #else
        guard isSafeIdentifier(runID) else { throw EvidenceError.invalidIdentity }
        return appSupportDirectory
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("startup-reliability-evidence", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(generationID.uuidString, isDirectory: true)
        #endif
    }

    public static func persistRejectedAudio(
        from stagedURL: URL,
        appSupportDirectory: URL,
        runID: String,
        generationID: UUID,
        durationSeconds: Double
    ) throws -> StartupReliabilityArtifactEvidence {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (stagedURL, appSupportDirectory, runID, generationID, durationSeconds)
        throw EvidenceError.invalidIdentity
        #else
        let directory = try evidenceDirectory(
            appSupportDirectory: appSupportDirectory,
            runID: runID,
            generationID: generationID
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("rejected.wav", isDirectory: false)
        let data = try Data(contentsOf: stagedURL, options: .mappedIfSafe)
        try data.write(to: destination, options: .atomic)
        return StartupReliabilityArtifactEvidence(
            kind: .rejectedAudio,
            sha256: sha256(data),
            byteCount: data.count,
            durationSeconds: durationSeconds
        )
        #endif
    }

    public static func persistCodecTrace(
        _ trace: VocelloQwen3CodecTrace,
        codecChunkRanges: [StartupReliabilityCodecFrameRange],
        appSupportDirectory: URL,
        runID: String,
        generationID: UUID
    ) throws -> StartupReliabilityArtifactEvidence {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (trace, codecChunkRanges, appSupportDirectory, runID, generationID)
        throw EvidenceError.invalidIdentity
        #else
        guard trace.frames.count <= maximumCodecFrames,
              trace.frames.allSatisfy({ !$0.isEmpty && $0.count <= 64 }) else {
            throw EvidenceError.traceOutOfBounds
        }
        try validate(ranges: codecChunkRanges, frameCount: trace.frames.count)
        let directory = try evidenceDirectory(
            appSupportDirectory: appSupportDirectory,
            runID: runID,
            generationID: generationID
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = encode(trace)
        try data.write(
            to: directory.appendingPathComponent("codec-trace-v1.bin", isDirectory: false),
            options: .atomic
        )
        let groupCounts = trace.frames.map(\.count)
        return StartupReliabilityArtifactEvidence(
            kind: .codecTrace,
            sha256: sha256(data),
            byteCount: data.count,
            codecFrameCount: trace.frames.count,
            codeGroupRange: groupCounts.min().flatMap { minimum in
                groupCounts.max().map { maximum in
                    StartupReliabilityArtifactEvidence.CodeGroupRange(
                        minimum: minimum,
                        maximum: maximum
                    )
                }
            },
            codecChunkRanges: codecChunkRanges,
            complete: trace.isComplete
        )
        #endif
    }

    public static func loadCodecTrace(
        appSupportDirectory: URL,
        runID: String,
        generationID: UUID
    ) throws -> VocelloQwen3CodecTrace {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (appSupportDirectory, runID, generationID)
        throw EvidenceError.invalidIdentity
        #else
        let directory = try evidenceDirectory(
            appSupportDirectory: appSupportDirectory,
            runID: runID,
            generationID: generationID
        )
        return try decode(Data(contentsOf: directory.appendingPathComponent("codec-trace-v1.bin")))
        #endif
    }

    /// Authenticate a collected trace against its original take before replaying
    /// it on another host. Merely decoding a valid binary is not source binding.
    public static func verifiedReplayTrace(
        data: Data,
        evidence: StartupReliabilityArtifactEvidence
    ) throws -> VocelloQwen3CodecTrace {
        guard evidence.schemaVersion == 1, evidence.kind == .codecTrace,
              evidence.complete == true, evidence.byteCount == data.count,
              data.count <= 16 + maximumCodecFrames * (2 + 64 * 4),
              sha256(data) == evidence.sha256 else {
            throw EvidenceError.corruptTrace
        }
        let trace = try decode(data)
        guard trace.isComplete, !trace.frames.isEmpty,
              evidence.codecFrameCount == trace.frames.count,
              evidence.codeGroupRange?.minimum == 16,
              evidence.codeGroupRange?.maximum == 16,
              trace.frames.allSatisfy({ frame in
                  frame.count == 16 && frame.enumerated().allSatisfy {
                      $0.element >= 0 && $0.element < ($0.offset == 0 ? 4_096 : 2_048)
                  }
              }), let ranges = evidence.codecChunkRanges else {
            throw EvidenceError.traceOutOfBounds
        }
        try validate(ranges: ranges, frameCount: trace.frames.count)
        return trace
    }

    public static func persistReplayAudio(
        samples: [Float],
        sampleRate: Int,
        kind: StartupReliabilityArtifactEvidence.Kind,
        appSupportDirectory: URL,
        runID: String,
        generationID: UUID,
        expectedPauseCount: Int
    ) throws -> (StartupReliabilityArtifactEvidence, AudioQCReport) {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (samples, sampleRate, kind, appSupportDirectory, runID, generationID, expectedPauseCount)
        throw EvidenceError.invalidIdentity
        #else
        guard kind == .incrementalReplayAudio || kind == .fullReplayAudio,
              !samples.isEmpty, sampleRate > 0 else {
            throw EvidenceError.invalidReplay
        }
        let directory = try evidenceDirectory(
            appSupportDirectory: appSupportDirectory,
            runID: runID,
            generationID: generationID
        )
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var limiter = PCM16StreamLimiter()
        var pcm: [Int16] = []
        limiter.append(samples, into: &pcm)
        let name = kind == .incrementalReplayAudio
            ? "incremental-replay.wav"
            : "full-replay.wav"
        let destination = directory.appendingPathComponent(name, isDirectory: false)
        try AtomicPCM16WAVWriter.write(
            pcmSamples: pcm,
            sampleRate: sampleRate,
            outputURL: destination
        )
        let data = try Data(contentsOf: destination, options: .mappedIfSafe)
        let report = try PersistedWAVAudioQCAnalyzer.evaluate(
            url: destination,
            expectedPauseCount: expectedPauseCount
        )
        return (
            StartupReliabilityArtifactEvidence(
                kind: kind,
                sha256: sha256(data),
                byteCount: data.count,
                durationSeconds: Double(pcm.count) / Double(sampleRate)
            ),
            report
        )
        #endif
    }

    public static func encode(_ trace: VocelloQwen3CodecTrace) -> Data {
        var data = Data("VQCT".utf8)
        append(UInt32(1), to: &data)
        append(UInt32(trace.frames.count), to: &data)
        append(UInt32(max(0, trace.droppedFrameCount)), to: &data)
        for frame in trace.frames {
            append(UInt16(frame.count), to: &data)
            for code in frame { append(code, to: &data) }
        }
        return data
    }

    public static func decode(_ data: Data) throws -> VocelloQwen3CodecTrace {
        let storage = [UInt8](data)
        var cursor = 0
        func readBytes(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count >= 0, cursor <= storage.count - count else {
                throw EvidenceError.corruptTrace
            }
            defer { cursor += count }
            return storage[cursor ..< cursor + count]
        }
        func readInteger<T: FixedWidthInteger>(_ type: T.Type) throws -> T {
            let bytes = try readBytes(MemoryLayout<T>.size)
            return bytes.enumerated().reduce(T.zero) { value, item in
                value | (T(item.element) << T(item.offset * 8))
            }
        }
        guard Data(try readBytes(4)) == Data("VQCT".utf8),
              try readInteger(UInt32.self) == 1 else {
            throw EvidenceError.corruptTrace
        }
        let frameCount = Int(try readInteger(UInt32.self))
        let dropped = Int(try readInteger(UInt32.self))
        guard frameCount <= maximumCodecFrames else { throw EvidenceError.traceOutOfBounds }
        var frames: [[Int32]] = []
        frames.reserveCapacity(frameCount)
        for _ in 0 ..< frameCount {
            let groupCount = Int(try readInteger(UInt16.self))
            guard (1...64).contains(groupCount) else { throw EvidenceError.traceOutOfBounds }
            var frame: [Int32] = []
            frame.reserveCapacity(groupCount)
            for _ in 0 ..< groupCount { frame.append(try readInteger(Int32.self)) }
            frames.append(frame)
        }
        guard cursor == storage.count else { throw EvidenceError.corruptTrace }
        return VocelloQwen3CodecTrace(frames: frames, droppedFrameCount: dropped)
    }

    private static func validate(
        ranges: [StartupReliabilityCodecFrameRange],
        frameCount: Int
    ) throws {
        guard !ranges.isEmpty, ranges.first?.start == 0,
              ranges.last?.endExclusive == frameCount else {
            throw EvidenceError.invalidRanges
        }
        var expected = 0
        for range in ranges {
            guard range.start == expected, range.endExclusive > range.start,
                  range.endExclusive <= frameCount else {
                throw EvidenceError.invalidRanges
            }
            expected = range.endExclusive
        }
    }

    public static func removeRun(
        appSupportDirectory: URL,
        runID: String
    ) throws {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
        _ = (appSupportDirectory, runID)
        throw EvidenceError.invalidIdentity
        #else
        guard isSafeIdentifier(runID) else { throw EvidenceError.invalidIdentity }
        let url = appSupportDirectory
            .appendingPathComponent("diagnostics", isDirectory: true)
            .appendingPathComponent("startup-reliability-evidence", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
        try? FileManager.default.removeItem(at: url)
        #endif
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var littleEndian = value.littleEndian
        withValueBytes(of: &littleEndian) { unsafe data.append(contentsOf: $0) }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { unsafe String(format: "%02x", $0) }.joined()
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
    private static func isSafeIdentifier(_ value: String) -> Bool {
        value != "." && value != ".."
            && (1...96).contains(value.count) && value.unicodeScalars.allSatisfy {
            CharacterSet.alphanumerics.contains($0) || $0 == "." || $0 == "_" || $0 == "-"
        }
    }
    #endif

    public enum EvidenceError: Error, Equatable {
        case invalidIdentity
        case traceOutOfBounds
        case corruptTrace
        case invalidRanges
        case invalidReplay
    }
}
