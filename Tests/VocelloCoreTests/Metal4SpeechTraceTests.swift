import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import QwenVoiceCore
import VocelloMetal4Core
import VocelloQwen3Core
import VocelloSharedPolicies

extension Metal4HostIntegrationTests {
    func testMetal4SpeechTraceWithLocalFixture() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VOCELLO_TEST_BENCH_FIXTURE"] else {
            throw XCTSkip("Requires an isolated, lead-only local speech fixture")
        }
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        let root = URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        let privateRoot = repository.appendingPathComponent("build/private/qc/multimodal", isDirectory: true)
        let source = root.appendingPathComponent("speech-plan.json")
        let folder = root.appendingPathComponent("native", isDirectory: true)
        guard env["QVOICE_LEAD_ONLY"] == "1", RuntimeDebugGate.isEnabled(),
              root.deletingLastPathComponent().standardizedFileURL.path == privateRoot.standardizedFileURL.path,
              source.resolvingSymlinksInPath().path == source.path,
              !FileManager.default.fileExists(atPath: folder.path)
        else { return XCTFail("Use a new private speech trace fixture and the isolated model lane") }
        let data = try Data(contentsOf: source)
        let plan = try JSONDecoder().decode(SpeechTrace.Plan.self, from: data)
        guard plan.supportsCapture else { throw SpeechTrace.Failure.invalidFixture }
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
        )
        let registry = try ContractBackedModelRegistry(
            manifestURL: repository.appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
        )
        let model = try XCTUnwrap(registry.models.first { $0.mode == plan.mode })
        let descriptor = ModelAssetDescriptor(model: model, version: model.artifactVersion, artifacts: [])
        let directory = root.appendingPathComponent("models", isDirectory: true)
            .appendingPathComponent(model.folder, isDirectory: true)
        let languages: [String: String] = Dictionary(
            registry.allSpeakers.compactMap { speaker -> (String, String)? in
                guard let language = speaker.nativeLanguage else { return nil }
                return (speaker.id.lowercased(), language)
            }, uniquingKeysWith: { first, _ in first }
        )
        try await Metal4SpeechEngineActor().observeSpeech(
            plan, descriptor: descriptor, languages: languages, model: directory, folder: folder
        )
        guard try Data(contentsOf: source) == data else { throw SpeechTrace.Failure.invalidFixture }
        try Data(SHA256.hash(data: data)).write(to: folder.appendingPathComponent("complete.sha256"), options: .withoutOverwriting)
    }

    func testSpeechTraceDrawTrialRequiresBoundControlAndOneTalkerStep() {
        let control: [[Int32]] = [[1], [2], [3]]
        let digest = SpeechTrace.digest(control.flatMap { $0 })
        let input = SpeechTrace.Input(
            text: "fixture", language: "chinese", speaker: "fixture", seed: 1, streaming: true, longForm: false
        )
        typealias Trial = SpeechTrace.DrawTrial
        let other = Trial.Alternative(code: 4, key: 2)
        func plan(_ alternatives: [Trial.Alternative], version: Int = 2, waveform: Bool = false) -> SpeechTrace.Plan {
            .init(
                schemaVersion: version, takes: [input], sibilanceTrial: waveform,
                drawTrial: Trial(step: 2, original: 3, controlDigest: digest, alternatives: alternatives)
            )
        }
        XCTAssertTrue(plan([other]).supportsTrial)
        XCTAssertFalse(plan([other], version: 1).supportsTrial)
        XCTAssertFalse(plan([other], waveform: true).supportsTrial)
        XCTAssertFalse(plan([]).supportsTrial)
        XCTAssertFalse(plan([other, other]).supportsTrial)
        XCTAssertFalse(plan([.init(code: 3, key: 2)]).supportsTrial)
        XCTAssertFalse(plan([.init(code: 4, key: 1)]).supportsTrial)
        XCTAssertFalse(plan([.init(code: 2_048, key: 2)]).supportsTrial)
        let trial = Trial(step: 2, original: 3, controlDigest: digest, alternatives: [other])
        XCTAssertTrue(trial.matches(control))
        XCTAssertFalse(trial.matches([[0], [2], [3]]))
        XCTAssertFalse(trial.matches([[1], [2]]))
        let base = Metal4TalkerEngine.SamplingConfig(repetitionPenalty: 1.05, seed: input.seed)
        XCTAssertEqual(trial.sampling(at: 1, original: base, alternative: other), base)
        XCTAssertEqual(trial.sampling(at: 2, original: base, alternative: other),
                       .init(repetitionPenalty: 1.05, seed: other.key))
        XCTAssertEqual(trial.sampling(at: 3, original: base, alternative: other), base)
    }

    func testKoreanContinuationBindsOnlyTheLastTwoLongFormGroups() throws {
        typealias Trial = SpeechTrace.DrawTrial
        let codes = (1 ... 4).map { [Int32](repeating: Int32($0), count: 16) }
        let digest = SpeechTrace.digest(codes.flatMap { $0 })
        func plan(
            step: Int = 3, distance: Int? = 1, version: Int = 4, language: String = "korean",
            streaming: Bool = true, longForm: Bool = true, waveform: Bool = false, copies: Int = 1
        ) -> SpeechTrace.Plan {
            let input = SpeechTrace.Input(
                text: "fixture", language: language, speaker: "fixture", seed: 1,
                streaming: streaming, longForm: longForm
            )
            let trial = Trial(
                step: step, original: codes.indices.contains(step) ? codes[step][0] : 1, controlDigest: digest,
                alternatives: [.init(code: 8, key: 2)], terminalDistance: distance
            )
            return .init(
                schemaVersion: version, takes: Array(repeating: input, count: copies),
                sibilanceTrial: waveform, drawTrial: trial
            )
        }
        for valid in [plan(), plan(step: 2, distance: 2)] {
            XCTAssertTrue(valid.supportsCapture)
            let trial = try XCTUnwrap(valid.drawTrial)
            XCTAssertTrue(trial.matches(codes))
            var changed = codes
            changed[0][15] += 1
            XCTAssertFalse(trial.matches(changed))
        }
        for invalid in [
            plan(distance: nil), plan(distance: 0), plan(distance: 3), plan(version: 2),
            plan(language: "chinese", longForm: false), plan(version: 2, language: "chinese", longForm: false),
            plan(streaming: false), plan(longForm: false), plan(waveform: true), plan(copies: 2)
        ] {
            XCTAssertFalse(invalid.supportsCapture)
        }
        XCTAssertFalse(try XCTUnwrap(plan(step: 2, distance: 1).drawTrial).matches(codes))
        XCTAssertFalse(try XCTUnwrap(plan(step: 3, distance: 2).drawTrial).matches(codes))
        // The stop decision itself needs a slot inside the generation budget.
        for distance in 1 ... 2 {
            XCTAssertTrue(plan(step: 2_047 - distance, distance: distance).supportsCapture)
            XCTAssertFalse(plan(step: 2_048 - distance, distance: distance).supportsCapture)
        }
    }

    func testDesignTraceRequiresMatchedKoreanPairsAndSeparateSchema() {
        func take(_ seed: UInt64, _ brief: String?, language: String = "korean", text: String = "fixture",
                  speaker: String = "", streaming: Bool = true, long: Bool = false) -> SpeechTrace.Input {
            .init(text: text, language: language, speaker: speaker, seed: seed,
                  streaming: streaming, longForm: long, designBrief: brief)
        }
        let prefix = [take(1, "a"), take(1, "b"), take(2, "a"), take(2, "b"), take(3, "a")]
        func plan(_ last: SpeechTrace.Input, version: Int = 3, trial: Bool = false) -> SpeechTrace.Plan {
            .init(schemaVersion: version, takes: prefix + [last], sibilanceTrial: trial)
        }
        let last = take(3, "b")
        XCTAssertTrue(plan(last).supportsCapture)
        XCTAssertEqual(plan(last).mode, .design)
        XCTAssertEqual(last.payload, .design(voiceDescription: "b", deliveryStyle: nil))
        XCTAssertFalse(last.hasSupportedContext)
        let duplicates = (1 ... 3).flatMap { seed in
            [take(UInt64(seed), "a"), take(UInt64(seed), " a ")]
        }
        XCTAssertFalse(SpeechTrace.Plan(schemaVersion: 3, takes: duplicates, sibilanceTrial: nil).supportsCapture)
        XCTAssertFalse(plan(last, version: 1).supportsCapture)
        XCTAssertFalse(plan(last, trial: true).supportsCapture)
        for invalid in [take(4, "b"), take(3, "a"), take(3, "c"), take(3, nil), take(3, " "),
                        take(3, "b", language: "chinese"), take(3, "b", speaker: "fixture"),
                        take(3, "b", text: "other"), take(3, "b", streaming: false), take(3, "b", long: true)] {
            XCTAssertFalse(plan(invalid).supportsCapture)
        }
    }

    func testSpeechTraceContextsKeepChineseInSingleTakeMode() {
        for language in ["chinese", "japanese", "korean", "unknown"] {
            for longForm in [false, true] {
                let input = SpeechTrace.Input(
                    text: "fixture", language: language, speaker: "fixture", seed: 1,
                    streaming: true, longForm: longForm
                )
                XCTAssertEqual(input.hasSupportedContext, longForm
                    ? language == "korean" : ["chinese", "japanese"].contains(language))
            }
        }
    }

    func testSibilanceTrialPreservesIsolatedSpikesAndLowFrequencies() {
        let length = 1_920
        var spike = [Float](repeating: 0, count: length)
        spike[500] = 0.9
        XCTAssertEqual(SpeechTrace.soften(spike), spike)
        XCTAssertEqual(SpeechTrace.soften([0, -1, 0]), [0, -1, 0])
        let low = (0 ..< length).map { Float(sin(Double($0) * .pi / 24) * 0.4) }
        XCTAssertEqual(SpeechTrace.soften(low), low)
        let quiet = (0 ..< length).map { $0.isMultiple(of: 2) ? Float(0.04) : -0.04 }
        XCTAssertEqual(SpeechTrace.soften(quiet), quiet)
        var high = (0 ..< length).map { $0.isMultiple(of: 2) ? Float(0.3) : -0.3 }
        let filtered = SpeechTrace.soften(high)
        XCTAssertEqual(filtered.count, high.count)
        XCTAssertEqual(filtered[960], 0.3 * pow(10, -1.0 / 20), accuracy: 1e-6)
        XCTAssertEqual(filtered.first, high.first)
        XCTAssertEqual(filtered.last, high.last)
        high[960] = 1
        XCTAssertEqual(SpeechTrace.soften(high), high)
    }

    func testSpeechTraceRawStatsExcludeReservedCodesAndDoNotDuplicateEOS() throws {
        let outside = try SpeechTrace.RawStats(logits: [1, 0, 99, 0], size: 2, eos: 3)
        let inside = try SpeechTrace.RawStats(logits: [1, 0, 0, 99], size: 3, eos: 1)
        XCTAssertEqual(outside.rank, 2)
        XCTAssertEqual(outside.best, 0)
        XCTAssertEqual(outside.probability, 1 / (exp(1.0) + 2), accuracy: 1e-12)
        XCTAssertEqual(inside.probability, outside.probability)
        XCTAssertEqual(inside.entropy, outside.entropy)
        XCTAssertThrowsError(try SpeechTrace.RawStats(logits: [.nan], size: 1, eos: 0))
        XCTAssertThrowsError(try SpeechTrace.RawStats(logits: [1], size: 1, eos: 1))
    }
}

