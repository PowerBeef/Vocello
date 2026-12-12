import Foundation
import Synchronization
@testable import VocelloQwen3Core
import XCTest

private final class FakeBackendModel: VocelloQwen3BackendModel {
    let sampleRate: Int = 24_000
    let loadDiagnostics = VocelloQwen3CompatibilityDiagnostics(timingsMilliseconds: ["load": 12])
    let latestPreparationDiagnostics = VocelloQwen3CompatibilityDiagnostics(timingsMilliseconds: ["prep": 4])
    let finalizedGenerationDiagnostics = VocelloQwen3GenerationDiagnostics(timingsMilliseconds: ["gen": 20])
    let hasSpeechTokenizerEncoder: Bool
    private let produceError: Mutex<(any Error & Sendable)?>

    init(
        hasSpeechTokenizerEncoder: Bool = true,
        produceError: (any Error & Sendable)? = nil
    ) {
        self.hasSpeechTokenizerEncoder = hasSpeechTokenizerEncoder
        self.produceError = Mutex(produceError)
    }

    func resetPreparationDiagnostics() {}

    func replayCodecTrace(
        frames: [[Int32]],
        incrementalRanges _: [VocelloQwen3CodecFrameRange],
        memory _: VocelloQwen3MemoryConfiguration
    ) throws -> VocelloQwen3CodecReplayResult {
        let audio = [Float](repeating: 0.1, count: max(1, frames.count * 1_920))
        return VocelloQwen3CodecReplayResult(incrementalAudio: audio, fullAudio: audio, sampleRate: sampleRate)
    }

    func codecRoundTrip(
        samples: [Float],
        memory _: VocelloQwen3MemoryConfiguration
    ) throws -> VocelloQwen3CodecRoundTripResult {
        VocelloQwen3CodecRoundTripResult(
            codes: [[1, 2, 3, 4]],
            audio: samples,
            sampleRate: sampleRate
        )
    }

    func produce(
        request _: VocelloQwen3SynthesisRequest,
        clonePrompt _: VocelloQwen3ClonePrompt?,
        sink: @escaping @Sendable (VocelloQwen3GenerationSignal) async throws -> Void,
        isolation _: isolated (any Actor)?
    ) async throws -> VocelloQwen3GenerationFinishReason {
        if let err = produceError.withLock({ $0 }) {
            throw err
        }
        try await sink(.prepared)
        try await sink(.token(1))
        try await sink(.audio([0.1, 0.2, 0.3, 0.4]))
        return .endOfSequence
    }

    func produceQualityFirst(
        request: VocelloQwen3SynthesisRequest,
        clonePrompt: VocelloQwen3ClonePrompt?,
        sink: @escaping @Sendable (VocelloQwen3GenerationSignal) async throws -> Void,
        isolation: isolated (any Actor)?
    ) async throws -> VocelloQwen3GenerationFinishReason {
        try await produce(request: request, clonePrompt: clonePrompt, sink: sink, isolation: isolation)
    }

    func prewarmCustomVoice(
        text _: String, language _: String, speaker _: String, instruction _: String?,
        sampling _: VocelloQwen3SamplingConfiguration, memory _: VocelloQwen3MemoryConfiguration,
        depth _: String?, isolation _: isolated (any Actor)?
    ) async throws {}

    func generateCustomVoice(
        text _: String, language _: String, speaker _: String, instruction _: String?,
        sampling _: VocelloQwen3SamplingConfiguration, memory _: VocelloQwen3MemoryConfiguration
    ) async throws -> VocelloQwen3GenerationCompletion {
        VocelloQwen3GenerationCompletion(audio: [0.1, 0.2], finishReason: .endOfSequence)
    }

    func prewarmVoiceDesign(
        text _: String, language _: String, description _: String,
        sampling _: VocelloQwen3SamplingConfiguration, memory _: VocelloQwen3MemoryConfiguration,
        isolation _: isolated (any Actor)?
    ) async throws {}

