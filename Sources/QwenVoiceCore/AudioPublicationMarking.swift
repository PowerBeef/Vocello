import Darwin
import Foundation
internal import VocelloMetal4Core
import VocelloQwen3Core

/// Publication-time audio marking (EU AI Act Article 50(2), roadmap CP-2).
///
/// Every published generation WAV carries two machine-readable marks that flip
/// on together (one byte-identity discontinuity for the fixed-seed evidence
/// methodology): the AudioSeal watermark embedded into the PCM and the
/// `LIST/INFO` provenance chunk appended after `data`. Marking runs on the
/// finalized staging file — after generation has ended, before Fast QC reads
/// the exact persisted bytes, before atomic publication — so QC always judges
/// what the user receives. The Metal actor can reuse a generator, while
/// the compatibility facade scopes a generator to one call. Embedding
/// coverage and signal changes do not establish detector accuracy.
public struct AudioMarkingConfiguration: Sendable {
    /// Catalog-delivered required artifact file, shared by the production
    /// checkpoints (same digest everywhere, validated by
    /// `model_catalog_contract.py`).
    public static let weightsRelativePath = "marking/audioseal_wm16_generator_fp16.safetensors"

    public let weightsURL: URL
    public let modelID: String
    public let mode: String

    public init(weightsURL: URL, modelID: String, mode: String) {
        self.weightsURL = weightsURL
        self.modelID = modelID
        self.mode = mode
    }

    static func weightsURL(modelDirectory: URL) -> URL {
        modelDirectory.appendingPathComponent(weightsRelativePath, isDirectory: false)
    }

    /// Resolves the marking weights inside an installed model directory.
    public static func resolve(
        modelDirectory: URL,
        modelID: String,
        mode: String
    ) -> AudioMarkingConfiguration {
        AudioMarkingConfiguration(
            weightsURL: weightsURL(modelDirectory: modelDirectory),
            modelID: modelID,
            mode: mode
        )
    }
}

/// Registered internal override (`config/runtime-debug-knobs.json`): marking
/// is default-on for every published WAV. `QWENVOICE_MARKING=off` disables
/// both marks only when the binary carries `VOCELLO_INTERNAL_DIAGNOSTICS` and
/// `QWENVOICE_DEBUG` enables overrides for that process. Distributed binaries
/// omit that capability, so there is no production path to an unmarked file.
public enum AudioMarkingPolicy {
    public static func resolvedEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        _ = environment
        return true
        #else
        let raw = RuntimeDebugGate.value(for: "QWENVOICE_MARKING", environment: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return !(raw == "off" || raw == "false" || raw == "0" || raw == "no")
        #endif
    }
}

public enum AudioPublicationMarker {
    /// Test seam: deterministic suites inject a transform instead of loading
    /// real AudioSeal weights; the live transform is integration-proven by
    /// the package parity tests plus the QC-neutrality and peak-equality
    /// evidence lanes.
    public typealias PCMTransform = @Sendable ([Float]) throws -> [Float]

    /// Marks a finalized staging WAV in place: embeds the watermark into the
    /// PCM (same byte count, header untouched) and appends the provenance
    /// chunk. Returns `false` without touching the file when the registered
    /// debug override disables marking.
    @discardableResult
    public static func markStagedWAV(
        at url: URL,
        configuration: AudioMarkingConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        transform: PCMTransform? = nil
    ) throws -> Bool {
        guard AudioMarkingPolicy.resolvedEnabled(environment: environment) else {
            return false
        }

        let stage = try StagedPCM(at: url)
        defer { try? stage.handle.close() }
        let marked: [Float]
        if let transform {
            marked = try transform(stage.samples)
        } else {
            marked = try VocelloQwen3AudioMarking.markedPCM(
                stage.samples,
                weightsURL: configuration.weightsURL
            )
        }
        try stage.commit(marked, configuration: configuration)
        return true
    }

    /// Keep exactly one original across the asynchronous actor hop. Nothing
    /// is written until the complete PCM16 replacement passes every window.
    @discardableResult
    static func markWithActor(
        at url: URL, configuration: AudioMarkingConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        checkCancellation: @Sendable () throws -> Void,
        transform: @Sendable ([Float]) async throws -> [Float]
    ) async throws -> Bool {
        guard AudioMarkingPolicy.resolvedEnabled(environment: environment) else { return false }
        try checkCancellation()
        let stage = try StagedPCM(at: url)
        defer { try? stage.handle.close() }
        let marked = try await transform(stage.samples)
        try checkCancellation()
        try stage.commit(marked, configuration: configuration, checkCancellation: checkCancellation)
        return true
    }