// Test-owned, opt-in trace. The shipping observer and its audio buffers are unchanged.
// Raw decoder evidence never leaves the private fixture. No consumer or audio device is attached.
enum SpeechTrace {
    enum Failure: Error { case invalidFixture, invalidCapture, invalidReplay }

    struct Input: Decodable, Sendable {
        let text: String
        let language: String
        let speaker: String
        let seed: UInt64
        let streaming: Bool
        let longForm: Bool
        var designBrief: String?

        var payload: GenerationRequest.Payload {
            if let designBrief { return .design(voiceDescription: designBrief, deliveryStyle: nil) }
            return .custom(speakerID: speaker, deliveryStyle: nil)
        }

        var hasSupportedContext: Bool {
            guard designBrief == nil else { return false }
            return switch language {
            case "chinese", "japanese": !longForm
            case "korean": longForm
            default: false
            }
        }
    }

    struct Plan: Decodable {
        let schemaVersion: Int
        let takes: [Input]
        let sibilanceTrial: Bool?
        var drawTrial: DrawTrial?

        var mode: GenerationMode { schemaVersion == 3 ? .design : .custom }

        var supportsCapture: Bool {
            guard (1 ... 24).contains(takes.count), takes.allSatisfy({
                !$0.text.isEmpty && $0.text.utf8.count <= 2_048
            }) else { return false }
            if mode == .design {
                // Three matched seeds, two instructions, one text. Never mix with a waveform
                // trial, a draw intervention or long-form trailing-text conditioning.
                guard drawTrial == nil, sibilanceTrial != true, takes.count == 6,
                      let first = takes.first else { return false }
                var pairs: [UInt64: Set<String>] = [:]
                for take in takes {
                    guard take.language == "korean", take.streaming, !take.longForm, take.speaker.isEmpty,
                          take.text.utf8.elementsEqual(first.text.utf8), let brief = take.designBrief,
                          brief.utf8.count <= 2_048
                    else { return false }
                    let instruction = Metal4Qwen3ChatTemplateText.preparedForTemplate(brief)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !instruction.isEmpty else { return false }
                    pairs[take.seed, default: []].insert(instruction)
                }
                return pairs.count == 3 && pairs.values.allSatisfy { $0.count == 2 && $0 == pairs[first.seed] }
            }
            return supportsTrial && takes.allSatisfy {
                $0.hasSupportedContext && !$0.speaker.isEmpty && (sibilanceTrial != true || $0.language == "chinese")
            }
        }

