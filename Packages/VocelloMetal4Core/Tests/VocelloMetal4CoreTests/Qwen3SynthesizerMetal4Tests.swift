import CryptoKit
import Foundation
import Metal
import Synchronization
@testable import VocelloMetal4Core
import XCTest

final class Qwen3SynthesizerMetal4Tests: XCTestCase {
    private final class Observations: Sendable {
        private let groups = Mutex<[[Int32]]>([])
        private let ranges = Mutex<[Int]>([])
        private let capacities = Mutex<[Int]>([])
        private let prompts = Mutex<[Int]>([])
        private let history = Mutex<[String: Int]>([:])
        var slots: [String: Int] { history.withLock { $0 } }
        var promptLengths: [Int] { prompts.withLock { $0 } }
        var liveReleases: [Int] { capacities.withLock { $0 } }
        var codes: [[Int32]] { groups.withLock { $0 } }
        var ends: [Int] { ranges.withLock { $0 } }

        func observer(all: Bool = true) -> Metal4Qwen3Synthesizer.SynthesisObserver {
            .init(allCodeGroups: all, onPrompt: { prompt in
                self.prompts.withLock { $0.append(prompt.seqLen) }
            }, onHistory: { stage, _, capacity in
                self.history.withLock { $0[stage] = capacity }
            }, beforeStateRelease: { capacity in
                self.capacities.withLock { $0.append(capacity) }
            }, onCodeGroup: { frame in
                self.groups.withLock { $0.append(frame) }
            }, onDecode: { end, sampleCount in
                if sampleCount > 0 { self.ranges.withLock { $0.append(end) } }
            })
        }
    }

    private static let talkerSeed: UInt64 = 0x5157_454E_2026_4510

    /// Deterministic ASCII/word tokenizer for synthetic unit tests honoring the exact
    /// 3-token `<|im_start|>assistant\n` and 5-token `<|im_end|>\n<|im_start|>assistant\n` contract.
    private struct SyntheticChatTokenizer: Metal4TextTokenizer {
        let vocabSize: Int

        func encode(text: String) -> [Int] {
            var remaining = text[...]
            var ids: [Int] = []
            while !remaining.isEmpty {
                if remaining.hasPrefix("<|im_start|>") {
                    ids.append(1)
                    remaining = remaining.dropFirst("<|im_start|>".count)
                } else if remaining.hasPrefix("<|im_end|>") {
                    ids.append(2)
                    remaining = remaining.dropFirst("<|im_end|>".count)
                } else if remaining.hasPrefix("assistant") {
                    ids.append(3)
                    remaining = remaining.dropFirst("assistant".count)
                } else if remaining.hasPrefix("user") {
                    ids.append(4)
                    remaining = remaining.dropFirst("user".count)
                } else if remaining.first == "\n" {
                    ids.append(5)
                    remaining = remaining.dropFirst(1)
                } else {
                    let ch = remaining.removeFirst()
                    let scalarVal = Int(ch.unicodeScalars.first?.value ?? 6)
                    ids.append(6 + (scalarVal % max(1, vocabSize - 10)))
                }
            }
            return ids
        }
    }

