import CryptoKit
import Foundation
import XCTest
@testable import QwenVoiceCore
import VocelloMetal4Core
import VocelloQwen3Core

/// Counterfactual logits only. This fixture has no sampler, decoder or audio output.
extension Metal4HostIntegrationTests {
    func testMetal4TextInfluenceWithLocalFixture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires a local text influence fixture")
        }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let source = root.appendingPathComponent("influence-plan.json")
        let folder = root.appendingPathComponent("native", isDirectory: true)
        guard env["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled(),
              root.deletingLastPathComponent().path == repository.appendingPathComponent("build/private/qc/multimodal").path,
              source.resolvingSymlinksInPath().path == source.path
        else { throw SpeechTrace.Failure.invalidFixture }
        let data = try Data(contentsOf: source)
        let plan = try JSONDecoder().decode(TextInfluence.Plan.self, from: data)
        guard plan.schemaVersion == 1, plan.takes.count == (plan.language == "korean" ? 9 : 18),
              ["korean", "japanese"].contains(plan.language)
        else { throw SpeechTrace.Failure.invalidFixture }
        let registry = try ContractBackedModelRegistry(
            manifestURL: repository.appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        )
        let model = try XCTUnwrap(registry.models.first { $0.mode == .custom })
        let directory = root.appendingPathComponent("models", isDirectory: true).appendingPathComponent(model.folder)
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        try await Metal4SpeechEngineActor().observeInfluence(plan, root: root, folder: folder, model: directory)
        guard try Data(contentsOf: source) == data else { throw SpeechTrace.Failure.invalidFixture }
        try Data(SHA256.hash(data: data)).write(to: folder.appendingPathComponent("complete.sha256"), options: .withoutOverwriting)
    }

    func testTextInfluenceDistributionsIncludeEOSOnceAndIgnoreReservedLogits() throws {
        let first = try TextInfluence.Distribution([0, 0, 88, 0], size: 2, eos: 3)
        let second = try TextInfluence.Distribution([0, log(2), 0, 88], size: 3, eos: 2)
        let change = first.compare(second, observed: 1)
        XCTAssertEqual(change.variation, 1.0 / 6, accuracy: 0.000001)
        XCTAssertEqual(change.logRatio, log(2.0 / 3), accuracy: 0.000001)
        XCTAssertEqual(first.compare(first, observed: 0).variation, 0)
        XCTAssertThrowsError(try TextInfluence.Distribution([0, .nan], size: 2, eos: 1))
        XCTAssertThrowsError(try TextInfluence.Distribution([0, 0], size: 2, eos: 2))
    }

    func testTextInfluencePreservesTargetEdgesAndTheCodecAndEndRows() throws {
        for trailing in [true, false] {
            let target = Array(1 ... 7).map { [Float($0), Float(-$0)] }
            let prefix: [Float] = [20, 30]
            let end: [Float] = [12, 13, 14, 15]
            let original = Metal4Qwen3PromptInputs(
                inputEmbeddings: prefix + (trailing ? target[0] : target.flatMap { $0 } + end),
                seqLen: trailing ? 2 : 10, trailingTextEmbeddings: trailing ? Array(target.dropFirst()) + [[8, 9]] : [[8, 9]],
                ttsPadEmbedding: [10, 11], refCodes: nil, refFrameCount: 0, targetTokenCount: 7, prefixCacheHit: false
            )
            let edited = try TextInfluence.reversed(original, range: 1 ..< 4, trailing: trailing)
            let expected = [target[0], target[3], target[2], target[1]] + Array(target.suffix(3))
            XCTAssertEqual(edited.inputEmbeddings, prefix + (trailing ? target[0] : expected.flatMap { $0 } + end))
            XCTAssertEqual(edited.trailingTextEmbeddings, trailing ? Array(expected.dropFirst()) + [[8, 9]] : [[8, 9]])
            XCTAssertEqual(edited.ttsPadEmbedding, original.ttsPadEmbedding)
            XCTAssertThrowsError(try TextInfluence.reversed(original, range: 0 ..< 3, trailing: trailing))
            XCTAssertThrowsError(try TextInfluence.reversed(original, range: 4 ..< 7, trailing: trailing))
        }
    }
}

private enum TextInfluence {
    struct Plan: Decodable, Sendable {
        struct Item: Decodable, Sendable {
            let sourceIndex: Int
            let traceSHA256: String
            let sentences: [String]
            let speaker: String
        }
        let schemaVersion: Int
        let language: String
        let takes: [Item]
    }

    struct Distribution {
        let logProbabilities: [Double]
        let probabilities: [Double]

