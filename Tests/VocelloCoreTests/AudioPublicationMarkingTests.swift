import Foundation
import Synchronization
import XCTest

@testable import QwenVoiceCore

/// The Article 50 publication marker (CP-2 piece 3): staged-WAV marking must
/// rewrite exactly the data chunk through an injected transform, append the
/// provenance chunk, honor the registered debug override, and refuse formats
/// it cannot mark. The live AudioSeal transform is integration-proven by the
/// owned-package parity tests plus the QC-neutrality and peak-equality
/// evidence lanes; these tests own the seam mechanics.
final class AudioPublicationMarkingTests: XCTestCase {
    private func makeWAV(samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("marking-\(UUID().uuidString).wav")
        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        withValueBytes(of: UInt32(36 + samples.count * 2).littleEndian) { unsafe data.append(contentsOf: $0) }
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        withValueBytes(of: UInt32(16).littleEndian) { unsafe data.append(contentsOf: $0) }
        withValueBytes(of: UInt16(1).littleEndian) { unsafe data.append(contentsOf: $0) }
        withValueBytes(of: UInt16(1).littleEndian) { unsafe data.append(contentsOf: $0) }
        withValueBytes(of: UInt32(24_000).littleEndian) { unsafe data.append(contentsOf: $0) }
        withValueBytes(of: UInt32(48_000).littleEndian) { unsafe data.append(contentsOf: $0) }
        withValueBytes(of: UInt16(2).littleEndian) { unsafe data.append(contentsOf: $0) }
        withValueBytes(of: UInt16(16).littleEndian) { unsafe data.append(contentsOf: $0) }
        data.append(contentsOf: "data".utf8)
        withValueBytes(of: UInt32(samples.count * 2).littleEndian) { unsafe data.append(contentsOf: $0) }
        samples.withBufferPointer { unsafe data.append(Data(buffer: $0)) }
        try data.write(to: url)
        return url
    }

    func testEnduranceDigestIgnoresDatedProvenanceButChecksEveryPCMByte() throws {
        let count = 524_289
        let first = try makeWAV(samples: [Int16](repeating: 9, count: count))
        defer { try? FileManager.default.removeItem(at: first) }
        let frames = Int64(count)
        let original = try SamplingTakeEvidence.publishedAudioDigests(at: first, frames: frames)
        XCTAssertEqual(original.pcm, "6830e77db22825edbab91c657d0f6a21cc3f9960ddb480828f50014e10fa78c6")
        XCTAssertEqual(original.file, try SamplingTakeEvidence.sha256FileDigest(at: first))
        try WAVProvenanceChunk.append(toWAVAt: first, software: "Vocello", comment: "dated")
        let dated = try SamplingTakeEvidence.publishedAudioDigests(at: first, frames: frames)
        XCTAssertEqual(dated.pcm, original.pcm)
        XCTAssertNotEqual(dated.file, original.file)
        XCTAssertEqual(dated.file, try SamplingTakeEvidence.sha256FileDigest(at: first))
        XCTAssertThrowsError(try SamplingTakeEvidence.publishedAudioDigests(at: first, frames: frames - 1))
        let second = try makeWAV(samples: [Int16](repeating: 9, count: count - 1) + [10])
        defer { try? FileManager.default.removeItem(at: second) }
        XCTAssertNotEqual(try SamplingTakeEvidence.publishedAudioDigests(at: second, frames: frames).pcm, original.pcm)
        let handle = try FileHandle(forWritingTo: second)
        try handle.truncate(atOffset: 44 + UInt64(count * 2) - 1)
        try handle.close()
        struct Take {
            let index: Int
            var pcm: String?
        }
        var completed: [Take] = []
        func record(_ index: Int, _ url: URL) throws {
            try SamplingTakeEvidence.recordCompletedTake(Take(index: index), in: &completed) { take in
                take.pcm = try SamplingTakeEvidence.publishedAudioDigests(at: url, frames: frames).pcm
            }
        }
        try record(1, first)
        XCTAssertThrowsError(try record(2, second))
        XCTAssertEqual(completed.map(\.index), [1, 2])
        XCTAssertEqual(completed.map(\.pcm), [original.pcm, nil])
    }