        var supportsTrial: Bool {
            guard let drawTrial else { return schemaVersion == 1 }
            return sibilanceTrial != true && takes.count == 1
                && drawTrial.supports(takes[0], schemaVersion: schemaVersion)
        }
    }

    // A separate fixture schema keeps experimental continuations out of ordinary histories.
    // Only the Talker draw changes. Predictor draws and every subsequent step retain their keys.
    struct DrawTrial: Decodable, Sendable {
        struct Alternative: Decodable, Sendable {
            let code: Int32
            let key: UInt64
        }

        let step: Int
        let original: Int32
        let controlDigest: Data
        let alternatives: [Alternative]

        // Only schema 4 may vary a Korean group. Distance 1 is the final emitted group.
        var terminalDistance: Int?

        func supports(_ input: Input, schemaVersion: Int) -> Bool {
            guard input.streaming, input.hasSupportedContext, (2 ..< 2_048).contains(step) else { return false }
            switch schemaVersion {
            case 2:
                guard input.language == "chinese", terminalDistance == nil else { return false }
            case 4:
                guard input.language == "korean", let terminalDistance, (1 ... 2).contains(terminalDistance),
                      step + terminalDistance < 2_048 else { return false }
            default:
                return false
            }
            return (0 ..< 2_048).contains(original)
                && controlDigest.count == 32 && (1 ... 3).contains(alternatives.count)
                && Set(alternatives.map(\.code)).count == alternatives.count
                && Set(alternatives.map(\.key)).count == alternatives.count
                && alternatives.allSatisfy {
                    $0.key != input.seed && $0.code != original && (0 ..< 2_048).contains($0.code)
                }
        }

