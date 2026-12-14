import Darwin
import Foundation
import Metal
@testable import VocelloMetal4Core
import XCTest

enum MimiParity {
    static func signalToNoiseDB(signal: Double, error: Double) throws -> Double {
        guard signal.isFinite, signal > 1e-6, error.isFinite, error >= 0 else {
            throw Metal4Error.invalidInput("Mimi parity requires a non-silent reference and finite energies")
        }
        return error > 0 ? 10 * log10(signal / error) : 120
    }

    static func maximumError(_ reference: [Float], _ candidate: [Float], expected: Int) throws -> Float {
        guard expected > 0, reference.count == expected, candidate.count == expected else {
            throw Metal4Error.invalidInput("Incomplete Mimi comparison. Expected \(expected) samples, got \(reference.count) and \(candidate.count)")
        }
        var maximum: Float = 0
        for (a, b) in zip(reference, candidate) {
            let error = abs(a - b)
            guard error.isFinite else {
                throw Metal4Error.invalidInput("Non-finite Mimi comparison")
            }
            maximum = max(maximum, error)
        }
        return maximum
    }
}

final class MimiCodecMetal4Tests: XCTestCase {
    func testMimiParityRequiresCompleteFiniteBuffers() throws {
        let reference: [Float] = [0, 0.5, 0.75]
        XCTAssertEqual(try MimiParity.maximumError(reference, reference, expected: 3), 0)
        XCTAssertEqual(try MimiParity.maximumError(reference, [0, 0.5, 0.5], expected: 3), 0.25)
        XCTAssertThrowsError(try MimiParity.maximumError([], [], expected: 0))
        XCTAssertThrowsError(try MimiParity.signalToNoiseDB(signal: 0, error: 0))
        XCTAssertThrowsError(try MimiParity.signalToNoiseDB(signal: 1, error: .nan))
        XCTAssertEqual(try MimiParity.signalToNoiseDB(signal: 1, error: 0), 120)
        XCTAssertEqual(try MimiParity.signalToNoiseDB(signal: 1, error: 0.0001), 40, accuracy: 1e-8)
        for bad: [Float] in [[], [0, 0.5], reference + [0], [0, .nan, 0.75], [0, 0.5, .infinity]] {
            XCTAssertThrowsError(try MimiParity.maximumError(reference, bad, expected: 3))
            XCTAssertThrowsError(try MimiParity.maximumError(bad, reference, expected: 3))
        }
    }

