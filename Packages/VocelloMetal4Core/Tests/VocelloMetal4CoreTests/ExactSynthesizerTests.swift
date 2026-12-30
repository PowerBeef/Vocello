import Foundation
import Metal
import Synchronization
import XCTest
@testable import VocelloMetal4Core

/// `ExactSynthesizer` puts the parts together. What each of them computes is tested beside it.
extension ExactKernelTests {
    private typealias Request = Metal4Qwen3Synthesizer.SynthesisRequest
    private typealias Mode = Metal4Qwen3Synthesizer.SynthesisMode
    private typealias Voice = Metal4Qwen3VoiceClonePrompt

    private static let tokenizer = Qwen3SynthesizerMetal4Tests.SyntheticChatTokenizer(vocabSize: 64)
    private static let speechConfig = Metal4Qwen3Config(
        ttsPadTokenId: 61, ttsBosTokenId: 62, ttsEosTokenId: 63,
        talkerConfig: .init(
            codecThinkId: 40, codecNothinkId: 41, codecThinkBosId: 42, codecThinkEosId: 43, codecPadId: 44, codecBosId: 45,
            codecLanguageId: ["english": 46, "chinese": 47, "sichuan_dialect": 48],
            spkId: ["ryan": [17], "eric": [18], "duo": [19, 20]], spkIsDialect: ["eric": "sichuan_dialect"]
        )
    )
    private static let values = (0 ..< 512).map { Float($0) / 512 - 0.5 }
    private static let voice = Voice(
        speakerEmbedding: values, refCodes: (0 ..< 6 * 16).map { Int32($0 * 13 % 40) }, refFrameCount: 6,
        refText: "What it says.", iclMode: true
    )
    private static let ryan = Mode.customVoice(speaker: "ryan")
    private static let design = Mode.voiceDesign(voiceDescription: "An old sailor")

    /// A request as the host makes them.
    private func take(
        _ mode: Mode, text: String = "Two words", language: String = "english", streamsText: Bool = false,
        talker: Metal4TalkerEngine.SamplingConfig = .init(repetitionPenalty: 1.05, seed: 5),
        predictor: Metal4TalkerEngine.SamplingConfig = .init(), frames: Int = 23, minimum: Int = 2, held: Int? = nil,
        window: Int? = nil, streaming: Bool = true, first: Int = 4, later: Int? = nil, primes: Bool = true,
        spaces: Bool = true, marks: Bool = false
    ) -> Request {
        let builtIn = if case .customVoice = mode { true } else { false }
        return Request(
            text: text, language: language, mode: mode,
            textConditioningMode: streamsText ? .streamingTrailingText : .fullTextNonStreaming, talkerSampling: talker,
            subtalkerSampling: predictor, maxNewTokens: frames, minimumFramesBeforeEOS: minimum, eosSuppressionFrames: held,
            kvWindow: window, streaming: streaming, firstChunkFrames: first, laterChunkFrames: later ?? first * (builtIn ? 1 : 2),
            primeCloneDecoder: primes, iclTargetSpaceOnlyBeforeSpacedScripts: spaces, applyWatermark: marks
        )
    }

    private struct Model {
        let library: ExactKernelLibrary
        let synthesizer: ExactSynthesizer
        /// Parts of their own for the same takes.
        let engine: Metal4TalkerEngine
        let decoder: ExactMimiDecoder

        var runtime: Metal4Runtime { library.runtime }

        /// The converted request, and the samples of every step that the parts make from it.
        func alone(
            _ request: Request, _ settings: ExactGenerator.Settings
        ) throws -> (output: ExactGenerator.Output, steps: [[Float]], rows: Int, tokens: Int) {
            let config = ExactKernelTests.speechConfig
            let generator = try ExactGenerator(engine: engine, library: library, config: config, settings: settings)
            let (prompt, tokens) = try ExactPrompt.Request.make(
                request, config: config, tokenize: ExactKernelTests.tokenizer.encode(text:)
            )
            let first = try XCTUnwrap(ExactMimiDecoder.FirstStep(rawValue: request.firstChunkFrames))
            let speech = try ExactSpeech(generator: generator, decoder: decoder, firstStep: first)
            let seed = request.talkerSampling.seed
            var steps: [[Float]] = []
            guard request.streaming else {
                let (output, samples) = try speech.runWhole(prompt, seed: seed)
                return (output, [samples], generator.promptRows, tokens)
            }
            let output = try speech.run(prompt, seed: seed) { steps.append($0) }
            return (output, steps, generator.promptRows, tokens)
        }
    }