        func sampling(
            at index: Int, original base: Metal4TalkerEngine.SamplingConfig, alternative: Alternative
        ) -> Metal4TalkerEngine.SamplingConfig {
            guard index == step else { return base }
            return .init(
                temperature: base.temperature, topP: base.topP, topK: base.topK, minP: base.minP,
                repetitionPenalty: base.repetitionPenalty, seed: alternative.key,
                reinsertsEOSAfterFiltering: base.reinsertsEOSAfterFiltering
            )
        }

        func matches(_ codes: [[Int32]]) -> Bool {
            guard codes.indices.contains(step) else { return false }
            if let terminalDistance, codes.count - step != terminalDistance { return false }
            return codes[step].first == original
                && SpeechTrace.digest(codes.flatMap { $0 }) == controlDigest
        }
    }

    struct Continuation: Encodable {
        let codes: [[Int32]]
        let stopped: Bool
        let frameEnds: [Int]
        var rawEOS: [Float]?
    }

    static func continueSpeech(
        _ trial: DrawTrial, alternative: DrawTrial.Alternative, control: Trace,
        prompt: Metal4Qwen3PromptInputs, request: Metal4Qwen3Synthesizer.SynthesisRequest,
        talker: Metal4TalkerEngine
    ) throws -> Continuation {
        guard trial.matches(control.codes), request.streaming, request.eosSuppressionFrames == nil,
              request.firstChunkFrames > 0, request.laterChunkFrames > 0,
              trial.step < request.maxNewTokens, request.maxNewTokens <= 2_048
        else { throw Failure.invalidFixture }
        talker.resetState()
        defer { talker.resetState() }
        let cache: Metal4TalkerEngine.KVCacheMode = if let window = request.kvWindow {
            .rotating(keep: prompt.seqLen, window: window)
        } else { .linear }

        var codes: [[Int32]] = []
        var rawEOS: [Float]? = trial.terminalDistance == nil ? nil : []
        var stopped = false
        for index in 0 ..< request.maxNewTokens {
            try Task.checkCancellation()
            let frame = try talker.generateFrame(
                inputEmbeddings: index == 0 ? prompt.inputEmbeddings : nil,
                seqLen: index == 0 ? prompt.seqLen : 1,
                nextTextEmbed: index == 0 ? nil : prompt.textEmbedding(forDecodeStep: index),
                cacheMode: index == 0 ? cache : .linear,
                talkerSampling: trial.sampling(at: index, original: request.talkerSampling, alternative: alternative),
                subtalkerSampling: request.subtalkerSampling, stepIndex: index,
                allowsEOS: index >= request.minimumFramesBeforeEOS
            )
            if trial.terminalDistance != nil {
                // The alternative changes the draw, never the distribution used to draw it.
                guard !frame.didSuppressEOS, (0 ... 1).contains(frame.eosProbability),
                      index > trial.step || frame.eosProbability == control.eos[index]
                else { throw Failure.invalidReplay }
                rawEOS?.append(frame.eosProbability)
            }
            if frame.isEOS {
                stopped = true
                break
            }
            guard frame.codes.count == 16,
                  index >= trial.step || frame.codes == control.codes[index]
            else { throw Failure.invalidReplay }
            codes.append(frame.codes)
        }
        guard codes.indices.contains(trial.step), codes[trial.step].first == alternative.code
        else { throw Failure.invalidReplay }
        let ends = Array(stride(from: request.firstChunkFrames, to: codes.count, by: request.laterChunkFrames))
        return Continuation(codes: codes, stopped: stopped, frameEnds: ends + [codes.count], rawEOS: rawEOS)
    }

    // Offline only. The zero-phase filter sees samples on both sides of a decoder
    // boundary. Its activation is independent of the limiter and the QC verdict.
    static func soften(_ x: [Float]) -> [Float] {
        let size = 240
        guard x.count >= size + 2, x.allSatisfy({ $0.isFinite && abs($0) < 1 }) else { return x }
        let depth = 1 - pow(Float(10), -1.0 / 20)
        let weights = (0 ..< size).map { i in
            depth * 0.5 * (1 - cos(2 * Float.pi * Float(i) / Float(size)))
        }
        var output = x
        for start in stride(from: 1, through: x.count - size - 1, by: size / 2) {
            var energy: Float = 0
            var high: Float = 0
            var peak: Float = 0
            for i in start ..< start + size {
                let residual = (2 * x[i] - x[i - 1] - x[i + 1]) * 0.25
                energy += x[i] * x[i]
                high += residual * residual
                peak = max(peak, abs(residual))
            }
            let mean = high / Float(size)
            guard mean >= 0.06 * 0.06, high >= 0.4 * energy, peak * peak <= 36 * mean else { continue }
            for i in start ..< start + size {
                let residual = (2 * x[i] - x[i - 1] - x[i + 1]) * 0.25
                output[i] -= weights[i - start] * residual
            }
        }
        return output
    }