    private struct StagedPCM {
        let handle: FileHandle
        let url: URL
        let original: stat
        let layout: WAVDataLayout
        let samples: [Float]

        init(at url: URL) throws {
            let fd = unsafe Darwin.open(url.path, O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { throw Self.invalid }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                let original = try Self.verified(handle, url)
                let layout = try WAVDataLayout(handle: handle)
                guard original.st_size > 0,
                      layout.dataOffset + UInt64(layout.sampleCount) * 2 <= UInt64(original.st_size) else {
                    throw Self.invalid
                }
                self.handle = handle
                self.url = url
                self.original = original
                self.layout = layout
                self.samples = try layout.readSamples(from: handle)
            } catch {
                try? handle.close()
                throw error
            }
        }

        private static var invalid: MLXTTSEngineError {
            .generationFailed("The staging WAV is missing, changed or no longer uniquely owned.")
        }

        private static func verified(_ handle: FileHandle, _ url: URL) throws -> stat {
            var file = stat()
            var path = stat()
            guard unsafe Darwin.fstat(handle.fileDescriptor, &file) == 0,
                  unsafe Darwin.lstat(url.path, &path) == 0,
                  file.st_mode & S_IFMT == S_IFREG, file.st_nlink == 1,
                  file.st_dev == path.st_dev, file.st_ino == path.st_ino,
                  file.st_size == path.st_size else { throw invalid }
            return file
        }

        func commit(
            _ marked: [Float], configuration: AudioMarkingConfiguration,
            checkCancellation: @Sendable () throws -> Void = {}
        ) throws {
            let raw = try layout.markedBytes(marked, replacing: samples)
            try checkCancellation()
            let current = try Self.verified(handle, url)
            guard current.st_size == original.st_size,
                  current.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  current.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  current.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  current.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec else { throw Self.invalid }
            try handle.seek(toOffset: layout.dataOffset)
            try handle.write(contentsOf: raw)
            // Append and synchronize both updates on the same descriptor.
            try WAVProvenanceChunk.append(
                to: handle, software: WAVProvenanceChunk.generatorSoftware(),
                comment: WAVProvenanceChunk.comment(
                    modelID: configuration.modelID, mode: configuration.mode,
                    createdAt: Date(), watermarkPayload: VocelloQwen3AudioMarking.payload
                )
            )
            _ = try Self.verified(handle, url)
        }
    }

    /// Appends only the provenance chunk (long-form assembly: the joined PCM
    /// is already watermarked because every segment was marked at its own
    /// publication, so re-embedding would stack deltas for no detection
    /// gain).
    public static func appendProvenanceChunk(
        toStagedWAVAt url: URL,
        configuration: AudioMarkingConfiguration,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws {
        guard AudioMarkingPolicy.resolvedEnabled(environment: environment) else { return }
        try WAVProvenanceChunk.append(
            toWAVAt: url,
            software: WAVProvenanceChunk.generatorSoftware(),
            comment: WAVProvenanceChunk.comment(
                modelID: configuration.modelID,
                mode: configuration.mode,
                createdAt: Date(),
                watermarkPayload: VocelloQwen3AudioMarking.payload
            )
        )
    }
}

/// Chunk-walked location of a PCM16 mono `data` payload inside a RIFF/WAVE
/// file. Both product writers emit the canonical 44-byte layout; the walk
/// keeps the marker correct if a writer ever adds a chunk before `data`.
struct WAVDataLayout {
    /// One scale both ways, the one the product writers quantize with
    /// (`Float(Int16.max)`), so a sample the marker leaves unchanged is written
    /// back bit for bit (CORE-22: reading /32768 and writing *32767 moved
    /// large samples by one LSB).
    static let pcm16Scale: Float = 32_767

    let dataOffset: UInt64
    let sampleCount: Int

    init(contentsOf url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try self.init(handle: handle)
    }