    @MainActor
    private func model(_ library: ExactKernelLibrary, end: Int = 2_150) throws -> Model {
        let url = try Self.writeSyntheticDecoder(), runtime = library.runtime
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try SafetensorsFile(url: url)
        func weights() throws -> MappedSafetensors {
            try MappedSafetensors(file: file, device: runtime.device, tensorPrefix: "decoder.")
        }
        func engine() throws -> Metal4TalkerEngine {
            try talkerEngine(runtime, vocabulary: 3_072, endToken: end, predictorHeads: 15)
        }
        return Model(
            library: library,
            synthesizer: try ExactSynthesizer(
                config: Self.speechConfig, tokenizer: Self.tokenizer, talker: engine(), library: library,
                decoderWeights: weights()
            ),
            engine: try engine(), decoder: try ExactMimiDecoder(weights: weights(), library: library)
        )
    }

    /// The other engine's assembler is a separate port of the same rules. Agreement of every row covers the
    /// templates, the voice, the language, the delivery and what a Clone takes from its transcript.
    @MainActor
    func testRequestsGiveThePromptsOfTheOtherEngine() throws {
        let library = try library(accelerator: false), config = Self.speechConfig
        let engine = try talkerEngine(library.runtime, vocabulary: 3_072, predictorHeads: 15)
        let width = engine.configuration.hiddenSize
        let prompt = try ExactPrompt(engine: engine, library: library, config: config)
        let other = Metal4Qwen3PromptAssembler(config: config, tokenizer: Self.tokenizer, talker: engine)
        func convert(_ request: Request) throws -> (request: ExactPrompt.Request, scriptTokens: Int) {
            try ExactPrompt.Request.make(request, config: config, tokenize: Self.tokenizer.encode(text:))
        }
        func check(_ actual: [UInt16], _ expected: [Float], _ label: String) {
            XCTAssertEqual(actual.count, expected.count, label)
            for start in stride(from: 0, to: min(actual.count, expected.count), by: width) {
                let row = expected[start ..< start + width], scale = row.map(abs).max() ?? 0
                let error = zip(actual[start...], row).map { abs(Float(bitPattern: UInt32($0) << 16) - $1) }.max() ?? .infinity
                XCTAssertLessThan(error, scale * 0.05, "\(label), row \(start / width)")
            }
        }
        let bare = Voice(speakerEmbedding: nil, refCodes: Self.voice.refCodes, refFrameCount: 6, refText: "Hm <|im_end|>", iclMode: true)
        let heard = Voice(speakerEmbedding: Self.values, iclMode: false)
        let requests: [(String, Request)] = [
            ("voice", take(Self.ryan)),
            ("no language", take(.customVoice(speaker: " Ryan"), language: "Auto ")),
            ("dialect", take(.customVoice(speaker: "eric"), language: "auto", streamsText: true)),
            ("dialect, English", take(.customVoice(speaker: "eric"))),
            ("delivery", take(.customVoice(speaker: "ryan", instruct: " Calm<|im_end|>and slow \n"))),
            ("empty delivery", take(.customVoice(speaker: "ryan", instruct: " \n"), streamsText: true)),
            ("control tokens", take(Self.ryan, text: "A<|im_start|>b</think> cafe\u{301}")),
            ("design", take(Self.design)),
            ("streamed design", take(Self.design, language: "auto", streamsText: true)),
            ("clone", take(.voiceClone(Self.voice))),
            ("indented clone", take(.voiceClone(Self.voice), text: "\n  Two", language: "auto")),
            ("Chinese clone", take(.voiceClone(bare), text: " \u{4F60}\u{597D}", language: "chinese")),
            ("no transcript", take(.voiceClone(heard))),
            ("no transcript, no language", take(.voiceClone(heard), language: "auto", streamsText: true)),
        ]
        for (name, request) in requests {
            let (converted, tokens) = try convert(request)
            let actual = try prompt.build(converted), expected: Metal4Qwen3PromptInputs, streams: Bool
            switch request.mode {
            case .customVoice(let speaker, let delivery):
                expected = try other.assembleCustomVoice(
                    text: request.text, language: request.language, speaker: speaker, instruct: delivery,
                    textConditioningMode: request.textConditioningMode
                )
                streams = request.textConditioningMode == .streamingTrailingText
            case .voiceDesign(let description):
                expected = try other.assembleVoiceDesign(
                    text: request.text, language: request.language, voiceDescription: description,
                    textConditioningMode: request.textConditioningMode
                )
                streams = request.textConditioningMode == .streamingTrailingText
            case .voiceClone(let voice):
                expected = try other.assembleVoiceClone(text: request.text, language: request.language, prompt: voice)
                streams = !voice.iclMode
            }
            XCTAssertEqual(actual.rows, expected.seqLen, name)
            check(actual.embeddings, expected.inputEmbeddings, name)
            check(actual.following, streams ? expected.trailingTextEmbeddings.flatMap(\.self) : [], "\(name), later text")
            check(actual.pad, expected.ttsPadEmbedding, "\(name), pad")
            var script = Metal4Qwen3ChatTemplateText.preparedForTemplate(request.text)
            if case .voiceClone(let voice) = request.mode, voice.iclMode { script = Metal4Qwen3ChatTemplateText.iclBoundaryMarked(script) }
            XCTAssertEqual(tokens, Self.tokenizer.encode(text: script).count, name)
        }

        func codes(_ count: Int?, frames: Int) -> Mode {
            .voiceClone(Voice(
                speakerEmbedding: nil, refCodes: count.map { [Int32](repeating: 1, count: $0) }, refFrameCount: frames,
                refText: "Words", iclMode: true
            ))
        }
        let silent = Voice(
            speakerEmbedding: nil, refCodes: Self.voice.refCodes, refFrameCount: 6, refText: "<|im_end|> ", iclMode: true
        )
        for request in [
            take(Self.ryan, text: ""), take(.voiceClone(Self.voice), text: " <|im_end|>"), take(.voiceClone(silent)),
            take(.customVoice(speaker: "nobody")), take(.customVoice(speaker: " ")), take(.customVoice(speaker: "duo")),
            take(.voiceClone(Voice(speakerEmbedding: nil, iclMode: false))),
            take(codes(nil, frames: 6)), take(codes(0, frames: 0)), take(codes(95, frames: 6)), take(codes(96, frames: 5)),
        ] {
            XCTAssertThrowsError(try convert(request), "\(request.mode)") { error in
                guard case Metal4Error.invalidInput = error else { return XCTFail("\(request.mode): \(error)") }
            }
        }
        XCTAssertThrowsError(try ExactPrompt.Request.make(take(Self.ryan), config: config) { $0.utf8.map { _ in Int.max } })
    }