    private var configuration: AudioMarkingConfiguration {
        AudioMarkingConfiguration(
            weightsURL: URL(fileURLWithPath: "/nonexistent/for-transform-tests"),
            modelID: "pro_custom_speed",
            mode: "custom"
        )
    }

    @MainActor
    func testMarkingKeepsOneStagedOriginalAcrossSuspension() async throws {
        let samples = (0..<4_800).map { Int16(truncatingIfNeeded: $0 &* 7) }
        let first = try makeWAV(samples: samples)
        let second = try makeWAV(samples: samples)
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let reference = try AudioPublicationMarker.markStagedWAV(
            at: first, configuration: configuration, environment: [:], transform: { $0.map { $0 * 0.5 } }
        )
        let transformCalls = Mutex(0)
        let asynchronous = try await AudioPublicationMarker.markWithActor(
            at: second, configuration: configuration, environment: [:], checkCancellation: {}
        ) { original in
            transformCalls.withLock { $0 += 1 }
            await Task.yield()
            return original.map { $0 * 0.5 }
        }
        XCTAssertEqual(transformCalls.withLock { $0 }, 1)
        XCTAssertTrue(reference && asynchronous)
        let a = try WAVDataLayout(contentsOf: first).readSamples(from: first)
        let b = try WAVDataLayout(contentsOf: second).readSamples(from: second)
        XCTAssertEqual(a.map(\.bitPattern), b.map(\.bitPattern))
        XCTAssertEqual(WAVProvenanceChunk.generationMode(fromWAVAt: second), "custom")
    }

    @MainActor
    func testStagingChangesAndCancellationDuringMarkingAbortTheWrite() async throws {
        for action in ["replaced", "truncated", "sameSize", "cancel"] {
            let url = try makeWAV(samples: Array(repeating: 100, count: 4_800))
            defer { try? FileManager.default.removeItem(at: url) }
            var target = try Data(contentsOf: url)
            if action == "truncated" { target.removeLast(2) }
            if action == "sameSize" { target[target.count - 1] ^= 1 }
            let expected = target
            let cancel = Mutex(false)
            do {
                try await AudioPublicationMarker.markWithActor(
                    at: url, configuration: configuration, environment: [:],
                    checkCancellation: { if cancel.withLock({ $0 }) { throw CancellationError() } }
                ) { samples in
                    await Task.yield()
                    switch action {
                    case "cancel": cancel.withLock { $0 = true }
                    case "replaced": try expected.write(to: url, options: .atomic)
                    case "sameSize":
                        let handle = try FileHandle(forUpdating: url)
                        defer { try? handle.close() }
                        try handle.write(contentsOf: expected)
                        try handle.synchronize()
                    default: try expected.write(to: url)
                    }
                    return samples.map { $0 * 0.5 }
                }
                XCTFail("Unexpected mark after \(action)")
            } catch {
                XCTAssertEqual(error is CancellationError, action == "cancel")
            }
            XCTAssertEqual(try Data(contentsOf: url), expected)
        }
    }

    func testMarkingRequiresAnUnsharedRegularStagingFile() throws {
        let fm = FileManager.default
        let original = try makeWAV(samples: Array(repeating: 128, count: 4_800))
        defer { try? fm.removeItem(at: original) }
        let bytes = try Data(contentsOf: original)
        let alias = original.appendingPathExtension("alias")
        let link = original.appendingPathExtension("link")
        defer {
            try? fm.removeItem(at: alias)
            try? fm.removeItem(at: link)
        }
        func assertRejected(_ url: URL) {
            XCTAssertThrowsError(try AudioPublicationMarker.markStagedWAV(
                at: url, configuration: configuration, environment: [:]
            ) { samples in
                XCTFail("A shared staging path reached the transform.")
                return samples.map { $0 * 0.5 }
            })
        }
        try fm.createSymbolicLink(at: alias, withDestinationURL: original)
        assertRejected(alias)
        try fm.linkItem(at: original, to: link)
        assertRejected(original)
        assertRejected(link)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
    }