        init(_ logits: [Float], size: Int, eos: Int) throws {
            guard size > 0, logits.count >= size, logits.indices.contains(eos),
                  logits.allSatisfy(\.isFinite) else { throw SpeechTrace.Failure.invalidReplay }
            var values = logits.prefix(size).map(Double.init)
            if eos >= size { values.append(Double(logits[eos])) }
            guard let top = values.max() else { throw SpeechTrace.Failure.invalidReplay }
            let total = log(values.reduce(0) { $0 + exp($1 - top) })
            logProbabilities = values.map { ($0 - top) - total }
            probabilities = logProbabilities.map { exp($0) }
        }

        func compare(_ altered: Self, observed: Int) -> (variation: Double, logRatio: Double) {
            let variation = zip(probabilities, altered.probabilities).reduce(0) { $0 + abs($1.0 - $1.1) } * 0.5
            return (variation, logProbabilities[observed] - altered.logProbabilities[observed])
        }
    }

    /// Reverse only the interior target rows. Keep prefix, speaker, all codec inputs,
    /// sentence edges, text EOS and every position unchanged.
    static func reversed(
        _ prompt: Metal4Qwen3PromptInputs, range: Range<Int>, trailing: Bool
    ) throws -> Metal4Qwen3PromptInputs {
        let width = prompt.ttsPadEmbedding.count
        guard width > 0, prompt.seqLen > 0, prompt.inputEmbeddings.count == width * prompt.seqLen,
              range.lowerBound >= 1, range.upperBound < prompt.targetTokenCount, range.count >= 2
        else { throw SpeechTrace.Failure.invalidFixture }
        var input = prompt.inputEmbeddings
        var rows = prompt.trailingTextEmbeddings
        if trailing {
            guard rows.count == prompt.targetTokenCount else { throw SpeechTrace.Failure.invalidFixture }
            for (source, destination) in zip(range, range.reversed()) {
                rows[destination - 1] = prompt.trailingTextEmbeddings[source - 1]
            }
        } else {
            let start = prompt.seqLen - prompt.targetTokenCount - 2
            guard start > 0 else { throw SpeechTrace.Failure.invalidFixture }
            for (source, destination) in zip(range, range.reversed()) {
                let from = (start + source) * width
                let to = (start + destination) * width
                for i in 0 ..< width { input[to + i] = prompt.inputEmbeddings[from + i] }
            }
        }
        guard rows != prompt.trailingTextEmbeddings || input != prompt.inputEmbeddings else {
            throw SpeechTrace.Failure.invalidFixture
        }
        return Metal4Qwen3PromptInputs(
            inputEmbeddings: input, seqLen: prompt.seqLen, trailingTextEmbeddings: rows,
            ttsPadEmbedding: prompt.ttsPadEmbedding, refCodes: nil, refFrameCount: 0,
            targetTokenCount: prompt.targetTokenCount, prefixCacheHit: prompt.prefixCacheHit
        )
    }

    struct Contrast: Encodable {
        let startToken: Int
        let endToken: Int
        let variation: [Double]
        let logRatio: [Double]
    }

    struct Result: Encodable {
        let traceSHA256: String
        let repeatedLogits: Bool
        let contrasts: [Contrast]
    }

    static func ranges(
        _ item: Plan.Item, using tokenizer: Metal4TokenizerLoader.Loaded,
        trace: SpeechTrace.Trace
    ) throws -> [Range<Int>] {
        let text = item.sentences.joined()
        let ids = tokenizer.encode(text: text)
        let chat = tokenizer.encode(text: "<|im_start|>assistant\n\(text)<|im_end|>\n<|im_start|>assistant\n")
        guard text.utf8.elementsEqual(Metal4Qwen3ChatTemplateText.preparedForTemplate(text).utf8),
              ids.count == trace.targetTokens, chat.count == ids.count + 8,
              chat.dropFirst(3).dropLast(5).elementsEqual(ids), SpeechTrace.digest(chat) == trace.tokenDigest
        else { throw SpeechTrace.Failure.invalidFixture }
        var prefix = "", offset = 0
        return try item.sentences.map { part in
            prefix += part
            let current = tokenizer.encode(text: prefix)
            guard ids.starts(with: current), current.count >= offset + 4 else { throw SpeechTrace.Failure.invalidFixture }
            let range = (offset + 1) ..< (current.count - 1)
            offset = current.count
            return range
        }
    }

