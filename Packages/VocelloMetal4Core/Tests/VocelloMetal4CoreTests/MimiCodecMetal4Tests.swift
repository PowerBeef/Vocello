import Foundation
import Metal
import VocelloMetal4Core
import XCTest

final class MimiCodecMetal4Tests: XCTestCase {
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

        // Linear KV cache growth beyond initial 256-frame capacity (2 x 135 = 270 frames).
        let longCodes: [Int32] = (0 ..< 270 * 4).map { Int32(($0 * 11 + 5) % 32) }
        let longWhole = try dec.decodeWhole(codes: longCodes, frameCount: 270)
        dec.resetStreamingState()
        let longPart1 = try dec.streamingStep(codes: Array(longCodes[0 ..< 135 * 4]), frameCount: 135)
        let longPart2 = try dec.streamingStep(codes: Array(longCodes[135 * 4 ..< 270 * 4]), frameCount: 135)
        let longStreamed = longPart1 + longPart2
        XCTAssertEqual(longStreamed.count, longWhole.count)
        var longMaxDiff: Float = 0
        for i in 0 ..< longWhole.count {
            longMaxDiff = max(longMaxDiff, abs(longWhole[i] - longStreamed[i]))
        }
        XCTAssertLessThan(longMaxDiff, 1e-5, "Streaming KV cache growth (>256 frames) drifted by \(longMaxDiff)")
        dec.resetStreamingState()

        // Empty decode returns empty cleanly.
        XCTAssertEqual(try dec.decode(codes: [], frameCount: 0), [])
        XCTAssertEqual(try dec.decodeWhole(codes: [], frameCount: 0), [])
        XCTAssertEqual(try dec.streamingStep(codes: [], frameCount: 0), [])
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
        poolDec.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baseRes, "MimiDecoder hibernate must detach StreamingScratchPool residency")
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

        // Round-trip Encode -> Decode on 1s multi-harmonic clip.
        let oneSec: [Float] = (0 ..< 24_000).map { i in
            let t = Float(i) / 24_000.0
            return 0.35 * sin(2 * .pi * 220 * t) + 0.18 * sin(2 * .pi * 660 * t + 0.4)
        }
        let encoded1s = try encAdj.encode(monoPCM: oneSec)
        XCTAssertEqual(encoded1s.frameCount, 13)
        XCTAssertEqual(encoded1s.numQuantizers, 16)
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