    func testMarksDataChunkThroughTransformAndAppendsProvenance() throws {
        let samples: [Int16] = (0 ..< 4_800).map { Int16(truncatingIfNeeded: $0 &* 7) }
        let url = try makeWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: url) }

        let marked = try AudioPublicationMarker.markStagedWAV(
            at: url,
            configuration: configuration,
            environment: [:],
            transform: { pcm in pcm.map { $0 * 0.5 } }
        )
        XCTAssertTrue(marked)

        let layout = try WAVDataLayout(contentsOf: url)
        XCTAssertEqual(layout.sampleCount, samples.count, "sample count must be preserved")
        let rewritten = try layout.readSamples(from: url)
        for (index, original) in samples.enumerated() where index % 977 == 0 {
            XCTAssertEqual(
                rewritten[index],
                Float(Int16((Float(original) * 0.5).rounded())) / 32767.0,
                accuracy: 1.0 / 32767.0,
                "transform must land in the data chunk"
            )
        }

        let fields = try WAVProvenanceChunk.readInfoFields(fromWAVAt: url)
        // ISFT is "Vocello <version>" when the test-host bundle carries a
        // marketing version, bare "Vocello" otherwise.
        XCTAssertEqual(fields["ISFT"], WAVProvenanceChunk.generatorSoftware())
        let comment = try XCTUnwrap(fields["ICMT"])
        XCTAssertTrue(comment.hasPrefix("AI-generated audio"), comment)
        XCTAssertTrue(comment.contains("model=pro_custom_speed"), comment)
        XCTAssertTrue(comment.contains("mode=custom"), comment)
        XCTAssertTrue(comment.contains("marking=AudioSeal:0x56C0"), comment)

        // RIFF size covers the appended chunk.
        let bytes = try Data(contentsOf: url)
        let riffSize = UInt32(bytes[4]) | UInt32(bytes[5]) << 8
            | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24
        XCTAssertEqual(Int(riffSize), bytes.count - 8)
    }

    /// CORE-22 uses a single scale so every unaffected sample, including
    /// both extremes, survives the round trip bit for bit.
    func testUnaffectedSamplesSurviveMarkingBitForBit() throws {
        var samples: [Int16] = [.min, .min + 1, -32_000, -1, 0, 1, 16_384, 31_620, 32_000, .max - 1, .max]
        samples += (0 ..< 4_800).map { Int16(truncatingIfNeeded: $0 &* 13_579) }
        let url = try makeWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: url) }
        let layout = try WAVDataLayout(contentsOf: url)
        let before = try Data(contentsOf: url).subdata(
            in: Int(layout.dataOffset) ..< Int(layout.dataOffset) + samples.count * 2
        )

        XCTAssertTrue(try AudioPublicationMarker.markStagedWAV(
            at: url,
            configuration: configuration,
            environment: [:],
            transform: { pcm in
                var adjusted = pcm
                adjusted[adjusted.count - 1] = 0.5
                return adjusted
            }
        ))

        let after = try Data(contentsOf: url).subdata(
            in: Int(layout.dataOffset) ..< Int(layout.dataOffset) + samples.count * 2
        )
        XCTAssertEqual(after.dropLast(2), before.dropLast(2))
        XCTAssertNotEqual(after.suffix(2), before.suffix(2))
    }

    func testInvalidOrQuantizedAwayMarkLeavesAudioAndProvenanceUnchanged() throws {
        let samples = [Int16](repeating: 100, count: 2_400)
        let transforms: [AudioPublicationMarker.PCMTransform] = [
            { $0 },
            { $0.map { $0 + 1e-7 } },
            { pcm in Array(repeating: Float.nan, count: pcm.count) },
            { pcm in
                var updated = pcm
                updated[0] = 0.5
                updated[updated.count - 1] = .infinity
                return updated
            },
        ]
        for transform in transforms {
            let url = try makeWAV(samples: samples)
            defer { try? FileManager.default.removeItem(at: url) }
            let before = try Data(contentsOf: url)
            XCTAssertThrowsError(try AudioPublicationMarker.markStagedWAV(
                at: url, configuration: configuration, environment: [:], transform: transform
            )) { error in
                let terminal = StreamingExecutionContext.publicationMarkingError(error)
                XCTAssertEqual(NativeGenerationTerminalClassifier.reason(for: terminal), .failed)
            }
            XCTAssertEqual(try Data(contentsOf: url), before)
            XCTAssertTrue(try WAVProvenanceChunk.readInfoFields(fromWAVAt: url).isEmpty)
        }
    }

    func testPCM16RequiresAnEffectiveMarkInEveryCoreIncludingThePartialTail() throws {
        let url = try makeWAV(samples: [Int16](repeating: 100, count: 41_603))
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        for unmarked in [0, 1, 2] {
            XCTAssertThrowsError(try AudioPublicationMarker.markStagedWAV(
                at: url, configuration: configuration, environment: [:],
                transform: { pcm in
                    pcm.enumerated().map { index, value in
                        value + (index / 20_480 == unmarked ? 1e-7 : 0.01)
                    }
                }
            ))
            XCTAssertEqual(try Data(contentsOf: url), before)
            XCTAssertTrue(try WAVProvenanceChunk.readInfoFields(fromWAVAt: url).isEmpty)
        }
        XCTAssertTrue(try AudioPublicationMarker.markStagedWAV(
            at: url, configuration: configuration, environment: [:],
            transform: { pcm in pcm.map { $0 + 0.01 } }
        ))
    }

    func testClippingAnExtremeAloneCannotClaimAMark() throws {
        let url = try makeWAV(samples: [.min, 0, .max])
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try AudioPublicationMarker.markStagedWAV(
            at: url, configuration: configuration, environment: [:],
            transform: { pcm in pcm.map { max(-1, $0) } }
        ))
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testRegisteredOverrideDisablesBothMarks() throws {
        let samples = [Int16](repeating: 1_000, count: 2_400)
        let url = try makeWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)

        let marked = try AudioPublicationMarker.markStagedWAV(
            at: url,
            configuration: configuration,
            environment: ["QWENVOICE_DEBUG": "1", "QWENVOICE_MARKING": "off"],
            transform: { _ in XCTFail("transform must not run when disabled"); return [] }
        )
        XCTAssertFalse(marked)
        XCTAssertEqual(try Data(contentsOf: url), before, "disabled marking must not touch the file")
    }

    func testOverrideIsInertWithoutTheMasterGate() throws {
        // QWENVOICE_MARKING without QWENVOICE_DEBUG must not disable marking.
        let samples = [Int16](repeating: 500, count: 2_400)
        let url = try makeWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: url) }

        let marked = try AudioPublicationMarker.markStagedWAV(
            at: url,
            configuration: configuration,
            environment: ["QWENVOICE_MARKING": "off"],
            transform: { pcm in pcm.map { $0 * 0.5 } }
        )
        XCTAssertTrue(marked, "the override is master-gated and inert on its own")
        XCTAssertTrue(try WAVProvenanceChunk.readInfoFields(fromWAVAt: url).keys.contains("ICMT"))
    }

    func testRefusesNonPCM16Targets() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("marking-\(UUID().uuidString).bin")
        try Data("definitely not RIFF".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(
            try AudioPublicationMarker.markStagedWAV(
                at: url,
                configuration: configuration,
                environment: [:],
                transform: { $0 }
            )
        )
    }

    func testSampleCountChangeFailsClosed() throws {
        let url = try makeWAV(samples: [Int16](repeating: 100, count: 2_400))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(
            try AudioPublicationMarker.markStagedWAV(
                at: url,
                configuration: configuration,
                environment: [:],
                transform: { pcm in Array(pcm.dropLast()) }
            )
        )
    }
}