    static func run(
        _ item: Plan.Item, trace: SpeechTrace.Trace, prompt: Metal4Qwen3PromptInputs, ranges: [Range<Int>],
        trailing: Bool, talker: Metal4TalkerEngine
    ) throws -> Result {
        let size = talker.configuration.codecVocabSize
        let eos = talker.configuration.codecEosTokenId
        let codes = trace.codes
        guard trace.index == item.sourceIndex, trace.finish == "end_of_sequence",
              (1 ... 2048).contains(codes.count), codes.allSatisfy({
                  $0.count == 16 && $0.allSatisfy { $0 >= 0 && Int($0) < size && Int($0) < 2048 }
              }), prompt.targetTokenCount == trace.targetTokens, prompt.seqLen == trace.promptRows,
              (trailing ? prompt.trailingTextEmbeddings.count + 1 : nil) == trace.firstPadStep,
              SpeechTrace.digest(prompt.inputEmbeddings) == trace.prefillDigest,
              SpeechTrace.digest(prompt.trailingTextEmbeddings.flatMap { $0 }) == trace.trailingDigest
        else { throw SpeechTrace.Failure.invalidFixture }

        // A fresh cache for every pass. Require both the historical teacher replay
        // and every raw logit of an independent null pass before perturbing text.
        var digests: [Data] = []
        var baseline: [Distribution] = []
        let (first, stats) = try SpeechTrace.teacher(codes, prompt: prompt, talker: talker, window: nil) { step, logits, _ in
            digests.append(SpeechTrace.digest(logits))
            if step < codes.count { baseline.append(try Distribution(logits, size: size, eos: eos)) }
        }
        guard first == trace.stepZeroLogits, stats == trace.teacherForced, baseline.count == codes.count,
              digests.count == codes.count + 1 else { throw SpeechTrace.Failure.invalidReplay }
        _ = try SpeechTrace.teacher(codes, prompt: prompt, talker: talker, window: nil) { step, logits, _ in
            guard SpeechTrace.digest(logits) == digests[step] else { throw SpeechTrace.Failure.invalidReplay }
        }

        let contrasts = try ranges.map { range in
            let altered = try reversed(prompt, range: range, trailing: trailing)
            var variation: [Double] = [], logRatio: [Double] = []
            _ = try SpeechTrace.teacher(codes, prompt: altered, talker: talker, window: nil) { step, logits, _ in
                guard step < codes.count else { return }
                if trailing && step < range.lowerBound {
                    guard SpeechTrace.digest(logits) == digests[step] else { throw SpeechTrace.Failure.invalidReplay }
                }
                let value = try Distribution(logits, size: size, eos: eos)
                let diff = baseline[step].compare(value, observed: Int(codes[step][0]))
                variation.append(diff.variation)
                logRatio.append(diff.logRatio)
            }
            return Contrast(startToken: range.lowerBound, endToken: range.upperBound, variation: variation, logRatio: logRatio)
        }
        return Result(traceSHA256: item.traceSHA256, repeatedLogits: true, contrasts: contrasts)
    }
}

private extension Metal4SpeechEngineActor {
    func observeInfluence(_ plan: TextInfluence.Plan, root: URL, folder: URL, model: URL) async throws {
        let tokenizer = try await Metal4TokenizerLoader.load(fromModelDirectory: model, cacheDirectory: folder)
        let synth = try Metal4Qwen3Synthesizer(
            modelDirectory: model, tokenizer: tokenizer,
            options: .init(
                mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: folder.appendingPathComponent("mimi")),
                loadSpeakerEncoder: false, loadSpeechTokenizerEncoder: false
            )
        )
        defer { synth.hibernate() }
        guard NativeMemoryPolicyResolver.resolvedTalkerKVGeneratedWindow() == nil else {
            throw SpeechTrace.Failure.invalidFixture
        }
        let trailing = plan.language == "korean"
        var receipt = Data()
        for (index, item) in plan.takes.enumerated() {
            try Task.checkCancellation()
            let path = root.appendingPathComponent("source-\(index).json")
            let text = item.sentences.joined()
            guard path.resolvingSymlinksInPath().path == path.path, !item.speaker.isEmpty,
                  (1 ... 16).contains(item.sentences.count), (1 ... 2048).contains(text.utf8.count)
            else { throw SpeechTrace.Failure.invalidFixture }
            let data = try Data(contentsOf: path)
            let digest = SHA256.hash(data: data).map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
            guard digest == item.traceSHA256 else {
                throw SpeechTrace.Failure.invalidFixture
            }
            let trace = try JSONDecoder().decode(SpeechTrace.Trace.self, from: data)
            let ranges = try TextInfluence.ranges(item, using: tokenizer, trace: trace)
            let prompt = try synth.promptAssembler.assembleCustomVoice(
                text: text, language: plan.language, speaker: item.speaker, instruct: nil,
                textConditioningMode: trailing ? .streamingTrailingText : .fullTextNonStreaming
            )
            let result = try TextInfluence.run(
                item, trace: trace, prompt: prompt, ranges: ranges, trailing: trailing, talker: synth.talker
            )
            let encoded = try JSONEncoder().encode(result)
            try encoded.write(to: folder.appendingPathComponent("contrast-\(index).json"), options: .withoutOverwriting)
            receipt.append(contentsOf: SHA256.hash(data: encoded))
        }
        try receipt.write(to: folder.appendingPathComponent("results.sha256"), options: .withoutOverwriting)
    }
}
