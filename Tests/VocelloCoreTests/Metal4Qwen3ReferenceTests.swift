import CryptoKit
import Foundation
import XCTest
@testable import QwenVoiceCore
import VocelloMetal4Core
import VocelloQwen3Core
import VocelloSharedPolicies

/// Synthetic conditioning and optional local generated-code replay. scripts/qwen3_reference.py checks the recorded
/// values against a dense CPU calculation with the same installed artifacts.
extension Metal4HostIntegrationTests {
    func testMetal4Qwen3ReferenceWithLocalFixture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires a local Qwen3 reference fixture")
        }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let source = root.appendingPathComponent("plan.json")
        let folder = root.appendingPathComponent("native", isDirectory: true)
        let manifest = repository.appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        let catalog = repository.appendingPathComponent("Sources/Resources/qwenvoice_production_model_catalog.json")
        guard env["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled(),
              root.deletingLastPathComponent().path == repository.appendingPathComponent("build/private/qc/qwen3-reference").path,
              source.resolvingSymlinksInPath().path == source.path
        else { throw QwenReferenceFailure.invalidFixture }
        let data = try Data(contentsOf: source)
        let plan = try JSONDecoder().decode(QwenReferencePlan.self, from: data)
        let digest = SHA256.hash(data: try Data(contentsOf: catalog))
        guard plan.schemaVersion == 1, [0, 4, 23, 27].contains(plan.traces.count),
              !FileManager.default.fileExists(atPath: folder.path),
              plan.catalogSHA256 == digest.hexString
        else { throw QwenReferenceFailure.invalidFixture }

        let registry = try ContractBackedModelRegistry(manifestURL: manifest)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let actor = Metal4SpeechEngineActor()
        for mode in GenerationMode.allCases {
            let model = try XCTUnwrap(registry.models.first { $0.mode == mode })
            let directory = root.appendingPathComponent("models", isDirectory: true).appendingPathComponent(model.folder)
            try await actor.observeQwenReference(mode, model: directory, folder: folder, traces: plan.traces)
        }
        guard try Data(contentsOf: source) == data else { throw QwenReferenceFailure.invalidFixture }
        try Data(SHA256.hash(data: data)).write(to: folder.appendingPathComponent("complete.sha256"), options: .withoutOverwriting)
    }
}

private extension SHA256.Digest {
    var hexString: String {
        map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
}

private enum QwenReferenceFailure: Error { case invalidFixture }

private struct QwenReferencePlan: Decodable {
    let schemaVersion: Int
    let catalogSHA256: String
    let traces: [String]
}

private struct QwenReferenceRow: Encodable {
    let prefix: [Float]
    let tail: [[Float]]
    let pad: [Float]
    let steps: [Int]
    let forced: [[Float]]
    let hidden: [[Float]]
    let logits: [[Float]]
    let codes: [[Int32]]

