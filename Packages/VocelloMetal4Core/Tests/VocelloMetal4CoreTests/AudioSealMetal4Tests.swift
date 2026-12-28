import Foundation
import Metal
import Synchronization
@testable import VocelloMetal4Core
import XCTest

final class AudioSealMetal4Tests: XCTestCase {
    private func requireMetal4Runtime() throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        return try TestMetal4Runtime.make(device: device)
    }

    private func snrDB(reference: [Float], error: [Float]) -> Double {
        var refPower = 0.0
        var errPower = 0.0
        for i in 0 ..< min(reference.count, error.count) {
            let r = Double(reference[i])
            let e = Double(error[i])
            refPower += r * r
            errPower += e * e
        }
        return 10.0 * log10(refPower / max(errPower, 1e-30))
    }

    /// P09-04: a non-finite watermark delta leaves its sample unmarked instead of clamping to +1.
    func testMarkedSampleGuardsNonFiniteValues() {
        XCTAssertEqual(Metal4AudioSealGenerator.markedSample(0.25, delta: .nan), 0.25)
        XCTAssertEqual(Metal4AudioSealGenerator.markedSample(0.25, delta: .infinity), 0.25)
        XCTAssertEqual(Metal4AudioSealGenerator.markedSample(-0.5, delta: -.infinity), -0.5)
        XCTAssertTrue(Metal4AudioSealGenerator.markedSample(.nan, delta: 0.01).isNaN)
        XCTAssertEqual(Metal4AudioSealGenerator.markedSample(0.25, delta: 0.01), 0.26, accuracy: 1e-6)
        XCTAssertEqual(Metal4AudioSealGenerator.markedSample(0.995, delta: 0.01), 1.0)
        XCTAssertEqual(Metal4AudioSealGenerator.markedSample(-0.995, delta: -0.01), -1.0)
        XCTAssertEqual(Metal4AudioSealGenerator.messagePayload, 0x56C0)
    }

    func testMarkingRejectsInvalidWindowsAndCountsOnlyUnpaddedSamples() throws {
        let input: [Float] = [0.25, -0.25, 0.5, 0, 1]
        func mark(_ deltas: [Float]) throws -> (samples: [Float], statistics: Metal4AudioSealGenerator.MarkingStatistics) {
            try Metal4AudioSealGenerator.applyDeltas(deltas, to: input, coreSamples: 2)
        }
        for bad: [Float] in [
            [], [1, 1, 1, 1], [.nan, .nan, .nan, .nan, .nan], [0, 0, 0, 0, 0],
            [0.25, 0.25, -.infinity, .nan, -0.25], [0.25, 0.25, 0.25, 0.25, .infinity],
            [0.25, 0.25, 0.25, 0.25, 0.25],
        ] {
            XCTAssertThrowsError(try mark(bad)) {
                guard case Metal4Error.gpuExecutionFailed = $0 else { return XCTFail("Expected invalid marking output") }
            }
        }
        XCTAssertThrowsError(try Metal4AudioSealGenerator.applyDeltas(
            [0, .nan], to: [-32_768.0 / 32_767, 0], coreSamples: 2
        ))
        XCTAssertEqual(Metal4AudioSealGenerator.markingWindowLength(for: 25_600), 25_600)
        XCTAssertEqual(Metal4AudioSealGenerator.markingWindowLength(for: 25_601), 20_480)
        let marked = try mark([.nan, 0.25, -0.25, .infinity, -0.25, .nan])
        XCTAssertEqual(marked.samples, [0.25, 0, 0.25, 0, 0.75])
        XCTAssertEqual(marked.statistics.sampleCount, 5)
        XCTAssertEqual(marked.statistics.windowCount, 3)
        XCTAssertEqual(marked.statistics.nonFiniteDeltaCount, 2)
        XCTAssertEqual(marked.statistics.changedSampleCount, 3)
    }

    func testMissingTensorBadShapeAndUnsupportedDtypeFailClosed() throws {
        let runtime = try requireMetal4Runtime()

        // Missing tensor
        let missingURL = try writeSyntheticAudioSealSafetensors(omitting: "msg_processor.msg_processor.weight")
        XCTAssertThrowsError(try Metal4AudioSealGenerator(weightsURL: missingURL, runtime: runtime)) { error in
            guard case .missingTensor(let name)? = error as? Metal4Error else {
                return XCTFail("Expected Metal4Error.missingTensor, got \(error)")
            }
            XCTAssertEqual(name, "msg_processor.msg_processor.weight")
        }

        // Shape mismatch on channel continuity (encoder.model.0 outChannels != 32)
        let badShapeURL = try writeSyntheticAudioSealSafetensors(corruptShapeFor: "encoder.model.0.conv.conv.inner_conv.weight")
        XCTAssertThrowsError(try Metal4AudioSealGenerator(weightsURL: badShapeURL, runtime: runtime)) { error in
            guard case .shapeMismatch? = error as? Metal4Error else {
                return XCTFail("Expected Metal4Error.shapeMismatch, got \(error)")
            }
        }

        // Unsupported dtype (BF16 in AudioSeal F16/F32 weight slot)
        let badDtypeURL = try writeSyntheticAudioSealSafetensors(overrideDtypeFor: ("encoder.model.0.conv.conv.inner_conv.weight", "BF16"))
        XCTAssertThrowsError(try Metal4AudioSealGenerator(weightsURL: badDtypeURL, runtime: runtime)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected Metal4Error.invalidInput, got \(error)")
            }
        }
    }

    private func loadPackedWeights(_ url: URL, runtime: Metal4Runtime) throws -> Metal4AudioSealGenerator {
        let events = Mutex<[(Metal4Runtime.BufferEvent, Int)]>([])
        let generator = try runtime.observingBuffers({ event, bytes in
            events.withLock { $0.append((event, bytes)) }
        }) {
            try Metal4AudioSealGenerator(weightsURL: url, runtime: runtime)
        }
        let observed = events.withLock { $0 }
        XCTAssertEqual(observed.map(\.0), [.entry, .created, .completed],
                       "Only the packed weights should need a Metal buffer")
        // Both fixtures store FP16 weights. Check actual allocated bytes at the
        // packed-buffer event too, even if a second source buffer went unreported.
        let size = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let entry = try XCTUnwrap(observed.first).1
        let peak = try XCTUnwrap(observed.map(\.1).max())
        XCTAssertGreaterThan(peak - entry, size / 2)
        XCTAssertLessThan(peak - entry, size + size / 2)
        return generator
    }

    func testAudioSealRequiresEightBindingsBeforeMappingOrDispatch() throws {
        let narrow = try TestMetal4Runtime.make(maxArgumentBuffers: 7)
        let url = try writeSyntheticAudioSealSafetensors()
        let count = narrow.attachedResidencySetCount
        XCTAssertThrowsError(try Metal4AudioSealGenerator(weightsURL: url.appendingPathExtension("absent"), runtime: narrow)) {
            guard case Metal4Error.invalidInput = $0 else { return XCTFail("Expected a capacity error before opening the file") }
        }
        XCTAssertEqual(narrow.attachedResidencySetCount, count)
        try narrow.requireIdle()

        let minimum = try TestMetal4Runtime.make(device: narrow.device, maxArgumentBuffers: 8)
        let generator = try loadPackedWeights(url, runtime: minimum)
        let pcm = (0 ..< 3_200).map { 0.25 * sin(Float($0) * 0.04) }
        let marked = try generator.watermark(pcm: pcm)
        XCTAssertEqual(marked.count, pcm.count)
        XCTAssertTrue(marked.allSatisfy(\.isFinite))
        XCTAssertNotEqual(marked, pcm)
    }

    func testSyntheticGeneratorMatchesMLXCPUGoldenAndWindowedParityAndEdgeCases() throws {
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticAudioSealSafetensors()
        let gen = try Metal4AudioSealGenerator(weightsURL: url, runtime: runtime)

        // Empty PCM returns empty cleanly.
        XCTAssertEqual(try gen.watermarkDelta(pcm: []), [])
        XCTAssertEqual(try gen.watermark(pcm: []), [])

        // Malformed window parameters fail closed instead of looping/trapping.
        let tinyPCM: [Float] = [0.1, -0.2, 0.3, -0.4]
        XCTAssertThrowsError(try gen.watermark(pcm: tinyPCM, coreFrames: 0, marginFrames: 8)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for coreFrames=0, got \(error)")
            }
        }
        XCTAssertThrowsError(try gen.watermark(pcm: tinyPCM, coreFrames: -4, marginFrames: 8)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for coreFrames<0, got \(error)")
            }
        }
        XCTAssertThrowsError(try gen.watermark(pcm: tinyPCM, coreFrames: 64, marginFrames: -1)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for marginFrames<0, got \(error)")
            }
        }
        // Overflowing coreFrames + 2 * marginFrames falls safely into non-windowed short path.
        let overflowSafe = try gen.watermark(pcm: tinyPCM, coreFrames: 64, marginFrames: Int.max / 2)
        XCTAssertEqual(overflowSafe.count, tinyPCM.count)
        XCTAssertTrue(overflowSafe.allSatisfy(\.isFinite))

        // Short-clip non-windowed path (totalFrames = 10 <= 64 + 2*8 = 80).
        let shortPCM: [Float] = (0 ..< 3_200).map { 0.25 * sin(Float($0) * 0.04) }
        let shortDelta = try gen.watermarkDelta(pcm: shortPCM)
        let (shortMarked, _, shortStats) = try gen.watermarkWithStatistics(pcm: shortPCM, coreFrames: 64, marginFrames: 8)
        XCTAssertEqual(shortStats.windowCount, 1)
        XCTAssertEqual(shortStats.sampleCount, shortPCM.count)
        XCTAssertEqual(shortStats.nonFiniteDeltaCount, 0)
        XCTAssertGreaterThan(shortStats.changedSampleCount, 0)
        XCTAssertEqual(shortMarked.count, shortPCM.count)
        let expectedShort = zip(shortPCM, shortDelta).map { Metal4AudioSealGenerator.markedSample($0, delta: $1) }
        XCTAssertEqual(shortMarked, expectedShort)

        // The sample primitive still preserves NaN (P09-04), but invalid
        // source PCM cannot leave the full pass as publication-ready audio.
        var poisoned = shortPCM
        poisoned[100] = .nan
        XCTAssertThrowsError(try gen.watermark(pcm: poisoned, coreFrames: 64, marginFrames: 8)) {
            guard case Metal4Error.invalidInput = $0 else { return XCTFail("Expected non-finite input rejection") }
        }

        // 32,000 samples = 100 frames (> 64 + 2*8 = 80), exercising batched multi-window execution.
        let pcm: [Float] = (0 ..< 32_000).map { i in
            let t = Float(i)
            return 0.3 * sin(t * 0.05) + 0.05 * sin(t * 0.31)
        }

        let wholeDelta = try gen.watermarkDelta(pcm: pcm)
        XCTAssertEqual(wholeDelta.count, pcm.count)
        XCTAssertTrue(wholeDelta.allSatisfy(\.isFinite))
        XCTAssertTrue(wholeDelta.contains { $0 != 0 })

        // Independent strict-IEEE MLX-CPU ground-truth golden samples (AudioSealGenerator on seed 0x56C0_2026_4000_0001;
        // full-waveform SNR = 108.70 dB, maxAbsErr = 1.572e-8). Catches any conv/LSTM/message-order regression in CI.
        let mlxCPUGolden: [(index: Int, value: Float)] = [
            (0, 0.00070994),
            (1, 0.00090351),
            (49, 0.00105454),
            (1_000, 0.00089955),
            (15_999, 0.00114300),
            (31_999, 0.00125331),
        ]
        for expected in mlxCPUGolden {
            XCTAssertEqual(
                wholeDelta[expected.index],
                expected.value,
                accuracy: 1e-5,
                "Synthetic AudioSeal MLX-CPU golden sample \(expected.index) mismatch"
            )
        }

        let whole = zip(pcm, wholeDelta).map { Metal4AudioSealGenerator.markedSample($0, delta: $1) }
        for (coreFrames, marginFrames) in [(64, 8), (16, 8), (24, 12)] {
            let (windowed, _, stats) = try gen.watermarkWithStatistics(
                pcm: pcm, coreFrames: coreFrames, marginFrames: marginFrames
            )
            XCTAssertEqual(stats.sampleCount, pcm.count)
            XCTAssertEqual(stats.windowCount, (100 + coreFrames - 1) / coreFrames)
            XCTAssertEqual(stats.nonFiniteDeltaCount, 0)
            XCTAssertGreaterThan(stats.changedSampleCount, 0)
            XCTAssertEqual(windowed.count, pcm.count)
            XCTAssertTrue(windowed.allSatisfy { $0.isFinite && $0 >= -1 && $0 <= 1 })
            let error = zip(windowed, whole).map(-)
            let snr = snrDB(reference: wholeDelta, error: error)
            XCTAssertGreaterThanOrEqual(
                snr, 55.0,
                "Windowed (\(coreFrames)/\(marginFrames)) SNR \(snr) dB below 55 dB parity bar"
            )
        }

        let partial = Array(pcm.dropLast(17))
        let (tail, _, stats) = try gen.watermarkWithStatistics(pcm: partial)
        XCTAssertEqual(stats.windowCount, 2)
        XCTAssertEqual(stats.sampleCount, partial.count)
        XCTAssertEqual(tail.count, partial.count)
        let delta = try gen.watermarkDelta(pcm: partial)
        XCTAssertEqual(delta.count, partial.count)
        let reference = zip(partial, delta).map { Metal4AudioSealGenerator.markedSample($0, delta: $1) }
        XCTAssertGreaterThanOrEqual(snrDB(reference: delta, error: zip(tail, reference).map(-)), 55.0)

        let repeatA = try gen.watermark(pcm: pcm)
        let repeatB = try gen.watermark(pcm: pcm)
        XCTAssertEqual(repeatA, repeatB, "Metal 4 AudioSeal watermark must be deterministic")
    }

    func testRealInstalledAudioSealMatchesMLXCPUGoldenAndWindowedParity() throws {
        let runtime = try requireMetal4Runtime()
        let modelURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/marking/audioseal_wm16_generator_fp16.safetensors")
        guard FileManager.default.fileExists(atPath: modelURL.path) else {
            throw XCTSkip("Installed AudioSeal weights not present on this host")
        }

        let gen = try loadPackedWeights(modelURL, runtime: runtime)
        let pcm: [Float] = (0 ..< 32_000).map { i in
            let t = Float(i) / 24_000.0
            return 0.35 * sin(2 * .pi * 220 * t) + 0.15 * sin(2 * .pi * 660 * t + 0.4)
        }

        let wholeDelta = try gen.watermarkDelta(pcm: pcm)
        // Independent strict-IEEE MLX-CPU ground-truth canaries on real audioseal_wm16_generator_fp16.safetensors
        // (full-waveform SNR = 106.90 dB, maxAbsErr = 4.994e-8 vs MLX-CPU).
        let realMLXCPUGolden: [(index: Int, value: Float)] = [
            (0, 0.00430491),
            (1, 0.00462039),
            (49, 0.01526693),
            (1_000, -0.00316943),
            (15_999, -0.00025076),
            (31_999, -0.00018886),
        ]
        for expected in realMLXCPUGolden {
            XCTAssertEqual(
                wholeDelta[expected.index],
                expected.value,
                accuracy: 1e-5,
                "Real AudioSeal MLX-CPU golden sample \(expected.index) mismatch"
            )
        }

        let whole = zip(pcm, wholeDelta).map { Metal4AudioSealGenerator.markedSample($0, delta: $1) }
        let (windowed, timing, stats) = try gen.watermarkWithStatistics(pcm: pcm, coreFrames: 64, marginFrames: 8)
        XCTAssertEqual(stats.sampleCount, pcm.count)
        XCTAssertEqual(stats.nonFiniteDeltaCount, 0)
        XCTAssertGreaterThan(stats.changedSampleCount, 0)
        XCTAssertEqual(whole.count, windowed.count)
        let repeatWindowed = try gen.watermark(pcm: pcm, coreFrames: 64, marginFrames: 8)

        XCTAssertEqual(windowed, repeatWindowed, "Real-weight AudioSeal marking must be bit-deterministic")
        XCTAssertTrue(windowed.allSatisfy { $0.isFinite && $0 >= -1 && $0 <= 1 })
        let err = zip(windowed, whole).map(-)
        let snr = snrDB(reference: wholeDelta, error: err)
        XCTAssertGreaterThanOrEqual(snr, 60.0, "Real AudioSeal windowed-vs-whole delta SNR \(snr) dB below 60 dB")
        XCTAssertGreaterThan(timing.encoderMs + timing.frameStagesMs + timing.decoderMs, 0)
    }

    // MARK: - Synthetic AudioSeal Safetensors Fixture Writer (all 73 shipping tensors, FP16)

    private func writeSyntheticAudioSealSafetensors(
        omitting omitted: String? = nil,
        corruptShapeFor: String? = nil,
        overrideDtypeFor: (name: String, dtype: String)? = nil
    ) throws -> URL {
        let url = try Self.makeSyntheticAudioSealSafetensors(
            omitting: omitted,
            corruptShapeFor: corruptShapeFor,
            overrideDtypeFor: overrideDtypeFor
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// The shipped file has `latentTaps: 7`. The golden values above came from 3. The tensors begin `start` bytes
    /// after a multiple of 16. In the shipped file 52 of the 73 begin two bytes after a multiple of four.
    static func makeSyntheticAudioSealSafetensors(
        latentTaps: Int = 3,
        start: Int = 0,
        omitting omitted: String? = nil,
        corruptShapeFor: String? = nil,
        overrideDtypeFor: (name: String, dtype: String)? = nil
    ) throws -> URL {
        var state: UInt64 = 0x56C0_2026_4000_0001
        func nextF16(scale: Float) -> UInt16 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(UInt32(truncatingIfNeeded: state >> 40)) / Float(1 << 24) // [0, 1)
            let v = (u * 2.0 - 1.0) * scale
            return Float16(v).bitPattern
        }

        var entries: [(name: String, dtype: String, shape: [Int], data: Data)] = []
        func addTensor(_ name: String, shape: [Int], scale: Float = 0.02) {
            if name == omitted { return }
            let actualShape: [Int]
            if name == corruptShapeFor, shape.count == 3 {
                actualShape = [max(1, shape[0] - 1), shape[1], shape[2]]
            } else {
                actualShape = shape
            }
            let count = actualShape.reduce(1, *)
            var bits = [UInt16](repeating: 0, count: count)
            for i in 0 ..< count {
                bits[i] = nextF16(scale: scale)
            }
            let dtype = (overrideDtypeFor?.name == name) ? overrideDtypeFor!.dtype : "F16"
            let data = bits.withUnsafeBytes { unsafe Data($0) }
            entries.append((name, dtype, actualShape, data))
        }

        func addConv(_ prefix: String, cOut: Int, cIn: Int, k: Int) {
            addTensor("\(prefix).conv.conv.inner_conv.weight", shape: [cOut, cIn, k], scale: 0.02)
            addTensor("\(prefix).conv.conv.inner_conv.bias", shape: [cOut], scale: 0.01)
        }
        func addConvT(_ prefix: String, cIn: Int, cOut: Int, k: Int) {
            addTensor("\(prefix).convtr.convtr.inner_conv.weight", shape: [cIn, cOut, k], scale: 0.02)
            addTensor("\(prefix).convtr.convtr.inner_conv.bias", shape: [cOut], scale: 0.01)
        }
        func addResnet(_ prefix: String, dim: Int) {
            addConv("\(prefix).block.1", cOut: dim / 2, cIn: dim, k: 3)
            addConv("\(prefix).block.3", cOut: dim, cIn: dim / 2, k: 1)
        }
        func addLSTM(_ prefix: String, hidden: Int) {
            for l in 0 ..< 2 {
                addTensor("\(prefix).lstm.weight_ih_l\(l)", shape: [4 * hidden, hidden], scale: 0.01)
                addTensor("\(prefix).lstm.weight_hh_l\(l)", shape: [4 * hidden, hidden], scale: 0.01)
                addTensor("\(prefix).lstm.bias_ih_l\(l)", shape: [4 * hidden], scale: 0.005)
                addTensor("\(prefix).lstm.bias_hh_l\(l)", shape: [4 * hidden], scale: 0.005)
            }
        }

        // Exact AudioSeal 16-bit architecture dimensions.
        addConv("encoder.model.0", cOut: 32, cIn: 1, k: 7)
        let encStrides = [2, 4, 5, 8]
        var ch = 32
        for (stage, stride) in encStrides.enumerated() {
            let base = 1 + stage * 3
            addResnet("encoder.model.\(base)", dim: ch)
            addConv("encoder.model.\(base + 2)", cOut: ch * 2, cIn: ch, k: stride * 2)
            ch *= 2
        }
        addLSTM("encoder.model.13", hidden: 512)
        addConv("encoder.model.15", cOut: 128, cIn: 512, k: latentTaps)
        addTensor("msg_processor.msg_processor.weight", shape: [32, 128], scale: 0.05)

        addConv("decoder.model.0", cOut: 512, cIn: 128, k: 7)
        addLSTM("decoder.model.1", hidden: 512)
        ch = 512
        for (stage, stride) in encStrides.reversed().enumerated() {
            let base = 2 + stage * 3
            addConvT("decoder.model.\(base + 1)", cIn: ch, cOut: ch / 2, k: stride * 2)
            ch /= 2
            addResnet("decoder.model.\(base + 2)", dim: ch)
        }
        addConv("decoder.model.15", cOut: 1, cIn: 32, k: 7)

        // Assemble the safetensors binary.
        var headerMap: [String: Any] = [:]
        var payload = Data()
        for entry in entries {
            let start = payload.count
            payload.append(entry.data)
            let end = payload.count
            headerMap[entry.name] = [
                "dtype": entry.dtype,
                "shape": entry.shape,
                "data_offsets": [start, end],
            ]
        }
        var headerData = try JSONSerialization.data(withJSONObject: headerMap, options: [.sortedKeys])
        let pad = (16 + start - ((8 + headerData.count) % 16)) % 16
        if pad > 0 {
            headerData.append(Data(repeating: 0x20, count: pad))
        }
        var fileData = Data()
        var headerLenLE = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLenLE) { unsafe fileData.append(contentsOf: $0) }
        fileData.append(headerData)
        fileData.append(payload)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloM4AudioSeal-\(UUID().uuidString).safetensors")
        try fileData.write(to: url)
        return url
    }

    func testScratchPoolReusesBuffersBitIdenticallyAcrossWarmAndHibernationCycles() throws {
        let runtime = try requireMetal4Runtime()
        let weightsURL = try Self.makeSyntheticAudioSealSafetensors()
        defer { try? FileManager.default.removeItem(at: weightsURL) }

        let windowedPCM: [Float] = (0 ..< 30_720).map { i in
            0.35 * sin(2.0 * Float.pi * 440.0 * Float(i) / 24_000.0)
        }
        let shortPCM = Array(windowedPCM.prefix(12_800))

        // Ground-truth short output from a fresh uncontaminated generator.
        let expectedShort: [Float]
        do {
            let fresh = try Metal4AudioSealGenerator(weightsURL: weightsURL, runtime: runtime)
            expectedShort = try fresh.watermark(pcm: shortPCM)
        }
        XCTAssertEqual(runtime.attachedResidencySetCount, 0, "deinit while awake must detach both weight and scratch residency")

        do {
            let generator = try Metal4AudioSealGenerator(weightsURL: weightsURL, runtime: runtime)
            XCTAssertEqual(generator.scratchPoolAllocationCount, 0)
            XCTAssertEqual(runtime.attachedResidencySetCount, 1)

            // Small -> Large growth exercises pool growth and residency rebuild cleanly.
            let initialShort = try generator.watermark(pcm: shortPCM)
            XCTAssertEqual(initialShort, expectedShort)
            XCTAssertEqual(runtime.attachedResidencySetCount, 2)
            let allocsAfterSmall = generator.scratchPoolAllocationCount
            XCTAssertGreaterThan(allocsAfterSmall, 0)
            XCTAssertLessThanOrEqual(allocsAfterSmall, 10, "Aliased scratch pool must allocate at most 10 slots")

            // Windowed take (> 80 frames: 96 frames = 30,720 samples) grows pooled workspaces cleanly.
            let firstWindowed = try generator.watermark(pcm: windowedPCM)
            let allocsAfterWindowed = generator.scratchPoolAllocationCount
            XCTAssertGreaterThan(allocsAfterWindowed, allocsAfterSmall)
            XCTAssertEqual(runtime.attachedResidencySetCount, 2)

            // Second identical windowed take must perform ZERO new scratch pool allocations and match bit-identically.
            let secondWindowed = try generator.watermark(pcm: windowedPCM)
            XCTAssertEqual(generator.scratchPoolAllocationCount, allocsAfterWindowed)
            XCTAssertEqual(secondWindowed, firstWindowed)

            // Hibernate (detaches residency + sets pooled scratch .volatile), simulate XNU volatile
            // purge (.empty), then wake: still ZERO new allocations, re-zeroes zeroHiddenBuf, bit-identical!
            generator.hibernate()
            XCTAssertTrue(generator.isHibernated)
            XCTAssertEqual(runtime.attachedResidencySetCount, 0)
            generator.simulateVolatilePurgeWhileHibernatedForTesting()
            let thirdWindowed = try generator.watermark(pcm: windowedPCM)
            XCTAssertFalse(generator.isHibernated)
            XCTAssertEqual(runtime.attachedResidencySetCount, 2)
            XCTAssertEqual(generator.scratchPoolAllocationCount, allocsAfterWindowed)
            XCTAssertEqual(thirdWindowed, firstWindowed)

            // Re-running shorter unwindowed clip inside larger pooled workspaces matches ground truth
            // bit-identically (proving zero stale tail contamination) with ZERO new allocations.
            let postLargeShort = try generator.watermark(pcm: shortPCM)
            XCTAssertEqual(generator.scratchPoolAllocationCount, allocsAfterWindowed)
            XCTAssertEqual(postLargeShort, expectedShort)

            // Oversized unwindowed watermarkDelta (>16 MiB workspace1/workspace2 cap: 135,000 samples * 32ch * 4B = 17.28 MB)
            // exercises transient fallback without polluting workspace1/workspace2 pool allocations.
            let oversizedPCM: [Float] = (0 ..< 135_000).map { i in
                0.2 * sin(2.0 * Float.pi * 220.0 * Float(i) / 24_000.0)
            }
            let oversizedDelta = try generator.watermarkDelta(pcm: oversizedPCM)
            XCTAssertEqual(oversizedDelta.count, oversizedPCM.count)
            XCTAssertTrue(oversizedDelta.allSatisfy(\.isFinite))
            XCTAssertTrue(oversizedDelta.contains { $0 != 0 })

            // Hibernating before deinit also leaves zero attached residency sets.
            generator.hibernate()
            XCTAssertEqual(runtime.attachedResidencySetCount, 0)
        }
        XCTAssertEqual(runtime.attachedResidencySetCount, 0, "deinit while hibernated must leave zero attached residency")
    }
}