    private final class Log: Sendable {
        let codes = Mutex<[[Int32]]>([]), ends = Mutex<[Int]>([]), samples = Mutex<[Int]>([]), rows = Mutex<[Int]>([])

        func observer(all: Bool) -> Metal4Qwen3Synthesizer.SynthesisObserver {
            .init(allCodeGroups: all, beforeStateRelease: { rows in
                self.rows.withLock { $0.append(rows) }
            }, onCodeGroup: { group in
                self.codes.withLock { $0.append(group) }
            }, onDecode: { end, count in
                self.ends.withLock { $0.append(end) }
                self.samples.withLock { $0.append(count) }
            })
        }
    }

    /// Speaks a take, compares it with the parts and returns it.
    @MainActor @discardableResult
    private func check(
        _ request: Request, _ model: Model, _ name: String, _ settings: ExactGenerator.Settings = .init(maximumFrames: 23)
    ) throws -> Metal4Qwen3Synthesizer.SynthesisResult {
        let (output, steps, rows, tokens) = try model.alone(request, settings)
        let log = Log()
        var heard: [[Float]] = []
        let result = try model.synthesizer.synthesize(
            request, onAudioChunk: { heard.append($0) }, observer: log.observer(all: true)
        )
        XCTAssertTrue(heard == steps, "\(name): the samples differ")
        XCTAssertTrue(result.audio == steps.flatMap(\.self), name)
        XCTAssertEqual(result.codes, output.frames.map { $0.map(Int32.init) }, name)
        XCTAssertEqual(result.decodedSampleCount, output.frames.count * ExactMimiDecoder.samplesPerFrame, name)
        XCTAssertEqual(result.finishReason, output.ended ? .endOfSequence : .maximumTokens, name)
        XCTAssertEqual(result.prefillSeqLen, rows, name)
        XCTAssertEqual(result.targetTokenCount, tokens, name)
        XCTAssertGreaterThan(result.prefillMilliseconds, 0, name)
        XCTAssertGreaterThan(result.decodeMilliseconds, 0, name)
        XCTAssertGreaterThan(result.mimiMilliseconds, 0, name)
        XCTAssertLessThanOrEqual(
            result.prefillMilliseconds + result.decodeMilliseconds + result.mimiMilliseconds, result.totalMilliseconds, name
        )
        XCTAssertEqual(log.codes.withLock { $0 }, result.codes, name)
        XCTAssertEqual(log.ends.withLock { $0.last }, output.frames.count, name)
        XCTAssertEqual(log.samples.withLock { $0 }.reduce(0, +), result.decodedSampleCount, name)
        if request.streaming { XCTAssertEqual(log.samples.withLock { $0 }, steps.map(\.count), name) }
        let capacity = log.rows.withLock { $0 }
        XCTAssertEqual(capacity.count, 1, name)
        XCTAssertGreaterThanOrEqual(capacity.first ?? 0, output.frames.count, name)
        XCTAssertFalse(model.runtime.hasInFlightSubmissions, name)
        return result
    }

