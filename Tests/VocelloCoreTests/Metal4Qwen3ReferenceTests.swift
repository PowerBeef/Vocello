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
    func testMandarinHistoryRequiresOneFourSeedSingleTakeFixture() {
        func take(_ seed: UInt64, _ language: String = "chinese", long: Bool = false,
                  speaker: String = "fixture", text: String = "test", streaming: Bool = true) -> SpeechTrace.Input {
            .init(text: text, language: language, speaker: speaker, seed: seed, streaming: streaming, longForm: long)
        }
        func supports(_ takes: [SpeechTrace.Input], sources: Int = 1, trial: Bool? = nil) -> Bool {
            QwenReferencePlan.supportsHistory(
                .init(schemaVersion: 1, takes: takes, sibilanceTrial: trial), sources: sources
            )
        }
        let first = [take(1), take(2), take(3)]
        let valid = first + [take(4)]
        XCTAssertTrue(supports(valid))
        XCTAssertFalse(supports(valid, sources: 2))
        XCTAssertFalse(supports(valid, trial: true))
        let trial = SpeechTrace.DrawTrial(
            step: 11, original: 1, controlDigest: Data(repeating: 0, count: 32),
            alternatives: [.init(code: 2, key: 5)]
        )
        XCTAssertFalse(QwenReferencePlan.supportsHistory(
            .init(schemaVersion: 1, takes: valid, sibilanceTrial: nil, drawTrial: trial), sources: 1
        ))
        XCTAssertFalse(supports(first))
        for other in [take(1), take(4, "japanese"), take(4, long: true),
                      take(4, speaker: "other"), take(4, text: "other"), take(4, streaming: false)] {
            XCTAssertFalse(supports(first + [other]))
        }
        let previous = [take(1, "korean", long: true)] + Array(repeating: take(2, "japanese"), count: 22)
        XCTAssertTrue(supports(previous, sources: 2))
    }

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
              plan.catalogSHA256 == digest.hexString,
              plan.decoderContext != true || (plan.history == nil && !plan.traces.isEmpty),
              plan.predictorHistory != true || plan.history != nil
        else { throw QwenReferenceFailure.invalidFixture }

        let registry = try ContractBackedModelRegistry(manifestURL: manifest)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let actor = Metal4SpeechEngineActor()
        let inputs = try plan.historyInputs(in: repository)
        for mode in GenerationMode.allCases {
            let model = try XCTUnwrap(registry.models.first { $0.mode == mode })
            let directory = root.appendingPathComponent("models", isDirectory: true).appendingPathComponent(model.folder)
            try await actor.observeQwenReference(
                mode, model: directory, folder: folder, plan: plan, inputs: inputs
            )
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
    struct Source: Decodable {
        let session: String
        let planSHA256: String
    }

    let schemaVersion: Int
    let catalogSHA256: String
    let traces: [String]
    let history: [Source]?
    let decoderContext: Bool?
    let predictorHistory: Bool?

    static func supportsHistory(_ plan: SpeechTrace.Plan, sources: Int) -> Bool {
        let takes = plan.takes
        guard plan.schemaVersion == 1, plan.drawTrial == nil, plan.sibilanceTrial != true,
              [4, 23].contains(takes.count), takes.allSatisfy({
            $0.hasSupportedContext && !$0.speaker.isEmpty && !$0.text.isEmpty && $0.text.utf8.count <= 2_048
        }) else { return false }
        guard let control = takes.first(where: { $0.language == "chinese" }) else { return true }
        // The Mandarin comparison changes only the seed. Never mix its traces
        // with the Japanese and Korean studies or with a waveform trial.
        return sources == 1 && takes.count == 4 && Set(takes.map(\.seed)).count == 4
            && takes.allSatisfy {
                $0.language == control.language && $0.speaker == control.speaker
                    && $0.text.utf8.elementsEqual(control.text.utf8) && $0.streaming == control.streaming
            }
    }

    func historyInputs(in repository: URL) throws -> [SpeechTrace.Input] {
        guard let history else { return [] }
        guard (1 ... 2).contains(history.count) else { throw QwenReferenceFailure.invalidFixture }
        let parent = repository.appendingPathComponent("build/private/qc/multimodal")
        var inputs = [SpeechTrace.Input]()
        for source in history {
            let url = parent.appendingPathComponent(source.session).appendingPathComponent("speech-plan.json")
            guard !source.session.isEmpty, !source.session.contains("/"), !source.session.contains("."),
                  url.resolvingSymlinksInPath().path == url.path
            else { throw QwenReferenceFailure.invalidFixture }
            let data = try Data(contentsOf: url)
            guard SHA256.hash(data: data).hexString == source.planSHA256 else { throw QwenReferenceFailure.invalidFixture }
            let plan = try JSONDecoder().decode(SpeechTrace.Plan.self, from: data)
            guard Self.supportsHistory(plan, sources: history.count)
            else { throw QwenReferenceFailure.invalidFixture }
            inputs.append(contentsOf: plan.takes)
        }
        guard inputs.count == traces.count else { throw QwenReferenceFailure.invalidFixture }
        return inputs
    }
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

// Only the optional predictor check retains hidden rows, never the EOS row.
// Release one model before opening the next. No separate device, raw prompts
// or hidden-state files are needed for the two-by-two comparison.
private struct QwenPredictionHistory {
    let index: Int
    let precision: Metal4TalkerEngine.KVCachePrecision
    let seed: UInt64
    let codes: [[Int32]]
    let hidden: [[Float]]
}

private extension Metal4SpeechEngineActor {
    func observeQwenReference(
        _ mode: GenerationMode, model: URL, folder: URL, plan: QwenReferencePlan, inputs: [SpeechTrace.Input]
    ) async throws {
        var histories = [QwenPredictionHistory]()
        let tokenizer = try await Metal4TokenizerLoader.load(fromModelDirectory: model, cacheDirectory: folder)
        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            try Task.checkCancellation()
            try autoreleasepool {
                let replay = mode == .custom && !plan.traces.isEmpty
                let compareContext = plan.decoderContext == true
                let window: Int? = replay && compareContext && precision == .fp16 ? 72 : nil
                let sourceDecoder = replay && inputs.isEmpty && (compareContext || precision == .fp32)
                let decoderWeights: Metal4MimiDecoder.WeightPrecision = sourceDecoder
                    ? .fp32
                    : .derivedFP16Cache(directoryURL: folder.appendingPathComponent("mimi"))
                let synth = try Metal4Qwen3Synthesizer(
                    modelDirectory: model, tokenizer: tokenizer,
                    options: .init(
                        kvCachePrecision: precision, mimiDecoderSlidingWindow: window,
                        mimiDecoderWeightPrecision: decoderWeights,
                        loadSpeakerEncoder: false, loadSpeechTokenizerEncoder: false
                    )
                )
                defer { synth.hibernate() }
                guard synth.talker.configuration.kvCachePrecision == precision,
                      synth.mimiDecoder.weightPrecision == decoderWeights,
                      synth.mimiDecoder.configuration.slidingWindow == window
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
                        try replayQwenCodes(
                            plan, inputs: inputs, tokenizer: tokenizer, folder: folder, synth: synth, histories: &histories
                        )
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
        if mode == .custom, plan.predictorHistory == true {
            guard !plan.traces.isEmpty, histories.count == 2 * plan.traces.count
            else { throw QwenReferenceFailure.invalidFixture }
            try checkResiduals(histories, model: model, folder: folder)
        }
    }

    // Force identical histories through either the Talker or decoder. Never draw new speech.
    func replayQwenCodes(
        _ plan: QwenReferencePlan, inputs: [SpeechTrace.Input], tokenizer: Metal4TokenizerLoader.Loaded,
        folder: URL, synth: Metal4Qwen3Synthesizer, histories: inout [QwenPredictionHistory]
    ) throws {
        let full = synth.talker.configuration.kvCachePrecision == .fp32
        for (i, digest) in plan.traces.enumerated() {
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
            if plan.decoderContext == true {
                try recordQwenContext(trace, index: i, folder: folder, decoder: synth.mimiDecoder)
                continue
            }
            if !inputs.isEmpty {
                if let history = try recordQwenHistory(
                    trace, index: i, input: inputs[i], tokenizer: tokenizer, folder: folder,
                    synth: synth, checkPredictor: plan.predictorHistory == true
                ) { histories.append(history) }
                continue
            }
            let samples = try SpeechTrace.replay(trace.codes, through: synth.mimiDecoder, ends: trace.frameEnds)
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

    // Use identical 25-group calls on both paths. Only the history policy varies.
    // The raw decoder weights are FP32 throughout, independent of Talker KV.
    func recordQwenContext(
        _ trace: SpeechTrace.Trace, index: Int, folder: URL, decoder: Metal4MimiDecoder
    ) throws {
        let full = decoder.configuration.slidingWindow == nil
        let tag = full ? "full" : "window72"
        let count = trace.codes.count
        func fixedBlocks(_ codes: [[Int32]]) throws -> [Float] {
            let ends = Array(stride(from: 25, to: codes.count, by: 25)) + [codes.count]
            return try SpeechTrace.replay(codes, through: decoder, ends: ends)
        }
        func save(_ samples: [Float], _ label: String, expected: Int) throws {
            guard samples.count == expected * 1_920, samples.allSatisfy(\.isFinite)
            else { throw QwenReferenceFailure.invalidFixture }
            let url = folder.appendingPathComponent("context-\(index)-\(label).f32")
            let data = samples.withBufferPointer { unsafe Data(buffer: $0) }
            try data.write(to: url, options: .withoutOverwriting)
            try Data(SHA256.hash(data: data)).write(to: url.appendingPathExtension("sha256"), options: .withoutOverwriting)
        }
        let continuous = try fixedBlocks(trace.codes)
        try save(continuous, tag, expected: count)
        if full {
            let original = try SpeechTrace.replay(trace.codes, through: decoder, ends: trace.frameEnds)
            try save(original, "original", expected: count)
        }

        // The first 300 groups are shared by construction. Save only the new suffix.
        if count > 300 {
            var suffix = [Float]()
            for boundary in stride(from: 300, to: count, by: 300) {
                let end = min(count, boundary + 300)
                let context = Array(trace.codes[(boundary - 25) ..< end])
                let block = try fixedBlocks(context)
                guard block.count == context.count * 1_920 else { throw QwenReferenceFailure.invalidFixture }
                suffix.append(contentsOf: block.dropFirst(25 * 1_920))
            }
            try save(suffix, tag + "-restart", expected: count - 300)
        }
        // After any partition or restart, repeating the control must reproduce its raw bytes.
        let repeated = try fixedBlocks(trace.codes)
        guard continuous.count == repeated.count,
              zip(continuous, repeated).allSatisfy({ $0.0.bitPattern == $0.1.bitPattern })
        else { throw QwenReferenceFailure.invalidFixture }
    }

    func checkResiduals(
        _ histories: [QwenPredictionHistory], model: URL, folder: URL
    ) throws {
        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            try Task.checkCancellation()
            try autoreleasepool {
                let engine = try Metal4TalkerEngine(
                    weightsURL: model.appendingPathComponent("model.safetensors"), runtime: Metal4Runtime(),
                    kvCachePrecision: precision
                )
                defer { engine.hibernate() }
                guard engine.configuration.kvCachePrecision == precision,
                      engine.configuration.hiddenSize == 2_048
                else { throw QwenReferenceFailure.invalidFixture }
                // Allocate persistent scratch once. Predictor calls take explicit
                // hidden states and begin their own within-group history.
                _ = try engine.talkerForward(inputEmbeddings: [Float](repeating: 0, count: 2_048), seqLen: 1)
                for caseRow in histories {
                    let sampling = Metal4TalkerEngine.SamplingConfig(seed: caseRow.seed &+ 0x9E37_79B9_7F4A_7C15)
                    var results = [[Int32]]()
                    for (step, codes) in caseRow.codes.enumerated() {
                        try Task.checkCancellation()
                        let residuals = try engine.runCodePredictor(
                            talkerHidden: caseRow.hidden[step], code0: codes[0], sampling: sampling, stepIndex: step
                        )
                        guard residuals.count == 15,
                              precision != .fp16 || caseRow.precision != .fp16 || residuals.elementsEqual(codes.dropFirst())
                        else { throw QwenReferenceFailure.invalidFixture }
                        results.append(residuals)
                    }
                    let input = caseRow.precision == .fp32 ? "fp32" : "fp16"
                    let predictor = precision == .fp32 ? "fp32" : "fp16"
                    let file = folder.appendingPathComponent("predictor-\(caseRow.index)-\(input)-\(predictor).json")
                    let data = try JSONEncoder().encode(results)
                    try data.write(to: file, options: .withoutOverwriting)
                    try Data(SHA256.hash(data: data)).write(
                        to: file.appendingPathExtension("sha256"), options: .withoutOverwriting
                    )
                }
            }
        }
    }

    func recordQwenHistory(
        _ trace: SpeechTrace.Trace, index: Int, input: SpeechTrace.Input,
        tokenizer: Metal4TokenizerLoader.Loaded, folder: URL, synth: Metal4Qwen3Synthesizer, checkPredictor: Bool
    ) throws -> QwenPredictionHistory? {
        let text = Metal4Qwen3ChatTemplateText.preparedForTemplate(input.text)
        let ids = tokenizer.encode(text: "<|im_start|>assistant\n\(text)<|im_end|>\n<|im_start|>assistant\n")
        let prompt = try synth.promptAssembler.assembleCustomVoice(
            text: input.text, language: input.language, speaker: input.speaker, instruct: nil,
            textConditioningMode: input.longForm ? .streamingTrailingText : .fullTextNonStreaming
        )
        guard ids.count == trace.targetTokens + 8, ids.count == trace.chatTokens,
              SpeechTrace.digest(ids) == trace.tokenDigest, prompt.seqLen == trace.promptRows,
              prompt.targetTokenCount == trace.targetTokens,
              (input.longForm ? prompt.trailingTextEmbeddings.count + 1 : nil) == trace.firstPadStep,
              SpeechTrace.digest(prompt.inputEmbeddings) == trace.prefillDigest,
              SpeechTrace.digest(prompt.trailingTextEmbeddings.flatMap { $0 }) == trace.trailingDigest
        else { throw QwenReferenceFailure.invalidFixture }
        let full = synth.talker.configuration.kvCachePrecision == .fp32
        var states = [[Float]]()
        var raw = Data(capacity: (trace.codes.count + 1) * 3_072 * 4)
        let (first, stats) = try SpeechTrace.teacher(trace.codes, prompt: prompt, talker: synth.talker, window: nil) {
            step, logits, hidden in
            if checkPredictor && step < trace.codes.count { states.append(hidden) }
            guard step * 3_072 * 4 == raw.count, logits.count == 3_072 else { throw QwenReferenceFailure.invalidFixture }
            logits.withBufferPointer { unsafe raw.append(Data(buffer: $0)) }
        }
        guard stats.count == trace.codes.count + 1,
              full || (first == trace.stepZeroLogits && stats == trace.teacherForced)
        else { throw QwenReferenceFailure.invalidFixture }
        let suffix = full ? "fp32" : "fp16"
        let file = folder.appendingPathComponent("talker-\(index)-\(suffix).f32")
        try raw.write(to: file, options: .withoutOverwriting)
        try Data(SHA256.hash(data: raw)).write(to: file.appendingPathExtension("sha256"), options: .withoutOverwriting)
        guard checkPredictor else { return nil }
        guard states.count == trace.codes.count else { throw QwenReferenceFailure.invalidFixture }
        return QwenPredictionHistory(
            index: index, precision: synth.talker.configuration.kvCachePrecision, seed: input.seed,
            codes: trace.codes, hidden: states
        )
    }
}