    init(handle: FileHandle) throws {
        try handle.seek(toOffset: 0)
        guard let preamble = try handle.read(upToCount: 12), preamble.count == 12,
              preamble[0 ..< 4].elementsEqual("RIFF".utf8),
              preamble[8 ..< 12].elementsEqual("WAVE".utf8) else {
            throw MLXTTSEngineError.generationFailed("Marking target is not a RIFF/WAVE file.")
        }
        var offset: UInt64 = 12
        var fmtIsPCM16Mono = false
        var found: (offset: UInt64, byteCount: Int)?
        while found == nil {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }
            let fourCC = header[0 ..< 4]
            let size = Int(UInt32(header[4]) | UInt32(header[5]) << 8
                | UInt32(header[6]) << 16 | UInt32(header[7]) << 24)
            if fourCC.elementsEqual("fmt ".utf8) {
                guard let fmt = try handle.read(upToCount: min(size, 16)), fmt.count >= 16 else {
                    throw MLXTTSEngineError.generationFailed("Marking target has a truncated fmt chunk.")
                }
                let format = UInt16(fmt[0]) | UInt16(fmt[1]) << 8
                let channels = UInt16(fmt[2]) | UInt16(fmt[3]) << 8
                let bits = UInt16(fmt[14]) | UInt16(fmt[15]) << 8
                fmtIsPCM16Mono = format == 1 && channels == 1 && bits == 16
            } else if fourCC.elementsEqual("data".utf8) {
                found = (offset + 8, size)
            }
            offset += 8 + UInt64(size) + UInt64(size % 2)
        }
        guard fmtIsPCM16Mono else {
            throw MLXTTSEngineError.generationFailed("Marking supports PCM16 mono WAV output only.")
        }
        guard let data = found, data.byteCount % 2 == 0 else {
            throw MLXTTSEngineError.generationFailed("Marking target has no even-length data chunk.")
        }
        dataOffset = data.offset
        sampleCount = data.byteCount / 2
    }

    func readSamples(from url: URL) throws -> [Float] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        return try readSamples(from: handle)
    }

    func readSamples(from handle: FileHandle) throws -> [Float] {
        try handle.seek(toOffset: dataOffset)
        guard let raw = try handle.read(upToCount: sampleCount * 2),
              raw.count == sampleCount * 2 else {
            throw MLXTTSEngineError.generationFailed("Marking target data chunk could not be read.")
        }
        var samples = [Float](repeating: 0, count: sampleCount)
        unsafe raw.withUnsafeBytes { bytes in
            let int16 = unsafe bytes.bindMemory(to: Int16.self)
            for index in 0 ..< sampleCount {
                samples[index] = unsafe Float(Int16(littleEndian: int16[index])) / Self.pcm16Scale
            }
        }
        return samples
    }

    /// Validate the exact bytes that will be published. A nonzero Float
    /// delta can disappear when the marker is quantized back to PCM16.
    func markedBytes(_ samples: [Float], replacing original: [Float]) throws -> Data {
        guard sampleCount > 0, samples.count == sampleCount, original.count == sampleCount else {
            throw MLXTTSEngineError.generationFailed("Audio marking requires a complete nonempty waveform.")
        }
        let core = Metal4AudioSealGenerator.markingWindowLength(for: sampleCount)
        var windowEnd = core
        var raw = Data(capacity: sampleCount * 2)
        var changed = false
        for (index, value) in samples.enumerated() {
            guard value.isFinite else {
                throw MLXTTSEngineError.generationFailed("Audio marking produced non-finite audio.")
            }
            let scaled = (value * Self.pcm16Scale).rounded()
            let quantized = Int16(max(-32768.0, min(32767.0, scaled)))
            if !changed {
                // Clipping -32768 to -32767 is not embedding. Count neither
                // that conversion nor an unchanged extreme.
                let prior = (original[index] * Self.pcm16Scale).rounded()
                changed = Float(quantized) != prior && Float(quantized) != max(-32_767, prior)
            }
            if index + 1 == windowEnd {
                guard changed else {
                    throw MLXTTSEngineError.generationFailed("Audio marking left a PCM16 window unchanged.")
                }
                windowEnd = min(sampleCount, windowEnd + core)
                changed = false
            }
            withValueBytes(of: quantized.littleEndian) { unsafe raw.append(contentsOf: $0) }
        }
        return raw
    }
}
