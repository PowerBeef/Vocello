import Foundation
import VocelloMetal4Core
@testable import VocelloQwen3Core
import XCTest

final class Qwen3CloneArtifactIntegrityTests: XCTestCase {
    func testSpeakerFeatureVersionNamesMetal4Numerics() {
        XCTAssertTrue(
            VocelloQwen3CloneArtifactSchema.speakerFeatureVersion.hasSuffix("+metal4-v1"),
            VocelloQwen3CloneArtifactSchema.speakerFeatureVersion
        )
        XCTAssertFalse(
            VocelloQwen3CloneArtifactSchema.speakerFeatureVersion.contains("mlx-swift"),
            VocelloQwen3CloneArtifactSchema.speakerFeatureVersion
        )
    }

    func testClonePromptRoundTripAndIntegrityTamperDetection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloCloneArtifact-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let metadata = VocelloQwen3CloneArtifactMetadata(
            modelID: "qwen3_clone_speed",
            modelRepository: "PowerBeef02/Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn",
            modelRevision: "0123456789abcdef0123456789abcdef01234567",
            modelArtifactVersion: "4.0.0",
            language: "English",
            sourceAudioFingerprint: "fp-1",
            hasTranscript: true,
            xVectorOnlyMode: false
        )
        let prompt = VocelloQwen3ClonePrompt(
            speakerEmbedding: [0.25, -0.5, 0.75, 1.0],
            refCodes: [[1, 2, 3], [4, 5, 6]],
            referenceText: "Hello world.",
            xVectorOnlyMode: false,
            artifactMetadata: metadata
        )
        try prompt.writeAtomically(to: dir)

        let loaded = try VocelloQwen3ClonePrompt.load(from: dir, expectedMetadata: metadata)
        XCTAssertEqual(loaded.speakerEmbedding, prompt.speakerEmbedding)
        XCTAssertEqual(loaded.refCodes, prompt.refCodes)
        XCTAssertEqual(loaded.referenceText, prompt.referenceText)
        XCTAssertFalse(loaded.xVectorOnlyMode)
        XCTAssertTrue(loaded.inContextLearningMode)