    func generateVoiceDesign(
        text _: String, language _: String, description _: String,
        sampling _: VocelloQwen3SamplingConfiguration, memory _: VocelloQwen3MemoryConfiguration
    ) async throws -> VocelloQwen3GenerationCompletion {
        VocelloQwen3GenerationCompletion(audio: [0.1, 0.2], finishReason: .endOfSequence)
    }

    func makeClonePrompt(
        referenceSamples _: [Float],
        referenceText: String?,
        xVectorOnlyMode: Bool
    ) throws -> VocelloQwen3ClonePrompt {
        VocelloQwen3ClonePrompt(
            speakerEmbedding: [0.5, -0.5],
            refCodes: xVectorOnlyMode ? nil : [[10, 20]],
            referenceText: referenceText,
            xVectorOnlyMode: xVectorOnlyMode
        )
    }

    func prewarmVoiceClone(
        text _: String, language _: String, prompt _: VocelloQwen3ClonePrompt,
        sampling _: VocelloQwen3SamplingConfiguration, memory _: VocelloQwen3MemoryConfiguration,
        isolation _: isolated (any Actor)?
    ) async throws {}

    func generateVoiceClone(
        text _: String, language _: String, prompt _: VocelloQwen3ClonePrompt,
        sampling _: VocelloQwen3SamplingConfiguration, memory _: VocelloQwen3MemoryConfiguration
    ) async throws -> VocelloQwen3GenerationCompletion {
        VocelloQwen3GenerationCompletion(audio: [0.1, 0.2], finishReason: .endOfSequence)
    }
}

final class VocelloQwen3FacadeTests: XCTestCase {
    private static let fixtureIdentity = VocelloQwen3ModelIdentity(
        modelID: "qwen3_fixture",
        repositoryID: "PowerBeef02/Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn",
        revision: "0123456789abcdef0123456789abcdef01234567",
        artifactVersion: "4.0.0"
    )

    private static let allCapabilities = VocelloQwen3CapabilitySet([
        .streaming, .customVoice, .instructionControl, .voiceDesign, .voiceClone, .audioOnlyClone, .typedDiagnostics,
    ])