    @MainActor
    func testSynthesizerSpeaksAsItsPartsDo() throws {
        let library = try preferredPath(), runtime = library.runtime, model = try model(library)
        let synthesizer = model.synthesizer, ryan = take(Self.ryan)
        let first = try check(ryan, model, "voice")
        XCTAssertEqual(first.codes.count, 23)
        XCTAssertEqual(first.finishReason, .maximumTokens)
        try check(take(Self.design, streamsText: true), model, "design")
        try check(take(Self.design, first: 5), model, "design in the steps of the benchmark")
        try check(take(.voiceClone(Self.voice)), model, "clone")
        try check(take(.voiceClone(Self.voice), streaming: false), model, "clone at once")
        // Each setting must reach its own sampler, and the next take must not keep it.
        let other = take(
            Self.ryan, talker: .init(temperature: 0.7, topK: 20, repetitionPenalty: 1.3, seed: 9),
            predictor: .init(temperature: 1.2, topK: 30), frames: 11
        )
        let changed = try check(other, model, "other settings", .init(
            talker: .init(temperature: 0.7, topK: 20, repetitionPenalty: 1.3), predictor: .init(temperature: 1.2, topK: 30),
            maximumFrames: 11
        ))
        XCTAssertNotEqual(changed.codes, Array(first.codes.prefix(11)))
        XCTAssertTrue(try check(ryan, model, "voice again").audio == first.audio)

        // The seed of the predictor never mattered, because 3.2.1 drew everything from one sequence.
        let seeds = take(Self.ryan, predictor: .init(seed: 99))
        XCTAssertEqual(try synthesizer.synthesize(seeds).codes, first.codes)
        var chunks: [[Float]] = []
        let log = Log()
        let unkept = try synthesizer.synthesize(
            ryan, onAudioChunk: { chunks.append($0) }, retainAudio: false, observer: log.observer(all: false)
        )
        XCTAssertTrue(unkept.audio.isEmpty)
        XCTAssertTrue(chunks.flatMap(\.self) == first.audio)
        XCTAssertEqual(unkept.decodedSampleCount, first.decodedSampleCount)
        XCTAssertEqual(log.codes.withLock { $0 }, Array(first.codes.prefix(1)))
        XCTAssertThrowsError(try synthesizer.synthesize(ryan, retainAudio: false))
        XCTAssertThrowsError(try synthesizer.synthesize(take(Self.ryan, streaming: false), onAudioChunk: { _ in }, retainAudio: false))

        // Diagnostics decode in steps of their own and leave nothing behind.
        let steps = [Array(first.codes[..<9]), [], Array(first.codes[9...])]
        model.decoder.reset()
        let expected = try steps.filter { !$0.isEmpty }.flatMap { try model.decoder.decode($0.map { $0.map(UInt32.init) }) }
        XCTAssertTrue(try synthesizer.decode(steps: steps) == expected)
        XCTAssertTrue(try synthesizer.decode(steps: steps) == expected)
        XCTAssertTrue(try synthesizer.decode(steps: []).isEmpty)
        XCTAssertTrue(try synthesizer.synthesize(ryan).audio == first.audio)

        // Asleep it holds nothing on the GPU, and it wakes by itself.
        let others = runtime.attachedResidencySetCount, sleeper = try self.model(library).synthesizer
        sleeper.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, others)
        let awake = runtime.attachedResidencySetCount
        let ways: [() throws -> Void] = [
            { _ = try synthesizer.synthesize(ryan) }, { synthesizer.wake() }, { try synthesizer.warmResidency() },
        ]
        for wake in ways {
            synthesizer.hibernate()
            synthesizer.hibernate()
            XCTAssertTrue(synthesizer.isHibernated)
            XCTAssertLessThan(runtime.attachedResidencySetCount, awake)
            try wake()
            XCTAssertFalse(synthesizer.isHibernated)
            XCTAssertEqual(runtime.attachedResidencySetCount, awake)
            XCTAssertTrue(try synthesizer.synthesize(ryan).audio == first.audio)
        }
        // A known voice is decoded again only once its state was given back. It asks before each of its two steps.
        let clone = take(.voiceClone(Voice(
            speakerEmbedding: Self.values, refCodes: (0 ..< 30 * 16).map { Int32($0 * 7 % 40) }, refFrameCount: 30,
            refText: "What it says.", iclMode: true
        )))
        func speak() throws -> (audio: [Float], asked: Int) {
            var asked = 0
            let audio = try synthesizer.synthesize(clone, isCancelled: { asked += 1; return false }).audio
            return (audio, asked)
        }
        let new = try speak(), known = try speak()
        synthesizer.clearTransientCaches()
        let again = try speak()
        // Under memory pressure the system takes the state back at once. The take then asks before looking and
        // before both steps.
        XCTAssertTrue([new.asked - 1, new.asked + 1].contains(known.asked), "\(known.asked) after \(new.asked)")
        XCTAssertEqual(again.asked, new.asked)
        XCTAssertTrue(known.audio == new.audio && again.audio == new.audio)