    struct RawStats: Codable, Equatable {
        let rank: Int
        let probability: Double
        let entropy: Double
        let best: Int

        // AQ-04 observes raw logits over the codec vocabulary plus EOS before filtering.
        init(logits: [Float], size: Int, eos: Int) throws {
            guard size > 0, logits.count >= size, logits.indices.contains(eos),
                  logits.allSatisfy(\.isFinite) else { throw Failure.invalidReplay }
            let indices = Array(0 ..< size) + (eos >= size ? [eos] : [])
            guard let top = indices.max(by: { logits[$0] < logits[$1] }) else { throw Failure.invalidReplay }
            let maxValue = Double(logits[top])
            var sum = 0.0
            var weighted = 0.0
            var aboveEOS = 0
            for index in indices {
                let x = Double(logits[index]) - maxValue
                let weight = exp(x)
                sum += weight
                weighted += weight * x
                if logits[index] > logits[eos] { aboveEOS += 1 }
            }
            rank = aboveEOS + 1
            probability = exp(Double(logits[eos]) - maxValue) / sum
            entropy = log(sum) - weighted / sum
            best = top
        }
    }

    struct Trace: Codable {
        let index: Int
        let promptRows: Int
        let targetTokens: Int
        let chatTokens: Int
        let firstPadStep: Int?
        let tokenDigest: Data
        let prefillDigest: Data
        let trailingDigest: Data
        let stepZeroLogits: [Float]
        let codes: [[Int32]]
        let frameEnds: [Int]
        let decodedCounts: [Int]
        let entropy: [Float]
        let eos: [Float]
        let teacherForced: [RawStats]
        let finish: String
        let prefillMS: Double
        let decodeMS: Double
        let mimiMS: Double
        let rawReplayEqual: Bool
        let maxAbsReplayDelta: Float
        let samples: Int
    }

    static func digest<T: BitwiseCopyable>(_ values: [T]) -> Data {
        var hash = SHA256()
        values.withBufferPointer { buffer in
            unsafe hash.update(bufferPointer: UnsafeRawBufferPointer(buffer))
        }
        return Data(hash.finalize())
    }

    @discardableResult
    static func writePCM(_ samples: [Float], counts: [Int], to url: URL) throws -> PCM16StreamLimiter.Metrics {
        let writer = try IncrementalPCM16WAVFileWriter(sampleRate: 24_000, outputURL: url)
        defer { writer.discard() }
        let scratch = PCM16ScratchBuffer()
        var offset = 0
        for n in counts {
            guard n > 0, n <= samples.count - offset else { throw Failure.invalidReplay }
            try writer.append(pcmSamples: scratch.convertLimited(Array(samples[offset ..< offset + n])))
            offset += n
        }
        guard offset == samples.count else { throw Failure.invalidReplay }
        try writer.finish()
        return scratch.limiterMetrics
    }

    // The phone recovery path caps artifacts at 60 seconds. Keep the longer replay test-only.
    static func replay(_ codes: [[Int32]], through decoder: Metal4MimiDecoder, ends: [Int]) throws -> [Float] {
        decoder.resetStreamingState()
        defer { decoder.resetStreamingState() }
        var samples: [Float] = []
        var start = 0
        for end in ends {
            try Task.checkCancellation()
            guard start < end, end <= codes.count else { throw Failure.invalidReplay }
            samples += try decoder.streamingStep(
                codes: codes[start ..< end].flatMap { $0 }, frameCount: end - start
            )
            start = end
        }
        guard start == codes.count else { throw Failure.invalidReplay }
        return samples
    }

    static func teacher(
        _ codes: [[Int32]], prompt: Metal4Qwen3PromptInputs, talker: Metal4TalkerEngine, window: Int?,
        observe: (Int, [Float], [Float]) throws -> Void = { _, _, _ in }
    ) throws -> ([Float], [RawStats]) {
        talker.resetState()
        defer { talker.resetState() }
        let cfg = talker.configuration
        let cache: Metal4TalkerEngine.KVCacheMode = if let window {
            .rotating(keep: prompt.seqLen, window: window)
        } else { .linear }
        let flat = try talker.sumCodecEmbeddings(codes: codes.flatMap { $0 }, frameCount: codes.count)
        guard flat.count == codes.count * cfg.hiddenSize else { throw Failure.invalidReplay }
        var first: [Float] = []
        var steps: [RawStats] = []
        for step in 0 ... codes.count {
            try Task.checkCancellation()
            let (logits, hidden) = try autoreleasepool {
                var input = step == 0 ? prompt.inputEmbeddings : prompt.textEmbedding(forDecodeStep: step)
                if step > 0 {
                    let base = (step - 1) * cfg.hiddenSize
                    guard input.count == cfg.hiddenSize else { throw Failure.invalidReplay }
                    for d in input.indices { input[d] += flat[base + d] }
                }
                return try talker.talkerForward(
                    inputEmbeddings: input, seqLen: step == 0 ? prompt.seqLen : 1, cacheMode: cache
                )
            }
            if step == 0 { first = logits }
            try observe(step, logits, hidden)
            steps.append(try RawStats(logits: logits, size: cfg.codecVocabSize, eos: cfg.codecEosTokenId))
        }
        return (first, steps)
    }
}