    private func requireMetal4Runtime() throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        return try TestMetal4Runtime.make(device: device)
    }

    static func writeF32Safetensors(entries: [(String, [Int], [Float])], filename: String) throws -> URL {
        var headerMap: [String: Any] = [:]
        var payload = Data()
        for (name, shape, values) in entries {
            let start = payload.count
            values.withUnsafeBytes { bytes in
                unsafe payload.append(contentsOf: bytes)
            }
            headerMap[name] = [
                "dtype": "F32",
                "shape": shape,
                "data_offsets": [start, payload.count],
            ]
        }
        var headerData = try JSONSerialization.data(withJSONObject: headerMap, options: [.sortedKeys])
        let pad = (16 - ((8 + headerData.count) % 16)) % 16
        if pad > 0 {
            headerData.append(Data(repeating: 0x20, count: pad))
        }
        var fileData = Data()
        var headerLen = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLen) { bytes in
            unsafe fileData.append(contentsOf: bytes)
        }
        fileData.append(headerData)
        fileData.append(payload)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(filename)-\(UUID().uuidString).safetensors")
        try fileData.write(to: url)
        return url
    }

    private func writeSyntheticDecoderSafetensors(
        omitting omittedKey: String? = nil,
        injectNaNIn nanKey: String? = nil,
        upsampleStageCount: Int = 2
    ) throws -> URL {
        try Self.makeSyntheticDecoderSafetensors(
            omitting: omittedKey,
            injectNaNIn: nanKey,
            upsampleStageCount: upsampleStageCount
        )
    }

    static func makeSyntheticDecoderSafetensors(
        omitting omittedKey: String? = nil,
        injectNaNIn nanKey: String? = nil,
        upsampleStageCount: Int = 2
    ) throws -> URL {
        var st: UInt64 = 0xD3C0_2026_4003_0001
        func nextF(_ scale: Float) -> Float {
            st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = Float(UInt32(truncatingIfNeeded: st >> 40)) / Float(1 << 24)
            return (u * 2.0 - 1.0) * scale
        }
        func nextPos(_ lo: Float, _ hi: Float) -> Float {
            st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = Float(UInt32(truncatingIfNeeded: st >> 40)) / Float(1 << 24)
            return lo + u * (hi - lo)
        }

        var entries: [(String, [Int], [Float])] = []
        func add(_ name: String, _ shape: [Int], _ scale: Float = 0.08) {
            var values = (0 ..< shape.reduce(1, *)).map { _ in nextF(scale) }
            if name == nanKey, !values.isEmpty { values[0] = .nan }
            if name != omittedKey { entries.append((name, shape, values)) }
        }
        func addPos(_ name: String, _ shape: [Int], _ lo: Float, _ hi: Float) {
            var values = (0 ..< shape.reduce(1, *)).map { _ in nextPos(lo, hi) }
            if name == nanKey, !values.isEmpty { values[0] = .nan }
            if name != omittedKey { entries.append((name, shape, values)) }
        }
        func addConv(_ prefix: String, _ co: Int, _ ci: Int, _ k: Int) {
            add("\(prefix).weight", [co, ci, k], 0.05)
            add("\(prefix).bias", [co], 0.01)
        }
        func addConvT(_ prefix: String, _ ci: Int, _ co: Int, _ k: Int) {
            add("\(prefix).weight", [ci, co, k], 0.05)
            add("\(prefix).bias", [co], 0.01)
        }
        func addSnake(_ prefix: String, _ c: Int) {
            add("\(prefix).alpha", [c], 0.2)
            add("\(prefix).beta", [c], 0.2)
        }

        add("decoder.quantizer.rvq_first.vq.layers.0._codebook.embedding_sum", [32, 16], 0.5)
        addPos("decoder.quantizer.rvq_first.vq.layers.0._codebook.cluster_usage", [32], 0.5, 4.0)
        add("decoder.quantizer.rvq_first.output_proj.weight", [32, 16, 1], 0.08)
        for q in 0 ..< 3 {
            add("decoder.quantizer.rvq_rest.vq.layers.\(q)._codebook.embedding_sum", [32, 16], 0.3)
            addPos("decoder.quantizer.rvq_rest.vq.layers.\(q)._codebook.cluster_usage", [32], 0.5, 4.0)
        }
        add("decoder.quantizer.rvq_rest.output_proj.weight", [32, 16, 1], 0.08)
        addConv("decoder.pre_conv.conv", 32, 32, 3)

        add("decoder.pre_transformer.input_proj.weight", [32, 32], 0.08)
        add("decoder.pre_transformer.input_proj.bias", [32], 0.01)
        for layer in 0 ..< 2 {
            let p = "decoder.pre_transformer.layers.\(layer)"
            addPos("\(p).input_layernorm.weight", [32], 0.8, 1.2)
            add("\(p).self_attn.q_proj.weight", [32, 32], 0.08)
            add("\(p).self_attn.k_proj.weight", [32, 32], 0.08)
            add("\(p).self_attn.v_proj.weight", [32, 32], 0.08)
            add("\(p).self_attn.o_proj.weight", [32, 32], 0.08)
            addPos("\(p).self_attn_layer_scale.scale", [32], 0.05, 0.2)
            addPos("\(p).post_attention_layernorm.weight", [32], 0.8, 1.2)
            add("\(p).mlp.gate_proj.weight", [64, 32], 0.08)
            add("\(p).mlp.up_proj.weight", [64, 32], 0.08)
            add("\(p).mlp.down_proj.weight", [32, 64], 0.08)
            addPos("\(p).mlp_layer_scale.scale", [32], 0.05, 0.2)
        }
        addPos("decoder.pre_transformer.norm.weight", [32], 0.8, 1.2)
        add("decoder.pre_transformer.output_proj.weight", [32, 32], 0.08)
        add("decoder.pre_transformer.output_proj.bias", [32], 0.01)

        // Two upsample stages by default (factors [2, 2]) to exercise Stage 4's idx > 0 loop barrier.
        for upIdx in 0 ..< upsampleStageCount {
            addConvT("decoder.upsample.\(upIdx).0.conv", 32, 32, 2)
            add("decoder.upsample.\(upIdx).1.dwconv.conv.weight", [32, 1, 7], 0.05)
            add("decoder.upsample.\(upIdx).1.dwconv.conv.bias", [32], 0.01)
            addPos("decoder.upsample.\(upIdx).1.norm.weight", [32], 0.8, 1.2)
            add("decoder.upsample.\(upIdx).1.norm.bias", [32], 0.01)
            add("decoder.upsample.\(upIdx).1.pwconv1.weight", [128, 32], 0.06)
            add("decoder.upsample.\(upIdx).1.pwconv1.bias", [128], 0.01)
            add("decoder.upsample.\(upIdx).1.pwconv2.weight", [32, 128], 0.06)
            add("decoder.upsample.\(upIdx).1.pwconv2.bias", [32], 0.01)
            addPos("decoder.upsample.\(upIdx).1.gamma", [32], 0.05, 0.2)
        }

        addConv("decoder.decoder.0.conv", 32, 32, 7)
        var c = 32
        for b in 1 ... 2 {
            let nextC = c / 2
            addSnake("decoder.decoder.\(b).block.0", c)
            addConvT("decoder.decoder.\(b).block.1.conv", c, nextC, 4)
            for u in 0 ..< 3 {
                let up = "decoder.decoder.\(b).block.\(2 + u)"
                addSnake("\(up).act1", nextC)
                addConv("\(up).conv1.conv", nextC, nextC, 7)
                addSnake("\(up).act2", nextC)
                addConv("\(up).conv2.conv", nextC, nextC, 1)
            }
            c = nextC
        }
        addSnake("decoder.decoder.3", 8)
        addConv("decoder.decoder.4.conv", 1, 8, 7)

        return try writeF32Safetensors(entries: entries, filename: "synth-mimi-dec")
    }

    private func writeSyntheticEncoderSafetensors(
        omitting omittedKey: String? = nil,
        injectNaNIn nanKey: String? = nil
    ) throws -> URL {
        try Self.makeSyntheticEncoderSafetensors(omitting: omittedKey, injectNaNIn: nanKey)
    }

    static func makeSyntheticEncoderSafetensors(
        omitting omittedKey: String? = nil,
        injectNaNIn nanKey: String? = nil
    ) throws -> URL {
        var st: UInt64 = 0xE4C0_2026_4003_0002
        func nextF(_ scale: Float) -> Float {
            st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = Float(UInt32(truncatingIfNeeded: st >> 40)) / Float(1 << 24)
            return (u * 2.0 - 1.0) * scale
        }
        func nextPos(_ lo: Float, _ hi: Float) -> Float {
            st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = Float(UInt32(truncatingIfNeeded: st >> 40)) / Float(1 << 24)
            return lo + u * (hi - lo)
        }

        var entries: [(String, [Int], [Float])] = []
        func add(_ name: String, _ shape: [Int], _ scale: Float = 0.08) {
            var values = (0 ..< shape.reduce(1, *)).map { _ in nextF(scale) }
            if name == nanKey, !values.isEmpty { values[0] = .nan }
            if name != omittedKey { entries.append((name, shape, values)) }
        }
        func addPos(_ name: String, _ shape: [Int], _ lo: Float, _ hi: Float) {
            var values = (0 ..< shape.reduce(1, *)).map { _ in nextPos(lo, hi) }
            if name == nanKey, !values.isEmpty { values[0] = .nan }
            if name != omittedKey { entries.append((name, shape, values)) }
        }
        func addConv(_ prefix: String, _ co: Int, _ ci: Int, _ k: Int, bias: Bool = true) {
            add("\(prefix).weight", [co, ci, k], 0.08)
            if bias { add("\(prefix).bias", [co], 0.02) }
        }

        addConv("encoder.encoder.layers.0.conv", 16, 1, 7)
        var ch = 16
        for s in 0 ..< 2 {
            let rIdx = 1 + 3 * s
            let dIdx = 3 + 3 * s
            addConv("encoder.encoder.layers.\(rIdx).block.1.conv", ch / 2, ch, 3)
            addConv("encoder.encoder.layers.\(rIdx).block.3.conv", ch, ch / 2, 1)
            addConv("encoder.encoder.layers.\(dIdx).conv", ch * 2, ch, 4)
            ch *= 2
        }
        addConv("encoder.encoder.layers.8.conv", 32, ch, 3)

        for layer in 0 ..< 2 {
            let p = "encoder.encoder_transformer.layers.\(layer)"
            addPos("\(p).input_layernorm.weight", [32], 0.8, 1.2)
            add("\(p).input_layernorm.bias", [32], 0.02)
            add("\(p).self_attn.q_proj.weight", [32, 32], 0.35)
            add("\(p).self_attn.k_proj.weight", [32, 32], 0.35)
            add("\(p).self_attn.v_proj.weight", [32, 32], 0.35)
            add("\(p).self_attn.o_proj.weight", [32, 32], 0.35)
            addPos("\(p).self_attn_layer_scale.scale", [32], 0.8, 1.4)
            addPos("\(p).post_attention_layernorm.weight", [32], 0.8, 1.2)
            add("\(p).post_attention_layernorm.bias", [32], 0.02)
            add("\(p).mlp.fc1.weight", [64, 32], 0.2)
            add("\(p).mlp.fc2.weight", [32, 64], 0.2)
            addPos("\(p).mlp_layer_scale.scale", [32], 0.5, 1.0)
        }
        addConv("encoder.downsample.conv", 32, 32, 4, bias: false)

        add("encoder.quantizer.semantic_residual_vector_quantizer.input_proj.weight", [16, 32, 1], 0.1)
        add("encoder.quantizer.semantic_residual_vector_quantizer.layers.0.codebook.embed_sum", [32, 16], 0.5)
        addPos("encoder.quantizer.semantic_residual_vector_quantizer.layers.0.codebook.cluster_usage", [32], 0.5, 3.0)
        add("encoder.quantizer.acoustic_residual_vector_quantizer.input_proj.weight", [16, 32, 1], 0.1)
        for a in 0 ..< 3 {
            add("encoder.quantizer.acoustic_residual_vector_quantizer.layers.\(a).codebook.embed_sum", [32, 16], 0.4)
            addPos("encoder.quantizer.acoustic_residual_vector_quantizer.layers.\(a).codebook.cluster_usage", [32], 0.5, 3.0)
        }

        return try writeF32Safetensors(entries: entries, filename: "synth-mimi-enc")
    }

    // MARK: - Synthetic CI-Always-Run Tests (Independent MLX-CPU Golden Canaries)

    func testSyntheticMimiDecoderMatchesMLXCPUGoldenStreamingRingAndChunking() throws {
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }

        let dec = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        XCTAssertEqual(dec.configuration.numQuantizers, 4)
        XCTAssertEqual(dec.configuration.codebookSize, 32)
        XCTAssertEqual(dec.configuration.upsamplingRatios, [2, 2])
        XCTAssertEqual(dec.configuration.totalUpsample, 16)

        let codes: [Int32] = (0 ..< 16 * 4).map { Int32(($0 * 7 + 3) % 32) }
        let whole = try dec.decodeWhole(codes: codes, frameCount: 16)
        XCTAssertEqual(whole.count, 256)
        XCTAssertTrue(whole.allSatisfy(\.isFinite))

        // Independent MLX-CPU strict FP32 golden canary checkpoints (2 upsample stages, SI-SDR = 133.68 dB).
        let goldenCheckpoints: [(Int, Float)] = [
            (0, -0.00386091),
            (1, -0.00319364),
            (17, -0.00038750),
            (63, -0.00050055),
            (128, -0.00205726),
            (255, -0.00051619),
        ]
        for (idx, expected) in goldenCheckpoints {
            XCTAssertEqual(whole[idx], expected, accuracy: 1e-6, "Synthetic decoder golden mismatch at sample \(idx)")
        }

        // Chunk-size-invariant streaming across chunk sizes 4, 2, and 1.
        for chunkFrames in [4, 2, 1] {
            dec.resetStreamingState()
            var streamed: [Float] = []
            for start in stride(from: 0, to: 16, by: chunkFrames) {
                let slice = Array(codes[(start * 4) ..< ((start + chunkFrames) * 4)])
                streamed.append(contentsOf: try dec.streamingStep(codes: slice, frameCount: chunkFrames))
            }
            XCTAssertEqual(streamed.count, whole.count)
            var maxDiff: Float = 0
            for i in 0 ..< whole.count {
                maxDiff = max(maxDiff, abs(whole[i] - streamed[i]))
            }
            XCTAssertLessThan(maxDiff, 1e-6, "Streaming invariance failed for chunkFrames=\(chunkFrames)")
        }

        // A-26 snapshot/restore bit-exact replay after diverging with different codes.
        dec.resetStreamingState()
        _ = try dec.streamingStep(codes: Array(codes[0 ..< 32]), frameCount: 8)
        let snap = try XCTUnwrap(dec.snapshotStreamingState())
        XCTAssertEqual(snap.transformerOffset, 8)
        let tailA = try dec.streamingStep(codes: Array(codes[32 ..< 64]), frameCount: 8)
        _ = try dec.streamingStep(codes: [Int32](repeating: 0, count: 16), frameCount: 4)
        try dec.restoreStreamingState(snap)
        let tailB = try dec.streamingStep(codes: Array(codes[32 ..< 64]), frameCount: 8)
        XCTAssertEqual(tailA, tailB, "A-26 snapshot replay must be bit-exact")
        dec.resetStreamingState()

        // Chunked batch decode matches whole exactly on its first un-dropped chunk [0 ..< 6*16].
        let chunked = try dec.decode(codes: codes, frameCount: 16, chunkSize: 6, leftContextSize: 2)
        XCTAssertEqual(chunked.count, 256)
        for i in 0 ..< (6 * 16) {
            XCTAssertEqual(chunked[i], whole[i], accuracy: 1e-6, "Chunked decode first chunk diverged at \(i)")
        }

        // PA-16 / RF-54 slidingWindow=4: matches whole on frames 0..<4, diverges on later frames,
        // and bounded-ring streaming (4x4f) + A-26 ring snapshot replay match decodeWhole!
        let winDec = try Metal4MimiDecoder(weightsURL: url, runtime: runtime, slidingWindow: 4)
        let winWhole = try winDec.decodeWhole(codes: codes, frameCount: 16)
        XCTAssertEqual(winWhole.count, 256)
        for i in 0 ..< (4 * 16) {
            XCTAssertEqual(winWhole[i], whole[i], accuracy: 1e-6, "Window=4 must match full causal on frames 0..<4")
        }
        var postWindowMaxDiff: Float = 0
        for i in (4 * 16) ..< 256 {
            postWindowMaxDiff = max(postWindowMaxDiff, abs(winWhole[i] - whole[i]))
        }
        XCTAssertGreaterThan(postWindowMaxDiff, 1e-7, "slidingWindow=4 must alter attention beyond frame 4")

        // Stream 48 frames across the bounded ring (initial ringCap = 4 + 16 = 20):
        // - chunks [4, 4, 4, 4, 4, 2] reach offset 22 (wrapping slots [18, 19, 0, 1] across ringCap=20)
        // - capture A-26 snapshot right across the wrap boundary at offset 22
        // - follow with chunks [6, 20], where T=20 forces ring rehash (requiredSlots = 23 > 20)!
        let ringCodes48: [Int32] = (0 ..< 48 * 4).map { Int32(($0 * 13 + 7) % 32) }
        let ringWhole48 = try winDec.decodeWhole(codes: ringCodes48, frameCount: 48)
        winDec.resetStreamingState()
        var ringStreamed48: [Float] = []
        var winSnap: Metal4MimiDecoder.StreamingSnapshot?
        var winTailA: [Float] = []
        let ringChunks = [4, 4, 4, 4, 4, 2, 6, 20]
        var ringPos = 0
        for chunkLen in ringChunks {
            if ringPos == 22 { winSnap = winDec.snapshotStreamingState() }
            let slice = Array(ringCodes48[(ringPos * 4) ..< ((ringPos + chunkLen) * 4)])
            let chunk = try winDec.streamingStep(codes: slice, frameCount: chunkLen)
            ringStreamed48.append(contentsOf: chunk)
            if ringPos >= 22 { winTailA.append(contentsOf: chunk) }
            ringPos += chunkLen
        }
        XCTAssertEqual(ringStreamed48.count, ringWhole48.count)
        for i in 0 ..< ringWhole48.count {
            XCTAssertEqual(ringStreamed48[i], ringWhole48[i], accuracy: 1e-6, "Bounded KV ring wrap/rehash diverged at \(i)")
        }
        let capturedWinSnap = try XCTUnwrap(winSnap)
        XCTAssertEqual(capturedWinSnap.transformerOffset, 22)
        // Restoring a bounded-ring snapshot into an unbounded decoder must fail closed.
        XCTAssertThrowsError(try dec.restoreStreamingState(capturedWinSnap)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput when restoring window snapshot into linear decoder, got \(error)")
            }
        }
        try winDec.restoreStreamingState(capturedWinSnap)
        var winTailB: [Float] = []
        var replayPos = 22
        for chunkLen in [6, 20] {
            let slice = Array(ringCodes48[(replayPos * 4) ..< ((replayPos + chunkLen) * 4)])
            winTailB.append(contentsOf: try winDec.streamingStep(codes: slice, frameCount: chunkLen))
            replayPos += chunkLen
        }
        XCTAssertEqual(winTailA, winTailB, "PA-16 bounded ring wrap-straddling A-26 snapshot replay must be bit-exact")
        winDec.resetStreamingState()

        try checkLinearGrowth(dec)

        // Empty decode returns empty cleanly.
        XCTAssertEqual(try dec.decode(codes: [], frameCount: 0), [])
        XCTAssertEqual(try dec.decodeWhole(codes: [], frameCount: 0), [])
        XCTAssertEqual(try dec.streamingStep(codes: [], frameCount: 0), [])
    }

    func testGPUHistoryUsesOnlyCommittedRegionsAcrossGrowthDiscardAndSnapshotRestore() throws {
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }
        let cpu = try Metal4MimiDecoder(
            source: MappedSafetensors(url: url, device: runtime.device), runtime: runtime, keepsHistoryOnGPU: false
        )
        let gpu = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        let codes = (0 ..< 1_024).map { Int32(($0 * 7 + $0 / 5) % 32) }
        var offset = 0
        func checkState() throws {
            let a = try XCTUnwrap(cpu.snapshotStreamingState())
            let b = try XCTUnwrap(gpu.snapshotStreamingState())
            XCTAssertEqual(a.transformerOffset, b.transformerOffset)
            XCTAssertEqual(a.estimatedByteCount, b.estimatedByteCount)
            XCTAssertEqual(gpu.snapshotPayloadBytes, b.estimatedByteCount)
            let direct = a.convolutionHistoryForTesting + a.kCacheData + a.vCacheData
            let restored = b.convolutionHistoryForTesting + b.kCacheData + b.vCacheData
            XCTAssertEqual(direct.count, restored.count)
            for (lhs, rhs) in zip(direct, restored) {
                XCTAssertTrue(lhs.elementsEqual(rhs) { $0.bitPattern == $1.bitPattern })
            }
        }
        func advance(_ frames: Int) throws {
            let input = Array(codes[(offset * 4) ..< ((offset + frames) * 4)])
            let baseline = try cpu.streamingStep(codes: input, frameCount: frames)
            let before = gpu.committedHistoryForTesting
            let pending = try gpu.beginStreamingStep(codes: input, frameCount: frames)
            XCTAssertNil(gpu.snapshotStreamingState())
            XCTAssertNil(gpu.snapshotPayloadBytes)
            XCTAssertEqual(gpu.committedHistoryForTesting, before)
            let result = try gpu.finishStreamingStep(pending)
            XCTAssertNotNil(gpu.committedHistoryForTesting)
            XCTAssertNotEqual(gpu.committedHistoryForTesting, before)
            XCTAssertTrue(baseline.elementsEqual(result) { $0.bitPattern == $1.bitPattern })
            offset += frames
            try checkState()
        }
        try advance(1)
        let first = gpu.committedHistoryForTesting
        try advance(1)
        try advance(1)
        XCTAssertEqual(gpu.committedHistoryForTesting, first)
        let checkpoint = try XCTUnwrap(gpu.snapshotStreamingState())
        let checkpointOffset = offset
        // Grow and then bypass the entire pool, discarding both submissions.
        for size in [14, 26] {
            let abandoned = try gpu.beginStreamingStep(codes: Array(codes.prefix(size * 4)), frameCount: size)
            gpu.discardPendingStreamingStep(abandoned)
            XCTAssertEqual(gpu.committedHistoryForTesting, first)
            try checkState()
        }
        XCTAssertThrowsError(try gpu.streamingStep(codes: [0, -1, 2, 3], frameCount: 1))
        try checkState()
        for size in [1, 7, 14, 25, 26, 27, 1, 2, 1] { try advance(size) }
        try cpu.restoreStreamingState(checkpoint)
        try gpu.restoreStreamingState(checkpoint)
        XCTAssertNil(gpu.committedHistoryForTesting)
        offset = checkpointOffset
        for size in [2, 1, 14, 1] { try advance(size) }
        gpu.resetStreamingState()
        XCTAssertNil(gpu.committedHistoryForTesting)
        let ring = try Metal4MimiDecoder(weightsURL: url, runtime: runtime, slidingWindow: 4)
        for _ in 0 ..< 6 {
            _ = try ring.streamingStep(codes: Array(codes.prefix(4 * 4)), frameCount: 4)
        }
        let wrapped = try ring.beginStreamingStep(codes: Array(codes.prefix(4 * 8)), frameCount: 8)
        ring.discardPendingStreamingStep(wrapped)
        XCTAssertNil(ring.committedHistoryForTesting)
        XCTAssertNil(ring.snapshotStreamingState())
    }

    private func checkLinearGrowth(_ decoder: Metal4MimiDecoder) throws {
        let length = 525
        let groups = decoder.configuration.numQuantizers
        let codes = (0 ..< (length * groups)).map { Int32(($0 * 11 + 5) % 32) }
        let whole = try decoder.decodeWhole(codes: codes, frameCount: length)
        decoder.resetStreamingState()
        defer { decoder.resetStreamingState() }
        func append(_ interval: Range<Int>) throws -> [Float] {
            try decoder.streamingStep(
                codes: Array(codes[(interval.lowerBound * groups) ..< (interval.upperBound * groups)]),
                frameCount: interval.count
            )
        }
        var streamed = try append(0 ..< 8)
        let initial = decoder.allocatedStreamingKVCapacity
        XCTAssertEqual(initial, 512)
        guard initial > 8, initial < length else { return XCTFail("Mimi fixture cannot exercise cache growth") }
        streamed += try append(8 ..< initial)
        XCTAssertEqual(decoder.allocatedStreamingKVCapacity, initial)
        let before = try XCTUnwrap(decoder.snapshotStreamingState())
        streamed += try append(initial ..< length)
        XCTAssertGreaterThan(decoder.allocatedStreamingKVCapacity, initial)
        let after = try XCTUnwrap(decoder.snapshotStreamingState())
        XCTAssertEqual(before.transformerOffset, initial)
        XCTAssertEqual(after.transformerOffset, length)
        let previous = before.kCacheData + before.vCacheData
        let current = after.kCacheData + after.vCacheData
        XCTAssertEqual(previous.count, 2 * decoder.configuration.numTransformerLayers)
        XCTAssertEqual(previous.count, current.count)
        for (old, grown) in zip(previous, current) {
            XCTAssertFalse(old.isEmpty)
            XCTAssertTrue(grown.starts(with: old), "Mimi growth changed a cached KV row")
        }
        let maximum = try MimiParity.maximumError(
            whole, streamed, expected: length * decoder.configuration.totalUpsample
        )
        XCTAssertLessThan(maximum, 1e-5)
        func replay(_ plan: Metal4HistoryPlan?) throws -> [Float] {
            decoder.resetStreamingState()
            decoder.historyPlan = plan
            var out: [Float] = []
            var offset = 0
            for (end, slots) in [(8, 128), (128, 128), (129, 256), (256, 256), (257, 512), (512, 512), (525, 1_024)] {
                out += try append(offset ..< end)
                if plan != nil { XCTAssertEqual(decoder.allocatedStreamingKVCapacity, slots) }
                offset = end
            }
            return out
        }
        let reference = try replay(nil)
        let grown = try replay(.init(known: 0, reserve: 96))
        XCTAssertTrue(reference.elementsEqual(grown) { $0.bitPattern == $1.bitPattern })

        // The 512-frame prime fits exactly, but even a one-frame continuation
        // needs a larger allocation. Restore it directly into final storage.
        decoder.resetStreamingState()
        let request = Metal4Qwen3Synthesizer.SynthesisRequest(
            text: "Test", mode: .customVoice(speaker: "test"), maxNewTokens: length - initial
        )
        decoder.historyPlan = .init(referenceFrames: initial, tokens: 1, request: request)
        try decoder.restoreStreamingState(before)
        let restored = decoder.kvBuffersForTesting.map(ObjectIdentifier.init)
        XCTAssertEqual(decoder.allocatedStreamingKVCapacity, 1_024)
        let tail = try append(initial ..< length)
        XCTAssertEqual(decoder.kvBuffersForTesting.map(ObjectIdentifier.init), restored)
        let expected = (length - initial) * decoder.configuration.totalUpsample
        XCTAssertEqual(tail.count, expected)
        XCTAssertTrue(streamed.suffix(expected).elementsEqual(tail) { $0.bitPattern == $1.bitPattern })
    }

    func testNonFiniteStepDoesNotPublishNewGPUHistory() throws {
        let url = try writeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }
        // The small fixture has 16 samples per frame. Only a two-frame
        // final convolution after the first commit produces a non-finite value.
        let runtime = try TestMetal4Runtime.editingKernels(in: "MimiKernels.metal") { source in
            let kernel = try TestMetal4Runtime.kernel("vocello_mimi_conv1d_1d_f32", in: source)
            let marker = "if (clampUnit && p.outLen == 32u && p.histLen > 0u && tid == 0u) acc = as_type<float>(0x7fc00000u);"
            let changed = kernel.replacingOccurrences(of: "y[tid] = acc;", with: marker + "\n    y[tid] = acc;")
            XCTAssertNotEqual(changed, kernel)
            return source.replacingOccurrences(of: kernel, with: changed)
        }
        let decoder = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        let group: [Int32] = [0, 1, 2, 3]
        _ = try decoder.streamingStep(codes: group, frameCount: 1)
        let prior = try XCTUnwrap(decoder.snapshotStreamingState())
        let committed = try XCTUnwrap(decoder.committedHistoryForTesting)
        XCTAssertThrowsError(try decoder.streamingStep(codes: group + group, frameCount: 2)) { error in
            guard case Metal4Error.gpuExecutionFailed = error else {
                return XCTFail("Expected non-finite output validation to reject the step")
            }
        }
        XCTAssertEqual(decoder.committedHistoryForTesting, committed)
        let after = try XCTUnwrap(decoder.snapshotStreamingState())
        XCTAssertEqual(after.transformerOffset, prior.transformerOffset)
        let left = prior.convolutionHistoryForTesting + prior.kCacheData + prior.vCacheData
        let right = after.convolutionHistoryForTesting + after.kCacheData + after.vCacheData
        XCTAssertEqual(left.count, right.count)
        for (lhs, rhs) in zip(left, right) {
            XCTAssertTrue(lhs.elementsEqual(rhs) { $0.bitPattern == $1.bitPattern })
        }
        let retry = try decoder.streamingStep(codes: group, frameCount: 1)
        try decoder.restoreStreamingState(prior)
        let control = try decoder.streamingStep(codes: group, frameCount: 1)
        XCTAssertTrue(retry.elementsEqual(control) { $0.bitPattern == $1.bitPattern })
    }

    func testSyntheticMimiDecoderFailClosedValidationAndNaNGuard() throws {
        let runtime = try requireMetal4Runtime()
        let missingURL = try writeSyntheticDecoderSafetensors(omitting: "decoder.pre_conv.conv.weight")
        defer { try? FileManager.default.removeItem(at: missingURL) }
        XCTAssertThrowsError(try Metal4MimiDecoder(weightsURL: missingURL, runtime: runtime)) { error in
            guard case .missingTensor? = error as? Metal4Error else {
                return XCTFail("Expected missingTensor, got \(error)")
            }
        }

        let url = try writeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try Metal4MimiDecoder(weightsURL: url, runtime: runtime, slidingWindow: Int.max))
        XCTAssertThrowsError(try Metal4MimiDecoder(weightsURL: url, runtime: runtime, rmsNormEps: 0))
        XCTAssertThrowsError(try Metal4MimiDecoder(weightsURL: url, runtime: runtime, ropeTheta: .nan))

        let dec = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        XCTAssertThrowsError(try dec.decodeWhole(codes: [-1, 0, 0, 0], frameCount: 1))
        XCTAssertThrowsError(try dec.decodeWhole(codes: [32, 0, 0, 0], frameCount: 1))
        XCTAssertThrowsError(try dec.decodeWhole(codes: [0, 0, 0], frameCount: 1))
        XCTAssertThrowsError(try dec.decode(codes: [0, 0, 0, 0], frameCount: 1, chunkSize: 0))
        XCTAssertThrowsError(try dec.decode(codes: [0, 0, 0, 0], frameCount: 1, leftContextSize: -1))

        // Failed first streamingStep must not leave dirty streamState behind.
        let tooLongCodes = [Int32](repeating: 0, count: 8_001 * 4)
        XCTAssertThrowsError(try dec.streamingStep(codes: tooLongCodes, frameCount: 8_001))
        XCTAssertNil(dec.snapshotStreamingState())

        // Restoring a snapshot from a decoder with different upsample count must fail closed.
        let oneUpURL = try writeSyntheticDecoderSafetensors(upsampleStageCount: 1)
        defer { try? FileManager.default.removeItem(at: oneUpURL) }
        let oneUpDec = try Metal4MimiDecoder(weightsURL: oneUpURL, runtime: runtime)
        _ = try oneUpDec.streamingStep(codes: [0, 1, 2, 3], frameCount: 1)
        let foreignSnap = try XCTUnwrap(oneUpDec.snapshotStreamingState())
        XCTAssertThrowsError(try dec.restoreStreamingState(foreignSnap)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for mismatched snapshot layout, got \(error)")
            }
        }

        // Fail-closed non-finite output guard (NaN injected in output conv bias).
        let nanURL = try writeSyntheticDecoderSafetensors(injectNaNIn: "decoder.decoder.4.conv.bias")
        defer { try? FileManager.default.removeItem(at: nanURL) }
        let nanDec = try Metal4MimiDecoder(weightsURL: nanURL, runtime: runtime)
        XCTAssertThrowsError(try nanDec.streamingStep(codes: [0, 1, 2, 3], frameCount: 1)) { error in
            guard case .gpuExecutionFailed? = error as? Metal4Error else {
                return XCTFail("Expected gpuExecutionFailed on NaN decoder output, got \(error)")
            }
        }
        XCTAssertNil(nanDec.snapshotStreamingState(), "Failed NaN first streamingStep must not persist state")

        // Odd upsampleStageCount (1 stage) non-streaming decodeWhole exercises curBuf==bufB -> bufA blit
        // and must match streamingStep output.
        let oddCodes: [Int32] = (0 ..< (6 * 4)).map { Int32(($0 * 5 + 1) % 32) }
        let oddWhole = try oneUpDec.decodeWhole(codes: oddCodes, frameCount: 6)
        oneUpDec.resetStreamingState()
        let oddStream1 = try oneUpDec.streamingStep(codes: Array(oddCodes[0 ..< (2 * 4)]), frameCount: 2)
        let oddStream2 = try oneUpDec.streamingStep(codes: Array(oddCodes[(2 * 4) ..< (6 * 4)]), frameCount: 4)
        let oddStreamed = oddStream1 + oddStream2
        XCTAssertEqual(oddWhole.count, oddStreamed.count)
        for i in 0 ..< oddWhole.count {
            XCTAssertEqual(oddWhole[i], oddStreamed[i], accuracy: 1e-4, "Odd-stage non-streaming decodeWhole diverged from streaming at sample \(i)")
        }

        // StreamingScratchPool resize (T=2 -> T=6 -> T=4) and in-place restoreStreamingState KV reuse
        // must keep attached residency count stable and detach completely on hibernate.
        runtime.drainCompletedSubmissions()
        let baseRes = runtime.attachedResidencySetCount
        let poolDec = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        let codes6: [Int32] = (0 ..< (6 * 4)).map { Int32(($0 * 3 + 2) % 32) }
        _ = try poolDec.streamingStep(codes: Array(codes6[0 ..< (2 * 4)]), frameCount: 2)
        let resAfterT2 = runtime.attachedResidencySetCount
        let snap2 = try XCTUnwrap(poolDec.snapshotStreamingState())
        let refTail = try poolDec.streamingStep(codes: Array(codes6[(2 * 4) ..< (6 * 4)]), frameCount: 4)
        let resAfterGrow = runtime.attachedResidencySetCount
        XCTAssertEqual(resAfterGrow, resAfterT2, "StreamingScratchPool resize must detach prior residency set")
        // Re-restore into live streamState (reusing existing KV buffers in-place without residency growth).
        try poolDec.restoreStreamingState(snap2)
        XCTAssertEqual(runtime.attachedResidencySetCount, resAfterGrow, "In-place restoreStreamingState must reuse existing KV residency")
        let replayTail = try poolDec.streamingStep(codes: Array(codes6[(2 * 4) ..< (6 * 4)]), frameCount: 4)
        XCTAssertEqual(replayTail, refTail, "In-place restored streaming tail must be bit-identical")
        poolDec.resetStreamingState()
        poolDec.trimIdleStreamingScratch()
        XCTAssertEqual(poolDec.streamingScratchBytes, 0)
        let first = try poolDec.beginStreamingStep(codes: Array(codes6.prefix(8)), frameCount: 2)
        let original = try XCTUnwrap(poolDec.scratchIdentityForTesting)
        poolDec.trimIdleStreamingScratch()
        XCTAssertEqual(poolDec.scratchIdentityForTesting, original)
        let earlier = try poolDec.finishStreamingStep(first)
        _ = try poolDec.streamingStep(codes: Array(codes6[8 ..< 16]), frameCount: 2)
        XCTAssertEqual(poolDec.scratchIdentityForTesting, original, "Incoming histories must fit the first allocation")
        poolDec.trimIdleStreamingScratch()
        XCTAssertEqual(poolDec.scratchIdentityForTesting, original)
        poolDec.resetStreamingState()
        poolDec.trimIdleStreamingScratch()
        XCTAssertNil(poolDec.scratchIdentityForTesting)
        let again = try poolDec.streamingStep(codes: Array(codes6.prefix(8)), frameCount: 2)
        XCTAssertEqual(again, earlier)
        poolDec.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baseRes, "MimiDecoder hibernate must detach StreamingScratchPool residency")
    }

    func testEncoderSubrangeRebasesViewsFromAnUnalignedFirstTensor() throws {
        let runtime = try requireMetal4Runtime()
        let large = [Float](repeating: -2, count: 65_536)
        let url = try Self.writeF32Safetensors(entries: [
            ("decoder.padding", [large.count], large),
            ("encoder.first", [2], [3.5, 9]),
            ("interposed", [1], [-1]),
            ("encoder.last", [3], [5, 4, 3]),
            ("decoder.suffix", [large.count], large),
        ], filename: "mimi-ranges")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try SafetensorsFile(url: url)
        let region = try MappedSafetensors(file: file, device: runtime.device, tensorPrefix: "encoder.")
        XCTAssertGreaterThan(region.fileOffset, 0)
        XCTAssertLessThan(region.mappedByteLength, file.fileByteLength / 2)
        XCTAssertEqual(try region.readFloatArray(named: "encoder.first"), [3.5, 9])
        XCTAssertEqual(try region.readFloatArray(named: "encoder.last"), [5, 4, 3])
        for (name, view) in region.tensors {
            XCTAssertEqual(try file.tensor(name).byteOffset, view.byteOffset + region.fileOffset)
            XCTAssertEqual(try region.gpuAddress(for: name), region.buffer.gpuAddress + UInt64(view.byteOffset))
            XCTAssertLessThanOrEqual(view.byteOffset + view.byteLength, region.buffer.length)
        }
        XCTAssertEqual(region.tensors.count, 2)
        XCTAssertThrowsError(try region.tensor("interposed"))
        XCTAssertThrowsError(try region.tensor("decoder.suffix"))
        XCTAssertThrowsError(try MappedSafetensors(file: file, device: runtime.device, tensorPrefix: "absent."))
        XCTAssertThrowsError(try MappedSafetensors(file: file, device: runtime.device, tensorPrefix: ""))
    }

    func testEncoderCapacityTracksBothDestinationsOnShortAndPaddedRows() throws {
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticEncoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }
        let encoder = try Metal4MimiEncoder(weightsURL: url, runtime: runtime, validNumQuantizers: 4, headDim: 16)
        for invalid in [0, -1, Int.max] { XCTAssertThrowsError(try encoder.activationPlan(samples: invalid)) }
        for count in 1 ... 2_048 {
            let plan = try encoder.activationPlan(samples: count)
            let half = (count + 1) / 2, quarter = (count + 3) / 4
            XCTAssertEqual(plan.transformerRows, quarter)
            XCTAssertEqual(plan.codecRows, (count + 7) / 8)
            XCTAssertEqual(plan.elementsA, max(16 * count, 64 * quarter))
            XCTAssertEqual(plan.elementsB, 32 * half)
        }
        for count in [1, 2, 3, 4, 5, 7, 8, 9, 31, 32, 33, 63, 64, 65, 129, 257] {
            let samples = (0 ..< count).map { Float($0 % 17 - 8) / 32 }
            let encoded = try encoder.encode(monoPCM: samples)
            XCTAssertEqual(encoded.frameCount, (count + 7) / 8)
            XCTAssertEqual(encoded.codes.count, encoded.frameCount * 4)
        }
    }

    func testSyntheticMimiEncoderMatchesMLXCPUGoldenDistinctRoPEWindowAndFailClosed() throws {
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticEncoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }

        let encAdj = try Metal4MimiEncoder(
            weightsURL: url, runtime: runtime, validNumQuantizers: 4, splitHalfRotary: false, headDim: 16
        )
        let encRef = try Metal4MimiEncoder(
            weightsURL: url, runtime: runtime, validNumQuantizers: 4, splitHalfRotary: true, headDim: 16
        )
        XCTAssertEqual(encAdj.configuration.totalDownsample, 8)
        XCTAssertEqual(encAdj.configuration.validNumQuantizers, 4)

        let pcm: [Float] = (0 ..< 160).map { i in 0.4 * sin(Float(i) * 0.17) + 0.15 * cos(Float(i) * 0.53) }
        let outAdj = try encAdj.encode(monoPCM: pcm)
        let outRef = try encRef.encode(monoPCM: pcm)
        XCTAssertEqual(outAdj.frameCount, 20)
        XCTAssertEqual(outAdj.numQuantizers, 4)

        // Independent MLX-CPU strict FP32 golden canaries for BOTH RoPE conventions (11 tokens differ).
        let expectedAdj: [Int32] = [
            1, 1, 24, 21, 1, 1, 24, 21, 1, 1, 28, 21, 1, 1, 28, 17,
            1, 1, 9, 14, 1, 1, 9, 14, 1, 1, 9, 17, 1, 1, 9, 17,
            1, 1, 9, 14, 1, 1, 9, 14, 1, 1, 9, 14, 1, 1, 9, 30,
            1, 1, 9, 30, 1, 1, 9, 14, 1, 1, 9, 30, 1, 1, 9, 17,
            1, 1, 9, 17, 1, 1, 9, 14, 1, 1, 9, 14, 1, 1, 9, 14,
        ]
        let expectedRef: [Int32] = [
            1, 1, 24, 21, 1, 1, 24, 17, 1, 1, 9, 14, 1, 1, 9, 14,
            1, 1, 9, 14, 1, 1, 9, 17, 1, 1, 9, 17, 1, 1, 9, 17,
            1, 1, 9, 17, 1, 1, 9, 14, 1, 1, 9, 17, 1, 1, 9, 17,
            1, 1, 9, 30, 1, 1, 9, 30, 1, 1, 9, 30, 1, 1, 9, 17,
            1, 1, 9, 17, 1, 1, 9, 30, 1, 1, 9, 14, 1, 1, 9, 14,
        ]
        XCTAssertEqual(outAdj.codes, expectedAdj)
        XCTAssertEqual(outRef.codes, expectedRef)
        XCTAssertNotEqual(outAdj.codes, outRef.codes, "splitHalfRotary toggle must alter synthetic encoder codes")

        // Sliding window=4 must preserve early frame 0 and genuinely alter later frames.
        let encWin = try Metal4MimiEncoder(
            weightsURL: url, runtime: runtime, validNumQuantizers: 4, slidingWindow: 4, headDim: 16
        )
        let outWin = try encWin.encode(monoPCM: pcm)
        XCTAssertEqual(outWin.frameCount, 20)
        XCTAssertEqual(Array(outWin.codes[0 ..< 4]), Array(outAdj.codes[0 ..< 4]))
        XCTAssertNotEqual(outWin.codes, outAdj.codes, "slidingWindow=4 must alter attention on frames beyond window")

        // Fail-closed input and init validation.
        XCTAssertThrowsError(try encAdj.encode(monoPCM: []))
        XCTAssertThrowsError(try encAdj.encode(monoPCM: [0.1, .nan, 0.2]))
        XCTAssertThrowsError(try encAdj.encode(monoPCM: [0.1, .infinity, 0.2]))
        XCTAssertThrowsError(try Metal4MimiEncoder(weightsURL: url, runtime: runtime, validNumQuantizers: 0, headDim: 16))
        XCTAssertThrowsError(try Metal4MimiEncoder(weightsURL: url, runtime: runtime, slidingWindow: Int.max, headDim: 16))
        XCTAssertThrowsError(try Metal4MimiEncoder(weightsURL: url, runtime: runtime, headDim: 15))
        XCTAssertThrowsError(try Metal4MimiEncoder(weightsURL: url, runtime: runtime, normEps: -1, headDim: 16))

        let missingURL = try writeSyntheticEncoderSafetensors(omitting: "encoder.downsample.conv.weight")
        defer { try? FileManager.default.removeItem(at: missingURL) }
        XCTAssertThrowsError(try Metal4MimiEncoder(weightsURL: missingURL, runtime: runtime, headDim: 16)) { error in
            guard case .missingTensor? = error as? Metal4Error else {
                return XCTFail("Expected missingTensor, got \(error)")
            }
        }

        // Fail-closed RVQ NaN detection: corrupt RVQ projection weight or codebook usage must fail closed (never emit code 0).
        let nanProjURL = try writeSyntheticEncoderSafetensors(
            injectNaNIn: "encoder.quantizer.semantic_residual_vector_quantizer.input_proj.weight"
        )
        defer { try? FileManager.default.removeItem(at: nanProjURL) }
        let nanProjEnc = try Metal4MimiEncoder(weightsURL: nanProjURL, runtime: runtime, validNumQuantizers: 4, headDim: 16)
        XCTAssertThrowsError(try nanProjEnc.encode(monoPCM: pcm)) { error in
            guard case .gpuExecutionFailed? = error as? Metal4Error else {
                return XCTFail("Expected gpuExecutionFailed on NaN RVQ input_proj, got \(error)")
            }
        }

        let nanUsageURL = try writeSyntheticEncoderSafetensors(
            injectNaNIn: "encoder.quantizer.acoustic_residual_vector_quantizer.layers.0.codebook.cluster_usage"
        )
        defer { try? FileManager.default.removeItem(at: nanUsageURL) }
        let nanUsageEnc = try Metal4MimiEncoder(weightsURL: nanUsageURL, runtime: runtime, validNumQuantizers: 4, headDim: 16)
        XCTAssertThrowsError(try nanUsageEnc.encode(monoPCM: pcm)) { error in
            guard case .gpuExecutionFailed? = error as? Metal4Error else {
                return XCTFail("Expected gpuExecutionFailed on NaN codebook usage, got \(error)")
            }
        }
    }

    // MARK: - Real Installed Speech Tokenizer Weight Tests

    private func installedSpeechTokenizerURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(
                "Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn/speech_tokenizer/model.safetensors"
            )
    }

    func testRealInstalledMimiDecoderMatchesMLXCPUGoldenAndStreamingBitExact() throws {
        let runtime = try requireMetal4Runtime()
        let url = installedSpeechTokenizerURL()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Installed Qwen3 speech_tokenizer weights not present on this host.")
        }

        let dec = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        XCTAssertEqual(dec.configuration.numQuantizers, 16)
        XCTAssertEqual(dec.configuration.codebookSize, 2_048)
        XCTAssertEqual(dec.configuration.totalUpsample, 1_920)

        func makeCodes(frames: Int) -> [Int32] {
            var st: UInt64 = 0x4D49_4D49_2026_4003
            var flat = [Int32](repeating: 0, count: frames * 16)
            for t in 0 ..< frames {
                for q in 0 ..< 16 {
                    st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    flat[t * 16 + q] = Int32((st >> 40) % 2_048)
                }
            }
            return flat
        }

        // Independent MLX-CPU golden canary on real 682 MB weights (SI-SDR = 111.54 dB).
        let wav12 = try dec.decodeWhole(codes: makeCodes(frames: 12), frameCount: 12)
        XCTAssertEqual(wav12.count, 23_040)
        let realGolden: [(Int, Float)] = [
            (0, -0.03119885),
            (1, -0.03427346),
            (1_920, -0.01119233),
            (7_777, -0.12870958),
            (15_000, -0.55360603),
            (23_039, -0.10673245),
        ]
        for (idx, expected) in realGolden {
            XCTAssertEqual(wav12[idx], expected, accuracy: 1e-4, "Real Mimi decoder MLX-CPU golden mismatch at \(idx)")
        }

        // Streaming 4x12f invariance vs whole 48f (92,160 samples) + A-26 snapshot replay.
        let codes48 = makeCodes(frames: 48)
        let whole48 = try dec.decodeWhole(codes: codes48, frameCount: 48)
        dec.resetStreamingState()
        var streamed48: [Float] = []
        var snap24: Metal4MimiDecoder.StreamingSnapshot?
        var tailA: [Float] = []
        for start in stride(from: 0, to: 48, by: 12) {
            if start == 24 { snap24 = dec.snapshotStreamingState() }
            let slice = Array(codes48[(start * 16) ..< ((start + 12) * 16)])
            let chunk = try dec.streamingStep(codes: slice, frameCount: 12)
            streamed48.append(contentsOf: chunk)
            if start >= 24 { tailA.append(contentsOf: chunk) }
        }
        var maxErr: Float = 0
        for i in 0 ..< whole48.count {
            maxErr = max(maxErr, abs(whole48[i] - streamed48[i]))
        }
        XCTAssertLessThan(maxErr, 1e-5, "Streaming 4x12f drifted from whole 48f by \(maxErr)")

        try dec.restoreStreamingState(try XCTUnwrap(snap24))
        var tailB: [Float] = []
        for start in stride(from: 24, to: 48, by: 12) {
            let slice = Array(codes48[(start * 16) ..< ((start + 12) * 16)])
            tailB.append(contentsOf: try dec.streamingStep(codes: slice, frameCount: 12))
        }
        XCTAssertEqual(tailA, tailB)
        dec.resetStreamingState()
    }

    private func encodedWithBoundaries(
        _ encoder: Metal4MimiEncoder, runtime: Metal4Runtime, input: [Float], tiled: Bool, useNAX: Bool
    ) throws -> (Metal4MimiEncoder.EncodedCodes, Data) {
        let core = Metal4MimiEncoder.FrontEnd.core
        let count = input.count
        let seams = Array(stride(from: core, to: count, by: core))
        let channels = [64, 32, 64, 128, 64, 128, 256, 128, 256, 512]
        let steps = [1, 1, 1, 4, 4, 4, 20, 20, 20, 120]
        let radius = 4
        let slot = radius * 2 * 512 * 4
        let bytes = max(4, channels.count * seams.count * slot)
        let debug = try runtime.makeSharedBuffer(byteCount: bytes, label: "MimiTests.Boundaries")
        _ = unsafe memset(debug.contents(), 0, bytes)
        var captured = Set<Int>()
        let probe = Metal4MimiEncoder.BoundaryProbe(buffer: debug) { cmd, source, layer, step, width, tile in
            guard steps.indices.contains(layer), step == steps[layer], width == channels[layer] else {
                throw Metal4Error.invalidInput("Unexpected SEANet boundary geometry.")
            }
            let keepStart = (tile.firstSample + tile.context) / step
            let keepEnd = (tile.firstSample + tile.samples + step - 1) / step
            for (index, sample) in seams.enumerated() {
                let seam = sample / step
                let lower = max(seam - radius, keepStart)
                let upper = min(seam + radius, keepEnd)
                guard lower < upper else { continue }
                let block = (index * channels.count + layer) * slot
                let start = block + (lower - seam + radius) * width * 4
                let src = (lower - tile.firstSample / step) * width * 4
                let size = (upper - lower) * width * 4
                guard src >= 0, src + size <= source.length, start >= block, start + size <= block + slot else {
                    throw Metal4Error.invalidInput("Invalid boundary readback range.")
                }
                for row in lower ..< upper {
                    XCTAssertTrue(captured.insert(block + (row - seam + radius) * width * 4).inserted)
                }
                cmd.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                cmd.copy(sourceBuffer: source, sourceOffset: src, destinationBuffer: debug, destinationOffset: start, size: size)
                cmd.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            }
        }
        let codes = try encoder.encode(monoPCM: input, tiled: tiled, useNAX: useNAX, probe: probe)
        var expected = 0
        for sample in seams {
            for step in steps { expected += radius + min(radius, (count - sample + step - 1) / step) }
        }
        XCTAssertEqual(captured.count, expected)
        return (codes, unsafe Data(bytes: debug.contents(), count: bytes))
    }

    func testRealInstalledMimiEncoderOverlapsAndAllBoundaryLayers() throws {
        let runtime = try requireMetal4Runtime()
        let url = installedSpeechTokenizerURL()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Installed Qwen3 speech_tokenizer weights not present on this host.")
        }
        let mapped = try MappedSafetensors(
            file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: "encoder."
        )
        let encoder = try Metal4MimiEncoder(mapped: mapped, runtime: runtime, splitHalfRotary: false)
        let core = Metal4MimiEncoder.FrontEnd.core
        for count in [1, core - 1, core, 1_182_720, 1_440_000] + Array((core + 1) ... (core + 120)) {
            let layout = try encoder.activationPlan(samples: count)
            let plan = try encoder.frontEnd(samples: count, layout: layout, tiled: true)
            XCTAssertEqual(plan.tiles.count, (count + core - 1) / core)
            XCTAssertEqual(plan.assemblyElements, count > core ? ((count + 119) / 120) * 512 : 0)
            var next = 0
            for tile in plan.tiles {
                XCTAssertEqual(tile.firstSample + tile.context, next)
                XCTAssertEqual(tile.firstSample % 7_680, 0)
                XCTAssertTrue(tile.context == 0 ? next == 0 : tile.context == 7_680)
                XCTAssertTrue(tile.samples <= core + 7_680)
                next = tile.firstSample + tile.samples
            }
            XCTAssertEqual(next, count)
            if count == 1_440_000 {
                XCTAssertEqual((plan.elementsA + plan.elementsB + plan.assemblyElements) * 4, 60 * 1_048_576)
            }
        }
        for invalid: [Float] in [[], [.nan], [.infinity]] {
            XCTAssertThrowsError(try encoder.encode(monoPCM: invalid, tiled: true))
        }
        XCTAssertThrowsError(try encoder.encode(monoPCM: [Float](repeating: 0, count: core + 1), tiled: true) {
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }

        for count in [core - 1, core, core + 1, 2 * core - 1, 2 * core, 2 * core + 1, 2 * core + 119, 1_182_720, 1_440_000] {
            // Deterministic transients on both sides of every join, plus a padded tail.
            var input = [Float](repeating: 0, count: count)
            for i in 0 ..< count where count < 1_440_000 || i < count - 24_000 {
                input[i] = Float(((i &* 1_103_515_245 &+ 12_345) >> 16) & 0x7fff) / 65_536 - 0.25
            }
            for i in stride(from: core, to: count, by: core) {
                input[i - 1] = -1
                input[i] = 1
            }
            for useNAX in [false, true] {
                try autoreleasepool {
                    let plain = try encodedWithBoundaries(encoder, runtime: runtime, input: input, tiled: false, useNAX: useNAX)
                    let tiled = try encodedWithBoundaries(encoder, runtime: runtime, input: input, tiled: true, useNAX: useNAX)
                    let label = "samples=\(count) allowNAX=\(useNAX)"
                    XCTAssertEqual(tiled.1, plain.1, label)
                    XCTAssertEqual(tiled.0.frameCount, (count + 1_919) / 1_920)
                    XCTAssertEqual(tiled.0.numQuantizers, 16)
                    XCTAssertTrue(tiled.0 == plain.0, label)
                    // Probe barriers can mask a missing production dependency.
                    let pairs = count == 1_182_720 ? 4 : 1
                    var created: [Bool: Int] = [:]
                    for pair in 0 ..< pairs {
                        for useTiles in [!pair.isMultiple(of: 2), pair.isMultiple(of: 2)] {
                            let id = "mimi \(label) pair=\(pair) candidate=\(useTiles)"
                            let result = try TestMetal4Runtime.workspace(runtime, id, created: { created[useTiles] = $0 }) {
                                try encoder.encode(monoPCM: input, tiled: useTiles, useNAX: useNAX)
                            }
                            XCTAssertTrue(result == plain.0, id)
                        }
                    }
                    if useNAX {
                        if count > core {
                            // Exactly one joined activation, regardless of the number of tiles.
                            XCTAssertEqual(try XCTUnwrap(created[true]) - XCTUnwrap(created[false]), 1)
                        }
                        let selected = runtime.capabilities.supportsApple10 && count > core * 2
                        var actual = 0
                        let routed = try TestMetal4Runtime.workspace(runtime, label, report: false, created: { actual = $0 }) {
                            try encoder.encode(monoPCM: input)
                        }
                        XCTAssertEqual(actual, try XCTUnwrap(created[selected]))
                        XCTAssertTrue(routed == plain.0, label)
                    }
                    TestMetal4Runtime.writeRecord("[MIMI_JOIN] \(label) frames=\(tiled.0.frameCount) seams=\((count - 1) / core)")
                }
            }
        }
    }

    func testRealInstalledMimiEncoderMatchesPyTorchGoldenBothConventionsAndRoundTrips() throws {
        let runtime = try requireMetal4Runtime()
        let url = installedSpeechTokenizerURL()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Installed Qwen3 speech_tokenizer weights not present on this host.")
        }

        let mapped = try MappedSafetensors(url: url, device: runtime.device)
        let encAdj = try Metal4MimiEncoder(mapped: mapped, runtime: runtime, splitHalfRotary: false)
        let encRef = try Metal4MimiEncoder(mapped: mapped, runtime: runtime, splitHalfRotary: true)
        let dec = try Metal4MimiDecoder(mapped: mapped, runtime: runtime)
        // Independent closed form for the downloaded 4/5/6/8 stack. Include every
        // stride remainder, very short signals and the full one-minute boundary.
        for count in 1 ... 1_440_000 {
            let plan = try encAdj.activationPlan(samples: count)
            let r1 = (count + 3) / 4, r2 = (count + 19) / 20, r3 = (count + 119) / 120
            let r4 = (count + 959) / 960, r5 = (count + 1_919) / 1_920
            let a = max(64 * count, 64 * r1, 256 * r2, 256 * r3, 1_024 * r4, 512 * r5)
            let b = max(32 * count, 128 * r1, 128 * r2, 512 * r3, 512 * r4)
            guard plan.elementsA == a, plan.elementsB == b,
                  plan.transformerRows == r4, plan.codecRows == r5 else {
                return XCTFail("Uncovered encoder write at \(count) samples")
            }
        }

        // Round-trip Encode -> Decode on 1s multi-harmonic clip.
        let oneSec: [Float] = (0 ..< 24_000).map { i in
            let t = Float(i) / 24_000.0
            return 0.35 * sin(2 * .pi * 220 * t) + 0.18 * sin(2 * .pi * 660 * t + 0.4)
        }
        let encoded1s = try encAdj.encode(monoPCM: oneSec)
        XCTAssertEqual(encoded1s.frameCount, 13)
        XCTAssertEqual(encoded1s.numQuantizers, 16)
        try autoreleasepool {
            let subset = try MappedSafetensors(
                file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: "encoder."
            )
            XCTAssertEqual(subset.tensors.count, mapped.tensors.keys.filter { $0.hasPrefix("encoder.") }.count)
            XCTAssertLessThan(subset.mappedByteLength, mapped.mappedByteLength / 2)
            let encoder = try Metal4MimiEncoder(mapped: subset, runtime: runtime, splitHalfRotary: false)
            XCTAssertEqual(try encoder.encode(monoPCM: oneSec), encoded1s)
            TestMetal4Runtime.writeRecord("[ENCODER_RANGE] full=\(mapped.mappedByteLength) encoder=\(subset.mappedByteLength) count=\(subset.tensors.count)")
        }
        let decoded1s = try dec.decodeWhole(codes: encoded1s.codes, frameCount: encoded1s.frameCount)
        XCTAssertEqual(decoded1s.count, 13 * 1_920)
        XCTAssertTrue(decoded1s.allSatisfy(\.isFinite))
        let rms = sqrt(decoded1s.reduce(0.0) { $0 + Double($1 * $1) } / Double(decoded1s.count))
        XCTAssertGreaterThan(rms, 0.05)

        // Verify against committed PyTorch transformers golden codes (config/encoder-golden-codes.json).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let goldenURL = repoRoot.appendingPathComponent("config/encoder-golden-codes.json")
        guard FileManager.default.fileExists(atPath: goldenURL.path) else {
            throw XCTSkip("Repository golden fixture config/encoder-golden-codes.json not found.")
        }

        let data = try Data(contentsOf: goldenURL)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let codesObj = try XCTUnwrap(json["codes"] as? [String: Any])

        let clipPCM = Self.makeVowelsLowGoldenClip()
        let m4Adj = try encAdj.encode(monoPCM: clipPCM)
        let m4Ref = try encRef.encode(monoPCM: clipPCM)
        XCTAssertEqual(m4Adj.frameCount, 75)
        XCTAssertEqual(m4Ref.frameCount, 75)

        for (convName, actual) in [("adjacent", m4Adj.codes), ("reference", m4Ref.codes)] {
            let convObj = try XCTUnwrap(codesObj[convName] as? [String: Any])
            let asIs = try XCTUnwrap(convObj["as-is"] as? [String: Any])
            let refFrames = try XCTUnwrap(asIs["vowels-low"] as? [[Int]])
            let expected = refFrames.flatMap { $0.map(Int32.init) }
            XCTAssertEqual(actual.count, expected.count)
            var overallMatches = 0
            var q0Matches = 0
            for f in 0 ..< 75 {
                if actual[f * 16] == expected[f * 16] { q0Matches += 1 }
                for q in 0 ..< 16 where actual[f * 16 + q] == expected[f * 16 + q] {
                    overallMatches += 1
                }
            }
            let overallRate = Double(overallMatches) / Double(expected.count)
            let q0Rate = Double(q0Matches) / 75.0
            XCTAssertGreaterThanOrEqual(overallRate, 0.99, "PyTorch golden \(convName) overall agreement too low: \(overallRate)")
            XCTAssertGreaterThanOrEqual(q0Rate, 0.99, "PyTorch golden \(convName) q0 agreement too low: \(q0Rate)")
        }

        // Adjacent vs Reference conventions must meaningfully differ on real weights (A-02 proof).
        let crossMatches = zip(m4Adj.codes, m4Ref.codes).reduce(0) { $0 + ($1.0 == $1.1 ? 1 : 0) }
        XCTAssertLessThan(Double(crossMatches) / Double(m4Adj.codes.count), 0.70)
    }

    func testCompactOutputConvolutionMatchesAllCausalTails() throws {
        try compareOutputTiles(measure: false)
    }

    func testPhase0MicrobenchOutputConvolutionTiles() throws {
        try compareOutputTiles(measure: true)
    }

    private func compareOutputTiles(measure: Bool) throws {
        let name = "vocello_mimi_output_conv_96to1_f32"
        let alternatives = measure ? [24, 32] : [32]
        let runtime: Metal4Runtime
        if measure {
            runtime = try TestMetal4Runtime.addingKernels(to: "MimiKernels.metal") { _ in
                """
                template [[host_name("vocello_mimi_output_conv_96to1_f32_24")]]
                kernel void mimi_output_conv_96to1<24>(
                    device const float*, device const float*, device const float*, device float*,
                    constant MimiConv1dParams&, device const float*, uint, uint, uint, uint
                );
                """
            }
        } else {
            runtime = try TestMetal4Runtime.make()
        }
        XCTAssertLessThan(
            try runtime.pipeline(named: name + "_32").staticThreadgroupMemoryLength,
            try runtime.pipeline(named: name).staticThreadgroupMemoryLength
        )
        let weight = try runtime.makeSharedBuffer(copying: (0 ..< 672).map { Float(($0 * 71) % 167 - 79) / 4_100 })
        let bias = try runtime.makeSharedBuffer(copying: [Float(0.003)])
        let hist = try runtime.makeSharedBuffer(copying: (0 ..< 576).map { Float(257 - $0) / 67 })
        for length in [5, 23, 24, 25, 31, 32, 33, 63, 64, 65, 1_920, 13_440, 26_880, 48_000] {
            try autoreleasepool {
                let input = try runtime.makeSharedBuffer(copying: (0 ..< length * 96).map { Float(($0 * 7) % 257 - 126) / 91 })
                let out = try runtime.makeSharedBuffer(byteCount: length * 4)
                for context in measure ? [0, 1, 6] : Array(0 ... 6) {
                    let fields: [UInt32] = [
                        UInt32(length + context), UInt32(length), 96, 1, 7, 1, 1, UInt32(6 - context), 0, 9, UInt32(context),
                    ]
                    let params = try runtime.makeSharedBuffer(copying: fields)
                    let buffers: [any MTLBuffer] = [input, weight, bias, out, params, hist]
                    let arms = try ([64] + alternatives).map { frames in
                        let variant = frames == 64 ? name : name + "_\(frames)"
                        let pass = try TestMetal4Runtime.Pass(runtime, variant, buffers, width: (length - 1) / frames + 1)
                        XCTAssertLessThanOrEqual(pass.state.staticThreadgroupMemoryLength, runtime.device.maxThreadgroupMemoryLength)
                        return TestMetal4Runtime.Arm(name: "tile\(frames)", passes: [pass], outputs: [out])
                    }
                    try TestMetal4Runtime.compare(
                        runtime, label: "output_n\(length)_h\(context)", arms: arms,
                        repeats: measure && length >= 1_920 ? 16 : 1,
                        pairs: measure ? (length >= 1_920 ? 4 : 1) : 0
                    )
                }
            }
        }
    }

    func testPhase0MicrobenchMimiCrossover() throws {
        let runtime = try requireMetal4Runtime()
        guard runtime.capabilities.supportsApple10 else { throw XCTSkip("NAX comparison requires Apple10 or newer") }
        let short = [1, 5, 7, 8, 10, 14, 16, 25, 28, 31, 32, 33, 56, 63, 64, 65]
        for w16 in [true, false] {
            // Rows denote linear / convolution output rows or transpose
            // phases, including any incoming overlap. Include actual first
            // and later 7/14 and 25-frame schedule shapes where applicable.
            for (op, cIn, cOut, k, stride, sizes) in [
                ("linear", 512, 512, 1, 1, short),
                ("linear", 512, 2_048, 1, 1, short),
                ("linear", 1_024, 4_096, 1, 1, [14, 20, 28, 31, 32, 33, 50, 56, 100]),
                ("conv1d", 512, 1_024, 3, 1, short),
                ("conv1d", 1_024, 1_536, 7, 1, [20, 28, 31, 32, 33, 56, 100]),
                ("conv_transpose1d", 1_024, 1_024, 2, 2, short),
                ("conv_transpose1d", 1_536, 768, 16, 8, [20, 28, 31, 32, 33, 57, 100]),
            ] {
                try autoreleasepool {
                    let tconv = op == "conv_transpose1d"
                    let linear = op == "linear"
                    var state: UInt32 = 0xAECB_017F
                    let values: [Float] = (0 ..< (cIn * cOut * k)).map { _ in
                        state = state &* 1_664_525 &+ 1_013_904_223
                        return Float(Int(state >> 13) - 262_144) / 21_567_044
                    }
                    let weights = w16 ? try runtime.makeSharedBuffer(copying: values.map { Float16($0) })
                        : try runtime.makeSharedBuffer(copying: values)
                    let bias = try runtime.makeSharedBuffer(copying: (0 ..< cOut).map { Float($0 % 11 - 5) / 53 })
                    for count in sizes {
                        let history = tconv ? (k > stride && count % 2 == 1 ? 1 : 0) : (linear || count % 2 == 0 ? 0 : k - 1)
                        let rows = tconv ? count - history : count
                        let length = rows * stride
                        let input = try runtime.makeSharedBuffer(copying: (0 ..< rows * cIn).map { Float($0 * 53 % 73 - 36) / 39 })
                        let hist = try runtime.makeSharedBuffer(copying: (0 ..< max(history, 1) * cIn).map { Float($0 % 23 - 10) / 47 })
                        let out = try runtime.makeSharedBuffer(byteCount: length * cOut * 4)
                        let fields: [Int]
                        if linear {
                            fields = [rows, cIn, cOut, 1]
                        } else if tconv {
                            fields = [rows + history, length, cIn, cOut, k, stride, history * stride, 1, history]
                        } else {
                            fields = [rows + history, length, cIn, cOut, k, 1, 1, k - 1 - history, 0, 1, history]
                        }
                        let layout = try runtime.makeSharedBuffer(copying: fields.map { UInt32($0) })
                        var args: [any MTLBuffer] = [input, weights, bias, out]
                        if tconv { args += [layout, hist] }
                        else if linear { args += [input, layout] }
                        else { args += [input, layout, bias, hist] }
                        let variants = count >= 32 ? ["nax", "tiled"] : ["tiled", "nax"]
                        let arms = try variants.map { variant in
                            let tile = variant == "nax" ? 64 : 32
                            let suffix = w16 ? "_w16" : ""
                            let name = "vocello_mimi_\(op)_\(variant)_f32\(suffix)"
                            let pass = try TestMetal4Runtime.Pass(
                                runtime, name, args, width: (cOut - 1) / tile + 1,
                                rows: (count - 1) / tile + 1, depth: stride, threads: 128
                            )
                            return TestMetal4Runtime.Arm(name: variant, passes: [pass], outputs: [out])
                        }
                        let label = "\(op)_\(cIn)x\(cOut)_k\(k)_w16\(w16)_r\(count)_h\(history)"
                        try TestMetal4Runtime.compare(
                            runtime, label: label, arms: arms,
                            repeats: values.count > 8_000_000 ? 3 : 12, pairs: 3,
                            characterizeExistingRoutes: true
                        )
                    }
                }
            }
        }
    }

    func testMimiOutputConv96To1TiledMatchesCPUReference() throws {
        struct Conv1DParams: BitwiseCopyable {
            var inLen: UInt32
            var outLen: UInt32
            var inChannels: UInt32
            var outChannels: UInt32
            var kernelSize: UInt32
            var stride: UInt32
            var dilation: UInt32
            var padLeft: UInt32
            var padMode: UInt32
            var flags: UInt32
            var histLen: UInt32
        }

        let runtime = try TestMetal4Runtime.make(maxArgumentBuffers: 8)
        let pipe = try runtime.pipeline(named: "vocello_mimi_output_conv_96to1_f32")

        let cIn = 96
        let kSize = 7
        let tLen = 135 // spans 2 full TILE_T=64 tiles + 7-sample tail + causal padLeft=6
        var x = [Float](repeating: 0, count: tLen * cIn) // channels-last [T, C]
        for t in 0 ..< tLen {
            for c in 0 ..< cIn {
                x[t * cIn + c] = sin(Float(c * 13 + t * 7) * 0.031) * 0.45
            }
        }
        var w = [Float](repeating: 0, count: cIn * kSize) // PyTorch [1, cIn, K]
        for c in 0 ..< cIn {
            for k in 0 ..< kSize {
                w[c * kSize + k] = cos(Float(c * 11 + k * 5) * 0.047) * 0.12
            }
        }
        let bias: [Float] = [0.275]

        var expected = [Float](repeating: 0, count: tLen)
        for t in 0 ..< tLen {
            var acc: Float = bias[0]
            for c in 0 ..< cIn {
                for k in 0 ..< kSize {
                    let src = t + k - (kSize - 1)
                    if src >= 0 && src < tLen {
                        acc += x[src * cIn + c] * w[c * kSize + k]
                    }
                }
            }
            expected[t] = max(-1.0, min(1.0, acc))
        }

        let xBuf = try runtime.makeSharedBuffer(copying: x, label: "Test.OutConv96.X")
        let wBuf = try runtime.makeSharedBuffer(copying: w, label: "Test.OutConv96.W")
        let bBuf = try runtime.makeSharedBuffer(copying: bias, label: "Test.OutConv96.B")
        let yBuf = try runtime.makeSharedBuffer(byteCount: tLen * 4, label: "Test.OutConv96.Y")
        let pBuf = try runtime.makeConstantBuffer(
            Conv1DParams(
                inLen: UInt32(tLen), outLen: UInt32(tLen),
                inChannels: UInt32(cIn), outChannels: 1,
                kernelSize: UInt32(kSize), stride: 1, dilation: 1,
                padLeft: UInt32(kSize - 1), padMode: 0, flags: 1 | 8, histLen: 0
            ),
            label: "Test.OutConv96.P"
        )

        try runtime.submitAndWait(temporaryBuffers: [xBuf, wBuf, bBuf, yBuf, pBuf]) { encoder, args in
            args.setAddress(xBuf.gpuAddress, index: 0)
            args.setAddress(wBuf.gpuAddress, index: 1)
            args.setAddress(bBuf.gpuAddress, index: 2)
            args.setAddress(yBuf.gpuAddress, index: 3)
            args.setAddress(pBuf.gpuAddress, index: 4)
            args.setAddress(xBuf.gpuAddress, index: 5)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (tLen + 63) / 64, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        var actual = [Float](repeating: 0, count: tLen)
        actual.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, yBuf.contents(), tLen * 4)
            }
        }
        var maxErr: Float = 0
        for i in 0 ..< tLen {
            maxErr = max(maxErr, abs(actual[i] - expected[i]))
        }
        XCTAssertLessThan(maxErr, 1e-5, "vocello_mimi_output_conv_96to1_f32 batch maxErr=\(maxErr)")

        // Streaming split-history mode: histLen = 6 in separate histBuf, newFrames in newXBuf, padLeft = 0!
        let streamHistLen = kSize - 1
        let streamOutLen = tLen - streamHistLen
        var streamExpected = [Float](repeating: 0, count: streamOutLen)
        for t in 0 ..< streamOutLen {
            var acc: Float = 0
            for c in 0 ..< cIn {
                for k in 0 ..< kSize {
                    acc += x[(t + k) * cIn + c] * w[c * kSize + k]
                }
            }
            streamExpected[t] = acc
        }
        let histSlice = Array(x[0 ..< (streamHistLen * cIn)])
        let newSlice = Array(x[(streamHistLen * cIn)...])
        let histBuf = try runtime.makeSharedBuffer(copying: histSlice, label: "Test.OutConv96.Hist")
        let newXBuf = try runtime.makeSharedBuffer(copying: newSlice, label: "Test.OutConv96.NewX")
        let streamYBuf = try runtime.makeSharedBuffer(byteCount: streamOutLen * 4, label: "Test.OutConv96.StreamY")
        let streamPBuf = try runtime.makeConstantBuffer(
            Conv1DParams(
                inLen: UInt32(tLen), outLen: UInt32(streamOutLen),
                inChannels: UInt32(cIn), outChannels: 1,
                kernelSize: UInt32(kSize), stride: 1, dilation: 1,
                padLeft: 0, padMode: 0, flags: 0, histLen: UInt32(streamHistLen)
            ),
            label: "Test.OutConv96.StreamP"
        )
        try runtime.submitAndWait(temporaryBuffers: [histBuf, newXBuf, wBuf, bBuf, streamYBuf, streamPBuf]) { encoder, args in
            args.setAddress(newXBuf.gpuAddress, index: 0)
            args.setAddress(wBuf.gpuAddress, index: 1)
            args.setAddress(bBuf.gpuAddress, index: 2)
            args.setAddress(streamYBuf.gpuAddress, index: 3)
            args.setAddress(streamPBuf.gpuAddress, index: 4)
            args.setAddress(histBuf.gpuAddress, index: 5)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (streamOutLen + 63) / 64, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
        var streamActual = [Float](repeating: 0, count: streamOutLen)
        streamActual.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, streamYBuf.contents(), streamOutLen * 4)
            }
        }
        var streamMaxErr: Float = 0
        for i in 0 ..< streamOutLen {
            streamMaxErr = max(streamMaxErr, abs(streamActual[i] - streamExpected[i]))
        }
        XCTAssertLessThan(streamMaxErr, 1e-5, "vocello_mimi_output_conv_96to1_f32 streaming maxErr=\(streamMaxErr)")
    }

    func testOnlyTheOriginatingMimiStreamCanConsumeAPendingStep() throws {
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: url) }
        let owner = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        let other = try Metal4MimiDecoder(weightsURL: url, runtime: runtime)
        let codes = [Int32](repeating: 1, count: owner.configuration.numQuantizers * 2)
        let expected = try owner.streamingStep(codes: codes, frameCount: 2)
        owner.resetStreamingState()

        // Both streams own a live command. A foreign attempt must leave
        // both handles usable, even when they share the same runtime.
        let first = try owner.beginStreamingStep(codes: codes, frameCount: 2)
        let second = try other.beginStreamingStep(codes: codes, frameCount: 2)
        XCTAssertThrowsError(try other.finishStreamingStep(first)) { error in
            guard case Metal4Error.invalidInput = error else { return XCTFail("Expected an ownership error") }
        }
        owner.discardPendingStreamingStep(second)
        XCTAssertEqual(try other.finishStreamingStep(second), expected)
        XCTAssertEqual(try owner.finishStreamingStep(first), expected)
        XCTAssertThrowsError(try owner.finishStreamingStep(first))
        let next = try owner.streamingStep(codes: codes, frameCount: 2)
        XCTAssertEqual(try other.streamingStep(codes: codes, frameCount: 2), next)

        let empty = try owner.beginStreamingStep(codes: [], frameCount: 0)
        other.discardPendingStreamingStep(empty)
        XCTAssertThrowsError(try other.finishStreamingStep(empty))
        XCTAssertEqual(try owner.finishStreamingStep(empty), [])
        XCTAssertThrowsError(try owner.finishStreamingStep(empty))
        let snapshot = try XCTUnwrap(owner.snapshotStreamingState())
        let beforeRestore = try owner.beginStreamingStep(codes: [], frameCount: 0)
        try owner.restoreStreamingState(snapshot)
        XCTAssertThrowsError(try owner.finishStreamingStep(beforeRestore))
        let stale = try owner.beginStreamingStep(codes: [], frameCount: 0)
        owner.resetStreamingState()
        XCTAssertThrowsError(try owner.finishStreamingStep(stale))
        let discarded = try owner.beginStreamingStep(codes: [], frameCount: 0)
        owner.discardPendingStreamingStep(discarded)
        XCTAssertThrowsError(try owner.finishStreamingStep(discarded))
    }

    func testMimiDecoderAndEncoderRequireEightArgumentBuffersAndAsyncStreamingParity() throws {
        let runtime = try requireMetal4Runtime()
        let decURL = try writeSyntheticDecoderSafetensors()
        let encURL = try writeSyntheticEncoderSafetensors()
        defer {
            try? FileManager.default.removeItem(at: decURL)
            try? FileManager.default.removeItem(at: encURL)
        }

        // 1. Both decoder and encoder must fail closed when maxArgumentBuffers < 8 (index 7 hist binding).
        let narrowRuntime = try TestMetal4Runtime.make(device: runtime.device, maxArgumentBuffers: 7)
        XCTAssertThrowsError(try Metal4MimiDecoder(weightsURL: decURL, runtime: narrowRuntime)) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for Mimi decoder with 7 arg buffers, got \(error)")
            }
        }
        XCTAssertThrowsError(try Metal4MimiEncoder(weightsURL: encURL, runtime: narrowRuntime, headDim: 16)) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for Mimi encoder with 7 arg buffers, got \(error)")
            }
        }

        // 2. Async beginStreamingStep / finishStreamingStep must match synchronous streamingStep bit-for-bit,
        // reject double-pending / double-consume misuse, and cleanly unwind via discardPendingStreamingStep.
        let dec = try Metal4MimiDecoder(weightsURL: decURL, runtime: runtime, slidingWindow: 12)
        let nQ = dec.configuration.numQuantizers
        let codes: [Int32] = (0 ..< (6 * nQ)).map { Int32(($0 * 7 + 3) % dec.configuration.codebookSize) }
        let c0 = Array(codes[0 ..< (2 * nQ)])
        let c1 = Array(codes[(2 * nQ) ..< (4 * nQ)])
        let c2 = Array(codes[(4 * nQ) ..< (6 * nQ)])

        let syncOut = try dec.streamingStep(codes: c0, frameCount: 2)
            + dec.streamingStep(codes: c1, frameCount: 2)
            + dec.streamingStep(codes: c2, frameCount: 2)
        dec.resetStreamingState()

        let p0 = try dec.beginStreamingStep(codes: c0, frameCount: 2)
        // Snapshot must fail closed (`nil`) while a PendingStreamingStep is live.
        XCTAssertNil(dec.snapshotStreamingState())
        XCTAssertNil(dec.snapshotPayloadBytes)
        XCTAssertThrowsError(try dec.beginStreamingStep(codes: c1, frameCount: 2)) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput on overlapping Mimi beginStreamingStep, got \(error)")
            }
        }
        let a0 = try dec.finishStreamingStep(p0)
        XCTAssertNotNil(dec.snapshotStreamingState())
        XCTAssertThrowsError(try dec.finishStreamingStep(p0)) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput on double finishStreamingStep, got \(error)")
            }
        }
        let p1 = try dec.beginStreamingStep(codes: c1, frameCount: 2)
        // Snapshot must also fail closed when streamState already exists and a new step is pending.
        XCTAssertNil(dec.snapshotStreamingState())
        XCTAssertNil(dec.snapshotPayloadBytes)
        let a1 = try dec.finishStreamingStep(p1)
        let p2 = try dec.beginStreamingStep(codes: c2, frameCount: 2)
        let a2 = try dec.finishStreamingStep(p2)
        XCTAssertEqual(a0 + a1 + a2, syncOut, "Async Mimi streaming must be 0-ULP bit-identical to synchronous streaming")

        // Resetting streaming state while a PendingStreamingStep is live (both existing-state and
        // isNewState == true) must invalidate the stale token AND detach pending KV residency without leaking.
        let stalePending = try dec.beginStreamingStep(codes: c0, frameCount: 2)
        dec.resetStreamingState()
        XCTAssertNil(dec.snapshotStreamingState())
        XCTAssertThrowsError(try dec.finishStreamingStep(stalePending)) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for invalidated PendingStreamingStep after reset, got \(error)")
            }
        }
        XCTAssertNil(dec.snapshotStreamingState(), "Invalidated pending step must never resurrect streamState")
        dec.discardPendingStreamingStep(stalePending) // idempotent no-op after reset

        // Verify isNewState == true reset detaches newly allocated KV residency (no residency leak!).
        let baselineResidencyCount = runtime.attachedResidencySetCount
        let staleNewStatePending = try dec.beginStreamingStep(codes: c0, frameCount: 2)
        XCTAssertGreaterThan(runtime.attachedResidencySetCount, baselineResidencyCount)
        dec.resetStreamingState()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResidencyCount, "Resetting an isNewState pending step must detach its KV residency set")
        XCTAssertThrowsError(try dec.finishStreamingStep(staleNewStatePending)) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for reset isNewState PendingStreamingStep, got \(error)")
            }
        }

        // Discard mid-stream on new state and confirm subsequent decode remains clean and bit-identical.
        let discardedNew = try dec.beginStreamingStep(codes: c0, frameCount: 2)
        dec.discardPendingStreamingStep(discardedNew)
        dec.discardPendingStreamingStep(discardedNew) // idempotent
        let afterDiscard = try dec.streamingStep(codes: c0, frameCount: 2)
        XCTAssertEqual(afterDiscard, a0, "Discarding a new pending streaming step must leave decoder clean")

        // Drive past slidingWindow (12) + ring headroom so didSubmitRingWrite == true on discard,
        // verifying discardPendingStreamingStep drops ring-overwritten streaming state cleanly.
        dec.resetStreamingState()
        for _ in 0 ..< 16 {
            _ = try dec.streamingStep(codes: c0, frameCount: 2)
        }
        XCTAssertNotNil(dec.snapshotStreamingState())
        let ringWrappedPending = try dec.beginStreamingStep(codes: c1, frameCount: 2)
        dec.discardPendingStreamingStep(ringWrappedPending)
        XCTAssertNil(dec.snapshotStreamingState(), "Discarding a ring-overwriting pending step must reset streamState")
    }

    func testApple10NAXMimiKernelsMatchCPUAndTiledReferenceAndResistTF32Drift() throws {
        let runtime = try requireMetal4Runtime()
        guard runtime.capabilities.supportsApple10 else {
            throw XCTSkip("Apple10+ NAX hardware required for Mimi NAX direct kernel parity tests.")
        }

        var rng: UInt64 = 0x4E41_5834_2026_0001
        func nextF(_ scale: Float) -> Float {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = Float(UInt32(truncatingIfNeeded: rng >> 40)) / Float(1 << 24)
            return (u * 2.0 - 1.0) * scale
        }

        // 1. vocello_mimi_linear_nax_f32: partial edge tiles (rows=35, inF=72, outF=70), 8-byte aligned weight offset,
        // bias + postGelu, aliased residual (y == residual), and hostile anti-TF32 mantissa precision check.
        struct LinearParams: BitwiseCopyable {
            var rows, inFeatures, outFeatures, flags: UInt32
        }
        do {
            let naxPipe = try runtime.pipeline(named: "vocello_mimi_linear_nax_f32")
            let tiledPipe = try runtime.pipeline(named: "vocello_mimi_linear_tiled_f32")
            let rows = 35, inF = 72, outF = 70
            let x = (0 ..< rows * inF).map { _ in nextF(0.4) }
            // Prefix weight buffer with 2 dummy floats (8-byte misaligned vs 16-byte) to verify unaligned device tensor offset!
            let wRaw = (0 ..< outF * inF).map { _ in nextF(0.25) }
            let wPadded = [Float(999.0), Float(-999.0)] + wRaw
            let bias = (0 ..< outF).map { _ in nextF(0.1) }
            let resInit = (0 ..< rows * outF).map { _ in nextF(0.3) }

            let xBuf = try runtime.makeSharedBuffer(copying: x, label: "NAX.Lin.X")
            let wBuf = try runtime.makeSharedBuffer(copying: wPadded, label: "NAX.Lin.W")
            let bBuf = try runtime.makeSharedBuffer(copying: bias, label: "NAX.Lin.B")
            let yNaxBuf = try runtime.makeSharedBuffer(copying: resInit, label: "NAX.Lin.YNax")
            let yTiledBuf = try runtime.makeSharedBuffer(copying: resInit, label: "NAX.Lin.YTiled")
            // flags = bias(1) | postGelu(2) | addRes(4) = 7 with aliased y == residual!
            let pBuf = try runtime.makeConstantBuffer(
                LinearParams(rows: UInt32(rows), inFeatures: UInt32(inF), outFeatures: UInt32(outF), flags: 7),
                label: "NAX.Lin.P"
            )
            let wOffsetAddr = wBuf.gpuAddress + 8 // 8-byte offset

            try runtime.submitAndWait(temporaryBuffers: [xBuf, wBuf, bBuf, yNaxBuf, yTiledBuf, pBuf]) { encoder, args in
                args.setAddress(xBuf.gpuAddress, index: 0)
                args.setAddress(wOffsetAddr, index: 1)
                args.setAddress(bBuf.gpuAddress, index: 2)
                args.setAddress(yNaxBuf.gpuAddress, index: 3)
                args.setAddress(yNaxBuf.gpuAddress, index: 4) // aliased residual
                args.setAddress(pBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outF + 63) / 64, height: (rows + 63) / 64, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )

                args.setAddress(yTiledBuf.gpuAddress, index: 3)
                args.setAddress(yTiledBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(tiledPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outF + 31) / 32, height: (rows + 31) / 32, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }

            let yNax = unsafe Array(UnsafeBufferPointer(start: yNaxBuf.contents().bindMemory(to: Float.self, capacity: rows * outF), count: rows * outF))
            let yTiled = unsafe Array(UnsafeBufferPointer(start: yTiledBuf.contents().bindMemory(to: Float.self, capacity: rows * outF), count: rows * outF))
            var maxCpuErr: Double = 0
            var maxTiledErr: Float = 0
            for r in 0 ..< rows {
                for o in 0 ..< outF {
                    var acc: Double = Double(bias[o])
                    for k in 0 ..< inF {
                        acc += Double(x[r * inF + k]) * Double(wRaw[o * inF + k])
                    }
                    let gelu = 0.5 * acc * (1.0 + erf(acc * 0.7071067811865475))
                    let ref = gelu + Double(resInit[r * outF + o])
                    maxCpuErr = max(maxCpuErr, abs(Double(yNax[r * outF + o]) - ref))
                    maxTiledErr = max(maxTiledErr, abs(yNax[r * outF + o] - yTiled[r * outF + o]))
                }
            }
            XCTAssertLessThan(maxCpuErr, 1e-5, "vocello_mimi_linear_nax_f32 vs FP64 maxErr=\(maxCpuErr)")
            XCTAssertLessThan(maxTiledErr, 1e-5, "vocello_mimi_linear_nax_f32 vs tiled maxErr=\(maxTiledErr)")

            // Hostile anti-TF32 check: 1.0 * 1.0 + (2^-12) * 1.0 + (-1.0) * 1.0 = 2^-12 (TF32 truncates 2^-12 to 0!).
            var hx = [Float](repeating: 0, count: 64 * 64)
            var hw = [Float](repeating: 0, count: 64 * 64)
            let eps: Float = 1.0 / 4096.0 // 2^-12, below TF32 10-bit mantissa!
            for r in 0 ..< 64 {
                hx[r * 64 + 0] = 1.0 + eps
                hx[r * 64 + 1] = -1.0
            }
            for o in 0 ..< 64 {
                hw[o * 64 + 0] = 1.0
                hw[o * 64 + 1] = 1.0
            }
            let hxBuf = try runtime.makeSharedBuffer(copying: hx, label: "NAX.TF32.X")
            let hwBuf = try runtime.makeSharedBuffer(copying: hw, label: "NAX.TF32.W")
            let hyBuf = try runtime.makeSharedBuffer(byteCount: 64 * 64 * 4, label: "NAX.TF32.Y")
            let hpBuf = try runtime.makeConstantBuffer(
                LinearParams(rows: 64, inFeatures: 64, outFeatures: 64, flags: 0),
                label: "NAX.TF32.P"
            )
            try runtime.submitAndWait(temporaryBuffers: [hxBuf, hwBuf, hyBuf, hpBuf]) { encoder, args in
                args.setAddress(hxBuf.gpuAddress, index: 0)
                args.setAddress(hwBuf.gpuAddress, index: 1)
                args.setAddress(hyBuf.gpuAddress, index: 2)
                args.setAddress(hyBuf.gpuAddress, index: 3)
                args.setAddress(hyBuf.gpuAddress, index: 4)
                args.setAddress(hpBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
            let hy = unsafe Array(UnsafeBufferPointer(start: hyBuf.contents().bindMemory(to: Float.self, capacity: 64 * 64), count: 64 * 64))
            for v in hy {
                XCTAssertEqual(v, eps, accuracy: 1e-7, "Apple10 NAX linear must preserve strict FP32 mantissa (no TF32 rounding)")
            }
        }

        // 2. vocello_mimi_conv1d_nax_f32: both K=1 fast path (addRes aliased + postSnake + clampUnit)
        // AND K=7 dilation=3 with histLen > 0, preElu, and padMode=1 edge clamp!
        struct Conv1dParams: BitwiseCopyable {
            var inLen, outLen, inChannels, outChannels, kernelSize, stride, dilation, padLeft, padMode, flags, histLen: UInt32
        }
        do {
            let naxPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_nax_f32")
            let outLen = 37, inC = 72, outC = 70

            // 2a. K=1 fast path with bias(1) | addRes(4, aliased) | clampUnit(8) | postSnake(16) = 29
            let x1 = (0 ..< outLen * inC).map { _ in nextF(0.35) }
            let w1 = (0 ..< outC * inC).map { _ in nextF(0.15) }
            let b1 = (0 ..< outC).map { _ in nextF(0.05) }
            let res1 = (0 ..< outLen * outC).map { _ in nextF(0.2) }
            let snakeLUT = (0 ..< outC).map { _ in SIMD2<Float>(0.5 + abs(nextF(0.5)), 0.5 + abs(nextF(0.5))) }

            let x1Buf = try runtime.makeSharedBuffer(copying: x1, label: "NAX.C1.X")
            let w1Buf = try runtime.makeSharedBuffer(copying: w1, label: "NAX.C1.W")
            let b1Buf = try runtime.makeSharedBuffer(copying: b1, label: "NAX.C1.B")
            let y1Buf = try runtime.makeSharedBuffer(copying: res1, label: "NAX.C1.Y")
            let s1Buf = try runtime.makeSharedBuffer(copying: snakeLUT, label: "NAX.C1.S")
            let p1Buf = try runtime.makeConstantBuffer(
                Conv1dParams(
                    inLen: UInt32(outLen), outLen: UInt32(outLen), inChannels: UInt32(inC), outChannels: UInt32(outC),
                    kernelSize: 1, stride: 1, dilation: 1, padLeft: 0, padMode: 0, flags: 29, histLen: 0
                ),
                label: "NAX.C1.P"
            )
            try runtime.submitAndWait(temporaryBuffers: [x1Buf, w1Buf, b1Buf, y1Buf, s1Buf, p1Buf]) { encoder, args in
                args.setAddress(x1Buf.gpuAddress, index: 0)
                args.setAddress(w1Buf.gpuAddress, index: 1)
                args.setAddress(b1Buf.gpuAddress, index: 2)
                args.setAddress(y1Buf.gpuAddress, index: 3)
                args.setAddress(y1Buf.gpuAddress, index: 4) // aliased residual
                args.setAddress(p1Buf.gpuAddress, index: 5)
                args.setAddress(s1Buf.gpuAddress, index: 6)
                args.setAddress(x1Buf.gpuAddress, index: 7)
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outC + 63) / 64, height: (outLen + 63) / 64, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
            let y1 = unsafe Array(UnsafeBufferPointer(start: y1Buf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
            var maxC1Err: Double = 0
            for t in 0 ..< outLen {
                for co in 0 ..< outC {
                    var acc = Double(b1[co])
                    for ci in 0 ..< inC {
                        acc += Double(x1[t * inC + ci]) * Double(w1[co * inC + ci])
                    }
                    acc += Double(res1[t * outC + co])
                    let sn = snakeLUT[co]
                    let s = sin(acc * Double(sn.x))
                    acc = acc + Double(sn.y) * s * s
                    acc = min(1.0, max(-1.0, acc))
                    maxC1Err = max(maxC1Err, abs(Double(y1[t * outC + co]) - acc))
                }
            }
            XCTAssertLessThan(maxC1Err, 1e-5, "vocello_mimi_conv1d_nax_f32 K=1 fast path maxErr=\(maxC1Err)")

            // 2b. K=7 dilation=3 with split history (histLen=5), padLeft=13, padMode=1 (edge clamp), preElu(2) + bias(1)
            let kSize = 7, dilation = 3, histLen = 5, padLeft = 13
            let totalInLen = histLen + outLen
            let histData = (0 ..< histLen * inC).map { _ in nextF(0.35) }
            let newData = (0 ..< outLen * inC).map { _ in nextF(0.35) }
            let fullX = histData + newData
            let w7 = (0 ..< outC * inC * kSize).map { _ in nextF(0.08) }
            let b7 = (0 ..< outC).map { _ in nextF(0.05) }
            let hBuf = try runtime.makeSharedBuffer(copying: histData, label: "NAX.C7.H")
            let nxBuf = try runtime.makeSharedBuffer(copying: newData, label: "NAX.C7.X")
            let w7Buf = try runtime.makeSharedBuffer(copying: w7, label: "NAX.C7.W")
            let b7Buf = try runtime.makeSharedBuffer(copying: b7, label: "NAX.C7.B")
            let y7Buf = try runtime.makeSharedBuffer(byteCount: outLen * outC * 4, label: "NAX.C7.Y")
            let p7Buf = try runtime.makeConstantBuffer(
                Conv1dParams(
                    inLen: UInt32(totalInLen), outLen: UInt32(outLen), inChannels: UInt32(inC), outChannels: UInt32(outC),
                    kernelSize: UInt32(kSize), stride: 1, dilation: UInt32(dilation),
                    padLeft: UInt32(padLeft), padMode: 1, flags: 3, histLen: UInt32(histLen)
                ),
                label: "NAX.C7.P"
            )
            try runtime.submitAndWait(temporaryBuffers: [hBuf, nxBuf, w7Buf, b7Buf, y7Buf, p7Buf]) { encoder, args in
                args.setAddress(nxBuf.gpuAddress, index: 0)
                args.setAddress(w7Buf.gpuAddress, index: 1)
                args.setAddress(b7Buf.gpuAddress, index: 2)
                args.setAddress(y7Buf.gpuAddress, index: 3)
                args.setAddress(y7Buf.gpuAddress, index: 4)
                args.setAddress(p7Buf.gpuAddress, index: 5)
                args.setAddress(y7Buf.gpuAddress, index: 6)
                args.setAddress(hBuf.gpuAddress, index: 7)
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outC + 63) / 64, height: (outLen + 63) / 64, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
            let y7 = unsafe Array(UnsafeBufferPointer(start: y7Buf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
            var maxC7Err: Double = 0
            for t in 0 ..< outLen {
                for co in 0 ..< outC {
                    var acc = Double(b7[co])
                    for k in 0 ..< kSize {
                        let rawIdx = t + k * dilation - padLeft
                        let idx = min(totalInLen - 1, max(0, rawIdx))
                        for ci in 0 ..< inC {
                            let xv = Double(fullX[idx * inC + ci])
                            let act = xv > 0 ? xv : (exp(xv) - 1.0)
                            acc += act * Double(w7[(co * inC + ci) * kSize + k])
                        }
                    }
                    maxC7Err = max(maxC7Err, abs(Double(y7[t * outC + co]) - acc))
                }
            }
            XCTAssertLessThan(maxC7Err, 1e-5, "vocello_mimi_conv1d_nax_f32 K=7 dilated+hist+padMode1+preElu maxErr=\(maxC7Err)")
        }

        // 3. vocello_mimi_conv_transpose1d_nax_f32: stride=4, K=8, partial tiles (qCount=35, inC=72, outC=70),
        // split history (histLen=1) and dropLeft=4!
        struct ConvTParams: BitwiseCopyable {
            var inLen, outLen, inChannels, outChannels, kernelSize, stride, dropLeft, flags, histLen: UInt32
        }
        do {
            let naxPipe = try runtime.pipeline(named: "vocello_mimi_conv_transpose1d_nax_f32")
            let tiledPipe = try runtime.pipeline(named: "vocello_mimi_conv_transpose1d_tiled_f32")
            let inNew = 34, histLen = 1, totalIn = histLen + inNew
            let stride = 4, kSize = 8, dropLeft = stride, outLen = inNew * stride
            let inC = 72, outC = 70
            let hData = (0 ..< histLen * inC).map { _ in nextF(0.35) }
            let xData = (0 ..< inNew * inC).map { _ in nextF(0.35) }
            let fullX = hData + xData
            let wT = (0 ..< inC * outC * kSize).map { _ in nextF(0.08) }
            let bT = (0 ..< outC).map { _ in nextF(0.05) }

            let hBuf = try runtime.makeSharedBuffer(copying: hData, label: "NAX.CT.H")
            let xBuf = try runtime.makeSharedBuffer(copying: xData, label: "NAX.CT.X")
            let wBuf = try runtime.makeSharedBuffer(copying: wT, label: "NAX.CT.W")
            let bBuf = try runtime.makeSharedBuffer(copying: bT, label: "NAX.CT.B")
            let yNaxBuf = try runtime.makeSharedBuffer(byteCount: outLen * outC * 4, label: "NAX.CT.YNax")
            let yTiledBuf = try runtime.makeSharedBuffer(byteCount: outLen * outC * 4, label: "NAX.CT.YTiled")
            let pBuf = try runtime.makeConstantBuffer(
                ConvTParams(
                    inLen: UInt32(totalIn), outLen: UInt32(outLen), inChannels: UInt32(inC), outChannels: UInt32(outC),
                    kernelSize: UInt32(kSize), stride: UInt32(stride), dropLeft: UInt32(dropLeft),
                    flags: 1, histLen: UInt32(histLen)
                ),
                label: "NAX.CT.P"
            )
            let qCount = (outLen + dropLeft + stride - 1) / stride
            try runtime.submitAndWait(temporaryBuffers: [hBuf, xBuf, wBuf, bBuf, yNaxBuf, yTiledBuf, pBuf]) { encoder, args in
                args.setAddress(xBuf.gpuAddress, index: 0)
                args.setAddress(wBuf.gpuAddress, index: 1)
                args.setAddress(bBuf.gpuAddress, index: 2)
                args.setAddress(yNaxBuf.gpuAddress, index: 3)
                args.setAddress(pBuf.gpuAddress, index: 4)
                args.setAddress(hBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(naxPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outC + 63) / 64, height: (qCount + 63) / 64, depth: stride),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )

                args.setAddress(yTiledBuf.gpuAddress, index: 3)
                encoder.setComputePipelineState(tiledPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outC + 31) / 32, height: (qCount + 31) / 32, depth: stride),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
            }
            let yNax = unsafe Array(UnsafeBufferPointer(start: yNaxBuf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
            let yTiled = unsafe Array(UnsafeBufferPointer(start: yTiledBuf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
            var maxCTErr: Double = 0
            var maxCTTiledErr: Float = 0
            for outIdx in 0 ..< outLen {
                let rawOut = outIdx + dropLeft
                for co in 0 ..< outC {
                    var acc = Double(bT[co])
                    for k in 0 ..< kSize {
                        let num = rawOut - k
                        if num >= 0 && (num % stride == 0) {
                            let ti = num / stride
                            if ti < totalIn {
                                for ci in 0 ..< inC {
                                    acc += Double(fullX[ti * inC + ci]) * Double(wT[(ci * outC + co) * kSize + k])
                                }
                            }
                        }
                    }
                    maxCTErr = max(maxCTErr, abs(Double(yNax[outIdx * outC + co]) - acc))
                    maxCTTiledErr = max(maxCTTiledErr, abs(yNax[outIdx * outC + co] - yTiled[outIdx * outC + co]))
                }
            }
            XCTAssertLessThan(maxCTErr, 1e-5, "vocello_mimi_conv_transpose1d_nax_f32 vs FP64 maxErr=\(maxCTErr)")
            XCTAssertLessThan(maxCTTiledErr, 1e-5, "vocello_mimi_conv_transpose1d_nax_f32 vs tiled maxErr=\(maxCTTiledErr)")
        }
    }

    func testDerivedSourceUsesOnlyCPUReadsOnHitAndRebuildsWithOneMapping() throws {
        final class Source: SafetensorsSource {
            let file: SafetensorsFile
            private(set) var mappings = 0
            var beforeMapping: (() throws -> Void)?
            var fileByteLength: Int { file.fileByteLength }
            var dataStart: Int { file.dataStart }
            var tensors: [String: SafetensorsTensorView] { file.tensors }
            init(_ url: URL) throws { file = try SafetensorsFile(url: url) }
            func tensor(_ name: String) throws -> SafetensorsTensorView { try file.tensor(name) }
            func readBytes(at offset: Int, count: Int) throws -> Data {
                try file.readBytes(at: offset, count: count)
            }
            func withSourceMapping(_ body: (UnsafeRawPointer) throws -> Void) throws {
                mappings += 1
                let hook = beforeMapping
                beforeMapping = nil
                try hook?()
                try unsafe file.withSourceMapping(body)
            }
        }
        let runtime = try requireMetal4Runtime()
        let url = try writeSyntheticDecoderSafetensors()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: url)
        }
        let source = try Source(url)
        let precision = Metal4MimiDecoder.WeightPrecision.derivedFP16Cache(directoryURL: dir)
        XCTAssertThrowsError(try source.readBytes(at: -1, count: 1))
        XCTAssertThrowsError(try source.readBytes(at: 1, count: Int.max))
        XCTAssertThrowsError(try source.readBytes(at: source.fileByteLength, count: 1))
        XCTAssertThrowsError(try Metal4MimiDecoder(source: source, runtime: runtime, weightPrecision: .fp32))
        func open() throws -> Metal4MimiDecoder {
            try Metal4MimiDecoder(source: source, runtime: runtime, weightPrecision: precision)
        }
        // Interleave two misses deterministically. A second opener finishes its entire
        // write after the first lookup but before the first writer starts conversion.
        var earlier: Metal4MimiDecoder?
        source.beforeMapping = {
            earlier = try Metal4MimiDecoder(weightsURL: url, runtime: runtime, weightPrecision: precision)
        }
        let cold = try open()
        let other = try XCTUnwrap(earlier)
        XCTAssertFalse(other.derivedFP16CacheHit)
        XCTAssertEqual(other.derivedFP16CacheFileURL, cold.derivedFP16CacheFileURL)
        XCTAssertFalse(cold.derivedFP16CacheHit)
        XCTAssertFalse(cold.retainsSourceMapping)
        XCTAssertEqual(source.mappings, 1)
        let warm = try open()
        XCTAssertTrue(warm.derivedFP16CacheHit)
        XCTAssertEqual(source.mappings, 1)
        let gpu = try MappedSafetensors(url: url, device: runtime.device)
        let existing = try Metal4MimiDecoder(mapped: gpu, runtime: runtime, weightPrecision: precision)
        XCTAssertTrue(existing.derivedFP16CacheHit)
        XCTAssertEqual(existing.derivedFP16CacheFileURL, cold.derivedFP16CacheFileURL)
        let codes = (0 ..< 6 * cold.configuration.numQuantizers).map { Int32($0 % cold.configuration.codebookSize) }
        let expected = try existing.decodeWhole(codes: codes, frameCount: 6)
        func check(_ decoder: Metal4MimiDecoder) throws {
            let actual = try decoder.decodeWhole(codes: codes, frameCount: 6)
            XCTAssertTrue(actual.elementsEqual(expected) { $0.bitPattern == $1.bitPattern })
        }
        try check(other)
        try check(cold)
        try check(warm)
        let cached = try XCTUnwrap(warm.derivedFP16CacheFileURL)
        let valid = try Data(contentsOf: cached)
        var wrongVersion = valid
        wrongVersion[8] ^= 1
        for damaged in [valid + Data(count: 16), Data(valid.dropLast(16)), wrongVersion] {
            let count = source.mappings
            try damaged.write(to: cached, options: .atomic)
            let rebuilt = try open()
            XCTAssertEqual(source.mappings, count + 1)
            XCTAssertFalse(rebuilt.derivedFP16CacheHit)
            XCTAssertEqual(try Data(contentsOf: cached), valid)
            try check(rebuilt)
        }
        // The loader rejects a non-regular source before reading its header. A
        // non-regular cache entry is a miss and can be replaced atomically.
        try FileManager.default.removeItem(at: cached)
        let created = unsafe Darwin.mkfifo(cached.path, 0o600)
        guard created == 0 else { return XCTFail("Could not create the non-regular file fixture.") }
        XCTAssertThrowsError(try SafetensorsFile(url: cached))
        let repaired = try open()
        XCTAssertFalse(repaired.derivedFP16CacheHit)
        XCTAssertEqual(try Data(contentsOf: cached), valid)
        try check(repaired)
        // Replacing a file must leave the old GPU owner usable through the last read.
        try check(other)
        try check(warm)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: dir.path).contains { $0.hasSuffix(".tmp") })
        // Simulate address-space pressure on a valid warm file. A cache miss
        // would open the full source mapping and repeat the conversion.
        let view = try XCTUnwrap(source.tensors.values.first { $0.dtype == .f32 && $0.elementCount > 0 })
        let specs = [Metal4MimiDerivedWeightsCache.TensorSpec(
            name: view.name, kind: .rawF32, dim0: view.elementCount, dim1: 1, dim2: 1, sourceView: view
        )]
        let probeDir = dir.appendingPathComponent("mapping-pressure")
        let probe = try Metal4MimiDerivedWeightsCache.openOrBuild(
            mapped: source, specs: specs, directoryURL: probeDir, device: runtime.device
        )
        let original = try Data(contentsOf: probe.cacheFileURL)
        let countBeforeFailure = source.mappings
        var attempts = 0
        do {
            _ = try unsafe Metal4MimiDerivedWeightsCache.openOrBuild(
                mapped: source, specs: specs, directoryURL: probeDir, device: runtime.device
            ) { _, _ in
                attempts += 1
                errno = ENOMEM
                return unsafe MAP_FAILED
            }
            XCTFail("Expected the failed mapping to propagate.")
        } catch Metal4Error.ioFailed(_, let reason) {
            XCTAssertEqual(reason, ENOMEM)
        }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(source.mappings, countBeforeFailure)
        XCTAssertEqual(try Data(contentsOf: probe.cacheFileURL), original)
        var replacement = try Data(contentsOf: url)
        replacement[replacement.count - 4] ^= 1
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0]))
        try handle.close()
        XCTAssertThrowsError(try source.file.checkUnchanged())
        XCTAssertThrowsError(try Metal4MimiDecoder(source: source.file, runtime: runtime, weightPrecision: precision))
        try replacement.write(to: url, options: .atomic)
        let changed = try Metal4MimiDecoder(weightsURL: url, runtime: runtime, weightPrecision: precision)
        XCTAssertFalse(changed.derivedFP16CacheHit)
        XCTAssertNotEqual(changed.derivedFP16CacheFileURL, cached)
        try check(other)
    }

    func testDerivedFP16MimiCacheLifecycleBackupExclusionCorruptionAndValidation() throws {
        let runtime = try requireMetal4Runtime()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-mimi-fp16-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        // 1. A synthetic cache miss, backup exclusion, a hit and streaming parity.
        let decURL = try writeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: decURL) }

        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let otherModelV1Bin = cacheDir.appendingPathComponent("mimi-dec-fp16-v1-0123456789abcdef.bin")
        let unrelatedBin = cacheDir.appendingPathComponent("keep-unrelated.bin")
        try Data([0x01, 0x02]).write(to: otherModelV1Bin)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: otherModelV1Bin.path
        )
        try Data([0x03, 0x04]).write(to: unrelatedBin)

        let baselineResidencyCount = runtime.attachedResidencySetCount
        let fp32Dec = try Metal4MimiDecoder(weightsURL: decURL, runtime: runtime, slidingWindow: 12)
        let sharedMapped = try MappedSafetensors(url: decURL, device: runtime.device)
        let fp16Dec1 = try Metal4MimiDecoder(
            mapped: sharedMapped, runtime: runtime, slidingWindow: 12,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        XCTAssertFalse(fp16Dec1.derivedFP16CacheHit, "First open must build derived FP16 cache")
        let cacheFile = try XCTUnwrap(fp16Dec1.derivedFP16CacheFileURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherModelV1Bin.path), "Retain other model caches")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedBin.path), "Unrelated cache files must not be pruned")
        let dirValues = try cacheDir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        let fileValues = try cacheFile.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(dirValues.isExcludedFromBackup, true, "Derived cache directory must be excluded from iCloud Backup (2.23)")
        XCTAssertEqual(fileValues.isExcludedFromBackup, true, "Derived cache file must be excluded from iCloud Backup (2.23)")
        XCTAssertTrue(fp32Dec.retainsSourceMapping, "FP32 decoder must retain source mapping")
        XCTAssertFalse(fp16Dec1.retainsSourceMapping, "Self-contained derived FP16 cache must release source mapping")
        XCTAssertFalse(
            fp16Dec1.residencyRetainedBuffers.contains(where: { ObjectIdentifier($0) == ObjectIdentifier(sharedMapped.buffer) }),
            "Self-contained derived FP16 cache must NOT retain source safetensors MTLBuffer in residencySet"
        )
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 0, "Derived FP16 decoder must not retain residency on shared source mapping")
        let fp32PrefetchBytes = fp32Dec.wakePrefetchByteRanges.reduce(0) { $0 + $1.count }
        let fp16PrefetchBytes = fp16Dec1.wakePrefetchByteRanges.reduce(0) { $0 + $1.count }
        XCTAssertEqual(fp16PrefetchBytes, 0, "Self-contained derived FP16 cache must not prefetch source safetensors")
        XCTAssertLessThan(fp16PrefetchBytes, fp32PrefetchBytes, "Derived FP16 must strictly reduce FP32 wake prefetch bytes")
        fp16Dec1.hibernate()
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 0)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResidencyCount + 1, "Hibernating derived FP16 decoder must detach its residency set")
        fp16Dec1.wake()
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 0)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResidencyCount + 2, "Waking derived FP16 decoder must re-attach its residency set")
        fp16Dec1.hibernate()

        // Even a hit must recover old scratch files. Recent writes, active
        // builders, directories and lookalikes are never cleanup candidates.
        func temporary(_ suffix: String, aged: Bool = true) throws -> URL {
            let url = cacheDir.appendingPathComponent("\(cacheFile.lastPathComponent).\(suffix).tmp")
            try Data([1]).write(to: url)
            if aged {
                try FileManager.default.setAttributes(
                    [.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: url.path
                )
            }
            return url
        }
        let abandoned = try temporary("9999999-\(UUID().uuidString)")
        let recent = try temporary("9999999-\(UUID().uuidString)", aged: false)
        let live = try temporary("\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)")
        let lookalike = try temporary("malformed")
        let negative = try temporary("-9999999-\(UUID().uuidString)")
        let nested = cacheDir.appendingPathComponent("\(cacheFile.lastPathComponent).9999999-\(UUID().uuidString).tmp")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: nested.path)
        let fp16Dec2 = try Metal4MimiDecoder(
            weightsURL: decURL, runtime: runtime, slidingWindow: 12,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        for keep in [recent, live, lookalike, negative, nested, cacheFile, otherModelV1Bin, unrelatedBin] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        }
        XCTAssertTrue(fp16Dec2.derivedFP16CacheHit, "Second open must hit existing read-only MAP_SHARED cache")

        let nQ = fp32Dec.configuration.numQuantizers
        let codes: [Int32] = (0 ..< (6 * nQ)).map { Int32(($0 * 11 + 5) % fp32Dec.configuration.codebookSize) }
        let refWav = try fp32Dec.decodeWhole(codes: codes, frameCount: 6)
        let fp16Whole = try fp16Dec2.decodeWhole(codes: codes, frameCount: 6)
        let expected = 6 * fp32Dec.configuration.totalUpsample
        let maxSynthDiff = try MimiParity.maximumError(refWav, fp16Whole, expected: expected)
        var sigSq: Double = 0
        var errSq: Double = 0
        for i in 0 ..< refWav.count {
            let r = Double(refWav[i])
            let e = Double(fp16Whole[i]) - r
            sigSq += r * r
            errSq += e * e
        }
        let synthSnrDB = try MimiParity.signalToNoiseDB(signal: sigSq, error: errSq)
        XCTAssertGreaterThan(synthSnrDB, 45.0, "Synthetic derived FP16 SNR vs FP32 must exceed 45 dB (got \(synthSnrDB) dB)")
        XCTAssertLessThan(maxSynthDiff, 1e-4, "Synthetic derived FP16 max diff vs FP32 = \(maxSynthDiff)")

        // Streaming vs whole bit-exactness on derived FP16!
        let s0 = try fp16Dec2.streamingStep(codes: Array(codes[0 ..< (2 * nQ)]), frameCount: 2)
        let s1 = try fp16Dec2.streamingStep(codes: Array(codes[(2 * nQ) ..< (4 * nQ)]), frameCount: 2)
        let s2 = try fp16Dec2.streamingStep(codes: Array(codes[(4 * nQ) ..< (6 * nQ)]), frameCount: 2)
        let streamDiff = try MimiParity.maximumError(fp16Whole, s0 + s1 + s2, expected: expected)
        XCTAssertLessThan(streamDiff, 1e-5, "Derived FP16 streaming vs whole diff = \(streamDiff)")

        // Keep the sliding-window fixture above separate from linear KV growth.
        try checkLinearGrowth(Metal4MimiDecoder(
            weightsURL: decURL, runtime: runtime,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        ))

        // Hibernate / wake cycle keeps derived FP16 output bit-identical.
        fp16Dec2.hibernate()
        let afterWake = try fp16Dec2.decodeWhole(codes: codes, frameCount: 6)
        XCTAssertEqual(afterWake, fp16Whole)

        // 2. Corruption probes covering magic, hostile payloadBytes overflow, fingerprint drift, AND payload bit-flip!
        let validCacheData = try Data(contentsOf: cacheFile)

        // 2a. Hostile payloadBytes = UInt64(Int.max) must NOT crash with arithmetic overflow; must rebuild cleanly.
        var overflowPayloadData = validCacheData
        var hostilePayloadBytes = UInt64(Int.max).littleEndian
        withUnsafeBytes(of: &hostilePayloadBytes) { src in
            unsafe overflowPayloadData.replaceSubrange(16 ..< 24, with: src)
        }
        try overflowPayloadData.write(to: cacheFile, options: .atomic)
        let afterOverflow = try Metal4MimiDecoder(
            weightsURL: decURL, runtime: runtime, slidingWindow: 12,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        XCTAssertFalse(afterOverflow.derivedFP16CacheHit, "Hostile payloadBytes must fail closed and rebuild")
        XCTAssertEqual(try afterOverflow.decodeWhole(codes: codes, frameCount: 6), fp16Whole)

        // 2b. Source fingerprint byte flip must trigger rebuild.
        var badFingerprintData = validCacheData
        badFingerprintData[24] ^= 0xFF
        try badFingerprintData.write(to: cacheFile, options: .atomic)
        let afterBadFP = try Metal4MimiDecoder(
            weightsURL: decURL, runtime: runtime, slidingWindow: 12,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        XCTAssertFalse(afterBadFP.derivedFP16CacheHit, "Mismatched source fingerprint must rebuild")

        // 2c. Payload bit-flip at final byte (header & directory intact!) must trigger checksum failure and rebuild.
        var tornPayloadData = validCacheData
        tornPayloadData[tornPayloadData.count - 17] ^= 0x55
        try tornPayloadData.write(to: cacheFile, options: .atomic)
        let afterTornPayload = try Metal4MimiDecoder(
            weightsURL: decURL, runtime: runtime, slidingWindow: 12,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        XCTAssertFalse(afterTornPayload.derivedFP16CacheHit, "Corrupted payload slice must fail checksum and rebuild")
        XCTAssertEqual(try afterTornPayload.decodeWhole(codes: codes, frameCount: 6), fp16Whole)

        // 3. Direct Metal4MimiDerivedWeightsCache fail-closed validation: empty specs, FP16 overflow (> 65504), and NaN.
        let mappedSynth = try MappedSafetensors(url: decURL, device: runtime.device)
        XCTAssertThrowsError(
            try Metal4MimiDerivedWeightsCache.openOrBuild(
                mapped: mappedSynth, specs: [], directoryURL: cacheDir, device: runtime.device
            )
        ) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for empty specs, got \(error)")
            }
        }
        let overflowURL = try Self.writeF32Safetensors(
            entries: [("w", [4, 4], [100_000.0] + Array(repeating: 0.1, count: 15))],
            filename: "mimi-fp16-overflow"
        )
        defer { try? FileManager.default.removeItem(at: overflowURL) }
        let mappedOverflow = try MappedSafetensors(url: overflowURL, device: runtime.device)
        let overflowView = try mappedOverflow.tensor("w")
        let obsoleteName = try XCTUnwrap(Metal4MimiDerivedWeightsCache.obsoleteFileName(
            mapped: mappedOverflow,
            specs: [.init(name: "w", kind: .linear, dim0: 4, dim1: 4, dim2: 1, sourceView: overflowView)]
        ))
        // Independent v1 key over the 80-byte safetensors header, 64-byte
        // payload and one FP16 linear spec (4 x 4, absolute byte offset 80).
        XCTAssertEqual(obsoleteName, "mimi-dec-fp16-v1-5fe7cc44440a614c.bin")
        let obsolete = cacheDir.appendingPathComponent(obsoleteName)
        try Data([1, 2]).write(to: obsolete)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-300)], ofItemAtPath: obsolete.path)
        XCTAssertThrowsError(
            try Metal4MimiDerivedWeightsCache.openOrBuild(
                mapped: mappedOverflow,
                specs: [.init(name: "w", kind: .linear, dim0: 4, dim1: 4, dim2: 1, sourceView: overflowView)],
                directoryURL: cacheDir,
                device: runtime.device
            )
        ) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for FP16 overflow weight, got \(error)")
            }
        }
        // Overflow fails during conversion. Cleanup must happen before that build.
        XCTAssertFalse(FileManager.default.fileExists(atPath: obsolete.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        let nanURL = try Self.writeF32Safetensors(
            entries: [("w", [4, 4], [Float.nan] + Array(repeating: 0.1, count: 15))],
            filename: "mimi-fp16-nan"
        )
        defer { try? FileManager.default.removeItem(at: nanURL) }
        let mappedNaN = try MappedSafetensors(url: nanURL, device: runtime.device)
        let nanView = try mappedNaN.tensor("w")
        XCTAssertThrowsError(
            try Metal4MimiDerivedWeightsCache.openOrBuild(
                mapped: mappedNaN,
                specs: [.init(name: "w", kind: .linear, dim0: 4, dim1: 4, dim2: 1, sourceView: nanView)],
                directoryURL: cacheDir,
                device: runtime.device
            )
        ) { error in
            guard case Metal4Error.invalidInput = error else {
                return XCTFail("Expected invalidInput for NaN weight, got \(error)")
            }
        }

        // 4. Direct `.rawF32` verbatim bit-exactness (values > FP16 max 65504) + kindRaw corruption rebuild.
        let rawF32Values: [Float] = [100_000.5, -250_000.25, 1.2345678e-20, 0.0]
        let rawF32URL = try Self.writeF32Safetensors(
            entries: [("raw_bias", [4], rawF32Values)],
            filename: "mimi-raw-f32-exact"
        )
        defer { try? FileManager.default.removeItem(at: rawF32URL) }
        let mappedRawF32 = try MappedSafetensors(url: rawF32URL, device: runtime.device)
        let rawView = try mappedRawF32.tensor("raw_bias")
        let rawSpec: [Metal4MimiDerivedWeightsCache.TensorSpec] = [
            .init(name: "raw_bias", kind: .rawF32, dim0: 4, dim1: 1, dim2: 1, sourceView: rawView)
        ]
        let rawCache1 = try Metal4MimiDerivedWeightsCache.openOrBuild(
            mapped: mappedRawF32, specs: rawSpec, directoryURL: cacheDir, device: runtime.device
        )
        XCTAssertFalse(rawCache1.wasCacheHit)
        let rawOff = try XCTUnwrap(rawCache1.offsetsByName["raw_bias"])
        let rawPtr = unsafe rawCache1.buffer.contents().advanced(by: rawOff).bindMemory(to: Float.self, capacity: 4)
        for i in 0 ..< 4 {
            XCTAssertEqual(unsafe rawPtr[i].bitPattern, rawF32Values[i].bitPattern, ".rawF32 must preserve exact FP32 bits")
        }
        // Flip directory entry kindRaw (header 64 + field offset 36) -> must fail closed and rebuild.
        var badKindData = try Data(contentsOf: rawCache1.cacheFileURL)
        badKindData[64 + 36] ^= 0x01
        try badKindData.write(to: rawCache1.cacheFileURL, options: .atomic)
        let rawCache2 = try Metal4MimiDerivedWeightsCache.openOrBuild(
            mapped: mappedRawF32, specs: rawSpec, directoryURL: cacheDir, device: runtime.device
        )
        XCTAssertFalse(rawCache2.wasCacheHit, "Corrupted kindRaw in directory must fail closed and rebuild")
    }

    func testRealInstalledDerivedFP16MimiCacheBenchmarkAndMemoryReduction() throws {
        let runtime = try requireMetal4Runtime()
        let mimiURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/speech_tokenizer/model.safetensors")
        guard FileManager.default.fileExists(atPath: mimiURL.path) else {
            throw XCTSkip("Installed CustomVoice speech_tokenizer weights not present on this host.")
        }
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-mimi-fp16-real-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
        }
        let buildStart = clock.now
        let realFP16 = try Metal4MimiDecoder(
            weightsURL: mimiURL, runtime: runtime,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        let buildMs = ms(buildStart.duration(to: clock.now))
        XCTAssertFalse(realFP16.derivedFP16CacheHit)
        let reopenStart = clock.now
        let realFP16Reopen = try Metal4MimiDecoder(
            weightsURL: mimiURL, runtime: runtime,
            weightPrecision: .derivedFP16Cache(directoryURL: cacheDir)
        )
        let reopenMs = ms(reopenStart.duration(to: clock.now))
        XCTAssertTrue(realFP16Reopen.derivedFP16CacheHit)
        let realCacheFile = try XCTUnwrap(realFP16Reopen.derivedFP16CacheFileURL)
        let cacheSizeMB = Double((try FileManager.default.attributesOfItem(atPath: realCacheFile.path)[.size] as? Int) ?? 0) / 1_048_576.0

        let realFP32 = try Metal4MimiDecoder(weightsURL: mimiURL, runtime: runtime)
        XCTAssertFalse(realFP16Reopen.retainsSourceMapping, "Derived FP16 decoder must release 682 MB speech_tokenizer mapping")
        let fp32RetainedMB = Double(realFP32.residencyRetainedByteLength) / 1_048_576.0
        let fp16RetainedMB = Double(realFP16Reopen.residencyRetainedByteLength) / 1_048_576.0
        XCTAssertLessThan(fp16RetainedMB, fp32RetainedMB - 400.0, "Self-contained derived FP16 cache must drop retained GPU residency by > 400 MB (fp32=\(fp32RetainedMB) MB, fp16=\(fp16RetainedMB) MB)")
        let fp32MappedMB = Double(realFP32.wakePrefetchByteRanges.reduce(0) { $0 + $1.count }) / 1_048_576.0
        let fp16MappedMB = Double(realFP16Reopen.wakePrefetchByteRanges.reduce(0) { $0 + $1.count }) / 1_048_576.0
        XCTAssertEqual(fp16MappedMB, 0.0, "Self-contained derived FP16 cache must not prefetch source safetensors")
        XCTAssertLessThan(fp16MappedMB + cacheSizeMB, fp32MappedMB - 150.0, "Derived FP16 cache must cut total wake physical working set by > 150 MB")

        var st: UInt64 = 0x4D49_4D49_2026_4003
        let totalFrames = 74
        var codes74 = [Int32](repeating: 0, count: totalFrames * 16)
        for t in 0 ..< totalFrames {
            for q in 0 ..< 16 {
                st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                codes74[t * 16 + q] = Int32((st >> 40) % 2_048)
            }
        }
        let ref74 = try realFP32.decodeWhole(codes: codes74, frameCount: totalFrames)
        _ = try realFP16Reopen.streamingStep(codes: Array(codes74[0 ..< (7 * 16)]), frameCount: 7)
        realFP16Reopen.resetStreamingState()

        let w0 = clock.now
        let fp16Whole74 = try realFP16Reopen.decodeWhole(codes: codes74, frameCount: totalFrames)
        let wholeMs = ms(w0.duration(to: clock.now))
        let expected = totalFrames * realFP32.configuration.totalUpsample
        let maxAbsErr = try MimiParity.maximumError(ref74, fp16Whole74, expected: expected)

        var sigSq: Double = 0
        var errSq: Double = 0
        for i in 0 ..< ref74.count {
            let r = Double(ref74[i])
            let e = Double(fp16Whole74[i]) - r
            sigSq += r * r
            errSq += e * e
        }
        let snrDB = try MimiParity.signalToNoiseDB(signal: sigSq, error: errSq)
        let rmsErr = sqrt(errSq / Double(ref74.count))

        func bench(_ first: Int, _ later: Int) throws -> (ms: Double, maxStreamErr: Float) {
            realFP16Reopen.resetStreamingState()
            var out: [Float] = []
            out.reserveCapacity(totalFrames * 1_920)
            var pos = 0, chunks = 0
            let t0 = clock.now
            while pos < totalFrames {
                let count = min(chunks == 0 ? first : later, totalFrames - pos)
                let slice = Array(codes74[(pos * 16) ..< ((pos + count) * 16)])
                out.append(contentsOf: try realFP16Reopen.streamingStep(codes: slice, frameCount: count))
                pos += count
                chunks += 1
            }
            let elapsed = ms(t0.duration(to: clock.now))
            let sErr = try MimiParity.maximumError(fp16Whole74, out, expected: expected)
            return (elapsed, sErr)
        }
        let b4_8 = try bench(4, 8)
        let b5_10 = try bench(5, 10)
        let b7_14 = try bench(7, 14)
        let schedules = [("4/8", b4_8), ("5/10", b5_10), ("7/14", b7_14)]
        for (label, result) in schedules {
            XCTAssertLessThan(result.maxStreamErr, 1e-4, "Derived FP16 schedule \(label) maxErr=\(result.maxStreamErr)")
        }
        XCTAssertGreaterThan(snrDB, 45.0, "Derived FP16 Mimi SNR must exceed 45 dB vs FP32 (got \(snrDB) dB)")
        func fmt2(_ v: Double) -> String { "\(Double((v * 100.0).rounded()) / 100.0)" }
        TestMetal4Runtime.writeRecord(
            "[PHASE5_MIMI_FP16] build=\(fmt2(buildMs))ms reopen=\(fmt2(reopenMs))ms cache=\(fmt2(cacheSizeMB))MB " +
            "wakeFP32=\(fmt2(fp32MappedMB))MB->\(fmt2(fp16MappedMB))MB+\(fmt2(cacheSizeMB))MB " +
            "whole=\(fmt2(wholeMs))ms (4,8)=\(fmt2(b4_8.ms))ms (5,10)=\(fmt2(b5_10.ms))ms (7,14)=\(fmt2(b7_14.ms))ms " +
            "vsFP32_maxErr=\(maxAbsErr) rmsErr=\(rmsErr) SNR=\(fmt2(snrDB))dB streamMaxErr=\(max(b4_8.maxStreamErr, b5_10.maxStreamErr, b7_14.maxStreamErr))"
        )
        realFP32.hibernate()
        realFP16.hibernate()
        realFP16Reopen.hibernate()
    }

    func testDerivedFP16MimiW16KernelsMatchFP64ReferenceAcrossTiledAndApple10NAX() throws {
        let runtime = try requireMetal4Runtime()
        let hasApple10 = runtime.capabilities.supportsApple10

        var rng: UInt64 = 0x5731_3630_2026_0001
        func nextF(_ scale: Float) -> Float {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let u = Float(UInt32(truncatingIfNeeded: rng >> 40)) / Float(1 << 24)
            return (u * 2.0 - 1.0) * scale
        }

        // 1. Linear w16 (tiled + Apple10 NAX) on partial edge tile (35x72x70), bias + postGelu + aliased residual.
        struct LinearParams: BitwiseCopyable { var rows, inFeatures, outFeatures, flags: UInt32 }
        do {
            let tiledPipe = try runtime.pipeline(named: "vocello_mimi_linear_tiled_f32_w16")
            let naxPipe = hasApple10 ? try runtime.pipeline(named: "vocello_mimi_linear_nax_f32_w16") : nil
            let rows = 35, inF = 72, outF = 70
            let x = (0 ..< rows * inF).map { _ in nextF(0.35) }
            let wH = (0 ..< outF * inF).map { _ in Float16(nextF(0.25)) }
            let wBits = wH.map(\.bitPattern)
            let bias = (0 ..< outF).map { _ in nextF(0.1) }
            let resInit = (0 ..< rows * outF).map { _ in nextF(0.25) }

            let xBuf = try runtime.makeSharedBuffer(copying: x, label: "W16.Lin.X")
            let wBuf = try runtime.makeSharedBuffer(copying: wBits, label: "W16.Lin.W")
            let bBuf = try runtime.makeSharedBuffer(copying: bias, label: "W16.Lin.B")
            let yTiledBuf = try runtime.makeSharedBuffer(copying: resInit, label: "W16.Lin.YT")
            let yNaxBuf = try runtime.makeSharedBuffer(copying: resInit, label: "W16.Lin.YN")
            let pBuf = try runtime.makeConstantBuffer(
                LinearParams(rows: UInt32(rows), inFeatures: UInt32(inF), outFeatures: UInt32(outF), flags: 7),
                label: "W16.Lin.P"
            )
            try runtime.submitAndWait(temporaryBuffers: [xBuf, wBuf, bBuf, yTiledBuf, yNaxBuf, pBuf]) { encoder, args in
                args.setAddress(xBuf.gpuAddress, index: 0)
                args.setAddress(wBuf.gpuAddress, index: 1)
                args.setAddress(bBuf.gpuAddress, index: 2)
                args.setAddress(yTiledBuf.gpuAddress, index: 3)
                args.setAddress(yTiledBuf.gpuAddress, index: 4)
                args.setAddress(pBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(tiledPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outF + 31) / 32, height: (rows + 31) / 32, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
                if let naxPipe {
                    args.setAddress(yNaxBuf.gpuAddress, index: 3)
                    args.setAddress(yNaxBuf.gpuAddress, index: 4)
                    encoder.setComputePipelineState(naxPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (outF + 63) / 64, height: (rows + 63) / 64, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                    )
                }
            }
            let yT = unsafe Array(UnsafeBufferPointer(start: yTiledBuf.contents().bindMemory(to: Float.self, capacity: rows * outF), count: rows * outF))
            let yN = unsafe Array(UnsafeBufferPointer(start: yNaxBuf.contents().bindMemory(to: Float.self, capacity: rows * outF), count: rows * outF))
            var maxTErr: Double = 0, maxNErr: Double = 0
            for r in 0 ..< rows {
                for o in 0 ..< outF {
                    var acc = Double(bias[o])
                    for k in 0 ..< inF { acc += Double(x[r * inF + k]) * Double(Float(wH[o * inF + k])) }
                    let ref = 0.5 * acc * (1.0 + erf(acc * 0.7071067811865475)) + Double(resInit[r * outF + o])
                    maxTErr = max(maxTErr, abs(Double(yT[r * outF + o]) - ref))
                    if hasApple10 { maxNErr = max(maxNErr, abs(Double(yN[r * outF + o]) - ref)) }
                }
            }
            XCTAssertLessThan(maxTErr, 1e-5, "linear_tiled_f32_w16 maxErr=\(maxTErr)")
            if hasApple10 { XCTAssertLessThan(maxNErr, 1e-5, "linear_nax_f32_w16 maxErr=\(maxNErr)") }
        }

        // 2. Conv1d w16 (tiled + Apple10 NAX): both K=1 zero-TG fast path AND K=3 dilated+hist+postSnake+clampUnit!
        struct Conv1dParams: BitwiseCopyable {
            var inLen, outLen, inChannels, outChannels, kernelSize, stride, dilation, padLeft, padMode, flags, histLen: UInt32
        }
        do {
            let tiledPipe = try runtime.pipeline(named: "vocello_mimi_conv1d_tiled_f32_w16")
            let naxPipe = hasApple10 ? try runtime.pipeline(named: "vocello_mimi_conv1d_nax_f32_w16") : nil
            let outLen = 37, inC = 72, outC = 70
            let snakeLUT = (0 ..< outC).map { _ in SIMD2<Float>(0.5 + abs(nextF(0.4)), 0.5 + abs(nextF(0.4))) }
            let sBuf = try runtime.makeSharedBuffer(copying: snakeLUT, label: "W16.C.S")

            for kSize in [1, 3] {
                let histLen = (kSize == 1) ? 0 : 2
                let dilation = (kSize == 1) ? 1 : 2
                let padLeft = (kSize == 1) ? 0 : 2
                let totalIn = histLen + outLen
                let histData = (0 ..< histLen * inC).map { _ in nextF(0.3) }
                let newData = (0 ..< outLen * inC).map { _ in nextF(0.3) }
                let fullX = histData + newData
                // Pre-transposed [K, outC, inC] FP16 layout
                let wH = (0 ..< kSize * outC * inC).map { _ in Float16(nextF(0.12)) }
                let bias = (0 ..< outC).map { _ in nextF(0.05) }
                let resInit = (0 ..< outLen * outC).map { _ in nextF(0.2) }

                let hBuf = try runtime.makeSharedBuffer(copying: histData.isEmpty ? [Float(0)] : histData, label: "W16.C.H")
                let xBuf = try runtime.makeSharedBuffer(copying: newData, label: "W16.C.X")
                let wBuf = try runtime.makeSharedBuffer(copying: wH.map(\.bitPattern), label: "W16.C.W")
                let bBuf = try runtime.makeSharedBuffer(copying: bias, label: "W16.C.B")
                let yTBuf = try runtime.makeSharedBuffer(copying: resInit, label: "W16.C.YT")
                let yNBuf = try runtime.makeSharedBuffer(copying: resInit, label: "W16.C.YN")
                let pBuf = try runtime.makeConstantBuffer(
                    Conv1dParams(
                        inLen: UInt32(totalIn), outLen: UInt32(outLen), inChannels: UInt32(inC), outChannels: UInt32(outC),
                        kernelSize: UInt32(kSize), stride: 1, dilation: UInt32(dilation),
                        padLeft: UInt32(padLeft), padMode: 0, flags: 29, histLen: UInt32(histLen)
                    ),
                    label: "W16.C.P"
                )
                try runtime.submitAndWait(temporaryBuffers: [hBuf, xBuf, wBuf, bBuf, yTBuf, yNBuf, pBuf, sBuf]) { encoder, args in
                    args.setAddress(xBuf.gpuAddress, index: 0)
                    args.setAddress(wBuf.gpuAddress, index: 1)
                    args.setAddress(bBuf.gpuAddress, index: 2)
                    args.setAddress(yTBuf.gpuAddress, index: 3)
                    args.setAddress(yTBuf.gpuAddress, index: 4)
                    args.setAddress(pBuf.gpuAddress, index: 5)
                    args.setAddress(sBuf.gpuAddress, index: 6)
                    args.setAddress(hBuf.gpuAddress, index: 7)
                    encoder.setComputePipelineState(tiledPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (outC + 31) / 32, height: (outLen + 31) / 32, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                    )
                    if let naxPipe {
                        args.setAddress(yNBuf.gpuAddress, index: 3)
                        args.setAddress(yNBuf.gpuAddress, index: 4)
                        encoder.setComputePipelineState(naxPipe)
                        encoder.setArgumentTable(args)
                        encoder.dispatchThreadgroups(
                            threadgroupsPerGrid: MTLSize(width: (outC + 63) / 64, height: (outLen + 63) / 64, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                        )
                    }
                }
                let yT = unsafe Array(UnsafeBufferPointer(start: yTBuf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
                let yN = unsafe Array(UnsafeBufferPointer(start: yNBuf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
                var maxTErr: Double = 0, maxNErr: Double = 0
                for t in 0 ..< outLen {
                    for co in 0 ..< outC {
                        var acc = Double(bias[co])
                        for k in 0 ..< kSize {
                            let ti = t + k * dilation - padLeft
                            if ti >= 0 && ti < totalIn {
                                for ci in 0 ..< inC {
                                    acc += Double(fullX[ti * inC + ci]) * Double(Float(wH[(k * outC + co) * inC + ci]))
                                }
                            }
                        }
                        acc += Double(resInit[t * outC + co])
                        let sn = snakeLUT[co]
                        let s = sin(acc * Double(sn.x))
                        acc = min(1.0, max(-1.0, acc + Double(sn.y) * s * s))
                        maxTErr = max(maxTErr, abs(Double(yT[t * outC + co]) - acc))
                        if hasApple10 { maxNErr = max(maxNErr, abs(Double(yN[t * outC + co]) - acc)) }
                    }
                }
                XCTAssertLessThan(maxTErr, 1e-5, "conv1d_tiled_f32_w16 K=\(kSize) maxErr=\(maxTErr)")
                if hasApple10 { XCTAssertLessThan(maxNErr, 1e-5, "conv1d_nax_f32_w16 K=\(kSize) maxErr=\(maxNErr)") }
            }
        }

        // 3. ConvTranspose1d w16 (tiled + Apple10 NAX): stride=4, K=8, histLen=1, dropLeft=4, partial tiles (qCount=35).
        struct ConvTParams: BitwiseCopyable {
            var inLen, outLen, inChannels, outChannels, kernelSize, stride, dropLeft, flags, histLen: UInt32
        }
        do {
            let tiledPipe = try runtime.pipeline(named: "vocello_mimi_conv_transpose1d_tiled_f32_w16")
            let naxPipe = hasApple10 ? try runtime.pipeline(named: "vocello_mimi_conv_transpose1d_nax_f32_w16") : nil
            let inNew = 34, histLen = 1, totalIn = histLen + inNew
            let stride = 4, kSize = 8, dropLeft = stride, outLen = inNew * stride
            let inC = 72, outC = 70
            let hData = (0 ..< histLen * inC).map { _ in nextF(0.3) }
            let xData = (0 ..< inNew * inC).map { _ in nextF(0.3) }
            let fullX = hData + xData
            let wH = (0 ..< kSize * outC * inC).map { _ in Float16(nextF(0.1)) }
            let bias = (0 ..< outC).map { _ in nextF(0.05) }

            let hBuf = try runtime.makeSharedBuffer(copying: hData, label: "W16.CT.H")
            let xBuf = try runtime.makeSharedBuffer(copying: xData, label: "W16.CT.X")
            let wBuf = try runtime.makeSharedBuffer(copying: wH.map(\.bitPattern), label: "W16.CT.W")
            let bBuf = try runtime.makeSharedBuffer(copying: bias, label: "W16.CT.B")
            let yTBuf = try runtime.makeSharedBuffer(byteCount: outLen * outC * 4, label: "W16.CT.YT")
            let yNBuf = try runtime.makeSharedBuffer(byteCount: outLen * outC * 4, label: "W16.CT.YN")
            let pBuf = try runtime.makeConstantBuffer(
                ConvTParams(
                    inLen: UInt32(totalIn), outLen: UInt32(outLen), inChannels: UInt32(inC), outChannels: UInt32(outC),
                    kernelSize: UInt32(kSize), stride: UInt32(stride), dropLeft: UInt32(dropLeft),
                    flags: 1, histLen: UInt32(histLen)
                ),
                label: "W16.CT.P"
            )
            let qCount = (outLen + dropLeft + stride - 1) / stride
            try runtime.submitAndWait(temporaryBuffers: [hBuf, xBuf, wBuf, bBuf, yTBuf, yNBuf, pBuf]) { encoder, args in
                args.setAddress(xBuf.gpuAddress, index: 0)
                args.setAddress(wBuf.gpuAddress, index: 1)
                args.setAddress(bBuf.gpuAddress, index: 2)
                args.setAddress(yTBuf.gpuAddress, index: 3)
                args.setAddress(pBuf.gpuAddress, index: 4)
                args.setAddress(hBuf.gpuAddress, index: 5)
                encoder.setComputePipelineState(tiledPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (outC + 31) / 32, height: (qCount + 31) / 32, depth: stride),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )
                if let naxPipe {
                    args.setAddress(yNBuf.gpuAddress, index: 3)
                    encoder.setComputePipelineState(naxPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (outC + 63) / 64, height: (qCount + 63) / 64, depth: stride),
                        threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                    )
                }
            }
            let yT = unsafe Array(UnsafeBufferPointer(start: yTBuf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
            let yN = unsafe Array(UnsafeBufferPointer(start: yNBuf.contents().bindMemory(to: Float.self, capacity: outLen * outC), count: outLen * outC))
            var maxTErr: Double = 0, maxNErr: Double = 0
            for outIdx in 0 ..< outLen {
                let rawOut = outIdx + dropLeft
                for co in 0 ..< outC {
                    var acc = Double(bias[co])
                    for k in 0 ..< kSize {
                        let num = rawOut - k
                        if num >= 0 && (num % stride == 0) {
                            let ti = num / stride
                            if ti < totalIn {
                                for ci in 0 ..< inC {
                                    acc += Double(fullX[ti * inC + ci]) * Double(Float(wH[(k * outC + co) * inC + ci]))
                                }
                            }
                        }
                    }
                    maxTErr = max(maxTErr, abs(Double(yT[outIdx * outC + co]) - acc))
                    if hasApple10 { maxNErr = max(maxNErr, abs(Double(yN[outIdx * outC + co]) - acc)) }
                }
            }
            XCTAssertLessThan(maxTErr, 1e-5, "conv_transpose1d_tiled_f32_w16 maxErr=\(maxTErr)")
            if hasApple10 { XCTAssertLessThan(maxNErr, 1e-5, "conv_transpose1d_nax_f32_w16 maxErr=\(maxNErr)") }
        }
    }

    private static func makeVowelsLowGoldenClip() -> [Float] {
        func env(_ pos: Double, _ len: Double) -> Double {
            if pos < 0 || pos > len { return 0.0 }
            return min(1.0, min(pos / 0.03, (len - pos) / 0.03))
        }
        func formantGain(_ freq: Double, _ f: (Double, Double, Double)) -> Double {
            let a = (freq - f.0) / 90.0
            let b = (freq - f.1) / 90.0
            let c = (freq - f.2) / 90.0
            return 1.0 / (1.0 + a * a) + 1.0 / (1.0 + b * b) + 1.0 / (1.0 + c * c)
        }
        func voiced(_ seconds: Double, _ pitch: (Double, Double), _ formants: (Double, Double, Double)) -> [Double] {
            let sr = 24_000.0
            let count = Int(seconds * sr)
            var phase = 0.0
            var out: [Double] = []
            out.reserveCapacity(count)
            for idx in 0 ..< count {
                let t = Double(idx) / sr
                let freq = (pitch.0 + (pitch.1 - pitch.0) * t / seconds) * (1.0 + 0.012 * sin(2 * .pi * 5.3 * t))
                phase += 2 * .pi * freq / sr
                var sample = 0.0
                for h in 1 ..< 25 {
                    let partial = Double(h) * freq
                    if partial > 7_500.0 { break }
                    sample += formantGain(partial, formants) / Double(h) * sin(Double(h) * phase)
                }
                out.append(sample * env(t, seconds))
            }
            let peak = out.map { abs($0) }.max() ?? 1.0
            let denom = peak == 0 ? 1.0 : peak
            return out.map { 0.5 * $0 / denom }
        }
        let formants: [String: (Double, Double, Double)] = [
            "a": (730, 1_090, 2_440),
            "i": (270, 2_290, 3_010),
            "u": (300, 870, 2_240),
            "e": (530, 1_840, 2_480),
            "o": (570, 840, 2_410),
        ]
        var raw: [Double] = []
        let seq: [(String, (Double, Double))] = [
            ("a", (118, 132)), ("i", (135, 120)), ("u", (112, 126)), ("e", (128, 150)), ("o", (140, 108)),
        ]
        for (vowel, pitch) in seq {
            raw += voiced(0.95, pitch, formants[vowel]!) + Array(repeating: 0.0, count: 4_800)
        }
        var pcm = [Float](repeating: 0, count: 6 * 24_000)
        for i in 0 ..< min(pcm.count, raw.count) {
            let q = max(-32_768, min(32_767, Int((raw[i] * 32_767.0).rounded())))
            pcm[i] = Float(q) / 32_768.0
        }
        return pcm
    }
}