    init(_ prompt: Metal4Qwen3PromptInputs, talker: Metal4TalkerEngine, extended: Bool) throws {
        talker.resetState()
        prefix = prompt.inputEmbeddings
        tail = prompt.trailingTextEmbeddings
        pad = prompt.ttsPadEmbedding
        steps = extended ? [0, 1, 4, 5, 16, 64, 128] : [0, 1]

        // Compare incremental KV state with a CPU full-prefix calculation.
        // The fixed history never depends on the output of either engine.
        let count = extended ? 128 : 1
        var history = [Int32]()
        for i in 0 ..< count {
            let first = 100 + i * 193
            for book in 0 ..< 16 {
                history.append(Int32((first + book) % 2_048))
            }
        }
        let sums = try talker.sumCodecEmbeddings(codes: history, frameCount: count)
        guard sums.count == count * pad.count else { throw QwenReferenceFailure.invalidFixture }
        var inputs = [[Float]]()
        var states = [[Float]]()
        var scores = [[Float]]()
        for step in 0 ... count {
            try Task.checkCancellation()
            var row = prefix
            if step > 0 {
                row = prompt.textEmbedding(forDecodeStep: step)
                guard row.count == pad.count else { throw QwenReferenceFailure.invalidFixture }
                let base = (step - 1) * row.count
                for i in row.indices { row[i] += sums[base + i] }
            }
            let result = try talker.talkerForward(inputEmbeddings: row, seqLen: step == 0 ? prompt.seqLen : 1)
            if steps.contains(step) {
                if step > 0 { inputs.append(row) }
                states.append(result.lastHidden)
                scores.append(result.lastLogits)
            }
        }
        forced = inputs
        hidden = states
        logits = scores

        // Separately check fused generation, all residual heads and GPU feedback.
        talker.resetState()
        let first = try talker.generateFrame(inputEmbeddings: prefix, seqLen: prompt.seqLen, allowsEOS: false)
        let second = try talker.generateFrame(
            nextTextEmbed: prompt.textEmbedding(forDecodeStep: 1), stepIndex: 1, allowsEOS: false
        )
        codes = [first.codes, second.codes]
    }
}

private extension Metal4SpeechEngineActor {
    func observeQwenReference(
        _ mode: GenerationMode, model: URL, folder: URL, traces: [String]
    ) async throws {
        let tokenizer = try await Metal4TokenizerLoader.load(fromModelDirectory: model, cacheDirectory: folder)
        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            try Task.checkCancellation()
            try autoreleasepool {
                let replay = mode == .custom && !traces.isEmpty
                let decoderWeights: Metal4MimiDecoder.WeightPrecision = replay && precision == .fp32
                    ? .fp32
                    : .derivedFP16Cache(directoryURL: folder.appendingPathComponent("mimi"))
                let synth = try Metal4Qwen3Synthesizer(
                    modelDirectory: model, tokenizer: tokenizer,
                    options: .init(
                        kvCachePrecision: precision,
                        mimiDecoderWeightPrecision: decoderWeights,
                        loadSpeakerEncoder: false, loadSpeechTokenizerEncoder: false
                    )
                )
                defer { synth.hibernate() }
                guard synth.talker.configuration.kvCachePrecision == precision,
                      synth.mimiDecoder.weightPrecision == decoderWeights
                else { throw QwenReferenceFailure.invalidFixture }
                let assembler = synth.promptAssembler
                func record(_ name: String, _ prompt: Metal4Qwen3PromptInputs) throws {
                    let suffix = precision == .fp32 ? "fp32" : "fp16"
                    let extended = name == "custom-trailing" || name == "icl"
                    let row = try QwenReferenceRow(prompt, talker: synth.talker, extended: extended)
                    let file = folder.appendingPathComponent("\(name)-\(suffix).json")
                    try JSONEncoder().encode(row).write(to: file, options: .withoutOverwriting)
                }
                // Only fixed symbolic tokens. Synthetic vectors replace the
                // speaker front end and the two reference codec frames.
                let target = "A123"
                switch mode {
                case .custom:
                    try record("custom-dialect", assembler.assembleCustomVoice(
                        text: target, language: "auto", speaker: "eric", instruct: "B"
                    ))
                    try record("custom-trailing", assembler.assembleCustomVoice(
                        text: target, language: "korean", speaker: "sohee", instruct: nil,
                        textConditioningMode: .streamingTrailingText
                    ))
                    if replay {
                        try replayQwenCodes(traces, folder: folder, decoder: synth.mimiDecoder, full: precision == .fp32)
                    }
                case .design:
                    try record("design", assembler.assembleVoiceDesign(
                        text: target, language: "japanese", voiceDescription: "B"
                    ))
                case .clone:
                    let vector = (0 ..< 2_048).map { Float($0 % 17 - 8) / 128 }
                    try record("speaker-only", assembler.assembleVoiceClone(
                        text: target, language: "auto", prompt: .init(speakerEmbedding: vector, iclMode: false)
                    ))
                    try record("icl", assembler.assembleVoiceClone(
                        text: target, language: "english",
                        prompt: .init(
                            speakerEmbedding: vector, refCodes: Array(0 ..< 32), refFrameCount: 2,
                            refText: "B", iclMode: true
                        )
                    ))
                }
            }
        }
    }

    // Never sample new speech. Replay only the verified synthetic histories
    // at their original chunk boundaries with the two decoder weight formats.
    func replayQwenCodes(_ traces: [String], folder: URL, decoder: Metal4MimiDecoder, full: Bool) throws {
        for (i, digest) in traces.enumerated() {
            try Task.checkCancellation()
            let file = folder.deletingLastPathComponent().appendingPathComponent("trace-\(i).json")
            guard file.resolvingSymlinksInPath().path == file.path else { throw QwenReferenceFailure.invalidFixture }
            let data = try Data(contentsOf: file)
            guard SHA256.hash(data: data).hexString == digest
            else { throw QwenReferenceFailure.invalidFixture }
            let trace = try JSONDecoder().decode(SpeechTrace.Trace.self, from: data)
            guard (1 ... 2_048).contains(trace.codes.count),
                  trace.codes.allSatisfy({ $0.count == 16 && $0.allSatisfy { (0 ..< 2_048).contains($0) } }),
                  trace.frameEnds.count <= trace.codes.count, trace.frameEnds.count == trace.decodedCounts.count,
                  trace.decodedCounts.allSatisfy({ $0 > 0 }),
                  trace.frameEnds.last == trace.codes.count,
                  trace.frameEnds.allSatisfy({ (1 ... trace.codes.count).contains($0) }),
                  zip(trace.frameEnds, [0] + trace.frameEnds).map({ ($0.0 - $0.1) * 1_920 }) == trace.decodedCounts
            else { throw QwenReferenceFailure.invalidFixture }
            let samples = try SpeechTrace.replay(trace.codes, through: decoder, ends: trace.frameEnds)
            guard samples.count == trace.codes.count * 1_920, samples.allSatisfy(\.isFinite)
            else { throw QwenReferenceFailure.invalidFixture }
            if !full {
                try SpeechTrace.writePCM(
                    samples, counts: trace.decodedCounts, to: folder.appendingPathComponent("limited-\(i).wav")
                )
            }
            let suffix = full ? "fp32" : "fp16"
            let raw = samples.withBufferPointer { unsafe Data(buffer: $0) }
            try raw.write(to: folder.appendingPathComponent("decoder-\(i)-\(suffix).f32"), options: .withoutOverwriting)
        }
    }
}