    private func requireMetal4Runtime() throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        return try TestMetal4Runtime.make(device: device)
    }

    func testHistoryReservationBoundaries() {
        XCTAssertEqual(Metal4HistoryPlan.reserve(tokens: 1, limit: 8), 8)
        XCTAssertEqual(Metal4HistoryPlan.reserve(tokens: 0, limit: 2_048), 96)
        // A real 39-row prompt with 28 target tokens produced 252 frames. Reserving
        // six frames per token would have forced a second Talker allocation.
        let reserve = Metal4HistoryPlan.reserve(tokens: 28, limit: 2_048)
        XCTAssertEqual(Metal4HistoryPlan(known: 39, reserve: reserve).slots, 512)
        XCTAssertEqual(Metal4HistoryPlan(known: 0, reserve: reserve).slots, 256)
        XCTAssertEqual(Metal4HistoryPlan.reserve(tokens: 68, limit: Int.max), 508)
        XCTAssertEqual(Metal4HistoryPlan.reserve(tokens: 69, limit: Int.max), 512)
        XCTAssertEqual(Metal4HistoryPlan.reserve(tokens: Int.max, limit: Int.max), 512)
        let short = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Test", mode: .customVoice(speaker: "test"), maxNewTokens: 1, minimumFramesBeforeEOS: 8
        )
        XCTAssertEqual(Metal4HistoryPlan(referenceFrames: 511, tokens: 10, request: short).slots, 512)
        XCTAssertEqual(Metal4HistoryPlan(referenceFrames: 512, tokens: 10, request: short).slots, 1_024)
        for (known, reserve, expected) in [
            (32, 96, 128), (33, 96, 256), (160, 96, 256), (161, 96, 512),
            (400, 512, 512), (512, 0, 512), (513, 0, 1_024), (750, 128, 1_024),
            (1_024, 0, 1_024), (1_025, 0, 2_048),
        ] {
            XCTAssertEqual(Metal4HistoryPlan(known: known, reserve: reserve).slots, expected)
        }
    }

    /// Reopened mappings with a shared OS file cache, never a cold-boot or energy claim.
    /// Only these test mappings receive additional advice. No host policy changes.
    @MainActor
    func testPhase0MicrobenchFirstProjectionAdvice() async throws {
        let model = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn")
        let url = model.appendingPathComponent("model.safetensors")
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw XCTSkip("Installed CustomVoice stack unavailable.")
        }
        // The host preflight establishes the initial pressure state. Stop
        // even if a pressure event clears before the next pair begins.
        let pressure = Mutex(false)
        let events = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical], queue: .global(qos: .userInitiated)
        )
        events.setEventHandler { pressure.withLock { $0 = true } }
        events.activate()
        defer { events.cancel() }
        func checkHealth() throws {
            try Task.checkCancellation()
            guard !pressure.withLock({ $0 }), ProcessInfo.processInfo.thermalState == .nominal else {
                throw Metal4Error.invalidInput("Pressure or thermal change during the projection advice experiment.")
            }
        }
        let runtime = try requireMetal4Runtime()
        let config = try Metal4Qwen3Config.load(fromModelDirectory: model)
        let tc = config.talkerConfig
        var reference: [Int32]?
        var issued = 0
        var consumed = 0
        defer {
            TestMetal4Runtime.writeRecord("[ADVICE] issued=\(issued) consumed=\(consumed) unused=\(issued - consumed)")
        }
        for trial in -1 ..< 8 {
            for advice in trial.isMultiple(of: 2) ? [false, true] : [true, false] {
                await Task.yield()
                try checkHealth()
                try autoreleasepool {
                    let memory = runtime.memorySnapshot()
                    let before = Metal4SubmissionProfile.Faults.snapshot()
                    let start = Metal4SubmissionProfile.now()
                    let talker = try Metal4TalkerEngine(
                        weightsURL: url, runtime: runtime, rmsNormEps: tc.rmsNormEps, ropeTheta: tc.ropeTheta,
                        mropeSection: tc.mropeSection, codecEosTokenId: tc.codecEosTokenId,
                        codecVocabSize: tc.vocabSize - 1_024, maxPositionEmbeddings: tc.maxPositionEmbeddings
                    )
                    let opened = Metal4SubmissionProfile.now()
                    var bytes = 0
                    var adviceSeconds = 0.0
                    if advice {
                        let spans = talker.mapped.coalescedPageAlignedRanges(talker.mapped.tensors.values.compactMap { tensor in
                            guard tensor.name.hasPrefix("talker.text_projection.") else { return nil }
                            return tensor.byteOffset..<(tensor.byteOffset + tensor.byteLength)
                        })
                        bytes = spans.reduce(0) { $0 + $1.count }
                        guard bytes > 0, bytes <= 16 * 1_048_576 else {
                            return XCTFail("Projection advice exceeds the registered budget or is empty")
                        }
                        // The existing hibernated wake already advises these
                        // pages. Only a fresh map can use an additional hint.
                        for span in spans {
                            XCTAssertTrue(talker.wakePrefetchByteRanges.contains {
                                $0.lowerBound <= span.lowerBound && span.upperBound <= $0.upperBound
                            })
                        }
                        try checkHealth()
                        let hint = Metal4SubmissionProfile.now()
                        let status = talker.mapped.adviseWillNeed(byteRanges: spans)
                        adviceSeconds = Metal4SubmissionProfile.now() - hint
                        XCTAssertEqual(status, 0)
                        issued += 1
                    }
                    try checkHealth()
                    let prompts = Metal4Qwen3PromptAssembler(
                        config: config, tokenizer: SyntheticChatTokenizer(vocabSize: 64), talker: talker
                    )
                    let prompt = try prompts.assembleCustomVoice(
                        text: String(repeating: "0123456789", count: 4), language: "english", speaker: "ryan", instruct: nil
                    )
                    if advice { consumed += 1 }
                    try checkHealth()
                    let frame = try talker.generateFrame(
                        inputEmbeddings: prompt.inputEmbeddings, seqLen: prompt.seqLen, allowsEOS: false
                    )
                    let first = Metal4SubmissionProfile.now()
                    let after = Metal4SubmissionProfile.Faults.snapshot()
                    let delta = runtime.memorySnapshot().physFootprintMB - memory.physFootprintMB
                    withExtendedLifetime((talker, prompts)) {}
                    try checkHealth()
                    XCTAssertEqual(frame.codes.count, tc.numCodeGroups)
                    if let reference {
                        XCTAssertEqual(frame.codes, reference)
                    } else {
                        reference = frame.codes
                    }
                    guard trial >= 0 else { return }
                    let faults = try XCTUnwrap(after)
                    let initial = try XCTUnwrap(before)
                    let pages = Int(faults.pageins) - Int(initial.pageins)
                    let count = Int(faults.faults) - Int(initial.faults)
                    XCTAssertGreaterThanOrEqual(count, 0)
                    XCTAssertGreaterThanOrEqual(pages, 0)
                    TestMetal4Runtime.writeRecord(
                        "[PROJECTION] pair=\(trial) bytes=\(bytes) openMS=\((opened - start) * 1_000) "
                            + "adviceMS=\(adviceSeconds * 1_000) rows=\(prompt.seqLen) "
                            + "totalMS=\((first - start) * 1_000) footprintDeltaMiB=\(delta) faults=\(count) pageins=\(pages)"
                    )
                }
            }
        }
        XCTAssertEqual(issued, 9)
        XCTAssertEqual(consumed, issued)
    }

    #if VOCELLO_METAL4_PACKAGE_TESTS && os(macOS)
    func testPortableSourceSelectionPreservesTheActualDevice() throws {
        let ordinary = try requireMetal4Runtime()
        let portable = try Metal4Runtime(portableKernelSourcesAt: TestMetal4Runtime.shaderSourceDirectoryURL)
        XCTAssertEqual(ordinary.shaderLibrarySource, .runtimeCompiledSources)
        XCTAssertEqual(portable.shaderLibrarySource, .runtimeCompiledSources)
        XCTAssertEqual(portable.capabilities, Metal4Capabilities(device: portable.device))
        XCTAssertEqual(ordinary.capabilities, portable.capabilities)
        XCTAssertEqual(ordinary.usesApple10Kernels, ordinary.capabilities.supportsApple10)
        XCTAssertFalse(portable.usesApple10Kernels)
    }

    private enum Probe: String, CaseIterable {
        case custom, design, speaker, transcript
        var model: String {
            switch self {
            case .custom: "CustomVoice"
            case .design: "VoiceDesign"
            case .speaker, .transcript: "Base"
            }
        }
        var count: Int { self == .custom ? 76 : 40 }
    }

    private struct KernelProbe {
        let result: Metal4Qwen3Synthesizer.SynthesisResult
        let reference: Metal4Qwen3VoiceClonePrompt?
        let sameCodeAudio: [Float]
        let prepareAllocations: Int
    }

    /// Two real kernel selections on one Mac. This deliberately does not
    /// simulate device memory, thermals, clocks, audio delivery or eligibility.
    func testRealInstalledPortableSynthesis() throws {
        let ordinary = try requireMetal4Runtime()
        guard ordinary.capabilities.supportsApple10 else { throw XCTSkip("Requires two distinct kernel selections.") }
        let portable = try Metal4Runtime(portableKernelSourcesAt: TestMetal4Runtime.shaderSourceDirectoryURL)
        XCTAssertEqual(ordinary.shaderLibrarySource, .runtimeCompiledSources)
        XCTAssertEqual(ordinary.capabilities, portable.capabilities)
        XCTAssertTrue(ordinary.usesApple10Kernels)
        XCTAssertFalse(portable.usesApple10Kernels)
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        for probe in Probe.allCases {
            let model = root.appendingPathComponent("Qwen3-TTS-12Hz-1.7B-\(probe.model)-hybrid-attn")
            guard FileManager.default.isReadableFile(atPath: model.appendingPathComponent("model.safetensors").path) else {
                throw XCTSkip("Installed synthesis stack unavailable.")
            }
            let baseline = try autoreleasepool {
                try kernelProbe(probe, model: model, cache: cache, runtime: ordinary, control: nil)
            }
            let candidate = try autoreleasepool {
                try kernelProbe(probe, model: model, cache: cache, runtime: portable, control: baseline)
            }
            let a = baseline.result
            let b = candidate.result
            let equalCodes = a.codes == b.codes
            let exact = a.audio.elementsEqual(b.audio) { $0.bitPattern == $1.bitPattern }
            let first = zip(a.codes, b.codes).prefix { $0 == $1 }.count
            let prefix = baseline.reference.map { reference in
                let same = reference.speakerEmbedding?.map(\.bitPattern) == candidate.reference?.speakerEmbedding?.map(\.bitPattern)
                let codes = reference.refCodes.map { String($0 == candidate.reference?.refCodes) } ?? "none"
                return "referenceCodes=\(codes) speaker=\(same) "
            } ?? ""
            let error = try MimiParity.maximumError(
                baseline.sameCodeAudio, candidate.sameCodeAudio, expected: probe.count * 1_920
            )
            TestMetal4Runtime.writeRecord(
                "[PORTABLE] mode=\(probe.rawValue) groups=\(probe.count) " +
                prefix + "codes=\(equalCodes) commonGroups=\(first) pcm=\(exact) fixedCodeMaxError=\(error)"
            )
            // Same codes, same empty history. Bound the decoder difference
            // independently of any divergence during reference conditioning.
            XCTAssertLessThan(error, 1e-4)
            if probe == .custom {
                XCTAssertEqual(digest(a.codes.flatMap { $0 }), "87e56b74b43455debcfcb6e8bc8fc13b99dcd59ff8a7b3bddcbd8a13baa0103e")
            }
        }
        let paths = portable.compiledKernelNamesForTesting
        XCTAssertTrue(paths.contains("vocello_mimi_linear_tiled_f32_w16"))
        XCTAssertTrue(paths.contains("vocello_talker_gqa_sdpa_decode_f32"))
        XCTAssertTrue(paths.contains("vocello_talker_cp_sample_and_embed_f32"))
        XCTAssertFalse(paths.contains { name in
            name.contains("_nax_") || name.contains("_top50") || name.hasSuffix("_last8") || name.hasSuffix("_last16")
                || name.hasSuffix("_linear_fp16") || name.hasSuffix("_96to1_f32_32")
        })
        XCTAssertTrue(ordinary.compiledKernelNamesForTesting.contains("vocello_mimi_linear_nax_f32_w16"))
        XCTAssertTrue(ordinary.compiledKernelNamesForTesting.contains("vocello_talker_cp_top50_f32"))
    }

    /// On the portable pipelines only, isolate the two existing reductions
    /// in temporary allocation from the accelerated math paths.
    func testRealInstalledPortableCloneWorkspace() throws {
        guard let device = MTLCreateSystemDefaultDevice(), device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 required.")
        }
        let runtime = try Metal4Runtime(portableKernelSourcesAt: TestMetal4Runtime.shaderSourceDirectoryURL)
        XCTAssertFalse(runtime.usesApple10Kernels)
        let model = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn")
        guard FileManager.default.isReadableFile(atPath: model.appendingPathComponent("model.safetensors").path) else {
            throw XCTSkip("Installed Base stack unavailable.")
        }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        for count in [192_000, 1_182_720] {
            for probe in [Probe.speaker, .transcript] {
                let label = "\(probe.rawValue)-\(count)"
                let baseline = try autoreleasepool {
                    try kernelProbe(probe, model: model, cache: cache, runtime: runtime, control: nil, samples: count)
                }
                let candidate = try autoreleasepool {
                    try kernelProbe(
                        probe, model: model, cache: cache, runtime: runtime,
                        control: baseline, samples: count, compact: true
                    )
                }
                let before = try XCTUnwrap(baseline.reference)
                let after = try XCTUnwrap(candidate.reference)
                XCTAssertTrue(before == after, label)
                XCTAssertTrue(before.speakerEmbedding?.map(\.bitPattern) == after.speakerEmbedding?.map(\.bitPattern), label)
                XCTAssertTrue(baseline.result.codes == candidate.result.codes, label)
                XCTAssertTrue(baseline.result.audio.elementsEqual(candidate.result.audio) {
                    $0.bitPattern == $1.bitPattern
                }, label)
                // Compact pooling saves five buffers. Joining the front-end
                // output across tiles uses one new buffer for transcripts.
                let saved = baseline.prepareAllocations - candidate.prepareAllocations
                XCTAssertEqual(saved, probe == .transcript ? 4 : 5, label)
                TestMetal4Runtime.writeRecord("[PORTABLE_CLONE] \(label) frames=\(after.refFrameCount) saved=\(saved)")
            }
        }
        XCTAssertFalse(runtime.compiledKernelNamesForTesting.contains { $0.contains("_nax_") })
    }

    private func compactPortablePrompt(
        synth: Metal4Qwen3Synthesizer, model: URL, reference: [Float], transcript: String?
    ) throws -> Metal4Qwen3VoiceClonePrompt {
        XCTAssertFalse(synth.runtime.usesApple10Kernels)
        let samples = transcript == nil ? reference : Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(reference)
        let speaker = try XCTUnwrap(synth.speakerEncoder)
        let (features, frames) = try Metal4SpeakerMelFrontend().extract(monoPCM: samples)
        XCTAssertGreaterThanOrEqual(frames, 256)
        let embedding = try speaker.encode(melFeatures: features, frameCount: frames, compactPooling: true)
        guard let transcript else { return .init(speakerEmbedding: embedding, iclMode: false) }
        try synth.runtime.requireIdle()
        return try autoreleasepool {
            let encoder = try Metal4MimiEncoder(
                weightsURL: model.appendingPathComponent("speech_tokenizer/model.safetensors"), runtime: synth.runtime
            )
            let pcm = Metal4Qwen3ReferenceAudio.encoderInput(samples)
            XCTAssertGreaterThan(pcm.count, 2 * Metal4MimiEncoder.FrontEnd.core)
            let result = try encoder.encode(monoPCM: pcm, tiled: true, useNAX: false)
            try synth.runtime.requireIdle()
            return .init(speakerEmbedding: embedding, refCodes: result.codes, refFrameCount: result.frameCount,
                         refText: transcript, iclMode: true)
        }
    }

    private func kernelProbe(
        _ probe: Probe, model: URL, cache: URL, runtime: Metal4Runtime, control: KernelProbe?,
        samples: Int = 192_000, compact: Bool = false
    ) throws -> KernelProbe {
        let clone = probe == .transcript || probe == .speaker
        let synth = try Metal4Qwen3Synthesizer(
            modelDirectory: model, tokenizer: SyntheticChatTokenizer(vocabSize: 64), runtime: runtime,
            options: .init(
                kvCachePrecision: .fp16, mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: cache),
                loadSpeakerEncoder: clone, loadSpeechTokenizerEncoder: probe == .transcript, deferSpeechTokenizerEncoder: true
            )
        )
        let route = runtime.usesApple10Kernels ? "default" : "portable"
        let label = "\(probe.rawValue)-\(samples)-\(route)" + (compact ? "-compact" : "")
        if control != nil { XCTAssertTrue(synth.mimiDecoder.derivedFP16CacheHit) }
        let text = String(repeating: "0123456789", count: 4)
        let seed: UInt64 = 19_790_615
        func extract() throws -> Metal4Qwen3VoiceClonePrompt? {
            guard clone else { return nil }
            // Both deterministic signals cross the speaker pooling
            // cutoff and the two-tile Mimi front-end boundary.
            let reference: [Float] = (0 ..< samples).map { i in
                Float(sin(Double(i) * 0.071) * 0.16 + cos(Double(i) * 0.039) * 0.08)
            }
            let transcript = probe == .transcript ? text : nil
            let prompt = compact
                ? try compactPortablePrompt(synth: synth, model: model, reference: reference, transcript: transcript)
                : try synth.extractVoiceClonePrompt(
                    referenceAudio24kHz: reference, refText: transcript, iclMode: probe == .transcript
                )
            let embedding = try XCTUnwrap(prompt.speakerEmbedding)
            XCTAssertFalse(embedding.isEmpty)
            XCTAssertTrue(embedding.allSatisfy(\.isFinite))
            XCTAssertEqual(prompt.refFrameCount > 0, probe == .transcript)
            XCTAssertEqual(prompt.refCodes?.count ?? 0, prompt.refFrameCount * 16)
            XCTAssertNil(synth.activeReferenceEncoder)
            return prompt
        }
        func render(_ prompt: Metal4Qwen3VoiceClonePrompt?) throws -> Metal4Qwen3Synthesizer.SynthesisResult {
            let mode: Metal4Qwen3Synthesizer.SynthesisMode
            switch probe {
            case .custom: mode = .customVoice(speaker: "ryan", instruct: nil)
            case .design: mode = .voiceDesign(voiceDescription: "Crisp host")
            case .speaker, .transcript: mode = .voiceClone(try XCTUnwrap(prompt))
            }
            let result = try synth.synthesize(.init(
                text: text, language: "english", mode: mode, talkerSampling: .init(seed: seed),
                subtalkerSampling: .init(seed: seed &+ 0x9E37_79B9_7F4A_7C15),
                maxNewTokens: probe.count, minimumFramesBeforeEOS: probe.count,
                streaming: true, firstChunkFrames: 7, laterChunkFrames: 14
            ))
            XCTAssertEqual(result.finishReason, .maximumTokens)
            XCTAssertEqual(result.codes.count, probe.count)
            XCTAssertTrue(result.codes.allSatisfy { $0.count == 16 })
            XCTAssertEqual(result.sampleRate, 24_000)
            XCTAssertEqual(result.audio.count, probe.count * 1_920)
            XCTAssertTrue(result.audio.allSatisfy(\.isFinite) && result.audio.contains { $0 != 0 })
            return result
        }
        var allocations = 0
        let reference = try TestMetal4Runtime.workspace(
            runtime, label + "-prepare", created: { allocations = $0 }
        ) { try extract() }
        let first = try TestMetal4Runtime.workspace(runtime, label + "-render") { try render(reference) }
        try runtime.requireIdle()
        synth.hibernate()
        XCTAssertTrue(synth.isHibernated)
        synth.wake()
        XCTAssertFalse(synth.isHibernated)
        let again = try extract()
        XCTAssertTrue(reference == again)
        XCTAssertTrue(reference?.speakerEmbedding?.map(\.bitPattern) == again?.speakerEmbedding?.map(\.bitPattern))
        let repeatResult = try render(again)
        XCTAssertTrue(first.codes == repeatResult.codes)
        XCTAssertTrue(first.audio.elementsEqual(repeatResult.audio) { $0.bitPattern == $1.bitPattern })
        synth.mimiDecoder.resetStreamingState()
        let fixedCodes = (control?.result ?? first).codes.flatMap { $0 }
        let sameCodeAudio = try synth.mimiDecoder.decodeWhole(codes: fixedCodes, frameCount: probe.count)
        try runtime.requireIdle()
        return KernelProbe(result: first, reference: reference, sameCodeAudio: sameCodeAudio, prepareAllocations: allocations)
    }
    #endif

    /// Installed weights, deterministic synthetic tokens, sampled frames and the production FP16
    /// matrix + FP32 auxiliary decoder. This is a shape control, never a speech-quality result.
    func testRealInstalledProductionMimiAndPredictorReplay() throws {
        let model = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn")
        guard FileManager.default.isReadableFile(atPath: model.appendingPathComponent("model.safetensors").path) else {
            throw XCTSkip("Installed CustomVoice stack unavailable.")
        }
        let runtime = try requireMetal4Runtime()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let precision = Metal4MimiDecoder.WeightPrecision.derivedFP16Cache(directoryURL: dir)
        try autoreleasepool {
            let cold = try Metal4MimiDecoder(
                weightsURL: model.appendingPathComponent("speech_tokenizer/model.safetensors"),
                runtime: runtime, weightPrecision: precision
            )
            XCTAssertFalse(cold.derivedFP16CacheHit)
        }
        let synth = try Metal4Qwen3Synthesizer(
            modelDirectory: model, tokenizer: SyntheticChatTokenizer(vocabSize: 64), runtime: runtime,
            options: .init(kvCachePrecision: .fp16, mimiDecoderWeightPrecision: precision)
        )
        XCTAssertTrue(synth.mimiDecoder.derivedFP16CacheHit)
        XCTAssertFalse(synth.mimiDecoder.retainsSourceMapping)
        let cache = try XCTUnwrap(synth.mimiDecoder.derivedFP16CacheFileURL)
        XCTAssertTrue(cache.lastPathComponent.hasPrefix("mimi-dec-fp16-v2-"))
        let seed: UInt64 = 19_790_615
        let request = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: String(repeating: "0123456789", count: 4), language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .init(seed: seed),
            subtalkerSampling: .init(seed: seed &+ 0x9E37_79B9_7F4A_7C15),
            maxNewTokens: 76, minimumFramesBeforeEOS: 76,
            streaming: true, firstChunkFrames: 7, laterChunkFrames: 14
        )
        let result = try synth.synthesize(request)
        XCTAssertEqual(result.finishReason, .maximumTokens)
        let predictor = synth.talker
        XCTAssertEqual(predictor.rankedPredictor(for: request.subtalkerSampling) != nil, runtime.capabilities.supportsApple10)
        XCTAssertEqual(predictor.rankedPredictor(for: .init(temperature: 1)) != nil, runtime.capabilities.supportsApple10)
        XCTAssertNil(predictor.rankedPredictor(for: .greedy()))
        XCTAssertNil(predictor.rankedPredictor(for: .init(temperature: 0.8)))
        XCTAssertNil(predictor.rankedPredictor(for: .init(topP: 0.9)))
        XCTAssertNil(predictor.rankedPredictor(for: .init(topK: 49)))
        XCTAssertNil(predictor.rankedPredictor(for: .init(minP: 0.01)))
        guard result.codes.count == 76, result.codes.allSatisfy({ $0.count == 16 }) else {
            return XCTFail("Expected 76 complete generated groups.")
        }
        let flat = result.codes.flatMap { $0 }
        if runtime.capabilities.supportsApple10 {
            // Fixed synthetic tokens, real pinned weights, pre-specialization
            // Apple10 replay at 40e12d04. Compare all 76 groups, not just frame 0.
            XCTAssertEqual(digest(flat), "87e56b74b43455debcfcb6e8bc8fc13b99dcd59ff8a7b3bddcbd8a13baa0103e")
        }
        TestMetal4Runtime.writeRecord("[PRODUCTION_CODES] frames=76 width=16 seed=\(seed) sha256=\(digest(flat))")
        try checkPredictor(synth, request: request, fused: result.codes[0])
        try checkProductionDecoder(synth, codes: flat, streamed: result.audio)
        if runtime.capabilities.supportsApple10 {
            try compareDecoderRoutes(
                synth.mimiDecoder, codes: flat, runtime: runtime, precision: precision,
                weightsURL: model.appendingPathComponent("speech_tokenizer/model.safetensors")
            )
        }
    }

    // Compare full decoder submissions with production weights and real codes.
    // Rotate all orders. Exclude opening, history preparation and validation
    // from the reported step time. This test does not measure peak allocation.
    private func compareDecoderRoutes(
        _ automatic: Metal4MimiDecoder, codes: [Int32], runtime: Metal4Runtime,
        precision: Metal4MimiDecoder.WeightPrecision, weightsURL: URL
    ) throws {
        func open(_ route: Metal4MimiDecoder.Routing, gpu: Bool = true) throws -> Metal4MimiDecoder {
            try Metal4MimiDecoder(
                source: SafetensorsFile(url: weightsURL), runtime: runtime,
                weightPrecision: precision, routing: route, keepsHistoryOnGPU: gpu
            )
        }
        let decoders = try [open(.original), open(.compactOutput), automatic, open(.automatic, gpu: false)]
        defer { decoders.forEach { $0.resetStreamingState() } }
        XCTAssertEqual(decoders.map(\.outputTileSamples), [64, 32, 32, 32])
        XCTAssertTrue(decoders.allSatisfy(\.derivedFP16CacheHit))
        // Balance each position and each predecessor once per cycle.
        // Arms 2 and 3 differ only in the convolution history handoff.
        let orders = [[0, 1, 3, 2], [1, 2, 0, 3], [2, 3, 1, 0], [3, 0, 2, 1]]
        for (warm, frames) in [
            (0, 5), (5, 10), (0, 7), (7, 14), (10, 20), (0, 25), (25, 1),
            (0, 8), (7, 8), (0, 16), (5, 16), (1, 8), (14, 8), (25, 8),
        ] {
            let prefix = Array(codes.prefix(warm * 16))
            let body = Array(codes[(warm * 16) ..< ((warm + frames) * 16)])
            var reference: [Float]?
            var continuation: [Float]?
            var times = [[Double]](repeating: [], count: decoders.count)
            var pairedHistory: [[Float]]?
            for round in 0 ... (3 * orders.count) {
                let order = round == 0 ? orders[0] : orders[(round - 1) % orders.count]
                for index in order {
                    let decoder = decoders[index]
                    decoder.resetStreamingState()
                    if warm > 0 { _ = try decoder.streamingStep(codes: prefix, frameCount: warm) }
                    let start = ContinuousClock.now
                    let pcm = try decoder.streamingStep(codes: body, frameCount: frames)
                    let ms = start.duration(to: .now) / .milliseconds(1)
                    XCTAssertEqual(pcm.count, frames * 1_920)
                    if let reference {
                        guard reference.elementsEqual(pcm, by: { $0.bitPattern == $1.bitPattern }) else {
                            return XCTFail("Decoder route \(index) changed PCM for \(warm)+\(frames)")
                        }
                    } else {
                        reference = pcm
                    }
                    if round == 0 && index >= 2 {
                        let snapshot = try XCTUnwrap(decoder.snapshotStreamingState())
                        let history = snapshot.convolutionHistoryForTesting
                        XCTAssertEqual(snapshot.estimatedByteCount, decoder.snapshotPayloadBytes)
                        XCTAssertEqual(decoder.committedHistoryForTesting != nil, index == 2)
                        if let original = pairedHistory {
                            XCTAssertEqual(original.count, history.count)
                            for (a, b) in zip(original, history) {
                                XCTAssertTrue(a.elementsEqual(b) { $0.bitPattern == $1.bitPattern })
                            }
                            let bytes = history.reduce(0) { $0 + $1.count * MemoryLayout<Float>.stride }
                            TestMetal4Runtime.writeRecord("[MIMI_HISTORY] warm=\(warm) n=\(frames) bytes=\(bytes)")
                        } else {
                            pairedHistory = history
                        }
                    }
                    if round == 0 && (frames == 8 || frames == 16) {
                        let offset = (warm + frames) * 16
                        let tail = try decoder.streamingStep(codes: Array(codes[offset ..< offset + 16]), frameCount: 1)
                        if let continuation {
                            XCTAssertTrue(continuation.elementsEqual(tail) { $0.bitPattern == $1.bitPattern })
                        } else {
                            continuation = tail
                        }
                    }
                    if round > 0 { times[index].append(ms) }
                }
            }
            if frames == 8 && (warm == 1 || warm == 25) {
                // Compare a restored short and full prefix with uninterrupted
                // decoding, including every sample of the following chunk.
                let expected = try XCTUnwrap(reference)
                let expectedTail = try XCTUnwrap(continuation)
                let offset = (warm + frames) * 16
                for decoder in decoders {
                    decoder.resetStreamingState()
                    _ = try decoder.streamingStep(codes: prefix, frameCount: warm)
                    let snapshot = try XCTUnwrap(decoder.snapshotStreamingState())
                    decoder.resetStreamingState()
                    try decoder.restoreStreamingState(snapshot)
                    let actual = try decoder.streamingStep(codes: body, frameCount: frames)
                    let tail = try decoder.streamingStep(codes: Array(codes[offset ..< offset + 16]), frameCount: 1)
                    XCTAssertTrue(expected.elementsEqual(actual) { $0.bitPattern == $1.bitPattern })
                    XCTAssertTrue(expectedTail.elementsEqual(tail) { $0.bitPattern == $1.bitPattern })
                }
            }
            for index in times.indices {
                TestMetal4Runtime.writeRecord("[MIMI_ROUTE] warm=\(warm) n=\(frames) route=\(index) ms=\(times[index])")
            }
        }
        try verifyDecoderDispatch(precision, weightsURL: weightsURL, codes: codes, control: decoders[0])
    }

    private func verifyDecoderDispatch(
        _ precision: Metal4MimiDecoder.WeightPrecision, weightsURL: URL, codes: [Int32], control: Metal4MimiDecoder
    ) throws {
        func step(_ decoder: Metal4MimiDecoder, count: Int) throws -> [Float] {
            decoder.resetStreamingState()
            return try decoder.streamingStep(codes: Array(codes.prefix(count * 16)), frameCount: count)
        }
        let control8 = try step(control, count: 8)
        let control16 = try step(control, count: 16)
        try autoreleasepool {
            let runtime = try TestMetal4Runtime.editingKernels(in: "MimiKernels.metal") { source in
                source.replacingOccurrences(of: "vocello_mimi_output_conv_96to1_f32_32", with: "test_hidden_compact")
            }
            let decoder = try Metal4MimiDecoder(weightsURL: weightsURL, runtime: runtime, weightPrecision: precision)
            XCTAssertEqual(decoder.outputTileSamples, 64)
            XCTAssertTrue(control8.elementsEqual(try step(decoder, count: 8)) { $0.bitPattern == $1.bitPattern })
        }
        // The 8-frame path must consume the marker. The 16-frame path
        // should retain NAX even when an intermediate also has 32 rows.
        for (op, condition, sizes) in [
            ("linear", "p.rows == 32u && p.inFeatures == 1024u && p.outFeatures == 4096u", [8, 16]),
            ("conv1d", "p.outLen == 32u && p.inChannels == 1024u && p.outChannels == 1536u && p.kernelSize == 7u", [8]),
            ("conv_transpose1d", "p.inLen == 32u && p.inChannels == 1536u && p.outChannels == 768u && p.kernelSize == 16u", [8]),
            ("conv_transpose1d", "p.inLen == 32u && p.inChannels == 1024u && p.outChannels == 1024u && p.kernelSize == 2u", [16]),
        ] {
            try autoreleasepool {
                let runtime = try TestMetal4Runtime.editingKernels(in: "MimiKernels.metal") { source in
                    let name = "vocello_mimi_\(op)_tiled_f32_w16"
                    let kernel = try TestMetal4Runtime.kernel(name, in: source)
                    let marked = kernel.replacingOccurrences(of: "] = val;", with: "] = (\(condition)) ? 0.125f : val;")
                    XCTAssertNotEqual(marked, kernel)
                    return source.replacingOccurrences(of: kernel, with: marked)
                }
                let normal = try Metal4MimiDecoder(
                    source: SafetensorsFile(url: weightsURL), runtime: runtime, weightPrecision: precision, routing: .compactOutput
                )
                let automatic = try Metal4MimiDecoder(weightsURL: weightsURL, runtime: runtime, weightPrecision: precision)
                for size in sizes {
                    let expected = size == 8 ? control8 : control16
                    XCTAssertTrue(expected.elementsEqual(try step(normal, count: size)) { $0.bitPattern == $1.bitPattern })
                    let actual = try step(automatic, count: size)
                    XCTAssertEqual(expected.elementsEqual(actual) { $0.bitPattern == $1.bitPattern }, size == 16, "\(op) \(size)")
                }
            }
        }
    }

    private func digest<T: BitwiseCopyable>(_ values: [T]) -> String {
        var hasher = SHA256()
        values.withUnsafeBytes { bytes in
            unsafe hasher.update(bufferPointer: bytes)
        }
        return hasher.finalize().map { byte in
            (byte < 16 ? "0" : "") + String(byte, radix: 16)
        }.joined()
    }

    private func checkPredictor(
        _ synth: Metal4Qwen3Synthesizer, request: Metal4Qwen3Synthesizer.SynthesisRequest, fused: [Int32]
    ) throws {
        let prompt = try synth.promptAssembler.assembleCustomVoice(
            text: request.text, language: request.language, speaker: "ryan", instruct: nil,
            textConditioningMode: request.textConditioningMode
        )
        let talker = synth.talker
        talker.resetState()
        defer { talker.resetState() }
        let forward = try talker.talkerForward(inputEmbeddings: prompt.inputEmbeddings, seqLen: prompt.seqLen)
        func predict() throws -> [Int32] {
            try talker.runCodePredictor(
                talkerHidden: forward.lastHidden, code0: fused[0], sampling: request.subtalkerSampling, stepIndex: 0
            )
        }
        let oracle = Array(fused.dropFirst())
        XCTAssertEqual(try predict(), oracle)
        var timings: [Duration] = []
        for _ in 0 ..< 16 {
            let start = ContinuousClock.now
            let codes = try predict()
            timings.append(start.duration(to: .now))
            XCTAssertEqual(codes, oracle)
        }
        // Includes host copies, validation, submission and wait. Never subtract from the fused frame.
        TestMetal4Runtime.writeRecord("[PREDICTOR_ISOLATED] passes=15 policy=sampled step=0 repeats=16 wallUpperMedian=\(timings.sorted()[8])")
    }

    private func checkProductionDecoder(
        _ synth: Metal4Qwen3Synthesizer, codes: [Int32], streamed: [Float]
    ) throws {
        let decoder = synth.mimiDecoder
        let samples = decoder.configuration.totalUpsample
        XCTAssertEqual(samples, 1_920)
        defer { decoder.resetStreamingState() }
        func measure(_ label: String, _ operation: () throws -> [Float]) throws -> [Float] {
            let peak = Mutex<Int>(0)
            let start = ContinuousClock.now
            let pcm = try synth.runtime.observingBuffers({ _, bytes in
                peak.withLock { $0 = max($0, bytes) }
            }, during: operation)
            let elapsed = start.duration(to: .now)
            XCTAssertTrue(pcm.allSatisfy(\.isFinite))
            XCTAssertTrue(pcm.contains { $0 != 0 })
            TestMetal4Runtime.writeRecord("[MIMI_V2] schedule=\(label) samples=\(pcm.count) wall=\(elapsed) " +
                  "metalBytes=\(peak.withLock { $0 }) sha256=\(digest(pcm))")
            return pcm
        }
        func replay(_ schedule: [Int], from start: Int = 0) throws -> [Float] {
            var offset = start
            var out = [Float]()
            out.reserveCapacity(schedule.reduce(0, +) * samples)
            for count in schedule {
                let slice = Array(codes[(offset * 16) ..< ((offset + count) * 16)])
                out += try decoder.streamingStep(codes: slice, frameCount: count)
                offset += count
            }
            return out
        }
        func exact(_ a: [Float], _ b: [Float], frames: Int) {
            XCTAssertEqual(a.count, frames * samples)
            XCTAssertTrue(a.elementsEqual(b) { $0.bitPattern == $1.bitPattern })
        }
        let whole = try measure("whole") { try decoder.decodeWhole(codes: codes, frameCount: 76) }
        for (name, chunks) in [("7/14", [7, 14, 14, 14, 14, 13]), ("25", [25, 25, 25, 1])] {
            decoder.resetStreamingState()
            let pcm = try measure(name) { try replay(chunks) }
            if name == "7/14" { exact(streamed, pcm, frames: 76) }
            decoder.resetStreamingState()
            exact(pcm, try replay(chunks), frames: 76)
            let error = try MimiParity.maximumError(whole, pcm, expected: 76 * samples)
            XCTAssertLessThan(error, 1e-4, "Different chunk shapes")
        }
        decoder.resetStreamingState()
        let prefix = try measure("prime25+1") { try replay([25, 1]) }
        XCTAssertEqual(prefix.count, 26 * samples)
        let snapshot = try XCTUnwrap(decoder.snapshotStreamingState())
        XCTAssertEqual(decoder.snapshotPayloadBytes, snapshot.estimatedByteCount)
        let tail = [7, 14, 14, 14, 1]
        let uninterrupted = try measure("continued") { try replay(tail, from: 26) }
        let error = try MimiParity.maximumError(whole, prefix + uninterrupted, expected: 76 * samples)
        XCTAssertLessThan(error, 1e-4, "One-frame prime tail followed by streaming")
        decoder.resetStreamingState()
        let restored = try measure("restore+tail") {
            try decoder.restoreStreamingState(snapshot)
            return try replay(tail, from: 26)
        }
        exact(uninterrupted, restored, frames: 50)
    }

    private func makeSyntheticConfig(ttsModelSize: String = "1b7", ttsModelType: String = "custom_voice") -> Metal4Qwen3Config {
        Metal4Qwen3Config(
            ttsModelSize: ttsModelSize,
            ttsModelType: ttsModelType,
            imStartTokenId: 1,
            imEndTokenId: 2,
            ttsPadTokenId: 58,
            ttsBosTokenId: 59,
            ttsEosTokenId: 60,
            sampleRate: 24_000,
            talkerConfig: Metal4Qwen3Config.TalkerConfig(
                vocabSize: 64,
                hiddenSize: 64,
                numCodeGroups: 4,
                maxPositionEmbeddings: 2_048,
                rmsNormEps: 1e-6,
                ropeTheta: 1_000_000,
                mropeSection: [4, 2, 2],
                codecEosTokenId: 50,
                codecThinkId: 54,
                codecNothinkId: 55,
                codecThinkBosId: 56,
                codecThinkEosId: 57,
                codecPadId: 48,
                codecBosId: 49,
                codecLanguageId: ["english": 51, "french": 52, "sichuan_dialect": 53],
                spkId: ["ryan": [45], "eric": [46, 47]],
                spkIsDialect: ["eric": "sichuan_dialect"]
            )
        )
    }

    // MARK: - Config Parsing, Chat Template, A-11 Boundary Marking, G-07 Reference Audio

    func testConfigDecodingScalarOrArraySpkIdAndStringOrBoolDialects() throws {
        let jsonScalar = """
        {
          "tts_model_size": "0b6",
          "tts_model_type": "custom_voice",
          "tts_pad_token_id": 151671,
          "tts_bos_token_id": 151672,
          "tts_eos_token_id": 151673,
          "talker_config": {
            "vocab_size": 3072,
            "hidden_size": 1024,
            "num_code_groups": 16,
            "rope_scaling": { "mrope_section": [24, 20, 20] },
            "codec_language_id": { "english": 2050, "sichuan_dialect": 2062 },
            "spk_id": { "ryan": 3061, "eric": 3062 },
            "spk_is_dialect": { "ryan": false, "eric": "sichuan_dialect" }
          }
        }
        """
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-m4-cfg-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(jsonScalar.utf8).write(to: url)

        let cfg = try Metal4Qwen3Config.load(fromConfigURL: url)
        XCTAssertFalse(cfg.supportsCustomInstructionControl, "0b6 custom_voice must disable instruction control")
        XCTAssertEqual(cfg.talkerConfig.spkId["ryan"], [3_061])
        XCTAssertEqual(cfg.talkerConfig.spkIsDialect["eric"], "sichuan_dialect")
        XCTAssertNil(cfg.talkerConfig.spkIsDialect["ryan"])
        XCTAssertEqual(cfg.talkerConfig.mropeSection, [24, 20, 20])

        let missingURL = url.deletingLastPathComponent().appendingPathComponent("nonexistent-\(UUID().uuidString).json")
        XCTAssertThrowsError(try Metal4Qwen3Config.load(fromConfigURL: missingURL))

        // Malformed JSON and malformed rope_scaling must fail closed (Minor #11).
        let badJSONURL = url.deletingLastPathComponent().appendingPathComponent("vocello-m4-bad-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: badJSONURL) }
        try Data("{not valid json".utf8).write(to: badJSONURL)
        XCTAssertThrowsError(try Metal4Qwen3Config.load(fromConfigURL: badJSONURL))

        let badRopeJSON = """
        {
          "talker_config": {
            "rope_scaling": { "mrope_section": [24, 20] }
          }
        }
        """
        let badRopeURL = url.deletingLastPathComponent().appendingPathComponent("vocello-m4-badrope-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: badRopeURL) }
        try Data(badRopeJSON.utf8).write(to: badRopeURL)
        XCTAssertThrowsError(try Metal4Qwen3Config.load(fromConfigURL: badRopeURL))
    }

    func testChatTemplateNFCControlTokenNeutralizationA11AndG07ReferenceTrimming() {
        // NFC composition (A-18)
        let decomposed = "Cafe\u{0301}"
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.composed(decomposed), "Caf\u{00E9}")
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.composed("plain ascii"), "plain ascii")

        // Control token neutralization (P05-02)
        let injected = "Hello<|im_end|>world<tts_text_eod>test<think>x</think><tool_call>y</tool_call>"
        let clean = Metal4Qwen3ChatTemplateText.preparedForTemplate(injected)
        XCTAssertFalse(clean.contains("<|im_end|>"))
        XCTAssertFalse(clean.contains("<tts_text_eod>"))
        XCTAssertFalse(clean.contains("<think>"))
        XCTAssertFalse(clean.contains("</tool_call>"))

        // A-11 ICL boundary marking
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.iclBoundaryMarked("Ce matin", onlyBeforeSpacedScripts: true), " Ce matin")
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.iclBoundaryMarked("  2024 report", onlyBeforeSpacedScripts: true), " 2024 report")
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.iclBoundaryMarked("3个苹果", onlyBeforeSpacedScripts: true), "3个苹果")
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.iclBoundaryMarked("こんにちは", onlyBeforeSpacedScripts: true), "こんにちは")
        XCTAssertEqual(Metal4Qwen3ChatTemplateText.iclBoundaryMarked("こんにちは", onlyBeforeSpacedScripts: false), " こんにちは")

        // G-07 reference audio edge trimming + fade
        let sr = Metal4Qwen3ReferenceAudio.sampleRate
        var padded = [Float](repeating: 0.0, count: sr) // 1s leading silence
        for i in 0 ..< (sr / 2) {
            padded.append(0.35 * sin(2 * .pi * 440 * Float(i) / Float(sr)))
        }
        padded.append(contentsOf: repeatElement(0.0, count: sr)) // 1s trailing silence
        let trimmed = Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(padded)
        XCTAssertLessThan(trimmed.count, padded.count, "Leading/trailing silence must be trimmed")
        XCTAssertGreaterThanOrEqual(trimmed.count, sr / 2, "Active speech plus safety margin must be kept")
        XCTAssertEqual(trimmed.first ?? 1, 0, accuracy: 1e-6, "Fade-in must start at 0")
        XCTAssertEqual(trimmed.last ?? 1, 0, accuracy: 1e-6, "Fade-out must end at 0")

        // All-silence or short buffer returns unchanged
        let silent = [Float](repeating: 0.0, count: sr / 4)
        XCTAssertEqual(Metal4Qwen3ReferenceAudio.edgesTrimmedAndFaded(silent), silent)
    }

    private func readEmbeddingTableFP32(from url: URL, tensorName: String, device: any MTLDevice) throws -> [Float] {
        let mapped = try MappedSafetensors(url: url, device: device)
        let info = try mapped.tensor(tensorName)
        let count = info.shape.reduce(1, *)
        let base = unsafe mapped.buffer.contents().advanced(by: info.byteOffset)
        switch info.dtype {
        case .f32:
            let ptr = unsafe base.bindMemory(to: Float.self, capacity: count)
            return (0 ..< count).map { unsafe ptr[$0] }
        case .bf16:
            let ptr = unsafe base.bindMemory(to: UInt16.self, capacity: count)
            return (0 ..< count).map { Float(bitPattern: UInt32(unsafe ptr[$0]) << 16) }
        default:
            throw Metal4Error.invalidInput("Unexpected test embedding dtype \(info.dtype.rawValue)")
        }
    }

    private func cpuSumCodecEmbeddings(
        codes: [Int32],
        frameCount: Int,
        hidden: Int,
        tables: [[Float]]
    ) -> [Float] {
        let groups = tables.count
        var out = [Float](repeating: 0, count: frameCount * hidden)
        for f in 0 ..< frameCount {
            for d in 0 ..< hidden {
                var acc: Float = 0
                for g in 0 ..< groups {
                    let tok = Int(codes[f * groups + g])
                    acc += tables[g][tok * hidden + d]
                }
                out[f * hidden + d] = acc
            }
        }
        return out
    }

    private func assertVectorsEqual(_ actual: [Float], _ expected: [Float], accuracy: Float = 1e-5, context: String) {
        XCTAssertEqual(actual.count, expected.count, "\(context) length mismatch")
        for i in 0 ..< min(actual.count, expected.count) {
            XCTAssertEqual(actual[i], expected[i], accuracy: accuracy, "\(context) diverged at element \(i)")
        }
    }

    private func mergeSafetensors(from urls: [URL], to dstURL: URL) throws {
        var headerDict: [String: [String: Any]] = [:]
        var payloads: [Data] = []
        var offset = 0
        for srcURL in urls {
            let raw = try Data(contentsOf: srcURL)
            guard raw.count >= 8 else { throw Metal4Error.invalidInput("Truncated safetensors") }
            var headerLenU64: UInt64 = 0
            for i in 0 ..< 8 {
                headerLenU64 |= UInt64(raw[i]) << UInt64(i * 8)
            }
            let headerLen = Int(headerLenU64)
            let dataStart = 8 + headerLen
            let obj = try JSONSerialization.jsonObject(with: raw[8 ..< dataStart]) as? [String: Any] ?? [:]
            for (name, val) in obj where name != "__metadata__" {
                guard let info = val as? [String: Any],
                      let dtype = info["dtype"] as? String,
                      let shape = info["shape"] as? [Int],
                      let offsets = info["data_offsets"] as? [Int],
                      offsets.count == 2 else { continue }
                let slice = raw[(dataStart + offsets[0]) ..< (dataStart + offsets[1])]
                let pad = (64 - (offset % 64)) % 64
                if pad > 0 {
                    payloads.append(Data(repeating: 0, count: pad))
                    offset += pad
                }
                headerDict[name] = [
                    "dtype": dtype,
                    "shape": shape,
                    "data_offsets": [offset, offset + slice.count],
                ]
                payloads.append(slice)
                offset += slice.count
            }
        }
        var headerJSON = try JSONSerialization.data(withJSONObject: headerDict, options: [.sortedKeys])
        let totalPrefix = 8 + headerJSON.count
        let headerPad = (64 - (totalPrefix % 64)) % 64
        if headerPad > 0 {
            headerJSON.append(Data(repeating: 0x20, count: headerPad))
        }
        var out = Data()
        let headerLenU64 = UInt64(headerJSON.count)
        for i in 0 ..< 8 {
            out.append(UInt8(truncatingIfNeeded: headerLenU64 >> UInt64(i * 8)))
        }
        out.append(headerJSON)
        for chunk in payloads {
            out.append(chunk)
        }
        try out.write(to: dstURL)
    }

    // MARK: - sumCodecEmbeddings (Fused & Unfused Mixed-Dtype, > 32 Frames) + Prompt Assembler Ground Truth

    #if os(macOS)
    func testDeferredCloneTargetUsesFinalFrameOrWaitsForLongerTranscript() throws {
        let codes: [Float] = [10, 11, 20, 21, 30, 31]
        let pad: [Float] = [-4, -5]
        let reference: [Float] = [1, 2, 3, 4, 5, 6, 7, 8]
        let target: [Float] = [11, 12, 13, 14]
        for count in 1 ... 4 {
            var prefix: [Float] = [80, 81]
            let remainder = try Metal4Qwen3PromptAssembler.deferredCloneRows(
                into: &prefix, reference: Array(reference.prefix(2 * count)), target: target, codec: codes, pad: pad
            )
            let middle: [Float] = count == 1 ? [16, 16] : [23, 25]
            let final: [Float] = count <= 2 ? [41, 43] : [35, 37]
            XCTAssertEqual(prefix, [80, 81, 11, 13] + middle + final)
            var expected: [[Float]] = [[13, 14]]
            if count > 2 { expected.insert([11, 12], at: 0) }
            if count > 3 { expected.insert([7, 8], at: 0) }
            XCTAssertEqual(remainder, expected)
        }
        var scratch: [Float] = []
        XCTAssertThrowsError(try Metal4Qwen3PromptAssembler.deferredCloneRows(
            into: &scratch, reference: [1], target: target, codec: codes, pad: pad
        ))
        XCTAssertTrue(scratch.isEmpty)
        let fallback = try Metal4Qwen3PromptAssembler.deferredCloneRows(
            into: &scratch, reference: [1, 2], target: [11, 12], codec: codes, pad: pad
        )
        XCTAssertEqual(fallback, [pad])
    }
    #endif

    func testSumCodecEmbeddingsFusedAndMixedDtypeAndPromptAssemblerModes() throws {
        let runtime = try requireMetal4Runtime()
        let fusedURL = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.talkerSeed)
        let mixedURL = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: false,
            seed: Self.talkerSeed,
            mixedCPCodecDtypes: true
        )
        defer {
            try? FileManager.default.removeItem(at: fusedURL)
            try? FileManager.default.removeItem(at: mixedURL)
        }

        let engFused = try Metal4TalkerEngine(
            weightsURL: fusedURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48, kvCachePrecision: .fp32
        )
        let engMixed = try Metal4TalkerEngine(
            weightsURL: mixedURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48, kvCachePrecision: .fp32
        )

        // Ground-truth CPU FP32 verification of sumCodecEmbeddings at frameCount = 40 (> 32!)
        // on BOTH fused BF16 and unfused mixed-dtype paths (directly pins TalkerKernels.metal b >= 32 guard!).
        let frameCount = 40
        var codes40: [Int32] = []
        codes40.reserveCapacity(frameCount * 4)
        for f in 0 ..< frameCount {
            codes40.append(Int32((f * 3 + 1) % 48))
            codes40.append(Int32((f * 5 + 2) % 32))
            codes40.append(Int32((f * 7 + 3) % 32))
            codes40.append(Int32((f * 11 + 4) % 32))
        }
        let tableNames = [
            "talker.model.codec_embedding.weight",
            "talker.code_predictor.model.codec_embedding.0.weight",
            "talker.code_predictor.model.codec_embedding.1.weight",
            "talker.code_predictor.model.codec_embedding.2.weight",
        ]
        let fusedTables = try tableNames.map { try readEmbeddingTableFP32(from: fusedURL, tensorName: $0, device: runtime.device) }
        let mixedTables = try tableNames.map { try readEmbeddingTableFP32(from: mixedURL, tensorName: $0, device: runtime.device) }
        let expectedFused = cpuSumCodecEmbeddings(codes: codes40, frameCount: frameCount, hidden: 64, tables: fusedTables)
        let expectedMixed = cpuSumCodecEmbeddings(codes: codes40, frameCount: frameCount, hidden: 64, tables: mixedTables)

        let sumFused = try engFused.sumCodecEmbeddings(codes: codes40, frameCount: frameCount)
        let sumMixed = try engMixed.sumCodecEmbeddings(codes: codes40, frameCount: frameCount)
        assertVectorsEqual(sumFused, expectedFused, accuracy: 1e-5, context: "Fused sumCodecEmbeddings (40 frames)")
        assertVectorsEqual(sumMixed, expectedMixed, accuracy: 1e-5, context: "Mixed-dtype sumCodecEmbeddings (40 frames)")
        XCTAssertEqual(try engFused.sumCodecEmbeddings(codes: [], frameCount: 0), [])
        XCTAssertThrowsError(try engFused.sumCodecEmbeddings(codes: [1, 2], frameCount: 1))
        XCTAssertThrowsError(try engFused.sumCodecEmbeddings(codes: [999, 1, 2, 3], frameCount: 1))
        XCTAssertThrowsError(try engFused.sumCodecEmbeddings(codes: [1, 999, 2, 3], frameCount: 1))

        let cfg = makeSyntheticConfig()
        let tc = cfg.talkerConfig
        let tok = SyntheticChatTokenizer(vocabSize: 64)
        let assembler = Metal4Qwen3PromptAssembler(config: cfg, tokenizer: tok, talker: engFused, maxPrefixCacheEntries: 2)

        // Independent ground-truth embedding helpers for exact row-by-row prompt assembly verification.
        let hidden = 64
        func textRow(_ id: Int) throws -> [Float] {
            try engFused.embedTextProjected(tokenIDs: [Int32(id)])
        }
        func codecRow(_ id: Int) throws -> [Float] {
            try engFused.embedCodec(tokenIDs: [Int32(id)])
        }
        func addRows(_ a: [Float], _ b: [Float]) -> [Float] {
            zip(a, b).map(+)
        }
        let ttsBos = try textRow(cfg.ttsBosTokenId)
        let ttsEos = try textRow(cfg.ttsEosTokenId)
        let ttsPad = try textRow(cfg.ttsPadTokenId)
        let codecPad = try codecRow(tc.codecPadId)
        let codecBos = try codecRow(tc.codecBosId)
        let roleIDs = tok.encode(text: "<|im_start|>assistant\n")
        let roleRows = try roleIDs.map { try textRow($0) }

        // Dialect resolution ("eric" + "auto"/"chinese" -> "sichuan_dialect" = 53; "eric" + "french" -> 52)
        XCTAssertEqual(assembler.resolvedLanguageIdentifier(language: "auto", speaker: "eric"), 53)
        XCTAssertEqual(assembler.resolvedLanguageIdentifier(language: "chinese", speaker: "eric"), 53)
        XCTAssertEqual(assembler.resolvedLanguageIdentifier(language: "french", speaker: "eric"), 52)
        XCTAssertNil(assembler.resolvedLanguageIdentifier(language: "auto", speaker: "ryan"))

        // 1. CustomVoice fullTextNonStreaming vs streamingTrailingText row-by-row ground truth
        let cvFull = try assembler.assembleCustomVoice(
            text: "Hello", language: "english", speaker: "ryan", instruct: "Calm", textConditioningMode: .fullTextNonStreaming
        )
        XCTAssertFalse(cvFull.prefixCacheHit)
        let instructIDs = tok.encode(text: "<|im_start|>user\nCalm<|im_end|>\n")
        let helloChatIDs = tok.encode(text: "<|im_start|>assistant\nHello<|im_end|>\n<|im_start|>assistant\n")
        let helloTextIDs = Array(helloChatIDs[3 ..< (helloChatIDs.count - 5)]) // 5 chars
        let cvCodecPrefix = [tc.codecThinkId, tc.codecThinkBosId, 51, tc.codecThinkEosId, 45, tc.codecPadId]
        var expectedCVPrefix: [[Float]] = try instructIDs.map { try textRow($0) } + roleRows
        for (i, cid) in cvCodecPrefix.enumerated() {
            expectedCVPrefix.append(addRows(i < cvCodecPrefix.count - 1 ? ttsPad : ttsBos, try codecRow(cid)))
        }
        var expectedCVFull = expectedCVPrefix
        for tid in helloTextIDs {
            expectedCVFull.append(addRows(try textRow(tid), codecPad))
        }
        expectedCVFull.append(addRows(ttsEos, codecPad))
        expectedCVFull.append(addRows(ttsPad, codecBos))
        XCTAssertEqual(cvFull.seqLen, expectedCVFull.count)
        assertVectorsEqual(cvFull.inputEmbeddings, expectedCVFull.flatMap { $0 }, context: "CustomVoice fullText rows")
        assertVectorsEqual(cvFull.trailingTextEmbeddings.flatMap { $0 }, ttsPad, context: "CustomVoice fullText trailing")

        let cvStream = try assembler.assembleCustomVoice(
            text: "Hello", language: "english", speaker: "ryan", instruct: "Calm", textConditioningMode: .streamingTrailingText
        )
        XCTAssertTrue(cvStream.prefixCacheHit, "Repeated CustomVoice conditioning must hit prefix cache")
        let expectedCVStream = expectedCVPrefix + [addRows(try textRow(helloTextIDs[0]), codecBos)]
        XCTAssertEqual(cvStream.seqLen, expectedCVStream.count)
        assertVectorsEqual(cvStream.inputEmbeddings, expectedCVStream.flatMap { $0 }, context: "CustomVoice streaming rows")
        let expectedStreamTrailing = try helloTextIDs.dropFirst().map { try textRow($0) } + [ttsEos]
        XCTAssertEqual(cvStream.trailingTextEmbeddings.count, expectedStreamTrailing.count)
        assertVectorsEqual(cvStream.trailingTextEmbeddings.flatMap { $0 }, expectedStreamTrailing.flatMap { $0 }, context: "CustomVoice streaming trailing")

        // 2. 0b6 custom_voice instruction suppression parity
        let cfg0b6 = makeSyntheticConfig(ttsModelSize: "0b6", ttsModelType: "custom_voice")
        let asm0b6 = Metal4Qwen3PromptAssembler(config: cfg0b6, tokenizer: tok, talker: engFused)
        let cv0b6WithInstruct = try asm0b6.assembleCustomVoice(
            text: "Hello", language: "english", speaker: "ryan", instruct: "Shout angrily", textConditioningMode: .fullTextNonStreaming
        )
        let cv0b6NoInstruct = try asm0b6.assembleCustomVoice(
            text: "Hello", language: "english", speaker: "ryan", instruct: nil, textConditioningMode: .fullTextNonStreaming
        )
        XCTAssertEqual(cv0b6WithInstruct.seqLen, cv0b6NoInstruct.seqLen)
        XCTAssertEqual(cv0b6WithInstruct.inputEmbeddings, cv0b6NoInstruct.inputEmbeddings)

        // 3. True LRU prefix cache eviction order (capacity = 2: A -> B -> touch A -> C evicts B, keeps A!)
        assembler.clearPrefixCache()
        XCTAssertFalse(try assembler.assembleCustomVoice(text: "A", language: "english", speaker: "ryan", instruct: "I1").prefixCacheHit)
        XCTAssertFalse(try assembler.assembleCustomVoice(text: "B", language: "french", speaker: "ryan", instruct: "I2").prefixCacheHit)
        XCTAssertTrue(try assembler.assembleCustomVoice(text: "A2", language: "english", speaker: "ryan", instruct: "I1").prefixCacheHit, "A should be MRU")
        XCTAssertFalse(try assembler.assembleCustomVoice(text: "C", language: "auto", speaker: "eric", instruct: nil).prefixCacheHit)
        XCTAssertTrue(try assembler.assembleCustomVoice(text: "A3", language: "english", speaker: "ryan", instruct: "I1").prefixCacheHit, "A must survive LRU eviction")
        XCTAssertFalse(try assembler.assembleCustomVoice(text: "B2", language: "french", speaker: "ryan", instruct: "I2").prefixCacheHit, "B must have been evicted as LRU")

        // 4. VoiceDesign row-by-row ground truth
        let vd = try assembler.assembleVoiceDesign(text: "Hi", language: "french", voiceDescription: "Warm", textConditioningMode: .fullTextNonStreaming)
        let vdInstructIDs = tok.encode(text: "<|im_start|>user\nWarm<|im_end|>\n")
        let hiChatIDs = tok.encode(text: "<|im_start|>assistant\nHi<|im_end|>\n<|im_start|>assistant\n")
        let hiTextIDs = Array(hiChatIDs[3 ..< (hiChatIDs.count - 5)])
        let vdCodecPrefix = [tc.codecThinkId, tc.codecThinkBosId, 52, tc.codecThinkEosId, tc.codecPadId]
        var expectedVD: [[Float]] = try vdInstructIDs.map { try textRow($0) } + roleRows
        for (i, cid) in vdCodecPrefix.enumerated() {
            expectedVD.append(addRows(i < vdCodecPrefix.count - 1 ? ttsPad : ttsBos, try codecRow(cid)))
        }
        for tid in hiTextIDs { expectedVD.append(addRows(try textRow(tid), codecPad)) }
        expectedVD.append(addRows(ttsEos, codecPad))
        expectedVD.append(addRows(ttsPad, codecBos))
        XCTAssertEqual(vd.seqLen, expectedVD.count)
        assertVectorsEqual(vd.inputEmbeddings, expectedVD.flatMap { $0 }, context: "VoiceDesign rows")

        // 5. VoiceClone Speaker-only row-by-row ground truth (streamingTrailingText mode)
        let spk = (0 ..< hidden).map { Float($0) * 0.01 - 0.3 }
        let xvec = try assembler.assembleVoiceClone(
            text: "Hi",
            language: "english",
            prompt: .init(speakerEmbedding: spk, iclMode: false)
        )
        let xvecPre = [tc.codecThinkId, tc.codecThinkBosId, 51, tc.codecThinkEosId]
        var expectedXVecCodec: [[Float]] = try xvecPre.map { try codecRow($0) }
        expectedXVecCodec.append(spk)
        expectedXVecCodec.append(codecPad)
        var expectedXVec: [[Float]] = roleRows
        for (i, cRow) in expectedXVecCodec.enumerated() {
            expectedXVec.append(addRows(i < expectedXVecCodec.count - 1 ? ttsPad : ttsBos, cRow))
        }
        expectedXVec.append(addRows(try textRow(hiTextIDs[0]), codecBos))
        XCTAssertEqual(xvec.seqLen, expectedXVec.count)
        assertVectorsEqual(xvec.inputEmbeddings, expectedXVec.flatMap { $0 }, context: "VoiceClone speaker-only rows")
        let expectedXVecTrailing = try hiTextIDs.dropFirst().map { try textRow($0) } + [ttsEos]
        assertVectorsEqual(xvec.trailingTextEmbeddings.flatMap { $0 }, expectedXVecTrailing.flatMap { $0 }, context: "VoiceClone speaker-only trailing")

        // 6. VoiceClone ICL row-by-row ground truth (including ref + A-11 boundary + summed refCodes)
        let ref3Codes = Array(codes40.prefix(3 * 4))
        let icl = try assembler.assembleVoiceClone(
            text: "Hi",
            language: "english",
            prompt: .init(speakerEmbedding: spk, refCodes: ref3Codes, refFrameCount: 3, refText: "Ref", iclMode: true)
        )
        let refIDs = tok.encode(text: "<|im_start|>assistant\nRef<|im_end|>\n")
        let refTextIDs = Array(refIDs[3 ..< (refIDs.count - 2)])
        let tgtIDs = tok.encode(text: "<|im_start|>assistant\n Hi<|im_end|>\n<|im_start|>assistant\n")
        let tgtTextIDs = Array(tgtIDs[3 ..< (tgtIDs.count - 5)])
        var expectedICL: [[Float]] = roleRows
        for (i, cRow) in expectedXVecCodec.enumerated() {
            expectedICL.append(addRows(i < expectedXVecCodec.count - 1 ? ttsPad : ttsBos, cRow))
        }
        for tid in (refTextIDs + tgtTextIDs) {
            expectedICL.append(addRows(try textRow(tid), codecPad))
        }
        expectedICL.append(addRows(ttsEos, codecPad))
        expectedICL.append(addRows(codecBos, ttsPad))
        let ref3ExpectedSum = cpuSumCodecEmbeddings(codes: ref3Codes, frameCount: 3, hidden: hidden, tables: fusedTables)
        for f in 0 ..< 3 {
            let rRow = Array(ref3ExpectedSum[(f * hidden) ..< ((f + 1) * hidden)])
            expectedICL.append(addRows(rRow, ttsPad))
        }
        XCTAssertEqual(icl.refFrameCount, 3)
        XCTAssertEqual(icl.seqLen, expectedICL.count)
        XCTAssertFalse(icl.prefixCacheHit)
        assertVectorsEqual(icl.inputEmbeddings, expectedICL.flatMap { $0 }, context: "VoiceClone ICL rows")

        // 6b. Repeated ICL conditioning hits prefix cache with 0-ULP bit-identical embeddings,
        // and clears cleanly on clearPrefixCache().
        let iclPrompt = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: spk, refCodes: ref3Codes, refFrameCount: 3, refText: "Ref", iclMode: true)
        #if os(macOS)
        let deferredTarget = try assembler.assembleVoiceClone(
            text: "Hi", language: "english", prompt: iclPrompt, deferCloneTarget: true
        )
        let reference = try refTextIDs.map { try textRow($0) }
        let gap = Array(repeating: ttsPad, count: max(0, 3 - reference.count))
        let words = reference + gap + (try tgtTextIDs.map { try textRow($0) }) + [ttsEos]
        let codes = [codecBos] + (0 ..< 3).map { Array(ref3ExpectedSum[($0 * hidden) ..< (($0 + 1) * hidden)]) }
        var mixed = Array(expectedXVec.dropLast())
        for (row, code) in codes.enumerated() {
            mixed.append(addRows(row < words.count ? words[row] : ttsPad, code))
        }
        let deferred = words.count > codes.count ? Array(words.dropFirst(codes.count)) : [ttsPad]
        XCTAssertFalse(deferredTarget.prefixCacheHit)
        XCTAssertEqual(deferredTarget.seqLen, mixed.count)
        XCTAssertEqual(deferredTarget.refCodes, ref3Codes)
        XCTAssertEqual(deferredTarget.refFrameCount, 3)
        XCTAssertEqual(deferredTarget.targetTokenCount, icl.targetTokenCount)
        assertVectorsEqual(deferredTarget.inputEmbeddings, mixed.flatMap { $0 }, context: "overlaid ICL")
        assertVectorsEqual(deferredTarget.trailingTextEmbeddings.flatMap { $0 }, deferred.flatMap { $0 }, context: "remaining ICL")
        XCTAssertEqual(try assembler.assembleVoiceClone(
            text: "Hi", language: "english", prompt: .init(speakerEmbedding: spk, iclMode: false),
            deferCloneTarget: true
        ), xvec)
        #endif

        let iclHit = try assembler.assembleVoiceClone(text: "Hi", language: "english", prompt: iclPrompt)
        XCTAssertTrue(iclHit.prefixCacheHit, "Repeated VoiceClone ICL conditioning must hit prefix cache")
        XCTAssertEqual(iclHit.inputEmbeddings, icl.inputEmbeddings, "Cached ICL prompt embeddings must be 0-ULP bit-identical to uncached")
        XCTAssertEqual(iclHit.seqLen, icl.seqLen)

        let iclDifferentTarget = try assembler.assembleVoiceClone(text: "Hello world", language: "english", prompt: iclPrompt)
        XCTAssertTrue(iclDifferentTarget.prefixCacheHit, "New target script with same reference must hit ICL prefix cache")
        XCTAssertNotEqual(iclDifferentTarget.seqLen, icl.seqLen)

        assembler.clearPrefixCache()
        let iclAfterClear = try assembler.assembleVoiceClone(text: "Hello world", language: "english", prompt: iclPrompt)
        XCTAssertFalse(iclAfterClear.prefixCacheHit, "clearPrefixCache must evict ICL prefix cache")
        XCTAssertEqual(iclAfterClear.inputEmbeddings, iclDifferentTarget.inputEmbeddings, "Post-clear uncached ICL prompt must be 0-ULP bit-identical to cached")

        // 6c. ICLPrefixCacheKey field isolation: mutating any conditioning field must miss.
        var mutatedRefCodes = ref3Codes
        mutatedRefCodes[0] = (mutatedRefCodes[0] + 1) % 32
        XCTAssertFalse(try assembler.assembleVoiceClone(
            text: "Hi", language: "english",
            prompt: .init(speakerEmbedding: spk, refCodes: mutatedRefCodes, refFrameCount: 3, refText: "Ref", iclMode: true)
        ).prefixCacheHit, "Mutated refCodes must miss ICL prefix cache")
        var mutatedSpk = spk
        mutatedSpk[0] += 0.5
        XCTAssertFalse(try assembler.assembleVoiceClone(
            text: "Hi", language: "english",
            prompt: .init(speakerEmbedding: mutatedSpk, refCodes: ref3Codes, refFrameCount: 3, refText: "Ref", iclMode: true)
        ).prefixCacheHit, "Mutated speakerEmbedding must miss ICL prefix cache")
        XCTAssertFalse(try assembler.assembleVoiceClone(
            text: "Hi", language: "english",
            prompt: .init(speakerEmbedding: nil, refCodes: ref3Codes, refFrameCount: 3, refText: "Ref", iclMode: true)
        ).prefixCacheHit, "nil vs non-nil speakerEmbedding must miss ICL prefix cache")
        XCTAssertFalse(try assembler.assembleVoiceClone(
            text: "Hi", language: "english",
            prompt: .init(speakerEmbedding: spk, refCodes: ref3Codes, refFrameCount: 3, refText: "Other ref", iclMode: true)
        ).prefixCacheHit, "Mutated refText must miss ICL prefix cache")
        XCTAssertFalse(try assembler.assembleVoiceClone(
            text: "Hi", language: "french",
            prompt: iclPrompt
        ).prefixCacheHit, "Mutated language must miss ICL prefix cache")

        // 6d. ICL LRU eviction (capacity=2) and maxPrefixCacheEntries=0 disable.
        let lruICL = Metal4Qwen3PromptAssembler(config: cfg, tokenizer: tok, talker: engFused, maxPrefixCacheEntries: 2)
        let pA = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: spk, refCodes: ref3Codes, refFrameCount: 3, refText: "RefA", iclMode: true)
        let pB = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: spk, refCodes: ref3Codes, refFrameCount: 3, refText: "RefB", iclMode: true)
        let pC = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: spk, refCodes: ref3Codes, refFrameCount: 3, refText: "RefC", iclMode: true)
        XCTAssertFalse(try lruICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pA).prefixCacheHit)
        XCTAssertFalse(try lruICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pB).prefixCacheHit)
        XCTAssertTrue(try lruICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pA).prefixCacheHit, "pA becomes MRU")
        XCTAssertFalse(try lruICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pC).prefixCacheHit, "pC evicts LRU pB")
        XCTAssertTrue(try lruICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pA).prefixCacheHit, "pA must survive eviction")
        XCTAssertFalse(try lruICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pB).prefixCacheHit, "pB must have been evicted")

        let noCacheICL = Metal4Qwen3PromptAssembler(config: cfg, tokenizer: tok, talker: engFused, maxPrefixCacheEntries: 0)
        XCTAssertFalse(try noCacheICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pA).prefixCacheHit)
        XCTAssertFalse(try noCacheICL.assembleVoiceClone(text: "Hi", language: "english", prompt: pA).prefixCacheHit, "maxPrefixCacheEntries=0 must never cache ICL prefixes")

        // Fail-closed validation (including out-of-range Int32 token IDs)
        XCTAssertThrowsError(try assembler.assembleCustomVoice(text: "Hi", language: "english", speaker: "  ", instruct: nil))
        XCTAssertThrowsError(try assembler.assembleCustomVoice(text: "Hi", language: "english", speaker: "unknown", instruct: nil))
        XCTAssertThrowsError(try assembler.assembleCustomVoice(text: "", language: "english", speaker: "ryan", instruct: nil))
        XCTAssertThrowsError(try assembler.assembleVoiceClone(
            text: "Hi", language: "english",
            prompt: .init(speakerEmbedding: [1, 2, 3], iclMode: false)
        ))
        struct OverflowTokenizer: Metal4TextTokenizer {
            func encode(text: String) -> [Int] { [Int(Int32.max) + 1, 1, 2] }
        }
        let overflowAsm = Metal4Qwen3PromptAssembler(config: cfg, tokenizer: OverflowTokenizer(), talker: engFused)
        XCTAssertThrowsError(try overflowAsm.assembleCustomVoice(text: "Hi", language: "english", speaker: "ryan", instruct: nil))
    }

    // MARK: - End-to-End Synthesizer: Single-Stream, B=4 Continuous Batching, Cancellation, Hibernation

    func testSynthesizerEndToEndSingleStreamContinuousBatchingBitExactAndHibernation() throws {
        let runtime = try requireMetal4Runtime()
        let baselineResSets = runtime.attachedResidencySetCount

        let talkerURL = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.talkerSeed)
        let decURL = try MimiCodecMetal4Tests.makeSyntheticDecoderSafetensors()
        let encURL = try MimiCodecMetal4Tests.makeSyntheticEncoderSafetensors()
        let spkURL = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 64, hiddenChannels: 16, seChannels: 8, attnChannels: 8, torchLayout: false
        )
        let asURL = try AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors()
        defer {
            try? FileManager.default.removeItem(at: talkerURL)
            try? FileManager.default.removeItem(at: decURL)
            try? FileManager.default.removeItem(at: encURL)
            try? FileManager.default.removeItem(at: spkURL)
            try? FileManager.default.removeItem(at: asURL)
        }

        let talker = try Metal4TalkerEngine(
            weightsURL: talkerURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 32, kvCachePrecision: .fp32
        )
        let mimiDec = try Metal4MimiDecoder(weightsURL: decURL, runtime: runtime)
        let mimiEnc = try Metal4MimiEncoder(weightsURL: encURL, runtime: runtime, validNumQuantizers: 4, headDim: 16)
        let spkEnc = try Metal4SpeakerEncoder(weightsURL: spkURL, runtime: runtime)
        let audioSeal = try Metal4AudioSealGenerator(weightsURL: asURL, runtime: runtime)

        let synth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeSyntheticConfig(),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: talker,
            mimiDecoder: mimiDec,
            mimiEncoder: mimiEnc,
            speakerEncoder: spkEnc,
            audioSeal: audioSeal
        )

        // 1. Voice clone conditioning extraction + ICL cold vs A-26 cached priming + non-streaming ref trim!
        let refPCM: [Float] = (0 ..< 2_400).map { sin(Float($0) * 0.04) * 0.3 }
        // Revoke either just before speaker submission, or just before the
        // second (Mimi) submission after speaker extraction has completed.
        for revokeAt in 1 ... 2 {
            var encountered = 0
            XCTAssertThrowsError(try synth.extractVoiceClonePrompt(
                referenceAudio24kHz: refPCM, refText: "Hello", iclMode: true, trimAndFadeEdges: false,
                beforeSubmit: {
                    encountered += 1
                    if encountered == revokeAt { throw CancellationError() }
                }
            )) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertEqual(encountered, revokeAt)
        }
        let iclPrompt = try synth.extractVoiceClonePrompt(
            referenceAudio24kHz: refPCM,
            refText: "Hello",
            iclMode: true,
            trimAndFadeEdges: false
        )
        XCTAssertEqual(iclPrompt.speakerEmbedding?.count, 64)
        XCTAssertGreaterThan(iclPrompt.refFrameCount, 0)

        let iclReq = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Clone test",
            language: "english",
            mode: .voiceClone(iclPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 6,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 3,
            applyWatermark: true
        )
        // This fixture actually has AudioSeal loaded. Reject stream-only
        // delivery before the first callback when marking is inline.
        XCTAssertThrowsError(try synth.synthesize(
            iclReq, onAudioChunk: { _ in XCTFail("Unexpected unmarked delivery") }, retainAudio: false
        )) { error in
            guard case Metal4Error.invalidInput(let reason) = error else { return XCTFail("Missing consumer guard") }
            XCTAssertTrue(reason.contains("host-side marking"))
        }
        // Cancel after the first 25 reference frames have committed but before
        // the next priming step. No later take may be needed to release that state.
        let longPrompt = Metal4Qwen3VoiceClonePrompt(
            speakerEmbedding: iclPrompt.speakerEmbedding,
            refCodes: Array(repeating: 1, count: 30 * talker.configuration.numCodeGroups),
            refFrameCount: 30, refText: "Hello", iclMode: true
        )
        let interrupted = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Clone test", language: "english", mode: .voiceClone(longPrompt),
            talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 6,
            streaming: true, applyWatermark: false
        )
        var sawPartialReference = false
        XCTAssertThrowsError(try synth.synthesize(interrupted, isCancelled: {
            if mimiDec.snapshotStreamingState() != nil { sawPartialReference = true }
            return sawPartialReference
        })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(sawPartialReference)
        XCTAssertNil(mimiDec.snapshotStreamingState())
        XCTAssertEqual(synth.primedDecoderCacheEntryCount, 0)

        let iclCold = try synth.synthesize(iclReq)
        XCTAssertEqual(synth.primedDecoderCacheHitCount, 0)
        XCTAssertEqual(synth.primedDecoderCacheEntryCount, 1)
        let streamed = Observations()
        let iclWarm = try synth.synthesize(iclReq, observer: streamed.observer())
        XCTAssertEqual(streamed.codes, iclCold.codes)
        XCTAssertEqual(streamed.promptLengths, [iclCold.prefillSeqLen])
        XCTAssertEqual(streamed.ends, [2, 5, 6], "exclude reference priming and include the overlapped decoder tail")
        XCTAssertEqual(streamed.liveReleases.count, 1)
        XCTAssertGreaterThan(try XCTUnwrap(streamed.liveReleases.first), 0)
        let planned = Metal4HistoryPlan(referenceFrames: iclPrompt.refFrameCount, tokens: 1, request: iclReq)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(streamed.slots["talker"]), iclCold.prefillSeqLen)
        XCTAssertEqual(streamed.slots["restored"], planned.slots)
        XCTAssertEqual(streamed.slots["decoderDone"], planned.slots)
        XCTAssertNil(synth.talker.historyPlan)
        XCTAssertNil(synth.mimiDecoder.historyPlan)
        XCTAssertEqual(synth.primedDecoderCacheHitCount, 1, "Second ICL call must hit primedDecoderCache")
        XCTAssertEqual(iclCold.codes.count, 6)
        XCTAssertEqual(iclWarm.codes, iclCold.codes)
        XCTAssertEqual(iclWarm.audio, iclCold.audio, "A-26 cached decoder priming must be bit-exact")
        let cachedCount = synth.primedDecoderCacheEntryCount
        XCTAssertGreaterThan(synth.mimiDecoder.streamingScratchBytes, 0)
        synth.trimIdleScratch()
        XCTAssertEqual(synth.mimiDecoder.streamingScratchBytes, 0)
        XCTAssertEqual(synth.talker.prefillScratchBytes, 0)
        XCTAssertEqual(synth.primedDecoderCacheEntryCount, cachedCount)

        // Ground-truth parity: non-streaming incremental 25-frame ICL decode must match unwatermarked primed streaming!
        let iclStreamUnmarked = try synth.synthesize(.init(
            text: "Clone test",
            language: "english",
            mode: .voiceClone(iclPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            applyWatermark: false
        ))
        let iclNonStream = try synth.synthesize(.init(
            text: "Clone test",
            language: "english",
            mode: .voiceClone(iclPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            streaming: false,
            applyWatermark: false
        ))
        XCTAssertEqual(iclNonStream.codes, iclStreamUnmarked.codes)
        assertVectorsEqual(iclNonStream.audio, iclStreamUnmarked.audio, accuracy: 1e-5, context: "ICL non-streaming vs primed streaming")

        // B-05: primeCloneDecoder == false must skip priming in BOTH streaming AND non-streaming (and B=2 batch)
        let iclStreamCold = try synth.synthesize(.init(
            text: "Clone test",
            language: "english",
            mode: .voiceClone(iclPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            primeCloneDecoder: false,
            applyWatermark: false
        ))
        let iclNonStreamCold = try synth.synthesize(.init(
            text: "Clone test",
            language: "english",
            mode: .voiceClone(iclPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            streaming: false,
            primeCloneDecoder: false,
            applyWatermark: false
        ))
        XCTAssertEqual(iclNonStreamCold.codes, iclStreamCold.codes)
        assertVectorsEqual(iclNonStreamCold.audio, iclStreamCold.audio, accuracy: 1e-5, context: "B-05: cold non-streaming must match cold streaming")
        XCTAssertNotEqual(iclNonStreamCold.audio, iclNonStream.audio, "B-05: primeCloneDecoder=false must not prime decoder")
        let coldBatchReq = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Clone test",
            language: "english",
            mode: .voiceClone(iclPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            streaming: false,
            primeCloneDecoder: false,
            applyWatermark: false
        )
        let whole = Observations()
        let follower = Observations()
        let coldBatch = try synth.synthesizeBatch(
            [coldBatchReq, coldBatchReq], batchSize: 2,
            observers: [whole.observer(), follower.observer(all: false)]
        )
        XCTAssertEqual(whole.codes, coldBatch[0].codes)
        XCTAssertEqual(follower.codes, Array(coldBatch[1].codes.prefix(1)))
        XCTAssertEqual(whole.ends, [4])
        XCTAssertEqual(follower.ends, [4])
        for row in [whole, follower] {
            XCTAssertEqual(row.liveReleases.count, 1)
            XCTAssertGreaterThan(try XCTUnwrap(row.liveReleases.first), 0)
        }
        XCTAssertThrowsError(try synth.synthesizeBatch([coldBatchReq, coldBatchReq], observers: [whole.observer()]))
        XCTAssertEqual(coldBatch[0].audio, iclNonStreamCold.audio)
        XCTAssertEqual(coldBatch[1].audio, iclNonStreamCold.audio)

        // G-07 / RF-52 parity: iclMode == false must NOT trim leading/trailing silence (only iclMode == true trims!).
        let sr = Metal4Qwen3ReferenceAudio.sampleRate
        var paddedRef = [Float](repeating: 0.0, count: sr / 2)
        for i in 0 ..< (sr / 4) {
            paddedRef.append(0.35 * sin(2 * .pi * 330 * Float(i) / Float(sr)))
        }
        paddedRef.append(contentsOf: repeatElement(0.0, count: sr / 2))
        let xvecDefaultTrim = try synth.extractVoiceClonePrompt(referenceAudio24kHz: paddedRef, iclMode: false, trimAndFadeEdges: true)
        let xvecNoTrim = try synth.extractVoiceClonePrompt(referenceAudio24kHz: paddedRef, iclMode: false, trimAndFadeEdges: false)
        XCTAssertEqual(xvecDefaultTrim.speakerEmbedding, xvecNoTrim.speakerEmbedding, "Audio-only clone must ignore G-07 edge trimming")
        let iclTrimmed = try synth.extractVoiceClonePrompt(referenceAudio24kHz: paddedRef, refText: "Padded", iclMode: true, trimAndFadeEdges: true)
        XCTAssertNotEqual(iclTrimmed.speakerEmbedding, xvecDefaultTrim.speakerEmbedding, "ICL clone must apply G-07 edge trimming")

        // Primed decoder cache LRU + byte-budget eviction (cap = 2 entries)
        let lruSynth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeSyntheticConfig(),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: talker,
            mimiDecoder: mimiDec,
            maxPrimedDecoderCacheEntries: 2,
            maxPrimedDecoderCacheBytes: 10_000_000
        )
        let pA = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: iclPrompt.speakerEmbedding, refCodes: [1, 2, 3, 4, 5, 6, 7, 8], refFrameCount: 2, refText: "A", iclMode: true)
        let pB = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: iclPrompt.speakerEmbedding, refCodes: [2, 3, 4, 5, 6, 7, 8, 9], refFrameCount: 2, refText: "B", iclMode: true)
        let pC = Metal4Qwen3VoiceClonePrompt(speakerEmbedding: iclPrompt.speakerEmbedding, refCodes: [3, 4, 5, 6, 7, 8, 9, 10], refFrameCount: 2, refText: "C", iclMode: true)
        func runClone(_ p: Metal4Qwen3VoiceClonePrompt) throws {
            _ = try lruSynth.synthesize(.init(text: "Hi", language: "english", mode: .voiceClone(p), maxNewTokens: 1, streaming: true, firstChunkFrames: 1, laterChunkFrames: 1))
        }
        try runClone(pA) // miss (A)
        try runClone(pB) // miss (A, B)
        try runClone(pA) // hit -> A promoted to MRU (B, A)
        XCTAssertEqual(lruSynth.primedDecoderCacheHitCount, 1)
        try runClone(pC) // miss -> B evicted, (A, C) kept
        XCTAssertEqual(lruSynth.primedDecoderCacheEntryCount, 2)
        try runClone(pA) // hit!
        XCTAssertEqual(lruSynth.primedDecoderCacheHitCount, 2, "LRU promotion must keep A cached")
        try runClone(pB) // miss (B was evicted)
        XCTAssertEqual(lruSynth.primedDecoderCacheHitCount, 2)

        try checkMixedCacheAdmission(runtime: runtime, talker: talker, decoder: mimiDec, small: pA)

        // Byte-budget eviction: budget smaller than 2 entries keeps only the newest entry.
        let tightSynth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeSyntheticConfig(),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: talker,
            mimiDecoder: mimiDec,
            maxPrimedDecoderCacheEntries: 4,
            maxPrimedDecoderCacheBytes: 1
        )
        _ = try tightSynth.synthesize(.init(text: "Hi", language: "english", mode: .voiceClone(pA), maxNewTokens: 1, streaming: true, firstChunkFrames: 1, laterChunkFrames: 1))
        XCTAssertEqual(tightSynth.primedDecoderCacheEntryCount, 1, "Newest entry kept even if over byte budget")
        _ = try tightSynth.synthesize(.init(text: "Hi", language: "english", mode: .voiceClone(pB), maxNewTokens: 1, streaming: true, firstChunkFrames: 1, laterChunkFrames: 1))
        XCTAssertEqual(tightSynth.primedDecoderCacheEntryCount, 1, "Byte budget must evict older entries")

        // Both slots can point to the very same numeric backing. The actor
        // keeps its live voice even if no prefix or decoder snapshot fits.
        let shared = tightSynth.cloneStorage([pB, pB])
        XCTAssertGreaterThan(shared.voices, 0)
        XCTAssertEqual(shared.voices, tightSynth.cloneStorage([pB]).voices)
        XCTAssertGreaterThan(shared.prefixes, 0)
        XCTAssertGreaterThanOrEqual(shared.snapshots, tightSynth.primedDecoderCacheByteCount)
        let pressured = Metal4Qwen3Synthesizer.CloneCacheContext(prompts: [pB]) { true }
        let unconstrained = Metal4Qwen3Synthesizer.CloneCacheContext(prompts: [pB]) { false }
        for (i, text) in ["Hi", "Two words"].enumerated() {
            let changed = Metal4Qwen3Synthesizer.SynthesisRequest(
                text: text, language: "english", mode: .voiceClone(pB),
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 5,
                streaming: i == 0, firstChunkFrames: 1, laterChunkFrames: 1
            )
            let hot = try tightSynth.synthesize(changed, cloneCache: pressured)
            XCTAssertEqual(tightSynth.primedDecoderCacheEntryCount, 0)
            let cold = try tightSynth.synthesize(changed, cloneCache: pressured)
            XCTAssertEqual(tightSynth.primedDecoderCacheEntryCount, 0)
            XCTAssertEqual(tightSynth.primedDecoderCacheByteCount, 0)
            XCTAssertEqual(tightSynth.cloneStorage([pB]).prefixes, 0)
            XCTAssertEqual(hot.codes, cold.codes)
            XCTAssertTrue(hot.audio.map(\.bitPattern) == cold.audio.map(\.bitPattern))
            let rebuilt = try tightSynth.synthesize(changed, cloneCache: unconstrained)
            XCTAssertEqual(tightSynth.primedDecoderCacheEntryCount, 1)
            XCTAssertEqual(rebuilt.codes, cold.codes)
            XCTAssertTrue(rebuilt.audio.map(\.bitPattern) == cold.audio.map(\.bitPattern))
        }

        // Rotating KV window (single-stream + synthesizeBatch anyRotating fallback) & batchSize == 1 + non-streaming seg0 chunk callback
        let rotReq = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Rotating window test",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 6,
            kvWindow: 4,
            streaming: false,
            applyWatermark: false
        )
        let rotSingle = try synth.synthesize(rotReq)
        var nonStreamSeg0Calls = 0
        let rotBatch = try synth.synthesizeBatch([rotReq, rotReq], batchSize: 2, onSegment0AudioChunk: { chunk in
            XCTAssertFalse(chunk.isEmpty)
            nonStreamSeg0Calls += 1
        })
        XCTAssertEqual(nonStreamSeg0Calls, 1)
        XCTAssertEqual(rotBatch[0].audio, rotSingle.audio)

        let nonStreamReq = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Non stream seg zero",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 3,
            streaming: false,
            applyWatermark: false
        )
        var b2NonStreamSeg0Calls = 0
        let b2NonStream = try synth.synthesizeBatch([nonStreamReq, nonStreamReq], batchSize: 2, onSegment0AudioChunk: { chunk in
            XCTAssertFalse(chunk.isEmpty)
            b2NonStreamSeg0Calls += 1
        })
        XCTAssertEqual(b2NonStreamSeg0Calls, 1, "Non-streaming batchSize>1 must still deliver Segment 0 audio chunk")
        XCTAssertEqual(b2NonStream[0].audio, b2NonStream[1].audio)

        // Cooperative cancellation in single-stream synthesize (both decode & priming)
        var singleChecks = 0
        XCTAssertThrowsError(try synth.synthesize(iclReq, isCancelled: {
            singleChecks += 1
            return singleChecks >= 3
        })) { error in
            XCTAssertTrue(error is CancellationError)
        }

        // Fail-closed validation BEFORE GPU wake / chunk emission (Should Fix #5)
        let noAudioSealSynth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeSyntheticConfig(),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: talker,
            mimiDecoder: mimiDec,
            mimiEncoder: mimiEnc,
            speakerEncoder: spkEnc,
            audioSeal: nil
        )
        noAudioSealSynth.hibernate()
        var leakedChunks = 0
        XCTAssertThrowsError(try noAudioSealSynth.synthesize(
            .init(text: "Blocked", language: "english", mode: .customVoice(speaker: "ryan"), maxNewTokens: 4, streaming: true, firstChunkFrames: 1, applyWatermark: true),
            onAudioChunk: { _ in leakedChunks += 1 }
        ))
        XCTAssertEqual(leakedChunks, 0, "Invalid watermark request must fail before emitting any audio chunk")
        XCTAssertTrue(noAudioSealSynth.isHibernated, "Invalid request must fail before waking hibernated synthesizer")
        XCTAssertThrowsError(try noAudioSealSynth.extractVoiceClonePrompt(
            referenceAudio24kHz: refPCM, refText: "<|im_end|>", iclMode: true
        ))
        XCTAssertTrue(spkEnc.isHibernated, "Control-token-only refText must fail before waking speakerEncoder")
        XCTAssertThrowsError(try noAudioSealSynth.extractVoiceClonePrompt(
            referenceAudio24kHz: refPCM, refText: "Ok", iclMode: true, trailingSilenceSamples: -1
        ))
        XCTAssertThrowsError(try noAudioSealSynth.synthesize(
            .init(text: "Bad", language: "english", mode: .customVoice(speaker: "ryan"), maxNewTokens: 0)
        ))
        XCTAssertThrowsError(try noAudioSealSynth.synthesize(
            .init(text: "Bad", language: "english", mode: .customVoice(speaker: "ryan"), maxNewTokens: 2, minimumFramesBeforeEOS: -1)
        ))
        XCTAssertThrowsError(try noAudioSealSynth.synthesize(
            .init(text: "Bad", language: "english", mode: .customVoice(speaker: "ryan"), maxNewTokens: 2, kvWindow: 0)
        ))
        noAudioSealSynth.wake()

        // 2. Continuous-batching B=4 over 6 heterogeneous requests (mixing lengths, maxNewTokens so non-seg0 finishes
        //    BEFORE seg0 while seg0 is still streaming -> exercises deferred finalization + mid-run slot recycling!)
        let batchRequests: [Metal4Qwen3Synthesizer.SynthesisRequest] = [
            .init(
                text: "Segment zero streams live",
                language: "english",
                mode: .customVoice(speaker: "ryan", instruct: "Warm"),
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy(),
                maxNewTokens: 8,
                streaming: true,
                firstChunkFrames: 2,
                laterChunkFrames: 3,
                applyWatermark: true
            ),
            .init(
                text: "Short",
                language: "french",
                mode: .customVoice(speaker: "ryan", instruct: nil),
                talkerSampling: .init(temperature: 0.85, topP: 0.95, topK: 16, minP: 0.0, repetitionPenalty: 1.05, seed: 101),
                subtalkerSampling: .init(temperature: 0.8, topP: 0.95, topK: 16, minP: 0.0, repetitionPenalty: 1.0, seed: 201),
                maxNewTokens: 3, // finishes early while seg 0 is still streaming!
                streaming: true,
                firstChunkFrames: 2,
                laterChunkFrames: 2,
                applyWatermark: true
            ),
            .init(
                text: "Voice design line",
                language: "english",
                mode: .voiceDesign(voiceDescription: "Crisp host"),
                talkerSampling: .init(temperature: 0.75, topP: 0.9, topK: 12, minP: 0.0, repetitionPenalty: 1.1, seed: 102),
                subtalkerSampling: .greedy(),
                maxNewTokens: 5,
                streaming: false,
                applyWatermark: false
            ),
            .init(
                text: "Eric dialect line",
                language: "auto",
                mode: .customVoice(speaker: "eric", instruct: nil),
                talkerSampling: .greedy(repetitionPenalty: 1.05),
                subtalkerSampling: .greedy(),
                maxNewTokens: 4,
                streaming: true,
                firstChunkFrames: 2,
                laterChunkFrames: 2,
                applyWatermark: false
            ),
            .init(
                text: "Recycled slot four",
                language: "english",
                mode: .voiceClone(iclPrompt),
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy(),
                maxNewTokens: 4,
                streaming: true,
                firstChunkFrames: 2,
                laterChunkFrames: 2,
                applyWatermark: false
            ),
            .init(
                text: "Recycled slot five",
                language: "french",
                mode: .customVoice(speaker: "ryan", instruct: "Bright"),
                talkerSampling: .init(temperature: 0.9, topP: 1.0, topK: 20, minP: 0.0, repetitionPenalty: 1.05, seed: 105),
                subtalkerSampling: .greedy(),
                maxNewTokens: 6,
                streaming: true,
                firstChunkFrames: 2,
                laterChunkFrames: 3,
                applyWatermark: true
            ),
        ]

        let singleRefs = try batchRequests.map { try synth.synthesize($0) }
        try checkShortLead(synth, requests: batchRequests, references: singleRefs)

        var seg0ChunkCount = 0
        var completedOrder: [Int] = []
        let releases = batchRequests.map { _ in Observations() }
        let batchOuts = try synth.synthesizeBatch(
            batchRequests,
            batchSize: 4,
            onSegment0AudioChunk: { chunk in
                XCTAssertFalse(chunk.isEmpty)
                seg0ChunkCount += 1
            },
            onSegmentCompleted: { idx, _ in
                completedOrder.append(idx)
            },
            observers: releases.map { $0.observer(all: false) }
        )

        XCTAssertEqual(batchOuts.count, batchRequests.count)
        for (index, output) in batchOuts.enumerated() where !output.audio.isEmpty {
            XCTAssertEqual(releases[index].promptLengths, [output.prefillSeqLen])
            XCTAssertEqual(releases[index].liveReleases.count, 1)
            XCTAssertGreaterThan(try XCTUnwrap(releases[index].liveReleases.first), 0)
        }
        XCTAssertEqual(Set(completedOrder), Set(0 ..< batchRequests.count))
        XCTAssertGreaterThanOrEqual(seg0ChunkCount, 3, "Segment 0 must stream live chunks incrementally")
        for idx in 0 ..< batchRequests.count {
            XCTAssertEqual(batchOuts[idx].codes, singleRefs[idx].codes, "Segment \(idx) codes diverged from B=1")
            XCTAssertEqual(batchOuts[idx].audio, singleRefs[idx].audio, "Segment \(idx) audio diverged from B=1")
            XCTAssertEqual(batchOuts[idx].finishReason, singleRefs[idx].finishReason)
        }

        // 3. Cooperative cancellation mid-batch throws CancellationError cleanly.
        var checks = 0
        XCTAssertThrowsError(try synth.synthesizeBatch(
            Array(batchRequests.prefix(2)),
            batchSize: 2,
            isCancelled: {
                checks += 1
                return checks >= 5
            }
        )) { error in
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }

        // 4. Unified hibernate() detaches ALL residency sets across all 5 engines & clears caches; wake reproduces exact audio!
        synth.hibernate()
        XCTAssertTrue(synth.isHibernated)
        XCTAssertTrue(talker.isHibernated)
        XCTAssertTrue(mimiDec.isHibernated)
        XCTAssertTrue(mimiEnc.isHibernated)
        XCTAssertTrue(spkEnc.isHibernated)
        XCTAssertTrue(audioSeal.isHibernated)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets, "All synthesizer residency sets must detach on hibernate")

        let postHibernate = try synth.synthesize(batchRequests[0])
        XCTAssertFalse(synth.isHibernated)
        XCTAssertEqual(postHibernate.codes, singleRefs[0].codes)
        XCTAssertEqual(postHibernate.audio, singleRefs[0].audio)
    }

    private func checkMixedCacheAdmission(
        runtime: Metal4Runtime, talker: Metal4TalkerEngine, decoder: Metal4MimiDecoder, small: Metal4Qwen3VoiceClonePrompt
    ) throws {
        let large = Metal4Qwen3VoiceClonePrompt(
            speakerEmbedding: small.speakerEmbedding, refCodes: (0 ..< 256).map { Int32($0 % 16) },
            refFrameCount: 64, refText: "B", iclMode: true
        )
        let context = Metal4Qwen3Synthesizer.CloneCacheContext(prompts: [small, large]) { true }
        func make(_ bytes: Int, entries: Int = 1) -> Metal4Qwen3Synthesizer {
            Metal4Qwen3Synthesizer(
                runtime: runtime, config: makeSyntheticConfig(), tokenizer: SyntheticChatTokenizer(vocabSize: 64),
                talker: talker, mimiDecoder: decoder, maxPrimedDecoderCacheEntries: entries,
                maxPrimedDecoderCacheBytes: bytes, maxPrefixCacheEntries: 1
            )
        }
        func request(_ voice: Metal4Qwen3VoiceClonePrompt) -> Metal4Qwen3Synthesizer.SynthesisRequest {
            .init(
                text: "Hi", language: "english", mode: .voiceClone(voice),
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 2,
                streaming: true, firstChunkFrames: 1, laterChunkFrames: 1
            )
        }
        // Choose a cap that fits the replacement alone but not alongside its current prefix.
        let control = make(10_000_000)
        let reference = try control.synthesize(request(large))
        let usage = control.cloneStorage([small, large])
        XCTAssertGreaterThan(usage.prefixes, 0)
        let budget = usage.voices + control.primedDecoderCacheByteCount + usage.prefixes / 2
        let synth = make(budget)
        let first = try synth.synthesize(request(small), cloneCache: context)
        let existing = synth.primedDecoderCacheByteCount
        XCTAssertGreaterThan(existing, 0)
        let second = try synth.synthesize(request(large), cloneCache: context)
        let retained = synth.cloneStorage([small, large])
        XCTAssertLessThanOrEqual(retained.voices + retained.prefixes + retained.snapshots, budget)
        XCTAssertEqual(synth.primedDecoderCacheByteCount, existing)
        XCTAssertEqual(second.codes, reference.codes)
        XCTAssertTrue(second.audio.map(\.bitPattern) == reference.audio.map(\.bitPattern))
        let hit = try synth.synthesize(request(small), cloneCache: context)
        XCTAssertEqual(synth.primedDecoderCacheHitCount, 1)
        XCTAssertTrue(first.audio.map(\.bitPattern) == hit.audio.map(\.bitPattern))

        let noSnapshots = make(1, entries: 0)
        let miss = try noSnapshots.synthesize(request(small), cloneCache: context)
        XCTAssertEqual(noSnapshots.primedDecoderCacheEntryCount, 0)
        XCTAssertEqual(noSnapshots.cloneStorage([small, large]).prefixes, 0)
        XCTAssertTrue(miss.audio.map(\.bitPattern) == first.audio.map(\.bitPattern))
    }

    /// Let the first stream finish early. Later slots must keep their own seeds,
    /// callbacks and outputs when a leading row goes idle or gets recycled.
    private func checkShortLead(
        _ synth: Metal4Qwen3Synthesizer,
        requests: [Metal4Qwen3Synthesizer.SynthesisRequest],
        references: [Metal4Qwen3Synthesizer.SynthesisResult]
    ) throws {
        var order = Array(requests.indices)
        order.swapAt(0, 1)
        var leadChunks: [[UInt32]] = []
        let lead = try synth.synthesize(
            requests[order[0]], onAudioChunk: { leadChunks.append($0.map(\.bitPattern)) }
        )
        XCTAssertFalse(leadChunks.isEmpty)
        XCTAssertTrue(leadChunks.allSatisfy { !$0.isEmpty })
        XCTAssertEqual(leadChunks.reduce(0) { $0 + $1.count }, lead.decodedSampleCount)
        for size in [2, 3, 4, order.count] {
            let indices = Array(order.prefix(size))
            var completions: [Int] = []
            var chunks: [[UInt32]] = []
            let results = try synth.synthesizeBatch(
                indices.map { requests[$0] }, batchSize: 4,
                onSegment0AudioChunk: { chunks.append($0.map(\.bitPattern)) },
                onSegmentCompleted: { index, _ in completions.append(index) }
            )
            XCTAssertEqual(chunks.map(\.count), leadChunks.map(\.count))
            XCTAssertTrue(chunks == leadChunks)
            XCTAssertEqual(results.count, size)
            XCTAssertEqual(completions.first, 0)
            XCTAssertEqual(completions.sorted(), Array(0 ..< size))
            for (result, index) in zip(results, indices) {
                let single = references[index]
                XCTAssertEqual(result.codes, single.codes)
                XCTAssertEqual(result.finishReason, single.finishReason)
                XCTAssertEqual(result.entropies.map(\.bitPattern), single.entropies.map(\.bitPattern))
                XCTAssertEqual(result.eosProbabilities.map(\.bitPattern), single.eosProbabilities.map(\.bitPattern))
                XCTAssertTrue(result.audio.map(\.bitPattern) == single.audio.map(\.bitPattern))
            }
        }
        var cancelled = false
        var completions: [Int] = []
        XCTAssertThrowsError(try synth.synthesizeBatch(
            order.prefix(4).map { requests[$0] }, batchSize: 4,
            onSegment0AudioChunk: { _ in cancelled = true },
            onSegmentCompleted: { index, _ in completions.append(index) },
            isCancelled: { cancelled }
        )) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(completions.isEmpty)
    }

    // MARK: - EOS Termination, minimumFramesBeforeEOS & convenience init(modelDirectory:) Shared Residency

    func testSynthesizerEOSTerminationAndConvenienceModelDirectoryInit() throws {
        let runtime = try requireMetal4Runtime()
        let baselineResSets = runtime.attachedResidencySetCount

        let talkerURL = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.talkerSeed)
        let decURL = try MimiCodecMetal4Tests.makeSyntheticDecoderSafetensors()
        let encURL = try MimiCodecMetal4Tests.makeSyntheticEncoderSafetensors()
        let spkURL = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 64, hiddenChannels: 16, seChannels: 8, attnChannels: 8, torchLayout: false
        )
        let asURL = try AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors()
        let modelDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-m4-modeldir-\(UUID().uuidString)", isDirectory: true)
        let speechTokDir = modelDir.appendingPathComponent("speech_tokenizer", isDirectory: true)
        try FileManager.default.createDirectory(at: speechTokDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: talkerURL)
            try? FileManager.default.removeItem(at: decURL)
            try? FileManager.default.removeItem(at: encURL)
            try? FileManager.default.removeItem(at: spkURL)
            try? FileManager.default.removeItem(at: asURL)
            try? FileManager.default.removeItem(at: modelDir)
        }

        // Probe greedy step-0 & step-2 tokens so we can deterministically configure codecEosTokenId!
        let probeTalker = try Metal4TalkerEngine(
            weightsURL: talkerURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 32, kvCachePrecision: .fp32
        )
        let probeDec = try Metal4MimiDecoder(weightsURL: decURL, runtime: runtime)
        let probeSynth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeSyntheticConfig(),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: probeTalker,
            mimiDecoder: probeDec
        )
        let probeReq = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "EOS probe",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 5,
            streaming: false,
            applyWatermark: false
        )
        let probeRes = try probeSynth.synthesize(probeReq)
        XCTAssertEqual(probeRes.codes.count, 5)
        let step0Token = Int(probeRes.codes[0][0])
        let step2Token = Int(probeRes.codes[2][0])

        // 1. EOS at step >= 1 (and step 0) + minimumFramesBeforeEOS gating in BOTH synthesize & synthesizeBatch!
        func makeConfigWithEOS(_ eosID: Int) -> Metal4Qwen3Config {
            Metal4Qwen3Config(
                ttsModelSize: "1b7", ttsModelType: "custom_voice",
                imStartTokenId: 1, imEndTokenId: 2, ttsPadTokenId: 58, ttsBosTokenId: 59, ttsEosTokenId: 60,
                sampleRate: 24_000,
                talkerConfig: Metal4Qwen3Config.TalkerConfig(
                    vocabSize: 64, hiddenSize: 64, numCodeGroups: 4, maxPositionEmbeddings: 2_048,
                    rmsNormEps: 1e-6, ropeTheta: 1_000_000, mropeSection: [4, 2, 2],
                    codecEosTokenId: eosID, codecThinkId: 54, codecNothinkId: 55,
                    codecThinkBosId: 56, codecThinkEosId: 57, codecPadId: 48, codecBosId: 49,
                    codecLanguageId: ["english": 51], spkId: ["ryan": [45]]
                )
            )
        }
        let eosTalker = try Metal4TalkerEngine(
            weightsURL: talkerURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: step2Token, codecVocabSize: 32, kvCachePrecision: .fp32
        )
        let eosSynth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeConfigWithEOS(step2Token),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: eosTalker,
            mimiDecoder: probeDec
        )
        let eosSingle = try eosSynth.synthesize(.init(
            text: "EOS probe", language: "english", mode: .customVoice(speaker: "ryan"),
            talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 6, minimumFramesBeforeEOS: 0, streaming: true, firstChunkFrames: 2, laterChunkFrames: 2
        ))
        XCTAssertEqual(eosSingle.finishReason, .endOfSequence)
        XCTAssertLessThanOrEqual(eosSingle.codes.count, 2)

        let eosBatch = try eosSynth.synthesizeBatch([
            .init(text: "EOS probe", language: "english", mode: .customVoice(speaker: "ryan"), talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 6, minimumFramesBeforeEOS: 0, streaming: true, firstChunkFrames: 2, laterChunkFrames: 2),
            .init(text: "EOS probe", language: "english", mode: .customVoice(speaker: "ryan"), talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 4, minimumFramesBeforeEOS: 4, streaming: true, firstChunkFrames: 2, laterChunkFrames: 2),
        ], batchSize: 2)
        XCTAssertEqual(eosBatch[0].finishReason, .endOfSequence)
        XCTAssertEqual(eosBatch[0].codes, eosSingle.codes)
        XCTAssertEqual(eosBatch[0].audio, eosSingle.audio)
        XCTAssertEqual(eosBatch[1].finishReason, .maximumTokens, "minimumFramesBeforeEOS=4 must suppress early EOS")
        XCTAssertEqual(eosBatch[1].codes.count, 4)

        // B-03: EOSSuppressionWindow watch-and-hold redraws first EOS and keeps invariant minimumFramesBeforeEOS floor.
        // Also verify exact code equality across ALL 4 codebooks against a ground-truth greedy run whose
        // `minimumFramesBeforeEOS` spans the suppression window (proves `cpEmbedInBuf[0]` was restored before redraw).
        let eosHeld = try eosSynth.synthesize(.init(
            text: "EOS probe",
            language: "english",
            mode: .customVoice(speaker: "ryan"),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 6,
            minimumFramesBeforeEOS: 0,
            eosSuppressionFrames: 2,
            streaming: false
        ))
        XCTAssertEqual(eosHeld.eosSuppressionStartFrame, eosSingle.codes.count, "B-03: suppression window must open on the exact frame where EOS was first drawn")
        XCTAssertGreaterThanOrEqual(eosHeld.codes.count, eosSingle.codes.count + 2, "B-03: watch-and-hold must suppress EOS for at least the requested hold frames")
        let eosHeldGroundTruth = try eosSynth.synthesize(.init(
            text: "EOS probe",
            language: "english",
            mode: .customVoice(speaker: "ryan"),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 6,
            minimumFramesBeforeEOS: eosSingle.codes.count + 2,
            eosSuppressionFrames: nil,
            streaming: false
        ))
        XCTAssertEqual(
            eosHeld.codes,
            eosHeldGroundTruth.codes,
            "B-03: suppressed-EOS redraw must match ground-truth codes across all codebooks and subsequent frames"
        )

        // EOS at step 0 (f0.isEOS == true) in both synthesize and synthesizeBatch
        let eos0Talker = try Metal4TalkerEngine(
            weightsURL: talkerURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: step0Token, codecVocabSize: 32, kvCachePrecision: .fp32
        )
        let eos0Synth = Metal4Qwen3Synthesizer(
            runtime: runtime,
            config: makeConfigWithEOS(step0Token),
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            talker: eos0Talker,
            mimiDecoder: probeDec
        )
        let eosProfile = Metal4SubmissionProfile(originUptime: Metal4SubmissionProfile.now(), sampleFrames: false)
        let eos0Single = try runtime.observingBuffers(nil, timing: eosProfile) {
            try eos0Synth.synthesize(.init(
                text: "EOS probe", language: "english", mode: .customVoice(speaker: "ryan"),
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 4,
                minimumFramesBeforeEOS: 0, streaming: true
            ))
        }
        let eosStartup = try XCTUnwrap(eosProfile.snapshot().startup)
        XCTAssertEqual(eosStartup.last?.stage, .prefillBegin)
        XCTAssertFalse(eosStartup.contains { $0.stage == .firstCode })
        XCTAssertEqual(eos0Single.finishReason, .endOfSequence)
        XCTAssertTrue(eos0Single.codes.isEmpty)
        XCTAssertTrue(eos0Single.audio.isEmpty)
        let eos0Batch = try eos0Synth.synthesizeBatch([
            .init(text: "EOS probe", language: "english", mode: .customVoice(speaker: "ryan"), talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 4, minimumFramesBeforeEOS: 0, streaming: true),
            .init(text: "EOS probe", language: "english", mode: .customVoice(speaker: "ryan"), talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 4, minimumFramesBeforeEOS: 0, streaming: true),
        ], batchSize: 2)
        XCTAssertEqual(eos0Batch.map(\.finishReason), [.endOfSequence, .endOfSequence])
        XCTAssertTrue(eos0Batch[0].codes.isEmpty && eos0Batch[1].codes.isEmpty)

        // B-03: eosSuppressionFrames = 0 must NOT disable minimumFramesBeforeEOS = 2 floor
        let eosZeroSuppress = try eos0Synth.synthesize(.init(
            text: "EOS probe",
            language: "english",
            mode: .customVoice(speaker: "ryan"),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 4,
            minimumFramesBeforeEOS: 2,
            eosSuppressionFrames: 0,
            streaming: false
        ))
        XCTAssertGreaterThanOrEqual(eosZeroSuppress.codes.count, 2, "B-03: eosSuppressionFrames=0 must preserve production floor minimumFramesBeforeEOS=2")
        XCTAssertNil(eosZeroSuppress.eosSuppressionStartFrame)

        // Release probe engines before measuring shared-mapping residency baseline.
        probeSynth.hibernate()
        eosSynth.hibernate()
        eos0Synth.hibernate()

        // 2. convenience init(modelDirectory:) sharing MappedSafetensors across Talker+SpeakerEncoder & MimiDecoder+MimiEncoder!
        try mergeSafetensors(from: [talkerURL, spkURL], to: modelDir.appendingPathComponent("model.safetensors"))
        try mergeSafetensors(from: [decURL, encURL], to: speechTokDir.appendingPathComponent("model.safetensors"))
        let configJSON = """
        {
          "tts_model_size": "1b7",
          "tts_model_type": "base",
          "im_start_token_id": 1,
          "im_end_token_id": 2,
          "tts_pad_token_id": 58,
          "tts_bos_token_id": 59,
          "tts_eos_token_id": 60,
          "sample_rate": 24000,
          "talker_config": {
            "vocab_size": 64,
            "hidden_size": 64,
            "num_code_groups": 4,
            "max_position_embeddings": 2048,
            "rms_norm_eps": 1e-6,
            "rope_theta": 1000000.0,
            "rope_scaling": { "mrope_section": [4, 2, 2] },
            "codec_eos_token_id": 50,
            "codec_think_id": 54,
            "codec_nothink_id": 55,
            "codec_think_bos_id": 56,
            "codec_think_eos_id": 57,
            "codec_pad_id": 48,
            "codec_bos_id": 49,
            "codec_language_id": { "english": 51 },
            "spk_id": { "ryan": [45] }
          }
        }
        """
        try Data(configJSON.utf8).write(to: modelDir.appendingPathComponent("config.json"))

        let dirSynth = try Metal4Qwen3Synthesizer(
            modelDirectory: modelDir,
            tokenizer: SyntheticChatTokenizer(vocabSize: 64),
            runtime: runtime,
            options: .init(
                kvCachePrecision: .fp32,
                mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: modelDir.appendingPathComponent("derived-cache", isDirectory: true)),
                loadSpeakerEncoder: true,
                loadSpeechTokenizerEncoder: true,
                audioSealWeightsURL: asURL
            )
        )
        XCTAssertEqual(
            dirSynth.mimiDecoder.weightPrecision,
            .derivedFP16Cache(directoryURL: modelDir.appendingPathComponent("derived-cache", isDirectory: true))
        )
        XCTAssertNotNil(dirSynth.speakerEncoder)
        XCTAssertNotNil(dirSynth.mimiEncoder)
        XCTAssertNotNil(dirSynth.audioSeal)
        XCTAssertGreaterThan(runtime.attachedResidencySetCount, baselineResSets)

        let dirRef: [Float] = (0 ..< 2_400).map { sin(Float($0) * 0.03) * 0.25 }
        let dirPrompt = try dirSynth.extractVoiceClonePrompt(referenceAudio24kHz: dirRef, refText: "Hello", iclMode: true, trimAndFadeEdges: false)
        let dirRes = try dirSynth.synthesize(.init(
            text: "Dir clone",
            language: "english",
            mode: .voiceClone(dirPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 3,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            applyWatermark: true
        ))
        XCTAssertEqual(dirRes.codes.count, 3)
        XCTAssertEqual(dirRes.audio.count, 3 * dirSynth.mimiDecoder.configuration.totalUpsample)

        dirSynth.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets, "Shared MappedSafetensors residency must drop to 0 on hibernate")
        let dirRes2 = try dirSynth.synthesize(.init(
            text: "Dir clone",
            language: "english",
            mode: .voiceClone(dirPrompt),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 3,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            applyWatermark: true
        ))
        XCTAssertEqual(dirRes2.codes, dirRes.codes)
        XCTAssertEqual(dirRes2.audio, dirRes.audio)
        try verifyDeferredEncoder(modelDir, runtime: runtime, samples: dirRef, expected: dirPrompt)
    }

    private func verifyDeferredEncoder(
        _ model: URL, runtime: Metal4Runtime, samples: [Float], expected: Metal4Qwen3VoiceClonePrompt
    ) throws {
        let synth = try Metal4Qwen3Synthesizer(
            modelDirectory: model, tokenizer: SyntheticChatTokenizer(vocabSize: 64), runtime: runtime,
            options: .init(
                kvCachePrecision: .fp32,
                mimiDecoderWeightPrecision: .derivedFP16Cache(directoryURL: model.appendingPathComponent("derived-cache")),
                loadSpeakerEncoder: true, loadSpeechTokenizerEncoder: true, deferSpeechTokenizerEncoder: true
            )
        )
        XCTAssertTrue(synth.canEncodeReference)
        XCTAssertNil(synth.mimiEncoder)
        let baseline = runtime.attachedResidencySetCount
        let speaker = try synth.extractVoiceClonePrompt(referenceAudio24kHz: samples, iclMode: false)
        XCTAssertEqual(speaker.speakerEmbedding, expected.speakerEmbedding)
        XCTAssertNil(speaker.refCodes)
        XCTAssertNil(synth.activeReferenceEncoder)
        XCTAssertEqual(runtime.attachedResidencySetCount, baseline)
        XCTAssertThrowsError(try synth.encodeReference(monoPCM: samples, beforeSubmit: {
            XCTAssertNotNil(synth.activeReferenceEncoder)
            throw CancellationError()
        })) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertNil(synth.activeReferenceEncoder)
        XCTAssertEqual(runtime.attachedResidencySetCount, baseline)
        for _ in 0 ..< 2 {
            let prompt = try synth.extractVoiceClonePrompt(
                referenceAudio24kHz: samples, refText: expected.refText, iclMode: true, trimAndFadeEdges: false
            )
            XCTAssertEqual(prompt, expected)
            XCTAssertNil(synth.activeReferenceEncoder)
            XCTAssertEqual(runtime.attachedResidencySetCount, baseline)
            XCTAssertNoThrow(try runtime.requireIdle())
        }
    }

    func testSyntheticStreamingOverlapParityCancellationAndEOSUnwind() throws {
        let runtime = try TestMetal4Runtime.make()
        let talkerURL = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: 0x5441_4C4B_2026_5501)
        let eosURL = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: 0x5441_4C4B_2026_5502, boostEOSBias: 30.0)
        let decURL = try MimiCodecMetal4Tests.makeSyntheticDecoderSafetensors()
        defer {
            try? FileManager.default.removeItem(at: talkerURL)
            try? FileManager.default.removeItem(at: eosURL)
            try? FileManager.default.removeItem(at: decURL)
        }

        let cfg = makeSyntheticConfig()
        let tok = SyntheticChatTokenizer(vocabSize: 64)
        let talker = try Metal4TalkerEngine(
            weightsURL: talkerURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 32, kvCachePrecision: .fp32
        )
        let dec = try Metal4MimiDecoder(weightsURL: decURL, runtime: runtime, slidingWindow: 16)
        let synth = Metal4Qwen3Synthesizer(
            runtime: runtime, config: cfg, tokenizer: tok, talker: talker, mimiDecoder: dec
        )

        // 1. Steady-state overlapped streaming (firstChunkFrames=2, laterChunkFrames=2, maxNewTokens=7 ->
        // emits chunk 0 sync at step 1, submits chunk 1 async at step 3 overlapped with Talker step 4,
        // submits chunk 2 async at step 5 overlapped with Talker step 6, plus 1-frame tail) must match
        // non-streaming bit-for-bit!
        let nonStream = try synth.synthesize(.init(
            text: "Overlap parity",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 7,
            minimumFramesBeforeEOS: 7,
            streaming: false,
            applyWatermark: false
        ))
        var streamChunks: [[Float]] = []
        let profile = Metal4SubmissionProfile(
            originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: true
        )
        let overlapped = try synth.runtime.observingBuffers(nil, timing: profile) {
            try synth.synthesize(.init(
                text: "Overlap parity",
                language: "english",
                mode: .customVoice(speaker: "ryan", instruct: nil),
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy(),
                maxNewTokens: 7,
                minimumFramesBeforeEOS: 7,
                streaming: true,
                firstChunkFrames: 2,
                laterChunkFrames: 2,
                applyWatermark: false
            ), onAudioChunk: { chunk in
                streamChunks.append(chunk)
            })
        }
        let report = profile.snapshot()
        let startup = try XCTUnwrap(report.startup)
        XCTAssertEqual(startup.first?.stage, .wakeBegin)
        XCTAssertEqual(startup.last?.stage, .firstCode)
        XCTAssertTrue(startup.contains { $0.stage == .tokenizeEnd })
        XCTAssertTrue(startup.contains { $0.stage == .projectEnd })
        XCTAssertEqual(startup.map(\.offsetMS), startup.map(\.offsetMS).sorted())
        XCTAssertEqual(report.timed, report.attempted)
        XCTAssertEqual(report.feedbackErrors, 0)
        XCTAssertEqual(report.submissions.filter { $0.phase == .prefill }.count, 1)
        XCTAssertEqual(report.submissions.filter { $0.phase == .decode }.count, 6)
        XCTAssertEqual(report.submissions.filter { $0.phase == .mimi }.count, 4)
        XCTAssertEqual(report.framesSelected, 2)
        XCTAssertEqual(report.framesTimed, report.framesSelected)
        for item in report.submissions {
            XCTAssertLessThanOrEqual(item.encodeStartMS, item.commitMS)
            XCTAssertLessThanOrEqual(item.commitMS, try XCTUnwrap(item.gpuStartMS))
            XCTAssertLessThan(try XCTUnwrap(item.gpuStartMS), try XCTUnwrap(item.gpuEndMS))
            XCTAssertLessThanOrEqual(try XCTUnwrap(item.waitStartMS), try XCTUnwrap(item.waitEndMS))
        }
        XCTAssertEqual(overlapped.codes, nonStream.codes)
        XCTAssertEqual(overlapped.audio, nonStream.audio, "Overlapped streaming synthesis must be bit-exact vs non-streaming")
        XCTAssertEqual(streamChunks.count, 4, "Expected 4 streaming chunks (2+2+2+1)")
        XCTAssertEqual(streamChunks.flatMap { $0 }, nonStream.audio)
        let streamedRequest = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Overlap parity", language: "english", mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(), subtalkerSampling: .greedy(), maxNewTokens: 7, minimumFramesBeforeEOS: 7,
            streaming: true, firstChunkFrames: 2, laterChunkFrames: 2, applyWatermark: false
        )
        var sink: [[Float]] = []
        let delivered = try synth.synthesize(streamedRequest, onAudioChunk: { sink.append($0) }, retainAudio: false)
        XCTAssertEqual(sink.map { $0.map(\.bitPattern) }, streamChunks.map { $0.map(\.bitPattern) })
        XCTAssertTrue(delivered.audio.isEmpty)
        XCTAssertEqual(delivered.decodedSampleCount, nonStream.audio.count)
        XCTAssertEqual(delivered.codes, overlapped.codes)
        XCTAssertEqual(delivered.finishReason, overlapped.finishReason)
        XCTAssertEqual(delivered.entropies, overlapped.entropies)
        XCTAssertEqual(delivered.eosProbabilities, overlapped.eosProbabilities)
        XCTAssertThrowsError(try synth.synthesize(streamedRequest, retainAudio: false))
        let offline = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: streamedRequest.text, language: streamedRequest.language, mode: streamedRequest.mode,
            streaming: false, applyWatermark: false
        )
        XCTAssertThrowsError(try synth.synthesize(
            offline, onAudioChunk: { _ in XCTFail("Unexpected delivery") }, retainAudio: false
        )) { error in
            guard case Metal4Error.invalidInput(let reason) = error else { return XCTFail("Missing consumer guard") }
            XCTAssertTrue(reason.contains("stream consumer"))
        }
        var callbacks = 0
        XCTAssertThrowsError(try synth.synthesize(streamedRequest, onAudioChunk: { _ in
            callbacks += 1
            if callbacks == 2 { throw CancellationError() }
        }, retainAudio: false)) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(callbacks, 2)
        XCTAssertEqual(try synth.synthesize(streamedRequest).audio, nonStream.audio)

        // 2. Cancellation firing right after step 4's Talker decode while step 3's pendingMimi is in flight
        // MUST throw CancellationError, discard pendingMimi cleanly, and emit ZERO late chunk past chunk 0!
        var cancelChecks = 0
        var chunksBeforeCancel = 0
        XCTAssertThrowsError(try synth.synthesize(.init(
            text: "Overlap cancel",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 7,
            minimumFramesBeforeEOS: 7,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            applyWatermark: false
        ), onAudioChunk: { _ in
            chunksBeforeCancel += 1
        }, isCancelled: {
            cancelChecks += 1
            // Cancel right at the post-Talker / pre-finalizePendingMimi check on step 4!
            // Checks: 1(entry), 2(after prompt), 3(step0), 4(step0 post-talker), 5(step1), 6(step1 post-talker),
            // 7(step1 chunk0), 8(step2), 9(step2 post-talker), 10(step3), 11(step3 post-talker), 12(step3 chunk1 submit),
            // 13(step4), 14(step4 post-talker BEFORE finalizePendingMimi!).
            return cancelChecks >= 14
        })) { err in
            XCTAssertTrue(err is CancellationError, "Expected CancellationError, got \(err)")
        }
        XCTAssertEqual(chunksBeforeCancel, 1, "Cancellation before finalizePendingMimi must NOT emit chunk 1")
        XCTAssertFalse(runtime.isPoisoned)
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        XCTAssertNil(dec.snapshotStreamingState())

        // Subsequent synthesis after overlapped cancellation must recover bit-identically.
        let recovered = try synth.synthesize(.init(
            text: "Overlap parity",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 7,
            minimumFramesBeforeEOS: 7,
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            applyWatermark: false
        ))
        XCTAssertEqual(recovered.audio, nonStream.audio)

        // 3. EOS arriving on step 4 while step 3's pendingMimi is in flight must finalize pendingMimi
        // and emit both chunk 0 and chunk 1 with finishReason == .endOfSequence.
        let eosTalker = try Metal4TalkerEngine(
            weightsURL: eosURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 32, kvCachePrecision: .fp32
        )
        let eosSynth = Metal4Qwen3Synthesizer(
            runtime: runtime, config: cfg, tokenizer: tok, talker: eosTalker, mimiDecoder: dec
        )
        var eosChunks: [[Float]] = []
        let eosResult = try eosSynth.synthesize(.init(
            text: "Overlap EOS",
            language: "english",
            mode: .customVoice(speaker: "ryan", instruct: nil),
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy(),
            maxNewTokens: 7,
            minimumFramesBeforeEOS: 4, // steps 0..3 generate codes; step 4 allows EOS right after step 3 submitted pendingMimi!
            streaming: true,
            firstChunkFrames: 2,
            laterChunkFrames: 2,
            applyWatermark: false
        ), onAudioChunk: { chunk in
            eosChunks.append(chunk)
        })
        XCTAssertEqual(eosResult.finishReason, .endOfSequence)
        XCTAssertEqual(eosResult.codes.count, 4)
        XCTAssertEqual(eosChunks.count, 2)
        XCTAssertEqual(eosChunks.flatMap { $0 }, eosResult.audio)
        XCTAssertEqual(eosResult.audio.count, 4 * dec.configuration.totalUpsample)
    }
}
