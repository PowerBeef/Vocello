import Foundation
import XCTest

@testable import QwenVoiceCore

/// The Article 50 provenance chunk (CP-2 piece 2): appended LIST/INFO must
/// keep the WAV well-formed, carry the machine-readable statement, and be
/// readable back field-for-field. Applied by both publication paths since
/// CP-2 piece 3; these tests own the utility's contract.
final class WAVProvenanceChunkTests: XCTestCase {
    private func makeBareWAV(samples: [Int16] = Array(repeating: 0, count: 2_400)) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("provenance-\(UUID().uuidString).wav")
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

    func testAppendedChunkRoundTripsAndPatchesRIFFSize() throws {
        let url = try makeBareWAV()
        defer { try? FileManager.default.removeItem(at: url) }
        let comment = WAVProvenanceChunk.comment(
            modelID: "pro_custom_speed", mode: "custom",
            createdAt: Date(timeIntervalSince1970: 1_786_000_000),
            watermarkPayload: 0x56C0, generatorVersion: "9.9.9")
        try WAVProvenanceChunk.append(toWAVAt: url, software: "Vocello test", comment: comment)

        let fields = try WAVProvenanceChunk.readInfoFields(fromWAVAt: url)
        XCTAssertEqual(fields["ISFT"], "Vocello test")
        XCTAssertEqual(fields["ICMT"], comment)
        XCTAssertTrue(comment.hasPrefix("AI-generated audio"), comment)
        XCTAssertTrue(comment.contains("marking=AudioSeal:0x56C0"), comment)

        // RIFF size must equal file length - 8 after the append.
        let bytes = try Data(contentsOf: url)
        let riffSize = UInt32(bytes[4]) | UInt32(bytes[5]) << 8
            | UInt32(bytes[6]) << 16 | UInt32(bytes[7]) << 24
        XCTAssertEqual(Int(riffSize), bytes.count - 8)
    }

    func testGenerationModeReadsOnlyVocellosOwnProvenance() throws {
        let generated = try makeBareWAV()
        defer { try? FileManager.default.removeItem(at: generated) }
        try WAVProvenanceChunk.append(toWAVAt: generated, software: "Vocello", comment: WAVProvenanceChunk.comment(
            modelID: "pro_design_speed", mode: "design", createdAt: Date(timeIntervalSince1970: 1_786_000_000),
            watermarkPayload: nil, generatorVersion: nil))
        XCTAssertEqual(WAVProvenanceChunk.generationMode(fromWAVAt: generated), "design")
        let renamed = generated.deletingPathExtension().appendingPathExtension("m4a")
        try FileManager.default.copyItem(at: generated, to: renamed)
        defer { try? FileManager.default.removeItem(at: renamed) }
        XCTAssertNil(WAVProvenanceChunk.generationMode(fromWAVAt: renamed), "Only a WAV can carry it")

        let foreign = try makeBareWAV()
        defer { try? FileManager.default.removeItem(at: foreign) }
        try WAVProvenanceChunk.append(toWAVAt: foreign, software: "Other",
                                      comment: "AI-generated audio; generator=Other; mode=design")
        XCTAssertNil(WAVProvenanceChunk.generationMode(fromWAVAt: foreign), "Only Vocello's own statement counts")

        let recording = try makeBareWAV()
        defer { try? FileManager.default.removeItem(at: recording) }
        XCTAssertNil(WAVProvenanceChunk.generationMode(fromWAVAt: recording))
        XCTAssertNil(WAVProvenanceChunk.generationMode(fromWAVAt: recording.appendingPathExtension("missing")))
    }

    func testPCMBytesAreUntouchedByTheAppend() throws {
        let samples: [Int16] = (0 ..< 4_800).map { Int16(truncatingIfNeeded: $0 &* 13) }
        let url = try makeBareWAV(samples: samples)
        defer { try? FileManager.default.removeItem(at: url) }
        let before = try Data(contentsOf: url)
        try WAVProvenanceChunk.append(toWAVAt: url, software: "Vocello", comment: "AI-generated audio")
        let after = try Data(contentsOf: url)
        XCTAssertEqual(after[12 ..< before.count], before[12 ..< before.count],
                       "everything after the RIFF header preamble must be byte-identical")
    }

    func testRefusesNonRIFFTargets() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("provenance-\(UUID().uuidString).wav")
        var forged = Data("NOTARIFFDATA".utf8)
        let comment = Data("generator=Vocello; mode=design\0\0".utf8)
        forged.append(contentsOf: "LIST".utf8)
        withValueBytes(of: UInt32(comment.count + 12).littleEndian) { unsafe forged.append(contentsOf: $0) }
        forged.append(contentsOf: "INFO".utf8)
        forged.append(contentsOf: "ICMT".utf8)
        withValueBytes(of: UInt32(comment.count).littleEndian) { unsafe forged.append(contentsOf: $0) }
        forged.append(comment)
        try forged.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(
            try WAVProvenanceChunk.append(toWAVAt: url, software: "V", comment: "c"))
        XCTAssertThrowsError(
            try WAVProvenanceChunk.readInfoFields(fromWAVAt: url))
        XCTAssertNil(WAVProvenanceChunk.generationMode(fromWAVAt: url))
    }

    func testCommentOmitsMarkingFieldWithoutPayload() {
        let comment = WAVProvenanceChunk.comment(
            modelID: "m", mode: "design", createdAt: Date(timeIntervalSince1970: 0),
            watermarkPayload: nil, generatorVersion: nil)
        XCTAssertFalse(comment.contains("marking="), comment)
        XCTAssertTrue(comment.contains("mode=design"), comment)
    }

    func testCommentCarriesGeneratorVersionAfterGeneratorField() {
        let comment = WAVProvenanceChunk.comment(
            modelID: "m", mode: "clone", createdAt: Date(timeIntervalSince1970: 0),
            watermarkPayload: 0x56C0, generatorVersion: "9.9.9")
        XCTAssertTrue(comment.contains("generator=Vocello; version=9.9.9; engine=Qwen3-TTS"), comment)
    }

    func testCommentOmitsVersionFieldWhenUnresolvable() {
        let comment = WAVProvenanceChunk.comment(
            modelID: "m", mode: "custom", createdAt: Date(timeIntervalSince1970: 0),
            watermarkPayload: nil, generatorVersion: nil)
        XCTAssertFalse(comment.contains("version="), comment)
    }

    func testGeneratorSoftwareFormatsVersion() {
        XCTAssertEqual(WAVProvenanceChunk.generatorSoftware(version: "9.9.9"), "Vocello 9.9.9")
        XCTAssertEqual(WAVProvenanceChunk.generatorSoftware(version: nil), "Vocello")
    }

    func testDiagnosticWAVUsesTheProductVersionFromTheTestBundle() throws {
        let producer = RuntimeDebugGate.internalDiagnosticsAvailable ? Bundle(for: Self.self) : Bundle.main
        let version = try XCTUnwrap(producer.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertFalse(version.isEmpty)
        XCTAssertEqual(WAVProvenanceChunk.generatorSoftware(), "Vocello \(version)")
        let comment = WAVProvenanceChunk.comment(
            modelID: "m", mode: "custom", createdAt: Date(timeIntervalSince1970: 0), watermarkPayload: 0x56C0
        )
        XCTAssertTrue(comment.contains("; version=\(version); "))
    }
}