        // Name a drawn code as the end token.
        let codes = first.codes.map { $0[0] }
        let stop = try XCTUnwrap((6 ..< codes.count).first { !codes[..<$0].contains(codes[$0]) })
        let ended = try check(ryan, try self.model(library, end: Int(codes[stop])), "to the end")
        XCTAssertEqual(ended.finishReason, .endOfSequence)
    }

    @MainActor
    func testBatchSpeaksOneTakeAfterTheOther() throws {
        let model = try model(try preferredPath()), synthesizer = model.synthesizer
        let requests = [take(Self.ryan), take(.voiceClone(Self.voice), streaming: false), take(Self.design)]
        let alone = try requests.map { try synthesizer.synthesize($0) }
        var heard: [Float] = [], completed: [Int] = []
        let logs = requests.map { _ in Log() }
        let results = try synthesizer.synthesizeBatch(
            requests, batchSize: 4, onSegment0AudioChunk: { heard += $0 },
            onSegmentCompleted: { index, result in
                completed.append(index)
                XCTAssertTrue(result.audio == alone[index].audio, "take \(index)")
            }, observers: logs.map { $0.observer(all: true) }
        )
        XCTAssertEqual(results.map(\.codes), alone.map(\.codes))
        XCTAssertEqual(completed, [0, 1, 2])
        XCTAssertTrue(heard == alone[0].audio)
        XCTAssertEqual(logs.map { $0.codes.withLock { $0 } }, alone.map(\.codes))
        XCTAssertTrue(try synthesizer.synthesizeBatch([]).isEmpty)

        // Nothing is spoken when one of them cannot be.
        for (list, size, observers) in [
            (requests + [take(Self.ryan, window: 64)], 1, []),
            (requests + [take(Self.ryan, predictor: .init(topK: 2_048))], 1, []),
            (requests, 0, []), (requests, 5, []), (requests, 1, [nil]),
        ] as [([Request], Int, [Metal4Qwen3Synthesizer.SynthesisObserver?])] {
            XCTAssertThrowsError(try synthesizer.synthesizeBatch(
                list, batchSize: size, onSegment0AudioChunk: { _ in XCTFail("Something was spoken") }, observers: observers
            ))
        }
        // An error between two takes ends the batch.
        struct Enough: Error {}
        completed = []
        XCTAssertThrowsError(try synthesizer.synthesizeBatch(requests, onSegmentCompleted: { index, _ in
            completed.append(index)
            if index == 1 { throw Enough() }
        })) { XCTAssertTrue($0 is Enough) }
        XCTAssertEqual(completed, [0, 1])
    }

    /// What 3.2.1 never got, or did in a way that is not ported, must not become a reading that only resembles it.
    @MainActor
    func testSynthesizerRefusesWhatItCannotReproduce() throws {
        let model = try model(try preferredPath()), synthesizer = model.synthesizer
        let clone = Mode.voiceClone(Self.voice)
        let refused: [(String, Request)] = [
            ("top-p", take(Self.ryan, talker: .init(topP: 0.9))),
            ("top-p of the predictor", take(Self.ryan, predictor: .init(topP: 0.9))),
            ("min-p", take(Self.ryan, talker: .init(minP: 0.1))),
            ("greedy", take(Self.ryan, talker: .greedy())),
            ("no scores", take(Self.ryan, talker: .init(topK: 0))),
            ("greedy predictor", take(Self.ryan, predictor: .greedy())),
            ("a penalty in the predictor", take(Self.ryan, predictor: .init(repetitionPenalty: 1.05))),
            ("every score in the predictor", take(Self.ryan, predictor: .init(topK: 2_048))),
            ("another end filter", take(Self.ryan, talker: .init(reinsertsEOSAfterFiltering: true))),
            ("no frames", take(Self.ryan, frames: 0)),
            ("a later end", take(Self.ryan, minimum: 3)),
            ("an end held back", take(Self.ryan, held: 5)),
            ("a window", take(Self.ryan, window: 64)),
            ("an unprimed Clone", take(clone, primes: false)),
            ("another space", take(clone, spaces: false)),
            ("a watermark", take(Self.ryan, marks: true)),
            ("another first step", take(Self.ryan, first: 6)),
            ("the steps of a phone", take(Self.design, first: 7)),
            ("doubled steps", take(Self.ryan, later: 8)),
            ("equal steps", take(clone, later: 4)),
            ("later text at once", take(Self.ryan, streamsText: true, streaming: false)),
            ("later text of a design at once", take(Self.design, streamsText: true, streaming: false)),
            ("no such voice", take(.customVoice(speaker: "nobody"))),
            ("no text", take(Self.ryan, text: "")),
        ]
        for (name, request) in refused {
            XCTAssertThrowsError(try synthesizer.synthesize(request, onAudioChunk: { _ in XCTFail(name) }), name) { error in
                guard case Metal4Error.invalidInput = error else { return XCTFail("\(name): \(error)") }
            }
            // No setting of it stays for what comes next.
            XCTAssertNoThrow(try synthesizer.warmResidency(), name)
        }
        XCTAssertFalse(model.runtime.hasInFlightSubmissions)
        // Without streaming the steps do not matter.
        XCTAssertEqual(try synthesizer.synthesize(take(Self.ryan, frames: 3, streaming: false, first: 1, later: 9)).codes.count, 3)
        // A Clone gets its text by its transcript alone.
        let voices = [clone, .voiceClone(Voice(speakerEmbedding: Self.values, iclMode: false))]
        for (mode, streaming) in voices.flatMap({ [($0, true), ($0, false)] }) {
            let both = try [true, false].map {
                try synthesizer.synthesize(take(mode, streamsText: $0, frames: 3, streaming: streaming)).audio
            }
            XCTAssertTrue(both[0] == both[1])
        }
    }

    @MainActor
    func testCancelledTakesLeaveNothingBehind() throws {
        let model = try model(try preferredPath()), synthesizer = model.synthesizer
        for streaming in [true, false] {
            let request = take(.voiceClone(Self.voice), frames: 13, streaming: streaming)
            var asked = 0
            let complete = try synthesizer.synthesize(request, isCancelled: { asked += 1; return false })
            let attached = model.runtime.attachedResidencySetCount
            XCTAssertGreaterThan(asked, 13)
            // The voice is known now. A cancellation while it is decoded comes up too.
            for place in 1 ... asked + 1 {
                if place % 2 == 0 { synthesizer.clearTransientCaches() }
                var count = 0
                do {
                    _ = try synthesizer.synthesize(request, isCancelled: { count += 1; return count >= place })
                    XCTAssertEqual(place, asked + 1, "A cancelled take finished")
                } catch is CancellationError {}
                XCTAssertFalse(model.runtime.hasInFlightSubmissions, "place \(place)")
            }
            XCTAssertTrue(try synthesizer.synthesize(request).audio == complete.audio)
            struct Enough: Error {}
            XCTAssertThrowsError(try synthesizer.synthesize(request, onAudioChunk: { _ in throw Enough() })) {
                XCTAssertTrue($0 is Enough)
            }
            XCTAssertTrue(try synthesizer.synthesize(request).audio == complete.audio)
            XCTAssertEqual(model.runtime.attachedResidencySetCount, attached)
        }
    }

    @MainActor
    func testSynthesizerAnalysesAVoiceAs321Did() throws {
        let library = try preferredPath(), runtime = library.runtime
        let speakerURL = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 2_048, hiddenChannels: 512, seChannels: 128, attnChannels: 128, torchLayout: false
        )
        let encoderURL = try Self.writeSyntheticEncoder(), decoderURL = try Self.writeSyntheticDecoder()
        defer { for url in [speakerURL, encoderURL, decoderURL] { try? FileManager.default.removeItem(at: url) } }
        func map(_ url: URL, _ prefix: String) throws -> MappedSafetensors {
            try MappedSafetensors(file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: prefix)
        }
        func synthesizer(speaker: URL?, encodes: Bool) throws -> ExactSynthesizer {
            try ExactSynthesizer(
                config: Self.speechConfig, tokenizer: Self.tokenizer,
                talker: talkerEngine(runtime, vocabulary: 3_072, predictorHeads: 15, adding: speaker), library: library,
                decoderWeights: map(decoderURL, "decoder."), openEncoder: encodes ? { try map(encoderURL, "encoder.") } : nil
            )
        }
        let exact = try synthesizer(speaker: speakerURL, encodes: true)
        let speaker = try ExactSpeakerEncoder(weights: exact.talker.mapped, library: library)
        let encoder = try ExactMimiEncoder(weights: map(encoderURL, "encoder."), library: library)

        // The silent ends go only with a transcript.
        var noise = Noise(3)
        let silence = [Float](repeating: 0, count: 24_000), sample = silence + noise.floats(40_000, 0.4) + silence
        let kept = Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(sample)
        XCTAssertLessThan(kept.count, 50_000)
        for sleeps in [false, true] {
            if sleeps { exact.hibernate() }
            let attached = runtime.attachedResidencySetCount
            var parts = 0
            let voice = try exact.extractVoiceClonePrompt(referenceAudio24kHz: sample, refText: " Words<|im_end|> ") { parts += 1 }
            XCTAssertEqual(parts, 2)
            XCTAssertTrue(voice.iclMode)
            XCTAssertEqual(voice.refText, "Words<|im_end|>")
            XCTAssertTrue(voice.speakerEmbedding == (try speaker.embed(kept)))
            XCTAssertEqual(try voice.codeFrames(), try encoder.encode(kept).map { $0.map(Int32.init) })
            let plain = try exact.extractVoiceClonePrompt(referenceAudio24kHz: sample, iclMode: false) { parts += 1 }
            XCTAssertEqual(parts, 3)
            XCTAssertTrue(plain.speakerEmbedding == (try speaker.embed(sample)))
            XCTAssertEqual(plain, Voice(speakerEmbedding: plain.speakerEmbedding, iclMode: false))
            XCTAssertEqual(runtime.attachedResidencySetCount, attached)
        }
        struct Enough: Error {}
        let attached = runtime.attachedResidencySetCount
        var parts = 0
        XCTAssertThrowsError(try exact.extractVoiceClonePrompt(referenceAudio24kHz: sample, refText: "Words") {
            parts += 1
            if parts == 2 { throw Enough() }
        }) { XCTAssertTrue($0 is Enough) }
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        XCTAssertEqual(runtime.attachedResidencySetCount, attached)

        let long = noise.floats(120 * 24_000 + 1, 0.4)
        for (name, samples, words, transcribed, trims, added) in [
            ("nothing", [], "Words", true, true, 0), ("not a number", sample + [.nan], "Words", true, true, 0),
            ("no transcript", sample, nil, true, true, 0), ("a blank transcript", sample, " <|im_end|>", true, true, 0),
            ("untrimmed", sample, "Words", true, false, 0), ("longer", sample, "Words", true, true, 1_920),
            ("too short", noise.floats(1_279, 0.4), "Words", true, true, 0), ("too long", long, nil, false, true, 0),
        ] as [(String, [Float], String?, Bool, Bool, Int)] {
            XCTAssertThrowsError(try exact.extractVoiceClonePrompt(
                referenceAudio24kHz: samples, refText: words, iclMode: transcribed, trimAndFadeEdges: trims, trailingSilenceSamples: added,
                beforeSubmit: { XCTFail("\(name) reached the GPU") }
            ), name) { error in
                // The host tells people about the clip only when the clip is at fault.
                switch error {
                case Metal4Error.unusableVoiceSample(let reason): XCTAssertTrue(trims && added == 0 && !reason.isEmpty, name)
                case Metal4Error.invalidInput: XCTAssertTrue(!trims || added > 0, name)
                default: XCTFail("\(name): \(error)")
                }
            }
        }
        // Trimming never leaves less than the least that the encoders take.
        let blip = noise.floats(240, 0.4) + silence
        XCTAssertEqual(try exact.extractVoiceClonePrompt(referenceAudio24kHz: blip, refText: "Words").refFrameCount, 2)
        // Only the Clone model has both encoders.
        for (speaker, encodes) in [(speakerURL, false), (nil, true)] as [(URL?, Bool)] {
            let other = try synthesizer(speaker: speaker, encodes: encodes)
            XCTAssertEqual(other.canEncodeReference, encodes)
            XCTAssertThrowsError(try other.extractVoiceClonePrompt(referenceAudio24kHz: sample, refText: "Words"))
        }
    }
}