    func testActorRequestCarriesExactCurrentChunkSchedulesAndLegacyDecodeDefaults() throws {
        let cases: [(VocelloQwen3SynthesisInput, Int, Int)] = [
            (.customVoice(speakerID: "fixture", deliveryInstruction: nil), 7, 14),
            (.voiceDesign(description: "fixture"), 7, 14),
            (.voiceClone(referenceID: "fixture"), 7, 14),
        ]
        for (input, expectedFirst, expectedLater) in cases {
            let request = VocelloQwen3SynthesisRequest(
                generationID: UUID(),
                text: "Chunk schedule fixture.",
                language: "en-US",
                input: input,
                sampling: VocelloQwen3SamplingConfiguration(
                    maxNewTokens: 32, temperature: 0.8, topP: 0.9, topK: 50, repetitionPenalty: 1, seed: 1
                ),
                memory: .compatibilityDefault
            )
            XCTAssertEqual(request.chunking.firstCodecFrames, expectedFirst)
            XCTAssertEqual(request.chunking.laterCodecFrames, expectedLater)
            var object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
            )
            object.removeValue(forKey: "chunking")
            object.removeValue(forKey: "executionStyle")
            let decoded = try JSONDecoder().decode(
                VocelloQwen3SynthesisRequest.self,
                from: try JSONSerialization.data(withJSONObject: object)
            )
            XCTAssertEqual(decoded.chunking, request.chunking)
            XCTAssertEqual(decoded.executionStyle, .streaming)
        }
    }

    func testCapabilityInventoryIsUniqueAndDeterministic() {
        let capabilities = VocelloQwen3CapabilitySet([
            .voiceClone, .streaming, .voiceClone, .audioOnlyClone,
        ])
        XCTAssertEqual(capabilities.values, [.audioOnlyClone, .streaming, .voiceClone])
        XCTAssertTrue(capabilities.supports(.voiceClone))
        XCTAssertFalse(capabilities.supports(.voiceDesign))
    }

    func testFacadeLoadIsUnsupportedAndLeavesBothEmptyAndAdoptedSessionsIntact() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundle = VocelloQwen3PreparedModelBundle(
            identity: Self.fixtureIdentity, preparedDirectory: directory,
            trustedPreparedCheckpoint: true, capabilities: Self.allCapabilities
        )
        let loaded = VocelloQwen3LoadedModel(
            backend: FakeBackendModel(), identity: Self.fixtureIdentity, capabilities: Self.allCapabilities
        )
        let adopted = VocelloQwen3Engine(loadedModel: loaded)
        let handle = try await adopted.makeCloneHandle(
            referenceSamples: [Float](repeating: 0.1, count: 480),
            referenceText: nil, xVectorOnlyMode: true, conditioningDigest: "fixture"
        )
        for engine in [VocelloQwen3Engine(), adopted] {
            let before = await engine.snapshot()
            do {
                _ = try await engine.load(bundle, cachePolicy: .directory(directory))
                XCTFail("The compatibility facade cannot load weights")
            } catch {
                XCTAssertEqual(error as? VocelloQwen3EngineError, .modelLoadingUnavailable)
            }
            let after = await engine.snapshot()
            XCTAssertEqual(after, before)
        }
        let valid = await adopted.isCloneHandleValid(handle)
        XCTAssertTrue(valid)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testEngineCompletesGenerationAndFinalizationAndTracksCloneHandles() async throws {
        let loaded = VocelloQwen3LoadedModel(
            backend: FakeBackendModel(),
            identity: Self.fixtureIdentity,
            capabilities: Self.allCapabilities
        )
        let engine = VocelloQwen3Engine(loadedModel: loaded, cloneHandleCapacity: 2)

        let handle = try await engine.makeCloneHandle(
            referenceSamples: [Float](repeating: 0.1, count: 480),
            referenceText: "Reference text.",
            xVectorOnlyMode: false,
            conditioningDigest: "digest-a"
        )
        let validBefore = await engine.isCloneHandleValid(handle)
        XCTAssertTrue(validBefore)

        let request = VocelloQwen3SynthesisRequest(
            generationID: UUID(),
            text: "Hello from Metal 4.",
            language: "English",
            input: .voiceClone(referenceID: "digest-a"),
            sampling: VocelloQwen3SamplingConfiguration(
                maxNewTokens: 64, temperature: 0.9, topP: 1.0, topK: 50, repetitionPenalty: 1.05, seed: 42
            ),
            memory: .compatibilityDefault
        )
        let reservation = try await engine.reserveGeneration(
            request: request,
            cloneHandle: handle,
            audioCapacityFrames: 16_384
        )
        let audioConsumer = try await reservation.session.claimAudioConsumer()
        try await engine.open(reservation.id)

        var collected: [Float] = []
        for try await chunk in audioConsumer {
            collected.append(contentsOf: chunk.samples)
        }
        XCTAssertEqual(collected, [0.1, 0.2, 0.3, 0.4])
        let terminal = await reservation.session.waitForModelTermination()
        XCTAssertEqual(terminal.outcome, .completed(.endOfSequence))
        _ = try await engine.acknowledgeProductFinalization(
            generationID: request.generationID,
            leaseID: reservation.lease.id,
            token: reservation.session.finalizationToken,
            disposition: .published
        )
        let snapshot = await engine.snapshot()
        XCTAssertEqual(snapshot.phase, .ready)
        let released = await engine.releaseCloneHandle(handle)
        XCTAssertTrue(released)
    }

    func testRuntimeAllocationFailureMarksEngineForUnload() async throws {
        let loaded = VocelloQwen3LoadedModel(
            backend: FakeBackendModel(produceError: VocelloQwen3RuntimeFailure.allocation),
            identity: Self.fixtureIdentity,
            capabilities: Self.allCapabilities
        )
        let engine = VocelloQwen3Engine(loadedModel: loaded)
        let request = VocelloQwen3SynthesisRequest(
            generationID: UUID(),
            text: "Allocation failure fixture.",
            language: "English",
            input: .customVoice(speakerID: "Ryan", deliveryInstruction: nil),
            sampling: VocelloQwen3SamplingConfiguration(
                maxNewTokens: 64, temperature: 0.9, topP: 1.0, topK: 50, repetitionPenalty: 1.05, seed: 7
            ),
            memory: .compatibilityDefault
        )
        let reservation = try await engine.reserveGeneration(request: request, audioCapacityFrames: 4_096)
        let consumer = try await reservation.session.claimAudioConsumer()
        try await engine.open(reservation.id)
        do {
            for try await _ in consumer {}
            XCTFail("Expected allocation failure")
        } catch let failure as VocelloQwen3RuntimeFailure {
            XCTAssertEqual(failure, .allocation)
        }
        let terminal = await reservation.session.waitForModelTermination()
        XCTAssertEqual(terminal.outcome, .failed(.memoryPressure))
        let requiresUnload = await engine.requiresUnloadAfterRuntimeFailure
        XCTAssertTrue(requiresUnload)
    }

    func testCancellationDoesNotMarkEngineForUnloadAndConcurrentReservationIsRefused() async throws {
        let loaded = VocelloQwen3LoadedModel(
            backend: FakeBackendModel(produceError: CancellationError()),
            identity: Self.fixtureIdentity,
            capabilities: Self.allCapabilities
        )
        let engine = VocelloQwen3Engine(loadedModel: loaded)
        let requestA = VocelloQwen3SynthesisRequest(
            generationID: UUID(),
            text: "First request.",
            language: "English",
            input: .customVoice(speakerID: "Ryan", deliveryInstruction: nil),
            sampling: VocelloQwen3SamplingConfiguration(
                maxNewTokens: 32, temperature: 0.9, topP: 1.0, topK: 50, repetitionPenalty: 1.05, seed: 1
            ),
            memory: .compatibilityDefault
        )
        let reservation = try await engine.reserveGeneration(request: requestA, audioCapacityFrames: 4_096)

        // Second concurrent reservation must fail while first is active.
        let requestB = VocelloQwen3SynthesisRequest(
            generationID: UUID(),
            text: "Second request.",
            language: "English",
            input: .customVoice(speakerID: "Ryan", deliveryInstruction: nil),
            sampling: requestA.sampling,
            memory: .compatibilityDefault
        )
        do {
            _ = try await engine.reserveGeneration(request: requestB, audioCapacityFrames: 4_096)
            XCTFail("Expected concurrent reservation refusal")
        } catch let error as VocelloQwen3EngineError {
            XCTAssertEqual(error, .operationInProgress(.generation))
        }

        let consumer = try await reservation.session.claimAudioConsumer()
        try await engine.open(reservation.id)
        do {
            for try await _ in consumer {}
            XCTFail("Expected audioChannelCancelled(.user)")
        } catch let error as VocelloQwen3SessionError {
            XCTAssertEqual(error, .audioChannelCancelled(.user))
        }
        let terminal = await reservation.session.waitForModelTermination()
        XCTAssertEqual(terminal.outcome, .cancelled(.user))
        let requiresUnload = await engine.requiresUnloadAfterRuntimeFailure
        XCTAssertFalse(requiresUnload)
    }

    func testCloneHandleLRUEvictionAndInvalidationOnCriticalReliefAndFullUnload() async throws {
        let loaded = VocelloQwen3LoadedModel(
            backend: FakeBackendModel(),
            identity: Self.fixtureIdentity,
            capabilities: Self.allCapabilities
        )
        let engine = VocelloQwen3Engine(loadedModel: loaded, cloneHandleCapacity: 2)
        let h1 = try await engine.makeCloneHandle(
            referenceSamples: [Float](repeating: 0.1, count: 480),
            referenceText: "One.",
            xVectorOnlyMode: false,
            conditioningDigest: "d-1"
        )
        let h2 = try await engine.makeCloneHandle(
            referenceSamples: [Float](repeating: 0.1, count: 480),
            referenceText: "Two.",
            xVectorOnlyMode: false,
            conditioningDigest: "d-2"
        )
        let h3 = try await engine.makeCloneHandle(
            referenceSamples: [Float](repeating: 0.1, count: 480),
            referenceText: "Three.",
            xVectorOnlyMode: false,
            conditioningDigest: "d-3"
        )
        // Capacity 2 evicts LRU handle h1.
        let valid1 = await engine.isCloneHandleValid(h1)
        let valid2 = await engine.isCloneHandleValid(h2)
        let valid3 = await engine.isCloneHandleValid(h3)
        XCTAssertFalse(valid1)
        XCTAssertTrue(valid2)
        XCTAssertTrue(valid3)

        // Non-critical cache trim preserves handles; critical pressure + cache trim invalidates them.
        try await engine.relieveMemory(.cacheTrim)
        let stillValid2 = await engine.isCloneHandleValid(h2)
        XCTAssertTrue(stillValid2)

        await engine.observeMemoryPressure(.critical)
        let closedSnapshot = await engine.snapshot()
        XCTAssertTrue(closedSnapshot.pressure.admissionClosed)
        try await engine.relieveMemory(.cacheTrim)
        let afterCritical2 = await engine.isCloneHandleValid(h2)
        let afterCritical3 = await engine.isCloneHandleValid(h3)
        let reopenedSnapshot = await engine.snapshot()
        XCTAssertFalse(afterCritical2)
        XCTAssertFalse(afterCritical3)
        XCTAssertFalse(reopenedSnapshot.pressure.admissionClosed)

        // Full unload increments modelEpoch and invalidates new handles too.
        let epochBefore = await engine.snapshot().modelEpoch
        let h4 = try await engine.makeCloneHandle(
            referenceSamples: [Float](repeating: 0.1, count: 480),
            referenceText: "Four.",
            xVectorOnlyMode: false,
            conditioningDigest: "d-4"
        )
        try await engine.relieveMemory(.fullUnload)
        let afterUnloadEpoch = await engine.snapshot().modelEpoch
        let afterUnload4 = await engine.isCloneHandleValid(h4)
        XCTAssertGreaterThan(afterUnloadEpoch, epochBefore)
        XCTAssertFalse(afterUnload4)
    }

    func testPreparedDirectoryPreparationSynthesizesAtomicTokenizerAndFailsClosedOnCorruptJSON() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloPrepDir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try Data("{\"a\": 0, \"b\": 1}".utf8).write(to: dir.appendingPathComponent("vocab.json"))
        try Data("#version: 0.2\na b\n".utf8).write(to: dir.appendingPathComponent("merges.txt"))
        let configJSON = """
        {
          "added_tokens_decoder": {
            "151644": {"content": "<|im_start|>", "special": true}
          }
        }
        """
        try Data(configJSON.utf8).write(to: dir.appendingPathComponent("tokenizer_config.json"))

        try VocelloQwen3Runtime.prepareModelDirectory(at: dir, repositoryID: "test/repo", modelType: nil)
        let tokURL = dir.appendingPathComponent("tokenizer.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: tokURL.path))
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: tokURL)) as? [String: Any]
        )
        let added = try XCTUnwrap(parsed["added_tokens"] as? [[String: Any]])
        XCTAssertEqual(added.count, 1)
        XCTAssertEqual(added.first?["content"] as? String, "<|im_start|>")

        // Corrupt tokenizer_config.json must fail closed instead of silently writing empty added_tokens.
        try FileManager.default.removeItem(at: tokURL)
        try Data("{not json".utf8).write(to: dir.appendingPathComponent("tokenizer_config.json"))
        XCTAssertThrowsError(try VocelloQwen3Runtime.prepareModelDirectory(at: dir, repositoryID: "test/repo", modelType: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tokURL.path))

        // Non-dictionary vocab.json must fail closed.
        try FileManager.default.removeItem(at: dir.appendingPathComponent("tokenizer_config.json"))
        try Data("[1, 2, 3]".utf8).write(to: dir.appendingPathComponent("vocab.json"))
        XCTAssertThrowsError(try VocelloQwen3Runtime.prepareModelDirectory(at: dir, repositoryID: "test/repo", modelType: nil)) { error in
            XCTAssertEqual(error as? VocelloQwen3PreparedDirectoryError, .invalidVocabJSON)
        }
    }

    func testTokenizerKeepsRankedNumberSignsAndOnlyUpgradesTheLegacyRecipe() throws {
        let vocabulary = Data(####"{"a":0,"b":1,"ab":2,"#":3,"##":4,"###":5,"ba":6}"####.utf8)
        func build(_ merges: String, existing: Data? = nil) throws -> Data? {
            try VocelloQwen3Runtime.tokenizerJSONIfNeeded(
                vocabulary: vocabulary, merges: Data(merges.utf8), configuration: nil, prebuilt: existing
            )
        }
        let full = "# #\na b\n## #\nb a\n"
        let correct = try XCTUnwrap(build(full))
        XCTAssertEqual(try build("#version: 0.2\r\n# #\r\na b\r\n\r\n## #\r\nb a\r\n"), correct)
        XCTAssertNil(try build(full, existing: correct))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: correct) as? [String: Any])
        let table = try XCTUnwrap(parsed["model"] as? [String: Any])
        XCTAssertEqual(table["merges"] as? [String], ["# #", "a b", "## #", "b a"])

        let legacy = try XCTUnwrap(build("a b\nb a\n"))
        XCTAssertEqual(try build(full, existing: legacy), correct)
        var current = try XCTUnwrap(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        var model = try XCTUnwrap(current["model"] as? [String: Any])
        model["merges"] = [["a", "b"], ["b", "a"]]
        current["model"] = model
        XCTAssertEqual(try build(full, existing: JSONSerialization.data(withJSONObject: current)), correct)
        current["normalizer"] = ["type": "NFC"]
        XCTAssertNil(try build(full, existing: JSONSerialization.data(withJSONObject: current)))
        XCTAssertNil(try build(full, existing: build("b a\na b\n")))
        XCTAssertNil(try build(full, existing: build("a b\n")))
        for malformed in ["#", "##  #", "# a", "a b\n# comment\n", "a b\n#version: 0.2"] {
            XCTAssertThrowsError(try build(malformed)) { error in
                XCTAssertEqual(error as? VocelloQwen3PreparedDirectoryError, .invalidMerges)
            }
        }
    }

    func testAudioMarkingConstantsAndImplementationDebugGate() {
        XCTAssertEqual(VocelloQwen3AudioMarking.payload, 0x56C0)
        XCTAssertEqual(VocelloQwen3AudioMarking.frameSampleCount, 320)

        #if !os(iOS)
        XCTAssertNil(
            VocelloQwen3ImplementationDebugGate.value(
                for: "QWENVOICE_REFERENCE_EDGES",
                internalDiagnosticsAvailable: false,
                environment: ["QWENVOICE_DEBUG": "1", "QWENVOICE_REFERENCE_EDGES": "as-given"]
            )
        )
        XCTAssertNil(
            VocelloQwen3ImplementationDebugGate.value(
                for: "QWENVOICE_REFERENCE_EDGES",
                internalDiagnosticsAvailable: true,
                environment: ["QWENVOICE_REFERENCE_EDGES": "as-given"]
            )
        )
        XCTAssertEqual(
            VocelloQwen3ImplementationDebugGate.value(
                for: "QWENVOICE_REFERENCE_EDGES",
                internalDiagnosticsAvailable: true,
                environment: ["QWENVOICE_DEBUG": "1", "QWENVOICE_REFERENCE_EDGES": "as-given"]
            ),
            "as-given"
        )
        #endif
    }
}