private extension Metal4SpeechEngineActor {
    func observeSpeech(
        _ plan: SpeechTrace.Plan, descriptor: ModelAssetDescriptor,
        languages: [String: String], model: URL, folder: URL
    ) async throws {
        let tokenizer = try await Metal4TokenizerLoader.load(fromModelDirectory: model, cacheDirectory: folder)
        let synth = try Metal4Qwen3Synthesizer(
            modelDirectory: model, tokenizer: tokenizer,
            options: .init(
                mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: folder.appendingPathComponent("mimi")),
                loadSpeakerEncoder: false, loadSpeechTokenizerEncoder: false
            )
        )
        defer { synth.hibernate() }
        for (index, spec) in plan.takes.enumerated() {
            try Task.checkCancellation()
            let request = GenerationRequest(
                mode: plan.mode, modelID: descriptor.id, text: spec.text,
                outputPath: folder.appendingPathComponent("marked-\(index).wav").path,
                shouldStream: spec.streaming,
                streamingInterval: spec.streaming ? GenerationSemantics.appStreamingInterval : nil,
                languageHint: spec.language, payload: spec.payload,
                generationID: UUID(), seed: spec.seed, suppressStreamingPreview: true, longFormSegment: spec.longForm
            )
            let item = try await Metal4GenerationBridge.prepareItem(
                request: request, modelDescriptor: descriptor, modelDirectory: model, actor: self,
                audioPreparationService: NativeAudioPreparationService(),
                normalizedCloneReferenceDirectory: folder, voicesDirectory: nil,
                speakerNativeLanguages: languages,
                samplingConfiguration: Qwen3TalkerSamplingOverride.samplingConfiguration(for: request),
                parityOptions: .production, warmState: .warm, operationGeneration: UInt64(index + 1),
                loadCapabilityProfile: plan.mode == .design ? .designOnly : .customOnly
            )
            let req = item.synthesisRequest
            guard req.streaming == spec.streaming, req.language == spec.language,
                  req.talkerSampling.seed == spec.seed, req.text == spec.text, !req.applyWatermark,
                  req.textConditioningMode == (spec.longForm ? .streamingTrailingText : .fullTextNonStreaming)
            else { throw SpeechTrace.Failure.invalidFixture }
            let (trace, original, metrics, prompt, hidden) = try speechTraceRow(
                index, synth: synth, tokenizer: tokenizer, request: req, folder: folder,
                predictorStep: plan.schemaVersion == 4 ? plan.drawTrial?.step : nil
            )
            let raw = folder.appendingPathComponent("decoder-\(index).wav")
            let staged = folder.appendingPathComponent("marked-\(index).wav")
            try FileManager.default.copyItem(at: raw, to: staged)
            let config = AudioMarkingConfiguration.resolve(modelDirectory: model, modelID: descriptor.id, mode: request.mode.rawValue)
            let applied = try await AudioPublicationMarker.markWithActor(
                at: staged, configuration: config, checkCancellation: { try Task.checkCancellation() }
            ) { samples in
                try await self.markPCM(samples, weightsURL: config.weightsURL)
            }
            guard applied else { throw SpeechTrace.Failure.invalidCapture }
            if let trial = plan.drawTrial {
                try await recordContinuations(
                    trial, trace: trace, prompt: prompt, request: req, synth: synth, config: config, folder: folder,
                    predictorInput: hidden
                )
            }
            if plan.mode == .design {
                // The instruction changes the prefix length. Preserve the actual prompt and
                // feedback pad for an independent attention replay without re-tokenizing it.
                guard prompt.trailingTextEmbeddings.count == 1 else { throw SpeechTrace.Failure.invalidCapture }
                for (name, values) in [("prefill", prompt.inputEmbeddings), ("pad", prompt.ttsPadEmbedding)] {
                    let bytes = values.withBufferPointer { unsafe Data(buffer: $0) }
                    try bytes.write(to: folder.appendingPathComponent("\(name)-\(index).f32"), options: .withoutOverwriting)
                }
            }
            if plan.sibilanceTrial == true || plan.mode == .design || plan.drawTrial != nil {
                // Retain the shared input for independent replay and impulse controls.
                let floats = original.withBufferPointer { unsafe Data(buffer: $0) }
                try floats.write(to: folder.appendingPathComponent("original-\(index).f32"), options: .withoutOverwriting)
                try recordTrialQC(
                    samples: trace.samples, frameEnds: trace.frameEnds, text: spec.text,
                    limited: raw, marked: staged, metrics: metrics,
                    to: folder.appendingPathComponent("control-qc-\(index).json")
                )
            }
            if plan.sibilanceTrial == true {
                try await recordSibilanceTrial(original, trace: trace, text: spec.text, config: config, folder: folder)
            }
            try JSONEncoder().encode(trace).write(
                to: folder.appendingPathComponent("trace-\(index).json"), options: .withoutOverwriting
            )
        }
    }

    func recordContinuations(
        _ trial: SpeechTrace.DrawTrial, trace: SpeechTrace.Trace, prompt: Metal4Qwen3PromptInputs,
        request: Metal4Qwen3Synthesizer.SynthesisRequest, synth: Metal4Qwen3Synthesizer,
        config: AudioMarkingConfiguration, folder: URL, predictorInput: [Float]?
    ) async throws {
        // The explicit loop must also match the synthesizer after the chosen step, including EOS.
        let control = try SpeechTrace.continueSpeech(
            trial, alternative: .init(code: trial.original, key: request.talkerSampling.seed),
            control: trace, prompt: prompt, request: request, talker: synth.talker
        )
        guard control.stopped, control.codes == trace.codes, control.frameEnds == trace.frameEnds,
              trial.terminalDistance == nil || control.rawEOS == trace.eos else {
            throw SpeechTrace.Failure.invalidReplay
        }
        // Independently replay the predictor at the unchanged hidden state. All 15 residuals
        // must agree with the integrated generation loop before we decode any altered audio.
        func verifyPredictor(_ group: [Int32]) throws {
            guard trial.terminalDistance != nil else { return }
            guard let predictorInput, let first = group.first else { throw SpeechTrace.Failure.invalidFixture }
            let residuals = try synth.talker.runCodePredictor(
                talkerHidden: predictorInput, code0: first, sampling: request.subtalkerSampling, stepIndex: trial.step
            )
            guard residuals.elementsEqual(group.dropFirst()) else { throw SpeechTrace.Failure.invalidReplay }
        }
        try verifyPredictor(control.codes[trial.step])
        for (slot, alternative) in trial.alternatives.enumerated() {
            let branch = try SpeechTrace.continueSpeech(
                trial, alternative: alternative, control: trace, prompt: prompt, request: request, talker: synth.talker
            )
            try verifyPredictor(branch.codes[trial.step])
            let samples = try SpeechTrace.replay(branch.codes, through: synth.mimiDecoder, ends: branch.frameEnds)
            guard samples.count == branch.codes.count * 1_920, samples.allSatisfy(\.isFinite)
            else { throw SpeechTrace.Failure.invalidReplay }
            let counts = zip([0] + branch.frameEnds, branch.frameEnds).map { ($1 - $0) * 1_920 }
            let url = folder.appendingPathComponent("branch-\(slot).wav")
            let raw = samples.withBufferPointer { unsafe Data(buffer: $0) }
            try raw.write(to: folder.appendingPathComponent("branch-\(slot).f32"), options: .withoutOverwriting)
            let limits = try SpeechTrace.writePCM(samples, counts: counts, to: url)
            let marked = folder.appendingPathComponent("branch-marked-\(slot).wav")
            try FileManager.default.copyItem(at: url, to: marked)
            let applied = try await AudioPublicationMarker.markWithActor(
                at: marked, configuration: config, checkCancellation: { try Task.checkCancellation() }
            ) { pcm in
                try await self.markPCM(pcm, weightsURL: config.weightsURL)
            }
            guard applied else { throw SpeechTrace.Failure.invalidCapture }
            try recordTrialQC(
                samples: samples.count, frameEnds: branch.frameEnds, text: request.text, limited: url,
                marked: marked, metrics: limits, to: folder.appendingPathComponent("branch-qc-\(slot).json")
            )
            try JSONEncoder().encode(branch).write(
                to: folder.appendingPathComponent("branch-\(slot).json"), options: .withoutOverwriting
            )
        }
    }

    func recordSibilanceTrial(
        _ samples: [Float], trace: SpeechTrace.Trace, text: String, config: AudioMarkingConfiguration, folder: URL
    ) async throws {
        let limited = folder.appendingPathComponent("soft-\(trace.index).wav")
        let marked = folder.appendingPathComponent("soft-marked-\(trace.index).wav")
        let metrics = try SpeechTrace.writePCM(SpeechTrace.soften(samples), counts: trace.decodedCounts, to: limited)
        try FileManager.default.copyItem(at: limited, to: marked)
        let applied = try await AudioPublicationMarker.markWithActor(
            at: marked, configuration: config, checkCancellation: { try Task.checkCancellation() }
        ) { pcm in
            try await self.markPCM(pcm, weightsURL: config.weightsURL)
        }
        guard applied else { throw SpeechTrace.Failure.invalidCapture }
        try recordTrialQC(
            samples: trace.samples, frameEnds: trace.frameEnds, text: text,
            limited: limited, marked: marked, metrics: metrics,
            to: folder.appendingPathComponent("soft-qc-\(trace.index).json")
        )
    }

    func recordTrialQC(
        samples: Int, frameEnds: [Int], text: String, limited: URL, marked: URL,
        metrics: PCM16StreamLimiter.Metrics, to output: URL
    ) throws {
        let silence = try StreamingExecutionContext.persistedLimiterMetrics(at: limited)
        let report = try StreamingExecutionContext.makePersistedWAVAudioQCReport(
            at: marked, preWriteMetrics: metrics, unmarkedSilenceMetrics: silence,
            expectedPauseCount: StreamingExecutionContext.expectedPauseCount(in: text),
            expectedSampleRate: 24_000, expectedChannelCount: 1, expectedFrameCount: samples,
            speakingRateText: text, seamFrameOffsets: frameEnds.dropLast().map { $0 * 1_920 }
        )
        try JSONEncoder().encode(report).write(to: output, options: .withoutOverwriting)
    }

    func speechTraceRow(
        _ index: Int, synth: Metal4Qwen3Synthesizer, tokenizer: Metal4TokenizerLoader.Loaded,
        request: Metal4Qwen3Synthesizer.SynthesisRequest, folder: URL, predictorStep: Int?
    ) throws -> (SpeechTrace.Trace, [Float], PCM16StreamLimiter.Metrics, Metal4Qwen3PromptInputs, [Float]?) {
        let promptBox = Mutex<Metal4Qwen3PromptInputs?>(nil)
        let chunks = Mutex<[(Int, Int)]>([])
        let observer = Metal4Qwen3Synthesizer.SynthesisObserver(
            onPrompt: { value in promptBox.withLock { $0 = value } },
            onCodeGroup: { _ in },
            onDecode: { end, samples in chunks.withLock { $0.append((end, samples)) } }
        )
        let result = try synth.synthesize(request, observer: observer, isCancelled: { Task.isCancelled })
        let frames = result.codes.count
        let parts = chunks.withLock { $0 }
        let ends = parts.map(\.0), counts = parts.map(\.1)
        guard let prompt = promptBox.withLock({ $0 }), result.finishReason == .endOfSequence,
              result.sampleRate == 24_000, frames > 0, result.codes.allSatisfy({ $0.count == 16 }),
              result.entropies.count == frames + 1, result.eosProbabilities.count == frames + 1,
              result.audio.count == result.decodedSampleCount, result.audio.allSatisfy(\.isFinite),
              ends.last == frames, counts.reduce(0, +) == result.audio.count,
              result.prefillSeqLen == prompt.seqLen, result.targetTokenCount == prompt.targetTokenCount
        else { throw SpeechTrace.Failure.invalidCapture }

        let prepared = Metal4Qwen3ChatTemplateText.preparedForTemplate(request.text)
        let textIDs = tokenizer.encode(text: prepared)
        let chatIDs = tokenizer.encode(text: "<|im_start|>assistant\n\(prepared)<|im_end|>\n<|im_start|>assistant\n")
        guard textIDs.count == prompt.targetTokenCount else { throw SpeechTrace.Failure.invalidCapture }
        let original = try SpeechTrace.replay(result.codes, through: synth.mimiDecoder, ends: ends)
        guard original.elementsEqual(result.audio, by: { $0.bitPattern == $1.bitPattern }) else { throw SpeechTrace.Failure.invalidReplay }
        let alternate: [Int]
        if request.streaming {
            alternate = Array(stride(from: 25, to: frames, by: 25)) + [frames]
        } else {
            alternate = Array(stride(from: request.firstChunkFrames, to: frames, by: request.laterChunkFrames)) + [frames]
        }
        let replay = try SpeechTrace.replay(result.codes, through: synth.mimiDecoder, ends: alternate)
        guard replay.count == original.count, replay.allSatisfy(\.isFinite) else { throw SpeechTrace.Failure.invalidReplay }
        let delta = zip(original, replay).lazy.map { abs($0.0 - $0.1) }.max() ?? 0
        let metrics = try SpeechTrace.writePCM(original, counts: counts, to: folder.appendingPathComponent("decoder-\(index).wav"))
        try SpeechTrace.writePCM(replay, counts: counts, to: folder.appendingPathComponent("replay-\(index).wav"))
        var predictorInput: [Float]?
        let (logits, steps) = try SpeechTrace.teacher(
            result.codes, prompt: prompt, talker: synth.talker, window: request.kvWindow
        ) { step, _, hidden in
            if predictorStep == step { predictorInput = hidden }
        }
        let trace = SpeechTrace.Trace(
            index: index, promptRows: prompt.seqLen, targetTokens: prompt.targetTokenCount,
            chatTokens: chatIDs.count,
            firstPadStep: request.textConditioningMode == .streamingTrailingText ? prompt.trailingTextEmbeddings.count + 1 : nil,
            tokenDigest: SpeechTrace.digest(chatIDs), prefillDigest: SpeechTrace.digest(prompt.inputEmbeddings),
            trailingDigest: SpeechTrace.digest(prompt.trailingTextEmbeddings.flatMap { $0 }), stepZeroLogits: logits,
            codes: result.codes, frameEnds: ends, decodedCounts: counts, entropy: result.entropies,
            eos: result.eosProbabilities, teacherForced: steps, finish: result.finishReason.rawValue,
            prefillMS: result.prefillMilliseconds, decodeMS: result.decodeMilliseconds, mimiMS: result.mimiMilliseconds,
            rawReplayEqual: original.elementsEqual(replay, by: { $0.bitPattern == $1.bitPattern }),
            maxAbsReplayDelta: delta, samples: original.count
        )
        return (trace, original, metrics, prompt, predictorInput)
    }
}