        let wrongMeta = VocelloQwen3CloneArtifactMetadata(modelID: "other-model")
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir, expectedMetadata: wrongMeta)) { error in
            XCTAssertEqual(error as? VocelloQwen3CloneArtifactError, .metadataMismatch)
        }

        // Extra unexpected file in the artifact directory must fail closed.
        let extraURL = dir.appendingPathComponent("injected.bin")
        try Data([0xDE, 0xAD]).write(to: extraURL)
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir, expectedMetadata: metadata)) { error in
            XCTAssertEqual(error as? VocelloQwen3CloneArtifactError, .unexpectedFile("injected.bin"))
        }
        try FileManager.default.removeItem(at: extraURL)

        // Tamper with ref_codes.json and verify SHA-256 integrity fails closed.
        let refCodesURL = dir.appendingPathComponent(VocelloQwen3ClonePrompt.refCodesFilename)
        let originalRefCodes = try Data(contentsOf: refCodesURL)
        try Data("[[9,9,9]]".utf8).write(to: refCodesURL, options: .atomic)
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir, expectedMetadata: metadata)) { error in
            XCTAssertEqual(
                error as? VocelloQwen3CloneArtifactError,
                .integrityVerificationFailed(VocelloQwen3ClonePrompt.refCodesFilename)
            )
        }
        try originalRefCodes.write(to: refCodesURL, options: .atomic)

        // Tamper with speaker_embedding.bin and verify SHA-256 integrity fails closed.
        let embURL = dir.appendingPathComponent(VocelloQwen3ClonePrompt.speakerEmbeddingFilename)
        let originalEmb = try Data(contentsOf: embURL)
        var bytes = originalEmb
        bytes[0] ^= 0xFF
        try bytes.write(to: embURL, options: .atomic)
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir, expectedMetadata: metadata)) { error in
            XCTAssertEqual(
                error as? VocelloQwen3CloneArtifactError,
                .integrityVerificationFailed(VocelloQwen3ClonePrompt.speakerEmbeddingFilename)
            )
        }
        try originalEmb.write(to: embURL, options: .atomic)

        // Missing required file must fail closed.
        try FileManager.default.removeItem(at: embURL)
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir, expectedMetadata: metadata)) { error in
            XCTAssertEqual(
                error as? VocelloQwen3CloneArtifactError,
                .missingRequiredFile(VocelloQwen3ClonePrompt.speakerEmbeddingFilename)
            )
        }
    }

    func testSchemaAndManifestInvariantsFailClosedOnLoad() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloCloneManifest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let prompt = VocelloQwen3ClonePrompt(
            speakerEmbedding: [0.5, -0.5],
            refCodes: nil,
            referenceText: nil,
            xVectorOnlyMode: true
        )
        try prompt.writeAtomically(to: dir)

        func rewriteManifest(_ transform: (inout [String: Any]) -> Void) throws {
            let manifestURL = dir.appendingPathComponent(VocelloQwen3ClonePrompt.manifestFilename)
            let integrityURL = dir.appendingPathComponent(VocelloQwen3ClonePrompt.integrityFilename)
            var manifestObj = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: manifestURL)) as? [String: Any]
            )
            transform(&manifestObj)
            let manifestData = try JSONSerialization.data(withJSONObject: manifestObj, options: [.sortedKeys])
            try manifestData.write(to: manifestURL, options: .atomic)

            // Re-sign integrity.json so we specifically exercise manifest invariant checks.
            var integrityObj = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: integrityURL)) as? [String: Any]
            )
            var files = try XCTUnwrap(integrityObj["files"] as? [String: [String: Any]])
            files[VocelloQwen3ClonePrompt.manifestFilename] = [
                "byteCount": manifestData.count,
                "sha256": VocelloQwen3ClonePrompt.sha256HexForTesting(manifestData),
            ]
            integrityObj["files"] = files
            let integrityData = try JSONSerialization.data(withJSONObject: integrityObj, options: [.sortedKeys])
            try integrityData.write(to: integrityURL, options: .atomic)
        }

        // Contradictory iclMode == xVectorOnlyMode must fail closed.
        try rewriteManifest { $0["iclMode"] = true }
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir)) { error in
            guard case .invalidModeRequirements? = error as? VocelloQwen3CloneArtifactError else {
                XCTFail("Expected invalidModeRequirements, got \(error)")
                return
            }
        }

        // Stale MLX speakerFeatureVersion must trigger rebuild via speakerFeatureVersionMismatch.
        try prompt.writeAtomically(to: dir)
        try rewriteManifest { $0["speakerFeatureVersion"] = "qwen-speaker-mel-v1+icl-ref-edges-trimmed-v4+mlx-swift-0.32.3" }
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir)) { error in
            guard case .speakerFeatureVersionMismatch? = error as? VocelloQwen3CloneArtifactError else {
                XCTFail("Expected speakerFeatureVersionMismatch, got \(error)")
                return
            }
        }

        // Unsupported schemaVersion must fail closed.
        try prompt.writeAtomically(to: dir)
        try rewriteManifest { $0["schemaVersion"] = 2 }
        XCTAssertThrowsError(try VocelloQwen3ClonePrompt.load(from: dir)) { error in
            XCTAssertEqual(error as? VocelloQwen3CloneArtifactError, .unsupportedSchemaVersion(2))
        }
    }

    func testXVectorOnlyRoundTripAndModeRequirementEnforcement() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloCloneModes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let xvec = VocelloQwen3ClonePrompt(
            speakerEmbedding: [0.1, 0.2, 0.3],
            refCodes: nil,
            referenceText: nil,
            xVectorOnlyMode: true
        )
        try xvec.writeAtomically(to: dir)
        let loaded = try VocelloQwen3ClonePrompt.load(from: dir)
        XCTAssertTrue(loaded.xVectorOnlyMode)
        XCTAssertEqual(loaded.speakerEmbedding, [0.1, 0.2, 0.3])
        XCTAssertNil(loaded.refCodes)

        let invalidPrompts: [VocelloQwen3ClonePrompt] = [
            // xVectorOnly without embedding
            VocelloQwen3ClonePrompt(speakerEmbedding: nil, refCodes: nil, referenceText: nil, xVectorOnlyMode: true),
            // ICL without refText
            VocelloQwen3ClonePrompt(speakerEmbedding: [0.1], refCodes: [[1, 2]], referenceText: "   ", xVectorOnlyMode: false),
            // ICL without refCodes
            VocelloQwen3ClonePrompt(speakerEmbedding: [0.1], refCodes: nil, referenceText: "Hello", xVectorOnlyMode: false),
            // ICL with ragged refCodes
            VocelloQwen3ClonePrompt(speakerEmbedding: [0.1], refCodes: [[1, 2], [3]], referenceText: "Hello", xVectorOnlyMode: false),
        ]
        for bad in invalidPrompts {
            XCTAssertThrowsError(try bad.writeAtomically(to: dir.appendingPathComponent(UUID().uuidString))) { error in
                guard case .invalidModeRequirements? = error as? VocelloQwen3CloneArtifactError else {
                    XCTFail("Expected invalidModeRequirements, got \(error)")
                    return
                }
            }
        }
    }

    func testNonFiniteSpeakerEmbeddingRefusesPersistence() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloCloneNonFinite-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let badPrompt = VocelloQwen3ClonePrompt(
            speakerEmbedding: [0.1, .nan, 0.2],
            refCodes: nil,
            referenceText: nil,
            xVectorOnlyMode: true
        )
        XCTAssertThrowsError(try badPrompt.writeAtomically(to: dir)) { error in
            XCTAssertEqual(error as? VocelloQwen3CloneArtifactError, .nonFiniteSpeakerEmbedding)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path))
    }

    func testCloneReferenceEdgeTrimmingExactMarginsFadeAndDiagnosticGate() {
        var samples = [Float](repeating: 0, count: 24_000)
        // Put 0.2 s of 0.5-amplitude tone in the middle [10_080 ..< 14_880] (aligned to 240-sample 10 ms windows).
        for i in 10_080 ..< 14_880 {
            samples[i] = 0.5 * sin(2.0 * Float.pi * 440.0 * Float(i) / 24_000.0)
        }
        let trimmed = VocelloQwen3CloneReference.conditionedSamples(
            samples,
            internalDiagnosticsAvailable: false
        )
        // Expected span: 100 ms (2,400) margin on both sides of 4,800-sample tone = 9,600 samples.
        XCTAssertEqual(trimmed.count, 9_600)
        XCTAssertEqual(trimmed.first ?? 1, 0, accuracy: 1e-6)
        XCTAssertEqual(trimmed.last ?? 1, 0, accuracy: 1e-6)

        // Sample-exact parity with VocelloMetal4Core's reference edge trimmer.
        let metal4Trimmed = Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(samples)
        XCTAssertEqual(trimmed, metal4Trimmed)

        // Short and all-zero clips pass through unchanged.
        let shortClip: [Float] = [0.1, 0.2, 0.3]
        XCTAssertEqual(VocelloQwen3ReferenceAudioConditioning.edgesTrimmedAndFaded(shortClip), shortClip)
        let silentClip = [Float](repeating: 0, count: 4_800)
        XCTAssertEqual(VocelloQwen3ReferenceAudioConditioning.edgesTrimmedAndFaded(silentClip), silentClip)

        #if !os(iOS)
        // Diagnostic gate: only exact "as-given" with capability + QWENVOICE_DEBUG=1 skips trimming.
        let asGiven = VocelloQwen3ReferenceAudioConditioning.conditionedSamples(
            samples,
            internalDiagnosticsAvailable: true,
            environment: ["QWENVOICE_DEBUG": "1", "QWENVOICE_REFERENCE_EDGES": "as-given"]
        )
        XCTAssertEqual(asGiven, samples)

        let unacceptedAlias = VocelloQwen3ReferenceAudioConditioning.conditionedSamples(
            samples,
            internalDiagnosticsAvailable: true,
            environment: ["QWENVOICE_DEBUG": "1", "QWENVOICE_REFERENCE_EDGES": "off"]
        )
        XCTAssertEqual(unacceptedAlias, trimmed)

        let withoutCapability = VocelloQwen3ReferenceAudioConditioning.conditionedSamples(
            samples,
            internalDiagnosticsAvailable: false,
            environment: ["QWENVOICE_DEBUG": "1", "QWENVOICE_REFERENCE_EDGES": "as-given"]
        )
        XCTAssertEqual(withoutCapability, trimmed)
        #endif
    }
}
