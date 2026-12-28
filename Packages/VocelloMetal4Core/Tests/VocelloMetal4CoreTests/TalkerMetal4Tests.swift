import Dispatch
import Foundation
import Metal
@testable import VocelloMetal4Core
import XCTest

final class TalkerMetal4Tests: XCTestCase {
    private static let synthASeed: UInt64 = 0x5441_4C4B_2026_4004
    private static let synthBSeed: UInt64 = 0x5441_4C4B_2026_4005

    private static let textIDs: [Int32] = [1, 5, 12, 27, 33, 41, 55, 63]
    private static let codecIDs: [Int32] = [0, 3, 7, 11, 15, 22, 31, 47]
    private static let trailIDs: [Int32] = [2, 9, 14, 28, 39]

    // Only these weight-reading probes are added in the SwiftPM fixture.
    // Both probes call the same sampler bodies as the production pipelines.
    private static let sampleChecks = """
    kernel void vocello_check_general_weights(
        device const float* logits [[buffer(0)]], device uint8_t* seen [[buffer(1)]],
        device int32_t* codes [[buffer(2)]], device float* diag [[buffer(3)]],
        constant TalkerSampleParams& p [[buffer(4)]], device float* out [[buffer(6)]],
        uint tid [[thread_index_in_threadgroup]], uint sgid [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        threadgroup float weights[4096];
        threadgroup float sgFloat[8];
        threadgroup uint sgUint[8];
        threadgroup uint invalid;
        threadgroup float scalars[2];
        threadgroup float values[256];
        threadgroup uint indices[256];
        talker_sample_and_introspect_body(logits, seen, codes, diag, p, weights, sgFloat,
            sgUint, invalid, scalars, values, indices, tid, sgid, lane);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint i = tid; i < 2048u; i += 256u) out[i] = weights[i];
    }
    kernel void vocello_check_ranked_weights(
        device const float* logits [[buffer(0)]], device int32_t* codes [[buffer(2)]],
        device uint* diag [[buffer(3)]], constant TalkerSampleParams& p [[buffer(4)]],
        device float* out [[buffer(6)]], uint tid [[thread_index_in_threadgroup]],
        uint sgid [[simdgroup_index_in_threadgroup]], uint lane [[thread_index_in_simdgroup]]
    ) {
        threadgroup float weights[2048];
        threadgroup atomic_uint bins[256];
        threadgroup uint counts[8];
        threadgroup float reductions[8];
        threadgroup uint positive[64];
        uint threshold = talker_cp_top50(
            logits, codes, p, weights, bins, counts, reductions, positive, tid, sgid, lane
        );
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0u) diag[0] = threshold;
        for (uint i = tid; i < 2048u; i += 256u) out[i] = weights[i];
    }
    """

    private struct SampleRow: BitwiseCopyable {
        let params: Metal4TalkerEngine.TalkerSampleParams
        let padding: UInt64 = 0
    }

    private struct SampleReadback {
        let codes: [Int32]
        let details: [UInt32]
        let outputs: [UInt32]
        let nanos: UInt64
    }

    /// One independent group per dispatch like the real loop. Only input
    /// addresses and output slots change. Every dispatch owns disjoint writes.
    private func samplePanel(
        _ runtime: Metal4Runtime, _ kernel: String, logits: [Float], rows: [SampleRow],
        captureWeights: Bool, useF32: Bool, serialized: Bool = false
    ) throws -> SampleReadback {
        let width = 2_048, dim = serialized ? 2_048 : 64
        let count = rows.count
        let stride = captureWeights ? width : dim
        guard MemoryLayout<SampleRow>.stride == 64, logits.count == width * count else {
            throw Metal4Error.invalidInput("Bad sampling test input or layout")
        }
        let pipe = try runtime.pipeline(named: kernel)
        let source = try runtime.makeSharedBuffer(copying: logits)
        let seen = try runtime.makeSharedBuffer(copying: [UInt8](repeating: 0, count: width))
        let codes = try runtime.makeSharedBuffer(copying: [Int32](repeating: -7, count: 16 * count))
        let details = try runtime.makeSharedBuffer(copying: [UInt32](repeating: 0x55AA_5AA5, count: 16 * count))
        let params = try runtime.makeSharedBuffer(copying: rows)
        let table = (0 ..< (width * dim)).map { Float($0 % 883) / 16 }
        let tableBuffer = useF32
            ? try runtime.makeSharedBuffer(copying: table)
            : try runtime.makeSharedBuffer(copying: table.map { UInt16(truncatingIfNeeded: $0.bitPattern >> 16) })
        let result = try runtime.makeSharedBuffer(byteCount: stride * count * 4)
        _ = unsafe memset(result.contents(), 0xFF, result.length)
        let embed = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerCPSampleEmbedParams(
            dim: UInt32(dim), vocabSize: UInt32(width), isF32: useF32 ? 1 : 0, reserved: 0
        ))
        let buffers: [any MTLBuffer] = [source, seen, codes, details, params, tableBuffer, result, embed]
        let start = DispatchTime.now().uptimeNanoseconds
        try runtime.submitAndWait(temporaryBuffers: buffers) { encoder, args in
            encoder.setComputePipelineState(pipe)
            for i in rows.indices {
                if serialized, i > 0 {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                }
                args.setAddress(source.gpuAddress + UInt64(i * width * 4), index: 0)
                args.setAddress(seen.gpuAddress, index: 1)
                args.setAddress(codes.gpuAddress + UInt64(i * 64), index: 2)
                args.setAddress(details.gpuAddress + UInt64(i * 64), index: 3)
                args.setAddress(params.gpuAddress + UInt64(i * 64), index: 4)
                args.setAddress(tableBuffer.gpuAddress, index: 5)
                args.setAddress(result.gpuAddress + UInt64(i * stride * 4), index: 6)
                args.setAddress(embed.gpuAddress, index: 7)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }
        }
        let nanos = DispatchTime.now().uptimeNanoseconds - start
        func read<T: BitwiseCopyable>(_ buffer: any MTLBuffer, _ count: Int, _: T.Type) -> [T] {
            let ptr = unsafe buffer.contents().bindMemory(to: T.self, capacity: count)
            return unsafe Array(UnsafeBufferPointer(start: ptr, count: count))
        }
        guard read(seen, width, UInt8.self).allSatisfy({ $0 == 0 }) else {
            throw Metal4Error.invalidInput("Code predictor changed the shared seen bitmap")
        }
        return SampleReadback(
            codes: read(codes, count * 16, Int32.self), details: read(details, count * 16, UInt32.self),
            outputs: read(result, count * stride, UInt32.self), nanos: nanos
        )
    }

    private func predictorPanel(count: Int, varied: Bool) -> (logits: [Float], rows: [SampleRow]) {
        var logits: [Float] = []
        var rows: [SampleRow] = []
        var state: UInt64 = 0x3C83_F334_2769_08E9
        for i in 0 ..< count {
            let shape = varied ? i % 13 : 0
            let temperature: Float
            if varied && i >= 260 {
                // Retain the original 260 comparisons. Each additional block
                // exercises all 13 shapes at a temperature outside dispatch.
                temperature = [0.01, 0.75, 2, 100][((i - 260) / 13) % 4]
            } else {
                temperature = !varied || i % 3 != 0 ? 0.9 : 1
            }
            let offset = UInt32(1 + i % 15)
            for j in 0 ..< 2_048 {
                state = state &* 6_364_136_223_846_793_005 &+ 1
                let raw = Float(Int(state >> 40) - 8_388_608) / 1_048_576
                let value: Float
                switch shape {
                case 1: value = j.isMultiple(of: 2) ? -0.0 : 0.0
                case 2: value = j < 49 ? 1 : 0
                case 3: value = j < 51 ? 1 : -1
                case 4: value = j >= 1_998 ? 0 : -1_000
                case 5: value = j % 37 == 0 ? raw : -Float.greatestFiniteMagnitude
                case 6: value = Float(bitPattern: 0x3F80_0000 + UInt32(j % 109))
                case 7: value = j == 1_024 ? .nan : raw
                case 8: value = j == 2_047 ? .infinity : raw
                case 9: value = j == 0 ? -.infinity : raw
                case 10: value = j >= 2_040 ? 0 : -Float.greatestFiniteMagnitude
                case 11: value = j.isMultiple(of: 32) ? 2 : -2
                case 12: value = -abs(raw)
                default: value = raw
                }
                logits.append(value)
            }
            rows.append(SampleRow(params: .init(
                vocabSize: 2_048, codecVocabSize: 2_048, eosTokenId: UInt32.max, flags: 0,
                temperature: temperature, topP: 1, topK: 50, minP: 0, repetitionPenalty: 1,
                outCodeOffset: offset, seedLo: UInt32(truncatingIfNeeded: state),
                seedHi: UInt32(state >> 32), stepCounter: UInt32(i), codebookIndex: offset
            )))
        }
        return (logits, rows)
    }

    func testPredictorTop50ThresholdWeightsEmbeddingsAndDrawAreExact() throws {
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal") { _ in Self.sampleChecks }
        // The fast top-50 path must consume every supplied residual draw, even
        // when ties at the cutoff leave all 2,048 bins equally likely.
        var stream = MLX321DrawStream(seed: 0)
        let draws = stream.nextFrame().uniforms
        let rows = predictorPanel(count: 15, varied: false).rows.map { row in
            var params = row.params
            params.flags = 32
            params.seedLo = draws[Int(params.codebookIndex)].bitPattern
            return SampleRow(params: params)
        }
        let equal = [Float](repeating: 0, count: rows.count * 2_048)
        let supplied = try samplePanel(runtime, "vocello_talker_cp_top50_f32", logits: equal,
                                       rows: rows, captureWeights: false, useF32: true)
        for book in 1...15 {
            XCTAssertEqual(supplied.codes[(book - 1) * 16 + book], Int32(draws[book] * 2_048))
        }
        let input = predictorPanel(count: 260 + 4 * 13, varied: true)
        let a = try samplePanel(runtime, "vocello_check_general_weights", logits: input.logits, rows: input.rows, captureWeights: true, useF32: true)
        let b = try samplePanel(runtime, "vocello_check_ranked_weights", logits: input.logits, rows: input.rows, captureWeights: true, useF32: true)
        XCTAssertTrue(a.codes == b.codes)
        let final = try samplePanel(runtime, "vocello_talker_cp_top50_f32", logits: input.logits, rows: input.rows, captureWeights: false, useF32: false)
        XCTAssertTrue(final.codes == a.codes)
        XCTAssertTrue(final.details.allSatisfy { $0 == 0x55AA_5AA5 })
        XCTAssertTrue(final.outputs.allSatisfy { $0 == UInt32.max })
        for (i, row) in input.rows.enumerated() {
            let range = (i * 2_048) ..< ((i + 1) * 2_048)
            let values = input.logits[range]
            let choice = i * 16 + Int(row.params.outCodeOffset)
            if !values.allSatisfy(\.isFinite) {
                XCTAssertEqual(a.codes[choice], -1)
                XCTAssertEqual(b.codes[choice], -1)
                continue
            }
            let inv: Float = 1 / row.params.temperature
            let sorted = values.map { $0 * inv }.filter(\.isFinite).sorted(by: >)
            let edge = sorted[min(50, sorted.count) - 1]
            let bits = edge == 0 ? UInt32(0) : edge.bitPattern
            let ordered = bits >> 31 == 0 ? bits ^ 0x8000_0000 : ~bits
            XCTAssertEqual(b.details[i * 16], ordered, "threshold at row \(i)")
            XCTAssertTrue(a.outputs[range].elementsEqual(b.outputs[range]), "weights at row \(i)")
            XCTAssertTrue((0 ..< 2_048).contains(Int(a.codes[choice])))
        }
        for f32 in [true, false] {
            let baseline = try samplePanel(runtime, "vocello_talker_cp_sample_and_embed_f32", logits: input.logits, rows: input.rows, captureWeights: false, useF32: f32)
            let ranked = try samplePanel(runtime, "vocello_talker_cp_top50_and_embed_f32", logits: input.logits, rows: input.rows, captureWeights: false, useF32: f32)
            XCTAssertTrue(baseline.codes == ranked.codes)
            XCTAssertTrue(ranked.codes == a.codes)
            XCTAssertTrue(baseline.outputs == ranked.outputs)
            XCTAssertTrue(baseline.details == ranked.details)
            XCTAssertTrue(ranked.details.allSatisfy { $0 == 0x55AA_5AA5 })
        }
    }

    func testTop50PipelineFailureFallsBackAsAPair() throws {
        typealias Pair = Metal4TalkerEngine.PredictorPipelines
        let runtime = try TestMetal4Runtime.make()
        let pipe = try runtime.pipeline(named: "vocello_talker_cp_top50_f32")
        var calls = 0
        XCTAssertNil(try Pair.load { name in
            calls += 1
            if calls == 1 { return pipe }
            throw Metal4Error.pipelineCreationFailed(name: name, detail: "test capability rejection")
        })
        XCTAssertEqual(calls, 2)
        XCTAssertNil(try Pair.load { throw Metal4Error.missingShaderFunction($0) })
        XCTAssertThrowsError(try Pair.load { _ in throw CancellationError() }) { XCTAssertTrue($0 is CancellationError) }
    }

    func testRankedDispatchSelectsBothPredictorPipelinesAndKeepsTheGeneralPath() throws {
        // Mark all four entry points so even a single misrouted pass fails.
        let runtime = try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") { source in
            var modified = source
            let rankedCall = "talker_cp_top50(logits, outCodes, p, weights, bins, counts, reductions, positiveMasks, tid, sgid, lane);"
            let generalCall = "tid, sgid, lane\n    );"
            for (name, call, token) in [
                ("vocello_talker_cp_top50_and_embed_f32", rankedCall, 17),
                ("vocello_talker_cp_top50_f32", rankedCall, 29),
                ("vocello_talker_cp_sample_and_embed_f32", generalCall, 31),
                ("vocello_talker_sample_and_introspect_f32", generalCall, 43),
            ] {
                let original = try TestMetal4Runtime.kernel(name, in: source)
                let marker = "if (tid == 0u) outCodes[p.outCodeOffset] = \(token);"
                let replacement = original.replacingOccurrences(of: call, with: call + "\n    " + marker)
                XCTAssertNotEqual(original, replacement)
                modified = modified.replacingOccurrences(of: original, with: replacement)
            }
            return modified
        }
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed, predictorVocabulary: 2_048)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        )
        let hidden = [Float](repeating: 0.25, count: engine.configuration.hiddenSize)
        func predict(_ s: Metal4TalkerEngine.SamplingConfig) throws -> [Int32] {
            try engine.runCodePredictor(talkerHidden: hidden, code0: 1, sampling: s)
        }
        let general: [Int32] = [31, 31, 43]
        let expected: [Int32] = runtime.capabilities.supportsApple10 ? [17, 17, 29] : general
        XCTAssertEqual(try predict(.init()), expected)
        XCTAssertEqual(try predict(.greedy()), general)
        XCTAssertEqual(try predict(.init(topK: 49)), general)
        XCTAssertEqual(try predict(.init(temperature: 0.75)), general)
        XCTAssertEqual(try predict(.init(topP: 0.95)), general)
        XCTAssertEqual(try predict(.init(minP: 0.01)), general)
        XCTAssertEqual(try predict(.init()), expected)
    }

    func testPhase0MicrobenchPredictorTop50Paired() throws {
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal") { _ in Self.sampleChecks }
        let panel = predictorPanel(count: 256, varied: false)
        let names = ["vocello_talker_cp_sample_and_embed_f32", "vocello_talker_cp_top50_and_embed_f32"]
        var results = [[UInt64](), [UInt64]()]
        var gpu = [[Double](), [Double]()]
        var oracle: SampleReadback?
        for iteration in 0 ..< 12 {
            for index in iteration.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                // The production chain serializes its 15 passes. This isolates the sampler and
                // 2,048-wide BF16 lookup. Wall time includes encoding and completion, GPU time does not.
                let profile = Metal4SubmissionProfile(originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: false)
                let result = try runtime.observingBuffers(nil, timing: profile) {
                    try samplePanel(
                        runtime, names[index], logits: panel.logits, rows: panel.rows,
                        captureWeights: false, useF32: false, serialized: true
                    )
                }
                let submissions = profile.snapshot().submissions
                guard submissions.count == 1 else { return XCTFail("Expected one top-50 submission") }
                let sample = try XCTUnwrap(submissions.first)
                let duration = try XCTUnwrap(sample.gpuEndMS) - XCTUnwrap(sample.gpuStartMS)
                guard duration.isFinite, duration > 0, result.nanos > 0 else {
                    return XCTFail("Invalid top-50 duration")
                }
                if let oracle {
                    guard result.codes == oracle.codes, result.details == oracle.details, result.outputs == oracle.outputs else {
                        return XCTFail("Changed top-50 result in \(names[index]) iteration \(iteration)")
                    }
                } else {
                    guard result.details.allSatisfy({ $0 == 0x55AA_5AA5 }) else { return XCTFail("Changed diagnostics") }
                    for (i, row) in panel.rows.enumerated() {
                        let code = Int(result.codes[i * 16 + Int(row.params.outCodeOffset)])
                        guard (0 ..< 2_048).contains(code) else { return XCTFail("Invalid reference code") }
                        for column in 0 ..< 2_048 {
                            let value = Float((code * 2_048 + column) % 883) / 16
                            guard result.outputs[i * 2_048 + column] == value.bitPattern & 0xFFFF_0000 else {
                                return XCTFail("Missing or invalid reference embedding")
                            }
                        }
                    }
                    oracle = result
                }
                if iteration > 1 {
                    results[index].append(result.nanos)
                    gpu[index].append(duration * 1_000 / Double(panel.rows.count))
                }
            }
        }
        for index in 0 ... 1 {
            let pipe = try runtime.pipeline(named: names[index])
            TestMetal4Runtime.writeRecord("[TOP50] \(names[index]) static=\(pipe.staticThreadgroupMemoryLength) batch256ns=\(results[index])")
            TestMetal4Runtime.writeRecord("[GPU_TRIAL] top50 \(names[index]) equal=true static=[\(pipe.staticThreadgroupMemoryLength)] microseconds=\(gpu[index])")
        }
    }

    private typealias Pass = TestMetal4Runtime.Pass
    private typealias Arm = TestMetal4Runtime.Arm

    /// Each SIMD group processes a second independent output. Extract only
    /// the post-barrier body so the production reduction and input order stay intact.
    private static func pairedColumns(_ name: String, in source: String) throws -> String {
        let raw = try TestMetal4Runtime.kernel(name, in: source)
        let index = name.contains("qkv") ? "gOutIdx" : "outIdx"
        let declaration = "const uint \(index) = tgid.x * 8u + sgid;"
        let prefix = try XCTUnwrap(raw.range(of: declaration))
        let gate = try XCTUnwrap(raw.range(of: "if (\(index) >= "))
        let body = raw[gate.lowerBound...].dropLast()
        XCTAssertFalse(body.contains("threadgroup_barrier"))
        return raw[..<prefix.lowerBound].replacingOccurrences(of: name, with: name + "_two")
            + String(raw[prefix.upperBound ..< gate.lowerBound])
            + "\n#pragma unroll\nfor (uint o=0; o<2; o++) {\n"
            + "const uint \(index) = tgid.x * 16u + sgid + o * 8u;\n"
            + String(body) + "\n}\n}\n"
    }

    private func bf16(_ values: [Float]) -> [UInt16] {
        values.map { UInt16(truncatingIfNeeded: $0.bitPattern >> 16) }
    }

    private func packedMatrix(
        _ runtime: Metal4Runtime, width: Int, columns: Int, q8: Bool, seed: Int
    ) throws -> [any MTLBuffer] {
        let n = width * columns
        var state = UInt32(seed &+ 1)
        let packed: [UInt32] = (0 ..< (n / (q8 ? 4 : 8))).map { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return state
        }
        let scale: [Float] = (0 ..< n / 64).map { Float(1 + ($0 * 37 + seed) % 67) / (q8 ? 65_536 : 4_096) }
        let bias: [Float] = (0 ..< n / 64).map { Float(($0 + seed) % 41 - 39) / 256 }
        return try [
            runtime.makeSharedBuffer(copying: packed),
            runtime.makeSharedBuffer(copying: bf16(scale)),
            runtime.makeSharedBuffer(copying: bf16(bias)),
        ]
    }

    private static let fusedProjections = [
        "vocello_talker_rmsnorm_qkv_gemv_f32",
        "vocello_talker_rmsnorm_q4_gate_up_swiglu_gemv_f32",
        "vocello_talker_rmsnorm_q4_gemv_f32",
    ]

    /// Keep the same RMS and dot-product reductions. Read the immutable input
    /// again instead of overwriting a shared copy with a swizzled output.
    /// Only the SIMD fence for that alias goes away. Both group fences remain.
    private static func directProjection(_ name: String, in source: String) throws -> String {
        var kernel = try TestMetal4Runtime.kernel(name, in: source)
        for (old, new) in [
            ("threadgroup float* xNorm = (threadgroup float*)xNorm4;", ""),
            ("xNorm[i] = xv;", ""),
            ("float4 raw = xNorm4[idx4];", "float4 raw = *(device const packed_float4*)(xRow + col);"),
            ("simdgroup_barrier(mem_flags::mem_threadgroup);", ""),
        ] {
            guard kernel.components(separatedBy: old).count == 2 else {
                throw Metal4Error.invalidInput("Unexpected activation staging in \(name)")
            }
            kernel = kernel.replacingOccurrences(of: old, with: new)
        }
        XCTAssertEqual(kernel.components(separatedBy: "threadgroup_barrier(").count, 3)
        return kernel
    }

    /// Installed complete Talker + 15 predictor passes, independent decode
    /// state, identical prefill inputs and opposite launch orders.
    func testPhase0MicrobenchDirectProjectionFrames() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models")
            .appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/model.safetensors")
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw XCTSkip("Installed CustomVoice unavailable.") }
        let control = try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") { $0 }
        let trial = try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") { source in
            var modified = source
            for name in Self.fusedProjections {
                let raw = try TestMetal4Runtime.kernel(name, in: source)
                let candidate = try Self.directProjection(name, in: source)
                modified = modified.replacingOccurrences(of: raw, with: candidate)
                XCTAssertEqual(try TestMetal4Runtime.kernel(name, in: modified), candidate)
            }
            return modified
        }
        let runtimes = [control, trial]
        let engines = try runtimes.map { try Metal4TalkerEngine(weightsURL: url, runtime: $0) }
        let policy = Metal4TalkerEngine.SamplingConfig(seed: 19_790_615)
        let cp = Metal4TalkerEngine.SamplingConfig(seed: policy.seed &+ 0x9E37_79B9_7F4A_7C15)
        let width = engines[0].configuration.hiddenSize
        let input = (0 ..< 480 * width).map { Float(($0 * 71 % 307) - 131) / 2_048 }
        let next = Array(input.prefix(width))
        for length in [32, 480] {
            let prefix = Array(input.prefix(length * width))
            var oracle: [Metal4TalkerEngine.FrameResult]?
            for round in 0 ..< 26 {
                for i in round.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                    guard ProcessInfo.processInfo.thermalState == .nominal else {
                        throw Metal4Error.invalidInput("Thermal change during projection trial.")
                    }
                    let engine = engines[i]
                    engine.resetState()
                    let first = try engine.generateFrame(
                        inputEmbeddings: prefix, seqLen: length, talkerSampling: policy, subtalkerSampling: cp, allowsEOS: false
                    )
                    var frames = [first]
                    frames.reserveCapacity(13)
                    let capacity = engine.allocatedKVCapacity
                    let profile = Metal4SubmissionProfile(
                        originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: false
                    )
                    let start = Metal4SubmissionProfile.now()
                    try runtimes[i].observingBuffers(nil, timing: profile) {
                        for step in 1 ... 12 {
                            frames.append(try engine.generateFrame(
                                nextTextEmbed: next, talkerSampling: policy, subtalkerSampling: cp,
                                stepIndex: step, allowsEOS: false
                            ))
                        }
                    }
                    let wall = (Metal4SubmissionProfile.now() - start) * 1_000 / 12
                    let timing = profile.snapshot()
                    let samples = timing.submissions
                    guard timing.attempted == 12, timing.timed == 12, timing.feedbackErrors == 0,
                          samples.count == 12, samples.allSatisfy({ $0.phase == .decode }),
                          ProcessInfo.processInfo.thermalState == .nominal,
                          engine.allocatedKVCapacity == capacity, engine.currentPositionOffset == length + 12 else {
                        return XCTFail("Unexpected submission count, phase, history position or capacity change")
                    }
                    let times = try samples.map { try XCTUnwrap($0.gpuEndMS) - XCTUnwrap($0.gpuStartMS) }
                    guard times.allSatisfy({ $0.isFinite && $0 > 0 }), wall.isFinite, wall > 0,
                          frames.allSatisfy({ !$0.isEOS && $0.codes.count == 16 && $0.entropy.isFinite && $0.eosProbability.isFinite }) else {
                        return XCTFail("Invalid timing or incomplete projection output")
                    }
                    if let oracle {
                        guard frames == oracle, zip(frames, oracle).allSatisfy({
                            $0.entropy.bitPattern == $1.entropy.bitPattern && $0.eosProbability.bitPattern == $1.eosProbability.bitPattern
                        }) else { return XCTFail("Projection mismatch in round \(round), arm \(i)") }
                    } else {
                        oracle = frames
                    }
                    TestMetal4Runtime.writeRecord(
                        "[DIRECT_PAIR] prefix=\(length) round=\(round) direct=\(i) gpu=\(times.reduce(0, +) / 12) wall=\(wall)"
                    )
                }
            }
        }
    }

    func testPhase0MicrobenchNormalizationReuse() throws {
        let names = Self.fusedProjections
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal") { source in
            try names.flatMap { name in
                try [
                    Self.pairedColumns(name, in: source),
                    Self.directProjection(name, in: source).replacingOccurrences(of: name, with: name + "_direct"),
                ]
            }.joined(separator: "\n")
        }
        // One-row CP shapes precede the larger Talker. Exercise two distinct
        // QKV boundaries and odd last columns, plus BF16 and FP32 norms.
        for width in [1_024, 2_048] {
            for op in names.indices where op != 2 || width == 1_024 {
                for odd in [false, true] {
                    try autoreleasepool {
                        let q8 = op == 0 && width == 2_048
                        let epsilon: Float = 1e-6
                        let dim = op == 1 ? width * 3 : 2_048
                        let first = dim - (odd ? 3 : 0)
                        let columns = op == 0 ? [first, 1_024, 1_024] : [first]
                        let total = columns.reduce(0, +)
                        let floats = (0 ..< width).map { Float(($0 * 71 % 307) - 131) / 127 }
                        let x = try runtime.makeSharedBuffer(copying: floats)
                        let norm: [Float] = (0 ..< width).map { 1 + Float($0 % 29 - 13) / 128 }
                        let weight = odd
                            ? try runtime.makeSharedBuffer(copying: norm)
                            : try runtime.makeSharedBuffer(copying: bf16(norm))
                        let count = op == 1 ? 2 : columns.count
                        var matrices: [[any MTLBuffer]] = []
                        for m in 0 ..< count {
                            matrices.append(try packedMatrix(
                                runtime, width: width, columns: op == 1 ? first : columns[m], q8: q8, seed: m
                            ))
                        }
                        let outputs = try columns.map { try runtime.makeSharedBuffer(byteCount: $0 * 4) }
                        let layout: any MTLBuffer
                        if op == 0 {
                            layout = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerFusedQKVParams(
                                rows: 1, inFeatures: UInt32(width), qOutFeatures: UInt32(first),
                                kOutFeatures: 1_024, vOutFeatures: 1_024, groupSize: 64, rmsNormEps: epsilon,
                                flags: (q8 ? 2 : 0) | (odd ? 0 : 1)
                            ))
                        } else {
                            layout = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerFusedGateUpParams(
                                rows: 1, inFeatures: UInt32(width), outFeatures: UInt32(first),
                                groupSize: 64, rmsNormEps: epsilon, normIsBF16: odd ? 0 : 1
                            ))
                        }
                        let args: [any MTLBuffer] = [x, weight] + matrices.flatMap { $0 } + outputs + [layout]
                        let standard = try Pass(runtime, names[op], args, width: (total + 7) / 8)
                        let direct = try Pass(runtime, names[op] + "_direct", args, width: (total + 7) / 8)
                        let paired = try Pass(runtime, names[op] + "_two", args, width: (total + 15) / 16)
                        var arms = [
                            Arm(name: "eight", passes: [standard], outputs: outputs),
                            Arm(name: "direct", passes: [direct], outputs: outputs),
                            Arm(name: "sixteen", passes: [paired], outputs: outputs),
                        ]

                        // Compare a completely separate RMS pass. Use the installed
                        // unfused kernels so the second pass includes the real barrier.
                        if !odd {
                            let normOut = try runtime.makeSharedBuffer(byteCount: width * 4)
                            let normal = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerNormParams(
                                rows: 1, dim: UInt32(width), eps: epsilon, weightIsBF16: 1
                            ))
                            var separate = [try Pass(runtime, "vocello_talker_rmsnorm_f32", [x, weight, normOut, normal], width: 1)]
                            for (j, size) in columns.enumerated() {
                                let params = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerLinearParams(
                                    rows: 1, inFeatures: UInt32(width), outFeatures: UInt32(size), groupSize: 64, flags: 0
                                ))
                                if op == 1 {
                                    let fields: [any MTLBuffer] = [normOut] + matrices.flatMap { $0 } + [outputs[j], params]
                                    separate.append(try Pass(runtime, "vocello_talker_q4_gate_up_swiglu_gemv_f32", fields, width: (size + 7) / 8))
                                } else {
                                    let name = q8 ? "vocello_talker_q8_gemv_f32" : "vocello_talker_q4_gemv_f32"
                                    let fields: [any MTLBuffer] = [normOut] + matrices[j] + [x, outputs[j], weight, params]
                                    // Q, K and V read the same normalized input and write disjoint outputs.
                                    separate.append(try Pass(runtime, name, fields, width: (size + 15) / 16, barrierBefore: j == 0))
                                }
                            }
                            arms.append(.init(name: "staged", passes: separate, outputs: outputs))
                        }
                        let key = "\(names[op])_\(width)x\(total)"
                        try TestMetal4Runtime.compare(runtime, label: key, arms: arms, repeats: odd ? 1 : 32, pairs: odd ? 1 : 5)
                    }
                }
            }
        }
    }

    private func attentionBuffers(
        _ runtime: Metal4Runtime, keys: Int, width: Int, fp32: Bool, wrapped: Bool
    ) throws -> [any MTLBuffer] {
        let heads = 16
        let count = 8 * width * keys
        let q = (0 ..< (heads * width)).map { Float(($0 * 53) % 101 - 50) / 37 }
        func cache(_ factor: Int) throws -> any MTLBuffer {
            let data = (0 ..< count).map { Float(($0 * factor) % 241 - 120) / 83 }
            return fp32 ? try runtime.makeSharedBuffer(copying: data)
                : try runtime.makeSharedBuffer(copying: data.map { Float16($0) })
        }
        let params = Metal4TalkerEngine.TalkerSDPAParams(
            seqLen: 1, numQHeads: UInt32(heads), numKVHeads: 8, headDim: UInt32(width),
            posOffset: UInt32(wrapped ? 2 * keys + 11 : keys - 1),
            kvCapacity: UInt32(keys), kvKeep: wrapped ? 4 : 0,
            kvWindow: wrapped ? UInt32(keys - 4) : 0, scale: 1 / sqrt(Float(width)), kvIsFP32: fp32 ? 1 : 0
        )
        return try [
            runtime.makeSharedBuffer(copying: q), cache(197), cache(139),
            runtime.makeSharedBuffer(byteCount: q.count * 4), runtime.makeConstantBuffer(params),
        ]
    }

    func testPhase0MicrobenchShortAttention() throws {
        let runtime = try TestMetal4Runtime.make()
        for keys in [1, 17, 32, 63, 64, 65] {
            for width in [64, 128] {
                for fp32 in [false, true] {
                    for wrapped in [false, true] where !wrapped || keys > 4 {
                        let data = try attentionBuffers(runtime, keys: keys, width: width, fp32: fp32, wrapped: wrapped)
                        let base = "vocello_talker_gqa_sdpa_decode_f32"
                        let single = "vocello_talker_gqa_sdpa_f32"
                        let full = try Pass(runtime, base, data, width: 16)
                        var arms = [Arm(name: "decode256", passes: [full], outputs: [data[3]])]
                        if keys < 64 {
                            arms.append(.init(name: "decode32", passes: [try Pass(runtime, base, data, width: 16, threads: 32)], outputs: [data[3]]))
                            arms.append(.init(name: "prompt32", passes: [try Pass(runtime, single, data, width: 16, threads: 32)], outputs: [data[3]]))
                        }
                        let label = "short_k\(keys)_d\(width)_fp32\(fp32)_ring\(wrapped)"
                        try TestMetal4Runtime.compare(runtime, label: label, arms: arms, repeats: 64, pairs: 3)
                    }
                }
            }
        }
    }

    private static let pairedAttention = """
    kernel void vocello_check_two_query_heads(
        device const float* q [[buffer(0)]], device const void* k [[buffer(1)]],
        device const void* v [[buffer(2)]], device float* out [[buffer(3)]],
        constant TalkerSDPAParams& p [[buffer(4)]],
        uint kvh [[threadgroup_position_in_grid]], uint sg [[simdgroup_index_in_threadgroup]],
        uint lane [[thread_index_in_simdgroup]]
    ) {
        const uint end = p.posOffset + 1u;
        const bool rotating = p.kvKeep > 0u && p.kvWindow > 0u && end > p.kvKeep + p.kvWindow;
        const uint keys = rotating ? p.kvKeep + p.kvWindow : end;
        if (p.headDim != 128u || p.seqLen != 1u || p.numQHeads != 2u * p.numKVHeads ||
            kvh >= p.numKVHeads || keys < 64u) return;
        const uint first = sg * ((keys + 7u) >> 3);
        const uint last = min(keys, first + ((keys + 7u) >> 3));
        const uint qBase = kvh * 256u + lane * 4u;
        const uint stride = p.numKVHeads * 128u;
        float4 queries[2] = {
            *(device const float4*)(q + qBase),
            *(device const float4*)(q + qBase + 128u)
        };
        float maximum[2] = {-INFINITY, -INFINITY};
        float sum[2] = {0.0f, 0.0f};
        float4 acc[2] = {float4(0.0f), float4(0.0f)};
        for (uint i = first; i < last; ++i) {
            uint slot = sdpa_logical_slot(i, end, p.kvKeep, p.kvWindow, rotating);
            if (slot >= p.kvCapacity) continue;
            uint64_t base = uint64_t(slot) * uint64_t(stride) + uint64_t(kvh * 128u + lane * 4u);
            float4 k4, v4;
            if (p.kvIsFP32 != 0u) {
                k4 = *(device const float4*)(((device const float*)k) + base);
                v4 = *(device const float4*)(((device const float*)v) + base);
            } else {
                k4 = float4(*(device const half4*)(((device const half*)k) + base));
                v4 = float4(*(device const half4*)(((device const half*)v) + base));
            }
            #pragma unroll
            for (uint h = 0; h < 2u; ++h) {
                float score = simd_sum(dot(queries[h], k4)) * p.scale;
                float m = (isnan(score) || score > maximum[h]) ? score : maximum[h];
                float a = (maximum[h] == -INFINITY && !isnan(m)) ? 0.0f : exp(maximum[h] - m);
                float w = (score == -INFINITY && m == -INFINITY) ? 0.0f : exp(score - m);
                acc[h] = acc[h] * a + w * v4;
                sum[h] = sum[h] * a + w;
                maximum[h] = m;
            }
        }
        threadgroup float maxes[16], totals[16];
        threadgroup float4 parts[16 * 32];
        for (uint h = 0; h < 2u; ++h) {
            uint j = 8u * h + sg;
            if (lane == 0u) {
                maxes[j] = maximum[h];
                totals[j] = sum[h];
            }
            parts[j * 32u + lane] = acc[h];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (sg < 2u) {
            float globalMax = -INFINITY;
            for (uint s = 0u; s < 8u; ++s) {
                float m = maxes[sg * 8u + s];
                if (isnan(m) || m > globalMax) globalMax = m;
            }
            float totalSum = 0.0f;
            float4 out4 = float4(0.0f);
            for (uint s = 0u; s < 8u; ++s) {
                uint j = sg * 8u + s;
                float m = maxes[j];
                float w = (m == -INFINITY && globalMax == -INFINITY) ? 0.0f : exp(m - globalMax);
                totalSum += totals[j] * w;
                out4 += w * parts[j * 32u + lane];
            }
            *(device float4*)(out + qBase + sg * 128u) = out4 * (1.0f / totalSum);
        }
    }
    """

    /// Read-side experiment for one layer. Each page keeps 512 positions of
    /// K followed by 512 of V. Only publish a larger set after every allocation
    /// succeeds. Seed the synthetic suffix on CPU while the runtime is idle.
    private struct HistoryPages {
        let strideBytes: Int
        private(set) var buffers: [any MTLBuffer] = []
        private(set) var rows = 0
        var planeBytes: Int { 512 * strideBytes }

        mutating func append(
            to count: Int, k: any MTLBuffer, v: any MTLBuffer, runtime: Metal4Runtime,
            allocate: (Int) throws -> any MTLBuffer
        ) throws {
            try runtime.requireIdle()
            guard count >= rows, count <= 4_096, strideBytes == 2_048 || strideBytes == 4_096,
                  k.storageMode == .shared, v.storageMode == .shared,
                  !buffers.contains(where: { $0 === k || $0 === v }),
                  min(k.length, v.length) >= count * strideBytes else {
                throw Metal4Error.invalidInput("Invalid linear history for the page probe")
            }
            let needed = (count + 511) / 512
            var next = buffers
            while next.count < needed {
                let page = try allocate(2 * planeBytes)
                guard page.length == 2 * planeBytes, page.storageMode == .shared,
                      page.device.registryID == runtime.device.registryID,
                      !next.contains(where: { $0 === page }), page !== k, page !== v else {
                    throw Metal4Error.invalidInput("Bad or reused page in the history probe")
                }
                next.append(page)
            }
            var pos = rows
            while pos < count {
                let page = next[pos / 512]
                let first = pos % 512
                let n = min(count - pos, 512 - first)
                let dst = unsafe page.contents().advanced(by: first * strideBytes)
                _ = unsafe memcpy(dst, k.contents().advanced(by: pos * strideBytes), n * strideBytes)
                _ = unsafe memcpy(dst.advanced(by: planeBytes), v.contents().advanced(by: pos * strideBytes), n * strideBytes)
                pos += n
            }
            buffers = next
            rows = count
        }
    }


    /// Reuse the shipping eight-way reduction and dot-product functions. This
    /// probe changes only addressing for full linear history, never eviction.
    private static func pageKernel(source: String) throws -> String {
        let name = "vocello_talker_gqa_sdpa_decode_f32"
        var entry = try TestMetal4Runtime.kernel(name, in: source)
        let begin = try XCTUnwrap(source.range(of: "inline void sdpa_coop8_body(")).lowerBound
        let end = try XCTUnwrap(source[begin...].range(of: "\n}")).upperBound
        var body = String(source[begin ..< end])
        // For the test-only comparison, extract just the generic loop. The
        // specialized production kernel is tested separately, unmodified.
        let branch = try XCTUnwrap(body.range(of: "        if (TiledLinear) {"))
        let fallback = try XCTUnwrap(body[branch.upperBound...].range(of: "        } else {\n"))
        let tail = try XCTUnwrap(body[fallback.upperBound...].range(of: "\n        }\n        if (!useSplits)"))
        let suffix = try XCTUnwrap(body[tail.lowerBound...].range(of: "\n        if (!useSplits)"))
        let loop = body[fallback.upperBound ..< tail.lowerBound].split(separator: "\n").map { $0.dropFirst(4) }
        body.replaceSubrange(branch.lowerBound ..< suffix.lowerBound, with: loop.joined(separator: "\n"))
        let params = (0 ..< 8).map { "device const uchar* page\($0)" }
        let bindings = params.enumerated().map { "\($1) [[buffer(\($0 + 1))]]" }
        let inputs = (0 ..< 8).map { "page\($0)" }.joined(separator: ", ")
        let selection = (1 ..< 8).map { "case \($0)u: page = page\($0); break;" }.joined(separator: "\n")

        func replace(_ old: String, _ new: String, in text: inout String, count: Int = 1) throws {
            guard text.components(separatedBy: old).count == count + 1 else {
                throw Metal4Error.invalidInput("Attention layout changed. Recheck the page probe.")
            }
            text = text.replacingOccurrences(of: old, with: new)
        }
        // Separate the cost of page selection from the cost of dynamic
        // rotating-cache addressing. Keep the same split and accumulation.
        var direct = entry
        try replace(name, "vocello_check_direct_linear", in: &direct)
        try replace("p.kvCapacity, p.kvKeep, p.kvWindow,", "p.kvCapacity, 0u, 0u,", in: &direct)
        var bounded = direct
        try replace("vocello_check_direct_linear", "vocello_check_bounded_linear", in: &bounded)
        try replace("sdpa_coop8_body<false>", "check_bounded_split", in: &bounded)
        var capped = body
        try replace("sdpa_coop8_body", "check_bounded_split", in: &capped)
        try replace("sdpa_coop8_body", "check_page_split", in: &body)
        try replace("device const void* kSlice,\n    device const void* vSlice,", params.joined(separator: ", ") + ",", in: &body)
        let original = """
        for (uint idx = startIdx; idx < endIdx; ++idx) {
                    uint slot = sdpa_logical_slot(idx, kEnd, kvKeep, kvWindow, rotating);
                    if (slot < kvCapacity) {
        """
        let paged = """
        for (uint pos = startIdx; pos < endIdx;) {
            device const uchar* page = page0;
            switch (pos >> 9) {
                \(selection)
                default: break;
            }
            device const void* kSlice = page;
            device const void* vSlice = page + 512u * kvStride * (kvIsFP32 ? 4u : 2u);
            const uint stop = min(endIdx, (pos | 511u) + 1u);
            for (; pos < stop; ++pos) {
                uint slot = pos & 511u;
        """
        let linear = "for (uint slot = startIdx; slot < min(endIdx, kvCapacity); ++slot) { {"
        try replace(original, linear, in: &capped, count: 2)
        try replace(original, paged, in: &body, count: 2)
        try replace(name, "vocello_check_linear_pages", in: &entry)
        try replace("p.kvCapacity, p.kvKeep, p.kvWindow,", "p.kvCapacity, 0u, 0u,", in: &entry)
        try replace("sdpa_coop8_body<false>", "check_page_split", in: &entry)
        try replace("kCacheRaw, vCacheRaw,", inputs + ",", in: &entry)
        try replace("[[buffer(3)]]", "[[buffer(9)]]", in: &entry)
        try replace("[[buffer(4)]]", "[[buffer(10)]]", in: &entry)
        let kv = "device const void* kCacheRaw [[buffer(1)]],\n    device const void* vCacheRaw [[buffer(2)]],"
        try replace(kv, bindings.joined(separator: ", ") + ",", in: &entry)
        return [body, entry, direct, capped, bounded].joined(separator: "\n")
    }


    func testPageGrowthRollsBackBeforeAnySuffixWrite() throws {
        let runtime = try TestMetal4Runtime.make()
        let data = try attentionBuffers(runtime, keys: 2_048, width: 128, fp32: false, wrapped: false)
        var history = HistoryPages(strideBytes: 2_048)
        func allocate(_ size: Int) throws -> any MTLBuffer {
            try runtime.makeSharedBuffer(byteCount: size)
        }
        try history.append(to: 511, k: data[1], v: data[2], runtime: runtime, allocate: allocate)
        let original = try XCTUnwrap(history.buffers.first)
        // Initialize the unused tail and compare the complete two planes.
        for index in [511, 1_023] {
            _ = unsafe memset(original.contents().advanced(by: index * 2_048), 0xD2, 2_048)
        }
        let saved = unsafe Data(bytes: original.contents(), count: original.length)
        XCTAssertThrowsError(try history.append(to: 512, k: original, v: data[2], runtime: runtime, allocate: allocate))
        XCTAssertThrowsError(try history.append(to: 512, k: data[1], v: original, runtime: runtime, allocate: allocate))
        var allocations = 0
        XCTAssertThrowsError(try history.append(to: 1_600, k: data[1], v: data[2], runtime: runtime) { size in
            allocations += 1
            if allocations == 2 { throw CancellationError() }
            return try allocate(size)
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(allocations, 2)
        XCTAssertThrowsError(try history.append(to: 513, k: data[1], v: data[2], runtime: runtime) { _ in original })
        XCTAssertThrowsError(try history.append(to: 513, k: data[1], v: data[2], runtime: runtime) { _ in
            try allocate(4_096)
        })
        for n in [-1, 510, 2_049, 4_097] {
            XCTAssertThrowsError(try history.append(to: n, k: data[1], v: data[2], runtime: runtime, allocate: allocate))
        }
        XCTAssertEqual(history.rows, 511)
        XCTAssertEqual(history.buffers.count, 1)
        XCTAssertTrue(history.buffers.first === original)
        let after = unsafe Data(bytes: original.contents(), count: original.length)
        XCTAssertTrue(saved == after)
        try history.append(to: 1_600, k: data[1], v: data[2], runtime: runtime, allocate: allocate)
        XCTAssertEqual(history.buffers.count, 4)
        XCTAssertEqual(history.rows, 1_600)
        XCTAssertTrue(history.buffers.first === original)
    }

    func testLinearHalfDecodePreservesEveryRowAcrossSplitAndTileBoundaries() throws {
        // Also compile the comparison kernels here so the synthetic suite
        // catches source-template drift before the installed benchmark.
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal", Self.pageKernel)
        let data = try attentionBuffers(runtime, keys: 4_096, width: 128, fp32: false, wrapped: false)
        for n in Array(1...8) + [36, 63, 64, 65, 511, 512, 513, 1_023, 1_024, 1_025, 1_504, 2_049, 4_096] {
            let params = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerSDPAParams(
                seqLen: 1, numQHeads: 16, numKVHeads: 8, headDim: 128, posOffset: UInt32(n - 1),
                kvCapacity: 4_096, kvKeep: 0, kvWindow: 0, scale: 1 / sqrt(Float(128)), kvIsFP32: 0
            ))
            let fields = [data[0], data[1], data[2], data[3], params]
            let a = try Pass(runtime, "vocello_talker_gqa_sdpa_decode_f32", fields, width: 16)
            let b = try Pass(runtime, "vocello_talker_gqa_sdpa_linear_fp16", fields, width: 16)
            try TestMetal4Runtime.compare(runtime, label: "linear_history_k\(n)", arms: [
                Arm(name: "general", passes: [a], outputs: [data[3]]),
                Arm(name: "tiled", passes: [b], outputs: [data[3]]),
            ], repeats: 1, pairs: 0)
        }
    }

    func testPhase0MicrobenchPagedHistory() throws {
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal", Self.pageKernel)
        for fp32 in [false, true] {
            let data = try attentionBuffers(runtime, keys: 4_096, width: 128, fp32: fp32, wrapped: false)
            var history = HistoryPages(strideBytes: fp32 ? 4_096 : 2_048)
            for n in [1, 36, 63, 64, 65, 128, 200, 256, 511, 512, 513, 1_023, 1_024, 1_025, 2_048, 2_049, 4_096] {
                let original = history.buffers.map(ObjectIdentifier.init)
                try history.append(to: n, k: data[1], v: data[2], runtime: runtime) { size in
                    try runtime.makeSharedBuffer(byteCount: size)
                }
                XCTAssertEqual(history.buffers.prefix(original.count).map(ObjectIdentifier.init), original)
                XCTAssertEqual(history.buffers.count, (n + 511) / 512)
                let params = Metal4TalkerEngine.TalkerSDPAParams(
                    seqLen: 1, numQHeads: 16, numKVHeads: 8, headDim: 128, posOffset: UInt32(n - 1),
                    kvCapacity: UInt32(n), kvKeep: 0, kvWindow: 0, scale: 1 / sqrt(Float(128)), kvIsFP32: fp32 ? 1 : 0
                )
                let p = try runtime.makeConstantBuffer(params)
                let first = try XCTUnwrap(history.buffers.first)
                let pages = history.buffers + Array(repeating: first, count: 8 - history.buffers.count)
                let fields = [data[0], data[1], data[2], data[3], p]
                let base = try Pass(runtime, "vocello_talker_gqa_sdpa_decode_f32", fields, width: 16)
                let direct = try Pass(runtime, "vocello_check_direct_linear", fields, width: 16)
                let bounded = try Pass(runtime, "vocello_check_bounded_linear", fields, width: 16)
                let page = try Pass(runtime, "vocello_check_linear_pages", [data[0]] + pages + [data[3], p], width: 16)
                let current = Arm(name: "linear", passes: [base], outputs: [data[3]])
                let constant = Arm(name: "direct", passes: [direct], outputs: [data[3]])
                let clamped = Arm(name: "bounded", passes: [bounded], outputs: [data[3]])
                let paged = Arm(name: "pages", passes: [page], outputs: [data[3]])
                // Each comparison gets its own alternating orders and poisoned outputs.
                var comparisons = [(current, constant), (current, clamped), (constant, clamped), (clamped, paged)]
                if !fp32 {
                    let candidate = try Pass(runtime, "vocello_talker_gqa_sdpa_linear_fp16", fields, width: 16)
                    comparisons.append((current, Arm(name: "tiled", passes: [candidate], outputs: [data[3]])))
                }
                for (a, b) in comparisons {
                    try TestMetal4Runtime.compare(
                        runtime, label: "pages_k\(n)_fp32\(fp32)_\(a.name)_\(b.name)",
                        arms: [a, b], repeats: 16, pairs: 3
                    )
                }
            }
        }
    }

    /// Compare the candidate inside all 28 installed layers. Interleave two
    /// independent histories at the exact same positions. No timed growth.
    func testPhase0MicrobenchInstalledLinearHistory() throws {
        try compareInstalledLinearHistory(forced: false)
    }

    /// Exercise the exact tiled shader even on a family that does not select
    /// it in production. This test library is valid only for linear FP16 B=1.
    func testPhase0MicrobenchForcedLinearHistory() throws {
        try compareInstalledLinearHistory(forced: true)
    }

    private static func forceLinearKernel(in source: String) throws -> String {
        let linear = "vocello_talker_gqa_sdpa_linear_fp16"
        let general = "vocello_talker_gqa_sdpa_decode_f32"
        let candidate = try TestMetal4Runtime.kernel(linear, in: source)
        let baseline = try TestMetal4Runtime.kernel(general, in: source)
        return source.replacingOccurrences(of: candidate, with: "")
            .replacingOccurrences(of: baseline, with: candidate.replacingOccurrences(of: linear, with: general))
    }

    private func compareInstalledLinearHistory(forced: Bool) throws {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models")
            .appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/model.safetensors")
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw XCTSkip("Installed CustomVoice unavailable.") }
        let runtimes = try [false, true].map { candidate in
            try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") { source in
                if candidate { return forced ? try Self.forceLinearKernel(in: source) : source }
                let name = "vocello_talker_gqa_sdpa_linear_fp16"
                let variant = try TestMetal4Runtime.kernel(name, in: source)
                return source.replacingOccurrences(of: variant, with: "")
            }
        }
        let engines = try runtimes.map { try Metal4TalkerEngine(weightsURL: url, runtime: $0, kvCachePrecision: .fp16) }
        XCTAssertTrue(engines[0].decodeAttentionPipeline(for: .linear) === engines[0].gqaSDPADecodePipe)
        let rotating = Metal4TalkerEngine.KVCacheMode.rotating(keep: 4, window: 32)
        XCTAssertTrue(engines[1].decodeAttentionPipeline(for: rotating) === engines[1].gqaSDPADecodePipe)
        let usesTiled = engines[1].decodeAttentionPipeline(for: .linear) !== engines[1].gqaSDPADecodePipe
        XCTAssertEqual(usesTiled, !forced && runtimes[1].capabilities.supportsApple10)
        guard forced || usesTiled else { return }
        let pipe = engines[1].decodeAttentionPipeline(for: .linear)
        guard pipe.threadExecutionWidth == 32, pipe.maxTotalThreadsPerThreadgroup >= 256 else {
            return XCTFail("Linear attention requires eight 32-lane groups.")
        }
        for engine in engines {
            let cfg = engine.configuration
            guard cfg.numLayers == 28, cfg.hiddenSize == 2_048, cfg.numQHeads == 16,
                  cfg.numKVHeads == 8, cfg.headDim == 128, cfg.kvCachePrecision == .fp16 else {
                throw Metal4Error.invalidInput("Unexpected installed history shape.")
            }
        }
        let inputs = try engines[0].embedTextProjected(tokenIDs: (0 ..< 1_600).map { Int32(($0 * 103) % 14_111) })
        try verifyLinearAttentionDispatch(engines[0], input: Array(inputs.prefix(2_048)), weights: url, forced: forced)
        let record = forced ? "FORCED_HISTORY_PAIR" : "HISTORY_PAIR"
        for length in [36, 128, 224, 480, 736, 992, 1_504] {
            let prefix = Array(inputs.prefix(length * 2_048))
            for engine in engines {
                engine.resetState()
                _ = try engine.talkerForward(inputEmbeddings: prefix, seqLen: length)
            }
            let capacity = engines.map(\.allocatedKVCapacity)
            XCTAssertEqual(capacity[0], capacity[1])
            guard capacity[0] >= length + 26 else { return XCTFail("Trial crosses a growth boundary") }
            for round in 0 ..< 26 {
                let offset = (length + round) * 2_048
                let input = Array(inputs[offset ..< offset + 2_048])
                var reference: [UInt32]?
                for i in round.isMultiple(of: 2) ? [0, 1] : [1, 0] {
                    guard ProcessInfo.processInfo.thermalState == .nominal else {
                        throw Metal4Error.invalidInput("Thermal change during the history trial.")
                    }
                    let profile = Metal4SubmissionProfile(
                        originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: false
                    )
                    let start = Metal4SubmissionProfile.now()
                    let (logits, hidden) = try runtimes[i].observingBuffers(nil, timing: profile) {
                        try engines[i].talkerForward(inputEmbeddings: input, seqLen: 1)
                    }
                    let wall = (Metal4SubmissionProfile.now() - start) * 1_000
                    let samples = profile.snapshot().submissions
                    guard samples.count == 1 else { return XCTFail("Expected one Talker submission") }
                    let gpu = try XCTUnwrap(samples[0].gpuEndMS) - XCTUnwrap(samples[0].gpuStartMS)
                    XCTAssertTrue(gpu.isFinite && gpu > 0)
                    XCTAssertEqual(engines[i].currentPositionOffset, length + round + 1)
                    XCTAssertEqual(engines[i].allocatedKVCapacity, capacity[i])
                    guard logits.allSatisfy(\.isFinite), hidden.allSatisfy(\.isFinite) else {
                        return XCTFail("Nonfinite output in linear history comparison.")
                    }
                    let bits = (logits + hidden).map(\.bitPattern)
                    if let reference {
                        XCTAssertTrue(bits == reference)
                    } else {
                        reference = bits
                    }
                    TestMetal4Runtime.writeRecord(
                        "[\(record)] prefix=\(length) round=\(round) tiled=\(i) gpu=\(gpu) wall=\(wall)"
                    )
                }
            }
        }
    }

    // Run a separate test-only library with the specialized output replaced.
    // This verifies the actual encoder binding, independently of the selector.
    private func verifyLinearAttentionDispatch(
        _ fallback: Metal4TalkerEngine, input: [Float], weights: URL, forced: Bool
    ) throws {
        let runtime = try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") { source in
            let kernel = try TestMetal4Runtime.kernel("vocello_talker_gqa_sdpa_linear_fp16", in: source)
            let start = try XCTUnwrap(kernel.firstIndex(of: "{"))
            let marker = String(kernel[...start]) + """

                if (tgid.x < 16u && tgid.y == 0u && sgid == 0u) {
                    for (uint i = 0; i < 4u; ++i) out[tgid.x * 128u + lane * 4u + i] = 0.0f;
                }
            }
            """
            let modified = source.replacingOccurrences(of: kernel, with: marker)
            return forced ? try Self.forceLinearKernel(in: modified) : modified
        }
        let marked = try Metal4TalkerEngine(weightsURL: weights, runtime: runtime, kvCachePrecision: .fp16)
        let modes: [Metal4TalkerEngine.KVCacheMode] = forced ? [.linear] : [.linear, .rotating(keep: 4, window: 32)]
        for mode in modes {
            fallback.resetState()
            marked.resetState()
            let control = try fallback.talkerForward(inputEmbeddings: input, seqLen: 1, cacheMode: mode)
            let result = try marked.talkerForward(inputEmbeddings: input, seqLen: 1, cacheMode: mode)
            let equal = result.lastHidden.map(\.bitPattern) == control.lastHidden.map(\.bitPattern)
            XCTAssertEqual(equal, mode != .linear)
        }
        fallback.resetState()
    }

    func testPhase0MicrobenchTwoQueryHeads() throws {
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal") { _ in Self.pairedAttention }
        for keys in [64, 65, 127, 128, 256, 513, 1_024, 2_048, 4_096] {
            for fp32 in [false, true] {
                for wrapped in [false, true] {
                    try autoreleasepool {
                        let data = try attentionBuffers(runtime, keys: keys, width: 128, fp32: fp32, wrapped: wrapped)
                        let single = try Pass(runtime, "vocello_talker_gqa_sdpa_decode_f32", data, width: 16)
                        let pair = try Pass(runtime, "vocello_check_two_query_heads", data, width: 8)
                        let label = "gqa_k\(keys)_fp32\(fp32)_ring\(wrapped)"
                        try TestMetal4Runtime.compare(runtime, label: label, arms: [
                            Arm(name: "oneQuery", passes: [single], outputs: [data[3]]),
                            Arm(name: "twoQuery", passes: [pair], outputs: [data[3]]),
                        ], repeats: keys < 512 ? 64 : 8, pairs: 3)
                    }
                }
            }
        }
    }

    private static func packedColumns(q8: Bool, count: Int) -> String {
        """
        kernel void vocello_check_packed_q\(q8 ? 8 : 4)_\(count)(
            device const float* x [[buffer(0)]],
            device const uint32_t* packedW [[buffer(1)]],
            device const bfloat* scales [[buffer(2)]],
            device const bfloat* biases [[buffer(3)]],
            device const void* addBias [[buffer(4)]],
            device float* result [[buffer(5)]],
            device const float* residual [[buffer(6)]],
            constant TalkerLinearParams& p [[buffer(7)]],
            uint2 group [[threadgroup_position_in_grid]],
            uint subgroup [[simdgroup_index_in_threadgroup]],
            uint lane [[thread_index_in_simdgroup]]
        ) {
            constexpr uint columns = \(count)u;
            constexpr bool q8 = \(q8 ? "true" : "false");
            uint first = (group.x * 8u + subgroup) * columns;
            if (first >= p.outFeatures || group.y >= p.rows || p.groupSize != 64u) return;
            const uint groups = p.inFeatures / 64u;
            const uint blocks = p.inFeatures / (q8 ? 16u : 32u);
            device const float4* row = (device const float4*)(x + uint64_t(group.y) * p.inFeatures);
            device const packed_uint4* words = (device const packed_uint4*)packedW;
            float sums[columns] = {};
            for (uint blk = lane; blk < blocks; blk += 32u) {
                uint4 weights[columns];
                uint indices[columns];
                float partial[columns] = {};
                #pragma unroll
                for (uint c = 0; c < columns; ++c) {
                    uint output = min(first + c, p.outFeatures - 1u);
                    indices[c] = output * groups + (blk >> (q8 ? 2u : 1u));
                    weights[c] = uint4(words[uint64_t(output) * blocks + blk]);
                }
                float xSum = 0.0f;
                #pragma unroll
                for (uint u = 0; u < 4; ++u) {
                    if (q8) {
                        float4 x0 = row[blk * 4u + u];
                        xSum += (x0.x + x0.y) + (x0.z + x0.w);
                        #pragma unroll
                        for (uint c = 0; c < columns; ++c) {
                            partial[c] += dot(x0, unpack_q8_word(weights[c][u]));
                        }
                    } else {
                        float4 x0 = row[blk * 8u + u * 2u];
                        float4 x1 = row[blk * 8u + u * 2u + 1u];
                        float4 both = x0 + x1;
                        xSum += (both.x + both.y) + (both.z + both.w);
                        #pragma unroll
                        for (uint c = 0; c < columns; ++c) {
                            float4 q0, q1;
                            unpack_q4_word(weights[c][u], q0, q1);
                            partial[c] += dot(x0, q0) + dot(x1, q1);
                        }
                    }
                }
                #pragma unroll
                for (uint c = 0; c < columns; ++c) {
                    sums[c] += partial[c] * float(scales[indices[c]]) + xSum * float(biases[indices[c]]);
                }
            }
            #pragma unroll
            for (uint c = 0; c < columns; ++c) {
                float total = simd_sum(sums[c]);
                uint output = first + c;
                if (lane == 0u && output < p.outFeatures) {
                    total += load_bias_val(addBias, output, p.flags);
                    if (p.flags & 4u) total = talker_silu(total);
                    uint64_t j = uint64_t(group.y) * p.outFeatures + output;
                    if (p.flags & 8u) total += residual[j];
                    result[j] = total;
                }
            }
        }
        """
    }

    func testPhase0MicrobenchPackedGroup64() throws {
        let options = [1, 2, 4]
        let runtime = try TestMetal4Runtime.addingKernels(to: "TalkerKernels.metal") { _ in
            [false, true].flatMap { bits in options.map { Self.packedColumns(q8: bits, count: $0) } }.joined(separator: "\n")
        }
        // Talker attention output, MLP down, vocabulary, CP input,
        // attention output and down. Odd widths exercise the final partial group.
        for (width, columns, q8) in [
            (2_048, 2_048, true), (6_144, 2_048, false), (2_048, 3_072, false),
            (2_048, 1_024, false), (3_072, 1_024, false), (1_024, 2_048, false),
            (2_048, 1_013, true), (1_024, 1_023, false),
        ] {
            try autoreleasepool {
                let edge = !columns.isMultiple(of: 32)
                let matrix = try packedMatrix(runtime, width: width, columns: columns, q8: q8, seed: 512)
                let x = try runtime.makeSharedBuffer(copying: (0 ..< width).map { Float(($0 * 101) % 443 - 203) / 64 })
                let bias = try runtime.makeSharedBuffer(copying: (0 ..< columns).map { Float($0 % 5) / 128 })
                let residual = try runtime.makeSharedBuffer(copying: (0 ..< columns).map { Float($0 % 11) / 128 })
                let y = try runtime.makeSharedBuffer(byteCount: columns * 4)
                let params = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerLinearParams(
                    rows: 1, inFeatures: UInt32(width), outFeatures: UInt32(columns), groupSize: 64, flags: edge ? 13 : 8
                ))
                let fields: [any MTLBuffer] = [x] + matrix + [bias, y, residual, params]
                let kind = q8 ? "q8" : "q4"
                let base = try Pass(runtime, "vocello_talker_\(kind)_gemv_f32", fields, width: (columns + 15) / 16)
                var arms = [Arm(name: "default", passes: [base], outputs: [y])]
                for count in options {
                    let name = "vocello_check_packed_\(kind)_\(count)"
                    let pass = try Pass(runtime, name, fields, width: (columns - 1) / (count * 8) + 1)
                    arms.append(.init(name: "cols\(count)", passes: [pass], outputs: [y]))
                }
                try TestMetal4Runtime.compare(
                    runtime, label: "packed_\(kind)_\(width)x\(columns)", arms: arms,
                    repeats: edge ? 1 : 32, pairs: edge ? 1 : 5
                )
            }
        }
    }

    func testLinearDispatchUsesOnlyTheExpectedFinalGroupAndHandlesMissingVariant() throws {
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }
        for missing in [false, true] {
            let runtime = try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") { source in
                // Tag every written row with both the actual precision and tile size.
                let start = try XCTUnwrap(source.range(of: "inline void talker_quantized_gemm(")).upperBound
                let store = try XCTUnwrap(source[start...].range(of: "y[outIdx] = val;"))
                var marked = source
                marked.replaceSubrange(store, with: "y[outIdx] = float((Q8 ? 800u : 400u) + R);")
                if missing {
                    marked = marked.replacingOccurrences(of: "vocello_talker_q4_gemm_tiled_f32_last16", with: "missing_last16")
                }
                return marked
            }
            let engine = try Metal4TalkerEngine(
                weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
            )
            let size = 1_024
            let matrix = try packedMatrix(runtime, width: size, columns: size, q8: true, seed: 709)
            let (w, s, b) = (matrix[0].gpuAddress, matrix[1].gpuAddress, matrix[2].gpuAddress)
            for q8 in [false, true] {
                let weights = Metal4TalkerEngine.LinearWeights(
                    encoding: q8 ? .q8(weightAddr: w, scalesAddr: s, biasesAddr: b, groupSize: 64)
                        : .q4(weightAddr: w, scalesAddr: s, biasesAddr: b, groupSize: 64),
                    addBiasAddr: 0, addBiasIsBF16: false, inFeatures: size, outFeatures: size
                )
                for rows in [33, 41, 49] {
                    let count = size * rows
                    let x = try runtime.makeSharedBuffer(copying: [Float](repeating: 1, count: count))
                    let y = try runtime.makeSharedBuffer(copying: [Float](repeating: -1, count: count))
                    let params = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerLinearParams(
                        rows: UInt32(rows), inFeatures: UInt32(size), outFeatures: UInt32(size), groupSize: 64, flags: 0
                    ))
                    try runtime.submitAndWait(temporaryBuffers: matrix + [x, y, params]) { encoder, args in
                        engine.encodeLinear(encoder, args, inBuf: x, w: weights, outBuf: y, rows: rows, paramAddr: params.gpuAddress)
                    }
                    let enabled = runtime.capabilities.supportsApple10 && (q8 || !missing)
                    let height = enabled && rows < 49 ? (rows == 33 ? 8 : 16) : 32
                    let ptr = unsafe y.contents().bindMemory(to: Float.self, capacity: count)
                    let values = unsafe Array(UnsafeBufferPointer(start: ptr, count: count))
                    let base = q8 ? 800 : 400
                    XCTAssertTrue(values.prefix(32 * size).allSatisfy { $0 == Float(base + 32) })
                    XCTAssertTrue(values.dropFirst(32 * size).allSatisfy { $0 == Float(base + height) })
                }
            }
        }
    }

    func testLinearBindingsKeepOptionalInputsDisjoint() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        )
        let output = try runtime.makeSharedBuffer(byteCount: 256)
        let skip = try runtime.makeSharedBuffer(byteCount: 256)
        // Capture the actual argument slots. No dispatch uses these synthetic weight addresses.
        let layouts: [(Metal4TalkerEngine.LinearEncoding, [UInt64])] = [
            (.q4(weightAddr: 2, scalesAddr: 3, biasesAddr: 4, groupSize: 64), [1, 2, 3, 4]),
            (.q8(weightAddr: 2, scalesAddr: 3, biasesAddr: 4, groupSize: 64), [1, 2, 3, 4]),
            (.dense(weightAddr: 2, isF32: false), [1, 2])
        ]
        for (encoding, prefix) in layouts {
            for bias in [UInt64(0), 5] {
                let w = Metal4TalkerEngine.LinearWeights(
                    encoding: encoding, addBiasAddr: bias, addBiasIsBF16: false, inFeatures: 64, outFeatures: 64
                )
                for enabled in [false, true] {
                    var slots = [UInt64](repeating: 0, count: prefix.count + 4)
                    engine.bindLinear(inAddr: 1, w: w, outBuf: output, resBuf: enabled ? skip : nil, paramAddr: 6) {
                        slots[$1] = $0
                    }
                    XCTAssertEqual(Array(slots.prefix(prefix.count)), prefix)
                    XCTAssertFalse(slots.contains(0))
                    XCTAssertEqual(Set(slots).count, slots.count)
                    if bias != 0 { XCTAssertEqual(slots[prefix.count], bias) }
                    XCTAssertEqual(slots[prefix.count + 1], output.gpuAddress)
                    if enabled { XCTAssertEqual(slots[prefix.count + 2], skip.gpuAddress) }
                    XCTAssertEqual(slots.last, 6)
                }
            }
        }
    }

    func testFallbackSwiGLUReplacesOnlyActiveGateValues() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        )
        let active: [Float] = [-3, -0.25, 0, 0.5, 2]
        let input = active + [Float](repeating: 17, count: 256 - active.count)
        let factors = input.indices.map { Float($0 - 3) + 0.5 }
        let gate = try runtime.makeSharedBuffer(copying: input)
        let up = try runtime.makeSharedBuffer(copying: factors)
        let count = try runtime.makeConstantBuffer(UInt32(active.count))
        try runtime.submitAndWait(temporaryBuffers: [gate, up, count]) { encoder, args in
            engine.encodeSwiGLU(
                encoder, args, gate: gate, up: up, count: active.count, countAddr: count.gpuAddress
            )
        }
        func read(_ buffer: any MTLBuffer) -> [Float] {
            let ptr = unsafe buffer.contents().bindMemory(to: Float.self, capacity: input.count)
            return unsafe Array(UnsafeBufferPointer(start: ptr, count: input.count))
        }
        let result = read(gate)
        for i in active.indices {
            let expected = active[i] / (1 + exp(-active[i])) * factors[i]
            XCTAssertEqual(result[i], expected, accuracy: 1e-6)
        }
        XCTAssertEqual(result.dropFirst(active.count), input.dropFirst(active.count))
        XCTAssertEqual(read(up), factors)
    }

    func testProductionPromptTailsPreserveSeparateResidualAndFallback() throws {
        typealias Tails = Metal4TalkerEngine.PromptTails
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        )
        let width = 1_024, columns = 1_029
        for kind in ["q4", "q8"] {
            let full = try runtime.pipeline(named: "vocello_talker_\(kind)_gemm_tiled_f32")
            let tails = try XCTUnwrap(Tails.load(kind, pipeline: runtime.pipeline(named:)))
            XCTAssertNil(try Tails.load(kind) { name in
                if name.hasSuffix("_last8") { return tails.last8 }
                throw Metal4Error.missingShaderFunction(name)
            })
            XCTAssertThrowsError(try Tails.load(kind) { _ in throw CancellationError() }) {
                XCTAssertTrue($0 is CancellationError)
            }
            for n in [4, 17, 31, 32, 49, 128, 212, 273, 288, 289, 300] {
                XCTAssertNil(tails.finalGroup(rows: n, width: width, columns: columns))
            }
            XCTAssertNil(tails.finalGroup(rows: 8, width: 512, columns: columns))
            XCTAssertNil(tails.finalGroup(rows: 9, width: width, columns: 512))
            let matrix = try packedMatrix(runtime, width: width, columns: columns, q8: kind == "q8", seed: 713)
            let (w, s, b) = (matrix[0].gpuAddress, matrix[1].gpuAddress, matrix[2].gpuAddress)
            let weights = Metal4TalkerEngine.LinearWeights(
                encoding: kind == "q8" ? .q8(weightAddr: w, scalesAddr: s, biasesAddr: b, groupSize: 64)
                    : .q4(weightAddr: w, scalesAddr: s, biasesAddr: b, groupSize: 64),
                addBiasAddr: 0, addBiasIsBF16: false, inFeatures: width, outFeatures: columns
            )
            for rows in [5, 9, 32, 33, 40, 41, 48, 49, 100, 129, 200, 263, 272, 273, 289] {
                let active = tails.finalGroup(rows: rows, width: width, columns: columns)
                if [5, 33, 40, 100, 129, 200, 263].contains(rows) {
                    XCTAssertTrue(active === tails.last8)
                } else if [9, 41, 48, 272].contains(rows) {
                    XCTAssertTrue(active === tails.last16)
                } else {
                    XCTAssertNil(active)
                }
                let x = try runtime.makeSharedBuffer(copying: (0..<(width * rows)).map { Float($0 % 199 - 107) / 64 })
                let count = columns * rows
                let values = (0..<count).map { Float($0 % 13 - 6) / 128 }
                let residual = try runtime.makeSharedBuffer(copying: values)
                let bias = try runtime.makeConstantBuffer(Float.zero)
                func run(production: Bool) throws -> [Float] {
                    let y = try runtime.makeSharedBuffer(copying: [Float](repeating: .nan, count: count))
                    let params = try runtime.makeConstantBuffer(engine.makeLinearParams(
                        rows: rows, w: weights, addResidual: production
                    ))
                    let fields: [any MTLBuffer] = [x] + matrix + [bias, y, residual, params]
                    try runtime.submitAndWait(temporaryBuffers: fields) { encoder, args in
                        if production {
                            engine.encodeLinear(
                                encoder, args, inBuf: x, w: weights, outBuf: y, resBuf: residual,
                                rows: rows, paramAddr: params.gpuAddress
                            )
                        } else {
                            // Force full tiles with residual addition disabled. Add the skip on CPU below.
                            for (slot, buffer) in fields.enumerated() { args.setAddress(buffer.gpuAddress, index: slot) }
                            Metal4TalkerEngine.encodeQuantizedTiles(
                                encoder, args, full, nil, width: width, columns: columns, rows: rows
                            )
                        }
                    }
                    let ptr = unsafe y.contents().bindMemory(to: Float.self, capacity: count)
                    return unsafe Array(UnsafeBufferPointer(start: ptr, count: count))
                }
                let base = try run(production: false)
                let result = try run(production: true)
                let skip = unsafe residual.contents().bindMemory(to: Float.self, capacity: count)
                let remaining = unsafe Array(UnsafeBufferPointer(start: skip, count: count))
                XCTAssertTrue(remaining == values)
                XCTAssertNil(result.indices.first {
                    !result[$0].isFinite || result[$0].bitPattern != (base[$0] + values[$0]).bitPattern
                }, "\(kind) \(rows) rows")
            }
        }
    }

    func testPhase0MicrobenchPromptTail() throws {
        let runtime = try TestMetal4Runtime.make()
        for (width, columns, q8) in [(2_048, 2_048, true), (6_144, 2_048, false), (1_024, 1_013, false)] {
            let matrix = try packedMatrix(runtime, width: width, columns: columns, q8: q8, seed: 717)
            let kind = q8 ? "q8" : "q4"
            let name = "vocello_talker_\(kind)_gemm_tiled_f32"
            let edge = !columns.isMultiple(of: 32)
            let bias = try runtime.makeSharedBuffer(copying: (0..<columns).map { Float($0 % 5) / 128 })
            // Includes all nine first-frame shapes observed in the 29-request
            // matrix, plus boundaries on either side of each proposed cut.
            for rows in [5, 8, 9, 16, 17, 31, 32, 33, 36, 37, 40, 41, 48, 49, 64, 65, 80, 97, 99, 100, 200, 212, 257, 263] {
                try autoreleasepool {
                    let x = try runtime.makeSharedBuffer(copying: (0..<(width * rows)).map { Float(($0 * 67) % 331 - 163) / 64 })
                    let residual = try runtime.makeSharedBuffer(copying: (0..<(columns * rows)).map { Float($0 % 11) / 128 })
                    let y = try runtime.makeSharedBuffer(byteCount: columns * rows * 4)
                    let params = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerLinearParams(
                        rows: UInt32(rows), inFeatures: UInt32(width), outFeatures: UInt32(columns),
                        groupSize: 64, flags: edge ? 13 : 8
                    ))
                    let fields: [any MTLBuffer] = [x] + matrix + [bias, y, residual, params]
                    let remaining = rows % 32
                    let full = try Pass(runtime, name, fields, width: (columns + 31) / 32,
                                        rows: (rows + 31) / 32, threads: 128)
                    var arms = [Arm(name: "full", passes: [full], outputs: [y])]
                    if (1 ... 16).contains(remaining) {
                        let groups = (columns + 31) / 32
                        var passes: [Pass] = []
                        if rows >= 32 {
                            passes.append(try Pass(runtime, name, fields, width: groups, rows: rows / 32, threads: 128))
                        }
                        let last = name + (remaining <= 8 ? "_last8" : "_last16")
                        // Disjoint output rows. Preserve the barrier at the beginning of each repeat.
                        passes.append(try Pass(runtime, last, fields, width: groups, threads: 128,
                                               barrierBefore: passes.isEmpty))
                        arms.append(Arm(name: "split", passes: passes, outputs: [y]))
                    }
                    try TestMetal4Runtime.compare(
                        runtime, label: "tile_split_\(kind)_\(width)x\(columns)_\(rows)", arms: arms,
                        repeats: edge || arms.count == 1 ? 1 : max(2, 16 / ((rows + 31) / 32)),
                        pairs: arms.count == 1 ? 0 : (edge ? 1 : 5)
                    )
                }
            }
        }
    }

    // MARK: - Synthetic Fixture A (1.7B-Style Hybrid Q8/Q4 + MTP + BF16)

    func testSyntheticTalkerWithMTPMatchesMLXCPUGoldenAndAQ04() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let engF32 = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let engF16 = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp16
        )

        XCTAssertEqual(engF32.configuration.hiddenSize, 64)
        XCTAssertEqual(engF32.configuration.numLayers, 2)
        XCTAssertEqual(engF32.configuration.cpHiddenSize, 32)
        XCTAssertEqual(engF32.configuration.cpNumLayers, 2)
        XCTAssertEqual(engF32.configuration.numCodeGroups, 4)
        XCTAssertTrue(engF32.configuration.hasMTPProjection)

        let raw = try engF32.embedTextRaw(tokenIDs: Self.textIDs)
        XCTAssertEqual(raw.count, 8 * 64)
        XCTAssertTrue(raw.allSatisfy(\.isFinite))

        let proj = try engF32.embedTextProjected(tokenIDs: Self.textIDs)
        let expectedProj: [(Int, Float)] = [
            (0, -0.11320605), (17, 0.19598114), (255, -0.10525236), (511, 0.03223121),
        ]
        for (idx, exp) in expectedProj {
            XCTAssertEqual(proj[idx], exp, accuracy: 1e-4, "TextProj mismatch at \(idx)")
        }

        let codecEmbs = try engF32.embedCodec(tokenIDs: Self.codecIDs)
        for n in [0, 1, 3, 8] {
            let role = Array(Self.textIDs.prefix(n))
            let expected = try engF32.embedTextProjected(tokenIDs: role)
            let profile = Metal4SubmissionProfile(originUptime: Metal4SubmissionProfile.now(), sampleFrames: false)
            let paired = try runtime.observingBuffers(nil, timing: profile) {
                try engF32.projectPrefix(tokenIDs: role, codecIDs: Self.codecIDs)
            }
            XCTAssertEqual(paired.text.map(\.bitPattern), expected.map(\.bitPattern))
            XCTAssertEqual(paired.codec.map(\.bitPattern), codecEmbs.map(\.bitPattern))
            XCTAssertEqual(profile.snapshot().attempted, 1)
        }
        XCTAssertThrowsError(try engF32.projectPrefix(tokenIDs: Self.textIDs, codecIDs: [-1]))
        XCTAssertThrowsError(try engF32.projectPrefix(tokenIDs: [-1], codecIDs: Self.codecIDs))
        let empty = try engF32.projectPrefix(tokenIDs: [], codecIDs: [])
        XCTAssertTrue(empty.text.isEmpty && empty.codec.isEmpty)
        let prefill = zip(proj, codecEmbs).map(+)
        let trailFlat = try engF32.embedTextProjected(tokenIDs: Self.trailIDs)
        let trailRows: [[Float]] = (0 ..< Self.trailIDs.count).map { i in
            Array(trailFlat[(i * 64) ..< ((i + 1) * 64)])
        }

        // Prefill logits & hidden vs independent MLX-CPU-F32 golden
        let (logits0, hidden0) = try engF32.talkerForward(inputEmbeddings: prefill, seqLen: 8)
        XCTAssertEqual(engF32.currentPositionOffset, 8)
        let expectedLogits: [(Int, Float)] = [
            (0, 5.40555477), (15, 1.79921842), (47, 2.34096646), (50, 1.19205046),
        ]
        for (idx, exp) in expectedLogits {
            XCTAssertEqual(logits0[idx], exp, accuracy: 1e-4, "Logits0 mismatch at \(idx)")
        }
        let expectedHidden: [(Int, Float)] = [
            (0, -1.49621761), (21, -0.90965629), (42, -0.01154819), (63, -0.72802323),
        ]
        for (idx, exp) in expectedHidden {
            XCTAssertEqual(hidden0[idx], exp, accuracy: 1e-4, "Hidden0 mismatch at \(idx)")
        }

        // Isolated CodePredictor parity
        let cpCodes = try engF32.runCodePredictor(talkerHidden: hidden0, code0: 9, sampling: .greedy(), stepIndex: 0)
        XCTAssertEqual(cpCodes, [2, 10, 7])

        // Reset and run full 6-frame autoregressive rollout on BOTH FP32-KV and FP16-KV
        engF32.resetState()
        XCTAssertEqual(engF32.currentPositionOffset, 0)

        let expectedFrames: [[Int32]] = Array(repeating: [9, 2, 10, 7], count: 6)
        var gotF32: [[Int32]] = []
        var gotF16: [[Int32]] = []
        for step in 0 ..< 6 {
            let fr32: Metal4TalkerEngine.FrameResult
            let fr16: Metal4TalkerEngine.FrameResult
            if step == 0 {
                fr32 = try engF32.generateFrame(
                    inputEmbeddings: prefill, seqLen: 8,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: 0, allowsEOS: false
                )
                fr16 = try engF16.generateFrame(
                    inputEmbeddings: prefill, seqLen: 8,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: 0, allowsEOS: false
                )
                // Independent MLX-CPU AQ-04 entropy & EOS probability check
                XCTAssertEqual(fr32.entropy, 2.8753710, accuracy: 1e-4)
                XCTAssertEqual(fr32.eosProbability, 0.0019275, accuracy: 1e-5)
                XCTAssertFalse(fr32.isEOS)
            } else {
                fr32 = try engF32.generateFrame(
                    nextTextEmbed: trailRows[step - 1],
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: step, allowsEOS: false
                )
                fr16 = try engF16.generateFrame(
                    nextTextEmbed: trailRows[step - 1],
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: step, allowsEOS: false
                )
            }
            XCTAssertEqual(engF32.currentPositionOffset, 8 + step)
            gotF32.append(fr32.codes)
            gotF16.append(fr16.codes)
        }
        XCTAssertEqual(gotF32, expectedFrames)
        XCTAssertEqual(gotF16, expectedFrames)

        engF32.resetState()
        XCTAssertEqual(engF32.currentPositionOffset, 0)
    }

    // MARK: - Synthetic Fixture B (0.6B-Style No MTP + F32 Norms/Embeds/Biases)

    func testMissingBatchOnlyKernelFailsOnSessionCreationAndLeavesSingleRequestsIntact() throws {
        let missing = "vocello_talker_batch_cp_sample_and_embed_f32"
        let runtime = try TestMetal4Runtime.editingKernels(in: "TalkerKernels.metal") {
            $0.replacingOccurrences(of: missing, with: "unavailable_batch_sample_and_embed_f32")
        }
        let url = try Self.writeSyntheticTalker(withMTP: false, seed: Self.synthBSeed)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2],
            codecEosTokenId: 50, codecVocabSize: 48, kvCachePrecision: .fp32
        )
        let input = try engine.embedTextProjected(tokenIDs: Self.textIDs)
        let expected = try engine.talkerForward(inputEmbeddings: input, seqLen: Self.textIDs.count)
        engine.resetState()
        let profile = Metal4SubmissionProfile(originUptime: Metal4SubmissionProfile.now(), sampleFrames: false)
        let before = runtime.attachedResidencySetCount
        XCTAssertThrowsError(try runtime.observingCompilation(profile) {
            try engine.makeBatchSession(batchSize: 2)
        }) { error in
            guard case Metal4Error.missingShaderFunction(let name) = error else {
                return XCTFail("Expected missing batch shader")
            }
            XCTAssertEqual(name, missing)
        }
        let recorded = try XCTUnwrap(profile.snapshot().compilation)
        XCTAssertEqual(recorded.created, 9)
        XCTAssertEqual(runtime.attachedResidencySetCount, before)
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        XCTAssertThrowsError(try engine.makeBatchSession(batchSize: 2))
        XCTAssertEqual(profile.snapshot().compilation, recorded)
        let actual = try engine.talkerForward(inputEmbeddings: input, seqLen: Self.textIDs.count)
        XCTAssertEqual(actual.0.map(\.bitPattern), expected.0.map(\.bitPattern))
        XCTAssertEqual(actual.1.map(\.bitPattern), expected.1.map(\.bitPattern))
    }

    func testSyntheticTalkerWithoutMTPAndF32WeightsMatchesMLXCPUGolden() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: false, seed: Self.synthBSeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let engF32 = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let engF16 = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp16
        )

        XCTAssertFalse(engF32.configuration.hasMTPProjection)
        XCTAssertEqual(engF32.configuration.cpHiddenSize, 64)

        let proj = try engF32.embedTextProjected(tokenIDs: Self.textIDs)
        let expectedProj: [(Int, Float)] = [
            (0, -0.08783533), (17, -0.06969856), (255, -0.16633353), (511, 0.21026935),
        ]
        for (idx, exp) in expectedProj {
            XCTAssertEqual(proj[idx], exp, accuracy: 1e-4)
        }

        let codecEmbs = try engF32.embedCodec(tokenIDs: Self.codecIDs)
        let prefill = zip(proj, codecEmbs).map(+)
        let trailFlat = try engF32.embedTextProjected(tokenIDs: Self.trailIDs)
        let trailRows: [[Float]] = (0 ..< Self.trailIDs.count).map { i in
            Array(trailFlat[(i * 64) ..< ((i + 1) * 64)])
        }

        let (logits0, hidden0) = try engF32.talkerForward(inputEmbeddings: prefill, seqLen: 8)
        XCTAssertEqual(logits0[0], -1.94472909, accuracy: 1e-4)
        XCTAssertEqual(logits0[50], -2.57049561, accuracy: 1e-4)
        XCTAssertEqual(hidden0[0], 0.01795637, accuracy: 1e-4)
        XCTAssertEqual(hidden0[63], 0.93892568, accuracy: 1e-4)

        engF32.resetState()
        let expectedFrames: [[Int32]] = [
            [7, 3, 9, 7],
            [40, 3, 25, 7],
            [40, 3, 25, 7],
            [6, 3, 25, 7],
            [7, 3, 9, 7],
            [40, 3, 25, 7],
        ]
        var gotF32: [[Int32]] = []
        var gotF16: [[Int32]] = []
        for step in 0 ..< 6 {
            let fr32: Metal4TalkerEngine.FrameResult
            let fr16: Metal4TalkerEngine.FrameResult
            if step == 0 {
                fr32 = try engF32.generateFrame(
                    inputEmbeddings: prefill, seqLen: 8,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: 0, allowsEOS: false
                )
                fr16 = try engF16.generateFrame(
                    inputEmbeddings: prefill, seqLen: 8,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: 0, allowsEOS: false
                )
                XCTAssertEqual(fr32.entropy, 3.3651126, accuracy: 1e-4)
                XCTAssertEqual(fr32.eosProbability, 0.0032070, accuracy: 1e-5)
            } else {
                fr32 = try engF32.generateFrame(
                    nextTextEmbed: trailRows[step - 1],
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: step, allowsEOS: false
                )
                fr16 = try engF16.generateFrame(
                    nextTextEmbed: trailRows[step - 1],
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: step, allowsEOS: false
                )
            }
            gotF32.append(fr32.codes)
            gotF16.append(fr16.codes)
        }
        XCTAssertEqual(gotF32, expectedFrames)
        XCTAssertEqual(gotF16, expectedFrames)
    }

    // MARK: - 3D Interleaved MRoPE

    func test3DInterleavedMRoPEIdentityAndDivergence() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let eng = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime,
            ropeTheta: 100.0,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let proj = try eng.embedTextProjected(tokenIDs: Self.textIDs)

        let (logits1D, _) = try eng.talkerForward(inputEmbeddings: proj, seqLen: 8)
        eng.resetState()

        // Identity 3D MRoPE [0..7, 0..7, 0..7] must match 1D sequential RoPE exactly.
        let seq: [Int32] = (0 ..< 8).map(Int32.init)
        let (logits3DIdent, _) = try eng.talkerForward(
            inputEmbeddings: proj, seqLen: 8, positionIDs3D: seq + seq + seq
        )
        for i in 0 ..< logits1D.count {
            XCTAssertEqual(logits1D[i], logits3DIdent[i], accuracy: 1e-5)
        }
        eng.resetState()

        // Constant per-axis shifts preserve relative positions (RoPE orthogonality).
        let hShift: [Int32] = (10 ..< 18).map(Int32.init)
        let wShift: [Int32] = (25 ..< 33).map(Int32.init)
        let (logits3DShift, _) = try eng.talkerForward(
            inputEmbeddings: proj, seqLen: 8, positionIDs3D: seq + hShift + wShift
        )
        for i in 0 ..< logits1D.count {
            XCTAssertEqual(logits1D[i], logits3DShift[i], accuracy: 1e-4, "Constant MRoPE axis shift must preserve relative attention")
        }
        eng.resetState()

        // Non-uniform T/H/W relative spacings must alter logits cleanly via interleaved MRoPE axis routing,
        // and swapping H vs W axes must produce distinct logits (proving distinct pair%3==1 vs pair%3==2 routing).
        let hNonUniform: [Int32] = [0, 0, 5, 5, 12, 12, 20, 20]
        let wNonUniform: [Int32] = [0, 4, 8, 12, 16, 20, 24, 28]
        let (logits3DDiff, _) = try eng.talkerForward(
            inputEmbeddings: proj, seqLen: 8, positionIDs3D: seq + hNonUniform + wNonUniform
        )
        let maxDiff = zip(logits1D, logits3DDiff).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(maxDiff, 5e-4, "3D MRoPE with non-uniform H/W relative positions should alter logits")
        eng.resetState()
        let (logits3DSwapped, _) = try eng.talkerForward(
            inputEmbeddings: proj, seqLen: 8, positionIDs3D: seq + wNonUniform + hNonUniform
        )
        let swapDiff = zip(logits3DDiff, logits3DSwapped).map { abs($0 - $1) }.max() ?? 0
        XCTAssertGreaterThan(swapDiff, 5e-4, "Swapping H and W MRoPE axes must alter logits")
    }

    // Capture only initialized rows after a synchronous dispatch. A missing
    // history row can be inaudible or too small to affect the selected code.
    static func kvPrefix(
        _ buffers: [any MTLBuffer], config: Metal4TalkerEngine.Configuration,
        capacity: Int, rows: Int, slot: Int = 0
    ) throws -> [Data] {
        let stride = config.numKVHeads * config.headDim * (config.kvCachePrecision == .fp32 ? 4 : 2)
        let offset = slot * capacity * stride
        let count = rows * stride
        guard rows > 0, rows <= capacity, slot >= 0, buffers.count == 2 * config.numLayers,
              buffers.allSatisfy({ offset + count <= $0.length }) else {
            throw Metal4Error.invalidInput("Missing initialized KV rows")
        }
        return buffers.map { buffer in
            unsafe Data(bytes: buffer.contents().advanced(by: offset), count: count)
        }
    }

    // MARK: - Rotating Pinned-Prefix KV Wraparound & Linear KV Growth

    func testUnderestimatedPrefillCanGrowPastBothSmallHistoryBuckets() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: false, seed: Self.synthBSeed, numTalkerLayers: 1)
        defer { try? FileManager.default.removeItem(at: url) }
        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            func engine() throws -> Metal4TalkerEngine {
                try Metal4TalkerEngine(
                    weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2],
                    codecEosTokenId: 50, codecVocabSize: 48, kvCachePrecision: precision
                )
            }
            let dynamic = try engine()
            let control = try engine()
            dynamic.historyPlan = .init(known: 8, reserve: 96)
            XCTAssertNil(dynamic.rankedPredictor(for: .init()))
            var previousCapacity = 0
            var previousKeys = Set<ObjectIdentifier>()
            var position = 0
            for (count, capacity) in [(8, 128), (120, 128), (1, 256), (127, 256), (1, 512), (255, 512), (1, 1_024)] {
                let width = dynamic.configuration.hiddenSize
                let inputs = (0 ..< count * width).map { Float(($0 + position) % 37 - 18) / 128 }
                let a = try control.talkerForward(inputEmbeddings: inputs, seqLen: count)
                let b = try dynamic.talkerForward(inputEmbeddings: inputs, seqLen: count)
                position += count
                XCTAssertEqual(dynamic.allocatedKVCapacity, capacity)
                XCTAssertEqual(dynamic.currentPositionOffset, position)
                let keys = Set(dynamic.kvBuffersForTesting.map { ObjectIdentifier($0) })
                XCTAssertEqual(keys.count, 2 * dynamic.configuration.numLayers)
                if capacity == previousCapacity {
                    XCTAssertEqual(keys, previousKeys)
                } else {
                    XCTAssertTrue(previousKeys.isDisjoint(with: keys))
                }
                previousCapacity = capacity
                previousKeys = keys
                XCTAssertTrue(a.lastLogits.elementsEqual(b.lastLogits) { $0.bitPattern == $1.bitPattern })
                XCTAssertTrue(a.lastHidden.elementsEqual(b.lastHidden) { $0.bitPattern == $1.bitPattern })
                func prefix(_ model: Metal4TalkerEngine) throws -> [Data] {
                    try Self.kvPrefix(model.kvBuffersForTesting, config: model.configuration,
                                      capacity: model.allocatedKVCapacity, rows: position)
                }
                XCTAssertEqual(try prefix(dynamic), try prefix(control))
            }
            dynamic.resetState()
            XCTAssertTrue(dynamic.kvBuffersForTesting.isEmpty)
        }
    }

    func testRotatingPinnedPrefixKVCacheWraparoundAndLinearGrowth() throws {
        let runtime = try TestMetal4Runtime.make()
        // Use a 1-layer model so wrapped rotating KV state [0..3] U [8..13] has an exact closed-form
        // reference via a single linear pass of those exact 10 embeddings with 3D positions [0..3, 8..13]!
        let url1L = try Self.writeSyntheticTalker(withMTP: false, seed: Self.synthBSeed, numTalkerLayers: 1)
        defer { try? FileManager.default.removeItem(at: url1L) }

        let engLin = try Metal4TalkerEngine(
            weightsURL: url1L, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let engRot = try Metal4TalkerEngine(
            weightsURL: url1L, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )

        // 14 distinct token embeddings so pinned prefix [0..3], evicted [4..7], and kept window [8..13] are all distinct.
        let tok14: [Int32] = [1, 5, 12, 27, 3, 7, 19, 23, 31, 37, 41, 43, 55, 61]
        let emb14Flat = try engLin.embedTextProjected(tokenIDs: tok14)
        let rows14: [[Float]] = (0 ..< 14).map { i in Array(emb14Flat[(i * 64) ..< ((i + 1) * 64)]) }
        let prefill4 = rows14[0 ..< 4].flatMap { $0 }

        // Rotating cache with keep=4, window=6 (capacity=10):
        // Fail closed on multi-token batch crossing keep+window (prevents GPU write-write race & causal leakage).
        XCTAssertThrowsError(try engRot.talkerForward(inputEmbeddings: Array(emb14Flat.prefix(12 * 64)), seqLen: 12, cacheMode: .rotating(keep: 4, window: 6)))
        XCTAssertEqual(engRot.currentPositionOffset, 0)
        XCTAssertThrowsError(try engRot.generateFrame(inputEmbeddings: Array(emb14Flat.prefix(12 * 64)), seqLen: 12, cacheMode: .rotating(keep: 4, window: 6)))
        XCTAssertEqual(engRot.currentPositionOffset, 0)

        // Steps 0..6 (positions 0..10) have ZERO evictions -> MUST match linear KV bit-for-bit!
        let (l0Lin, _) = try engLin.talkerForward(inputEmbeddings: prefill4, seqLen: 4, cacheMode: .linear)
        let (l0Rot, _) = try engRot.talkerForward(inputEmbeddings: prefill4, seqLen: 4, cacheMode: .rotating(keep: 4, window: 6))
        XCTAssertEqual(l0Lin, l0Rot)

        // Reject seqLen > 1 batch that crosses wraparound mid-session without corrupting state (offset stays 4).
        let batch8 = rows14[4 ..< 12].flatMap { $0 }
        XCTAssertThrowsError(try engRot.talkerForward(inputEmbeddings: batch8, seqLen: 8))
        XCTAssertEqual(engRot.currentPositionOffset, 4)

        for step in 4 ..< 10 {
            let (ll, _) = try engLin.talkerForward(inputEmbeddings: rows14[step], seqLen: 1)
            let (lr, _) = try engRot.talkerForward(inputEmbeddings: rows14[step], seqLen: 1)
            for i in 0 ..< ll.count {
                XCTAssertEqual(ll[i], lr[i], accuracy: 1e-5, "Rotating cache diverged before wraparound at pos \(step)")
            }
        }
        XCTAssertEqual(engRot.currentPositionOffset, 10)

        // Advance 4 steps past wraparound (positions 10..13): slots hold [0..3] U [8..13], [4..7] evicted!
        var rotLogits13: [Float] = []
        for pos in 10 ..< 14 {
            let (lr, _) = try engRot.talkerForward(inputEmbeddings: rows14[pos], seqLen: 1)
            rotLogits13 = lr
        }
        XCTAssertEqual(engRot.currentPositionOffset, 14)

        // Independent exact ground-truth check: fresh linear pass on [0..3, 8..13] with exact original RoPE positions!
        engLin.resetState()
        let keptEmbeds = (Array(rows14[0 ..< 4]) + Array(rows14[8 ..< 14])).flatMap { $0 }
        let keptPos: [Int32] = [0, 1, 2, 3, 8, 9, 10, 11, 12, 13]
        let (refWrappedLogits, _) = try engLin.talkerForward(
            inputEmbeddings: keptEmbeds, seqLen: 10, positionIDs3D: keptPos + keptPos + keptPos, cacheMode: .linear
        )
        for i in 0 ..< rotLogits13.count {
            XCTAssertEqual(rotLogits13[i], refWrappedLogits[i], accuracy: 1e-4, "Wrapped rotating KV mismatch at logit \(i)")
        }

        // Allocate with a short first prompt. A long initial prefill would
        // reserve headroom and never exercise a copy of live cache rows.
        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            let incremental = try Metal4TalkerEngine(
                weightsURL: url1L, runtime: runtime,
                mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
                kvCachePrecision: precision
            )
            let reference = try Metal4TalkerEngine(
                weightsURL: url1L, runtime: runtime,
                mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
                kvCachePrecision: precision
            )
            let length = 520
            let embeddings = (0 ..< length).flatMap { rows14[$0 % rows14.count] }
            _ = try incremental.talkerForward(inputEmbeddings: prefill4, seqLen: 4, cacheMode: .linear)
            let initial = incremental.allocatedKVCapacity
            XCTAssertEqual(initial, 512)
            guard initial > 4, initial < length else { return XCTFail("Growth fixture no longer crosses capacity") }
            _ = try incremental.talkerForward(
                inputEmbeddings: Array(embeddings[(4 * 64) ..< (initial * 64)]), seqLen: initial - 4
            )
            XCTAssertEqual(incremental.allocatedKVCapacity, initial)
            let history = try Self.kvPrefix(
                incremental.kvBuffersForTesting, config: incremental.configuration, capacity: initial, rows: initial
            )
            for idx in initial ..< length {
                let (grown, _) = try incremental.talkerForward(inputEmbeddings: rows14[idx % rows14.count], seqLen: 1)
                XCTAssertGreaterThan(incremental.allocatedKVCapacity, initial)
                XCTAssertEqual(incremental.currentPositionOffset, idx + 1)
                guard idx == initial || idx == length - 1 else { continue }
                XCTAssertEqual(try Self.kvPrefix(
                    incremental.kvBuffersForTesting, config: incremental.configuration,
                    capacity: incremental.allocatedKVCapacity, rows: initial
                ), history)
                reference.resetState()
                let (whole, _) = try reference.talkerForward(
                    inputEmbeddings: Array(embeddings.prefix((idx + 1) * 64)), seqLen: idx + 1, cacheMode: .linear
                )
                XCTAssertFalse(whole.isEmpty)
                XCTAssertEqual(grown.count, whole.count)
                for (a, b) in zip(grown, whole) {
                    XCTAssertEqual(a, b, accuracy: 1e-4, "Growth at \(idx + 1), \(precision)")
                }
            }
        }
    }

    // MARK: - Stochastic Philox4x32-10 Sampling, 0-ULP Top-K, Repetition Penalty & EOS Rescue

    func testStochasticSamplingDeterminismRepetitionPenaltyAndEOSControl() throws {
        let runtime = try TestMetal4Runtime.make()
        try checkMLX321FrameOrder(runtime)
        let url = try Self.writeSyntheticTalker(withMTP: false, seed: Self.synthBSeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let eng = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let proj = try eng.embedTextProjected(tokenIDs: Self.textIDs)
        let trail = try eng.embedTextProjected(tokenIDs: [2])

        func runRollout(seed: UInt64, repPenalty: Float = 1.0, allowsEOS: Bool = false, reinsertEOS: Bool = false) throws -> [[Int32]] {
            eng.resetState()
            let tSamp = Metal4TalkerEngine.SamplingConfig(
                temperature: 0.95, topP: 0.92, topK: 16, minP: 0.02,
                repetitionPenalty: repPenalty, seed: seed, reinsertsEOSAfterFiltering: reinsertEOS
            )
            let cpSamp = Metal4TalkerEngine.SamplingConfig(
                temperature: 0.95, topP: 0.92, topK: 16, minP: 0.02,
                repetitionPenalty: 1.0, seed: seed, reinsertsEOSAfterFiltering: false
            )
            var out: [[Int32]] = []
            for s in 0 ..< 6 {
                let fr: Metal4TalkerEngine.FrameResult
                if s == 0 {
                    fr = try eng.generateFrame(
                        inputEmbeddings: proj, seqLen: 8,
                        talkerSampling: tSamp, subtalkerSampling: cpSamp,
                        stepIndex: 0, allowsEOS: allowsEOS
                    )
                } else {
                    fr = try eng.generateFrame(
                        nextTextEmbed: trail,
                        talkerSampling: tSamp, subtalkerSampling: cpSamp,
                        stepIndex: s, allowsEOS: allowsEOS
                    )
                }
                if !allowsEOS {
                    XCTAssertNotEqual(fr.codes[0], 50)
                    XCTAssertFalse(fr.isEOS)
                }
                out.append(fr.codes)
            }
            return out
        }

        let rA1 = try runRollout(seed: 12_345)
        let rA2 = try runRollout(seed: 12_345)
        let rB = try runRollout(seed: 99_999)
        XCTAssertEqual(rA1, rA2, "Identical Philox4x32-10 seed must be bit-exact deterministic")
        XCTAssertNotEqual(rA1, rB, "Distinct Philox4x32-10 seeds must sample different trajectories")

        // For this fixture every maximum is unique. See the direct sampler test for exact ties.
        eng.resetState()
        let greedy0 = try eng.generateFrame(
            inputEmbeddings: proj, seqLen: 8,
            talkerSampling: .greedy(), subtalkerSampling: .greedy(),
            stepIndex: 0, allowsEOS: false
        )
        for testSeed: UInt64 in [1, 77, 999, 123_456, 9_876_543] {
            eng.resetState()
            let top1 = try eng.generateFrame(
                inputEmbeddings: proj, seqLen: 8,
                talkerSampling: Metal4TalkerEngine.SamplingConfig(temperature: 0.01, topP: 1.0, topK: 1, minP: 0.0, seed: testSeed),
                subtalkerSampling: Metal4TalkerEngine.SamplingConfig(temperature: 0.01, topP: 1.0, topK: 1, minP: 0.0, seed: testSeed),
                stepIndex: 0, allowsEOS: false
            )
            XCTAssertEqual(top1.codes, greedy0.codes, "Top-K=1 must isolate a unique maximum across all seeds")
        }

        // Verify repetition penalty applied on Step 1 STILL sees Step 0's token even when Step 0 had repPenalty == 1.0!
        let urlA = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: urlA) }
        let engA = try Metal4TalkerEngine(
            weightsURL: urlA, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let projA = try engA.embedTextProjected(tokenIDs: Self.textIDs)
        let trailA = try engA.embedTextProjected(tokenIDs: [2])

        let f0 = try engA.generateFrame(
            inputEmbeddings: projA, seqLen: 8,
            talkerSampling: .greedy(repetitionPenalty: 1.0), subtalkerSampling: .greedy(),
            stepIndex: 0, allowsEOS: false
        )
        let f1 = try engA.generateFrame(
            nextTextEmbed: trailA,
            talkerSampling: .greedy(repetitionPenalty: 50.0), subtalkerSampling: .greedy(),
            stepIndex: 1, allowsEOS: false
        )
        XCTAssertEqual(f0.codes[0], 9)
        XCTAssertNotEqual(f1.codes[0], 9, "Step 0 token must be tracked in seenMask even when Step 0 used repetitionPenalty=1.0")

        // Verify EOS reinsertion rescues EOS when Top-K=1 filters it out, and never leaks when reinsertsEOS=false!
        // Fixture A has top logit ~5.41 and EOS (50) logit ~1.19; boost EOS bias so EOS sits ~0.1 below top logit.
        let urlEOS = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed, boostEOSBias: 4.1)
        defer { try? FileManager.default.removeItem(at: urlEOS) }
        let engEOS = try Metal4TalkerEngine(
            weightsURL: urlEOS, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let projEOS = try engEOS.embedTextProjected(tokenIDs: Self.textIDs)
        var rescuedCount = 0
        for s: UInt64 in 0 ..< 24 {
            engEOS.resetState()
            let noRescue = try engEOS.generateFrame(
                inputEmbeddings: projEOS, seqLen: 8,
                talkerSampling: Metal4TalkerEngine.SamplingConfig(
                    temperature: 0.7, topP: 1.0, topK: 1, minP: 0.0, seed: s, reinsertsEOSAfterFiltering: false
                ),
                subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: true
            )
            XCTAssertFalse(noRescue.isEOS, "Top-K=1 without EOS reinsertion must filter out rank-2 EOS")

            engEOS.resetState()
            let withRescue = try engEOS.generateFrame(
                inputEmbeddings: projEOS, seqLen: 8,
                talkerSampling: Metal4TalkerEngine.SamplingConfig(
                    temperature: 0.7, topP: 1.0, topK: 1, minP: 0.0, seed: s, reinsertsEOSAfterFiltering: true
                ),
                subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: true
            )
            if withRescue.isEOS {
                XCTAssertEqual(withRescue.codes[0], 50)
                rescuedCount += 1
            }
        }
        XCTAssertGreaterThan(rescuedCount, 0, "reinsertsEOSAfterFiltering must rescue filtered rank-2 EOS across seeds")
        XCTAssertLessThan(rescuedCount, 24, "Top-1 token must still compete with rescued EOS")
    }

    // MARK: - Dense Linear Kernels, Unfused Fallbacks & Mixed-Dtype Codec Embeddings

    func testDenseLinearUnfusedAndMixedDtypeCodecEmbeddingFallbacks() throws {
        let runtime = try TestMetal4Runtime.make()
        let urlDense = try Self.writeSyntheticTalker(
            withMTP: true, seed: Self.synthASeed, denseLinears: true, mixedCPCodecDtypes: true
        )
        defer { try? FileManager.default.removeItem(at: urlDense) }

        let eng = try Metal4TalkerEngine(
            weightsURL: urlDense, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let proj = try eng.embedTextProjected(tokenIDs: Self.textIDs)
        let trail = try eng.embedTextProjected(tokenIDs: [2])

        func run3Frames() throws -> [[Int32]] {
            eng.resetState()
            let f0 = try eng.generateFrame(inputEmbeddings: proj, seqLen: 8, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false)
            let f1 = try eng.generateFrame(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false)
            let f2 = try eng.generateFrame(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 2, allowsEOS: false)
            return [f0.codes, f1.codes, f2.codes]
        }

        let r1 = try run3Frames()
        let r2 = try run3Frames()
        XCTAssertEqual(r1, r2, "Dense linear + unfused SwiGLU + mixed-dtype !useFusedSum codec embedding fallback must be deterministic")

        // Quantized (Q8) codec_embedding must fail closed in init instead of reading out-of-bounds.
        let urlQ8Codec = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed, q8CodecEmbedding: true)
        defer { try? FileManager.default.removeItem(at: urlQ8Codec) }
        XCTAssertThrowsError(try Metal4TalkerEngine(
            weightsURL: urlQ8Codec, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        ))
    }

    // MARK: - Fail-Closed Validation, Mid-Stream Exception Safety & NaN-Weight Rollback

    func testFailClosedValidationAndNaNWeightRollback() throws {
        let runtime = try TestMetal4Runtime.make()
        let url = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        // Init parameter validation (including mropeSection upper bound & runtime maxArgumentBuffers >= 15)
        XCTAssertThrowsError(try Metal4TalkerEngine(weightsURL: url, runtime: runtime, rmsNormEps: 0))
        XCTAssertThrowsError(try Metal4TalkerEngine(weightsURL: url, runtime: runtime, ropeTheta: -1))
        XCTAssertThrowsError(try Metal4TalkerEngine(weightsURL: url, runtime: runtime, mropeSection: [4, 2]))
        XCTAssertThrowsError(try Metal4TalkerEngine(weightsURL: url, runtime: runtime, mropeSection: [24, 20, 20])) // > headDim/2
        XCTAssertThrowsError(try Metal4TalkerEngine(weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecVocabSize: 999))
        XCTAssertThrowsError(try Metal4TalkerEngine(weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 999, codecVocabSize: 48))

        let smallArgRuntime = try TestMetal4Runtime.make(maxArgumentBuffers: 8)
        XCTAssertThrowsError(try Metal4TalkerEngine(
            weightsURL: url, runtime: smallArgRuntime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        ))

        let eng = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertThrowsError(try eng.embedTextRaw(tokenIDs: [-1]))
        XCTAssertThrowsError(try eng.embedTextProjected(tokenIDs: [999]))
        XCTAssertThrowsError(try eng.embedCodec(tokenIDs: [64]))
        XCTAssertThrowsError(try eng.talkerForward(inputEmbeddings: [Float](repeating: .nan, count: 64), seqLen: 1))
        XCTAssertThrowsError(try eng.generateFrame(nextTextEmbed: [Float](repeating: 0, count: 64))) // before prefill
        XCTAssertThrowsError(try eng.talkerForward(inputEmbeddings: [Float](repeating: 0, count: 64), seqLen: 1, cacheMode: .rotating(keep: 0, window: 4)))
        // Sampling bounds & stepIndex bounds
        XCTAssertThrowsError(try eng.generateFrame(
            inputEmbeddings: [Float](repeating: 0, count: 64), seqLen: 1,
            talkerSampling: Metal4TalkerEngine.SamplingConfig(repetitionPenalty: 0)
        ))
        XCTAssertThrowsError(try eng.generateFrame(
            inputEmbeddings: [Float](repeating: 0, count: 64), seqLen: 1,
            talkerSampling: Metal4TalkerEngine.SamplingConfig(minP: 1.5)
        ))
        XCTAssertThrowsError(try eng.generateFrame(
            inputEmbeddings: [Float](repeating: 0, count: 64), seqLen: 1,
            talkerSampling: Metal4TalkerEngine.SamplingConfig(topP: -0.1)
        ))
        XCTAssertThrowsError(try eng.generateFrame(
            inputEmbeddings: [Float](repeating: 0, count: 64), seqLen: 1,
            stepIndex: -1
        ))
        XCTAssertThrowsError(try eng.runCodePredictor(talkerHidden: [Float](repeating: 0, count: 64), code0: 0, stepIndex: -1))
        XCTAssertThrowsError(try eng.runCodePredictor(
            talkerHidden: [Float](repeating: 0, count: 64), code0: 0, stepIndex: Int(UInt32.max) + 1
        ))

        // Mixed API guard: talkerForward does NOT populate nextCodecEmbedBuf -> continuation generateFrame must throw!
        let validIn = [Float](repeating: 0.1, count: 64)
        _ = try eng.talkerForward(inputEmbeddings: validIn, seqLen: 1)
        XCTAssertEqual(eng.currentPositionOffset, 1)
        XCTAssertThrowsError(try eng.generateFrame(nextTextEmbed: validIn))

        // Step >= 1 strong exception safety: commit Step 0, fail Step 1, then verify Step 1 still produces exact baseline!
        eng.resetState()
        let proj = try eng.embedTextProjected(tokenIDs: Self.textIDs)
        let trail = try eng.embedTextProjected(tokenIDs: [2])
        let base0 = try eng.generateFrame(inputEmbeddings: proj, seqLen: 8, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false)
        let base1 = try eng.generateFrame(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false)

        eng.resetState()
        let retry0 = try eng.generateFrame(inputEmbeddings: proj, seqLen: 8, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false)
        XCTAssertEqual(retry0.codes, base0.codes)
        XCTAssertThrowsError(try eng.generateFrame(nextTextEmbed: [Float](repeating: .nan, count: 64), stepIndex: 1))
        XCTAssertThrowsError(try eng.generateFrame(nextTextEmbed: trail, talkerSampling: Metal4TalkerEngine.SamplingConfig(minP: 2.0), stepIndex: 1))
        XCTAssertEqual(eng.currentPositionOffset, 8)
        let retry1 = try eng.generateFrame(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false)
        XCTAssertEqual(retry1.codes, base1.codes, "Failed Step 1 must leave Step 0 committed state intact")

        // NaN injection in talker.codec_head.scales -> fail closed & keep currentPositionOffset == 0!
        let nanTalkerURL = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed, corruptTensorWithNaN: "talker.codec_head.scales")
        defer { try? FileManager.default.removeItem(at: nanTalkerURL) }
        let nanTalker = try Metal4TalkerEngine(
            weightsURL: nanTalkerURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertThrowsError(try nanTalker.talkerForward(inputEmbeddings: validIn, seqLen: 1))
        XCTAssertEqual(nanTalker.currentPositionOffset, 0)
        XCTAssertThrowsError(try nanTalker.generateFrame(inputEmbeddings: validIn, seqLen: 1))
        XCTAssertEqual(nanTalker.currentPositionOffset, 0)

        // NaN injection in talker.code_predictor.lm_head.0.scales -> fail closed on BOTH Step 0 and Step >= 1!
        let nanCPURL = try Self.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed, corruptTensorWithNaN: "talker.code_predictor.lm_head.0.scales")
        defer { try? FileManager.default.removeItem(at: nanCPURL) }
        let nanCP = try Metal4TalkerEngine(
            weightsURL: nanCPURL, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertThrowsError(try nanCP.runCodePredictor(talkerHidden: validIn, code0: 1))
        XCTAssertThrowsError(try nanCP.generateFrame(inputEmbeddings: validIn, seqLen: 1))
        XCTAssertEqual(nanCP.currentPositionOffset, 0)
        // Even if Talker advances via talkerForward, a failing generateFrame at Step >= 1 must NOT advance talkerOffset!
        _ = try nanCP.talkerForward(inputEmbeddings: validIn, seqLen: 1)
        XCTAssertEqual(nanCP.currentPositionOffset, 1)
        XCTAssertThrowsError(try nanCP.generateFrame(inputEmbeddings: validIn, seqLen: 1))
        XCTAssertEqual(nanCP.currentPositionOffset, 1, "Failed Step >= 1 CodePredictor must not advance talkerOffset")
    }

    // MARK: - Real Installed Qwen3-TTS 1.7B Checkpoints (Independent MLX-CPU-F32 Golden)

    func testRealInstalledTalkerCheckpointsLoadAndMatchMLXCPUGolden() throws {
        let modelsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models")
        let cvURL = modelsDir.appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/model.safetensors")
        guard FileManager.default.fileExists(atPath: cvURL.path) else {
            throw XCTSkip("Installed CustomVoice-hybrid-attn checkpoint not present on this machine.")
        }

        let runtime = try TestMetal4Runtime.make()

        // Verify Base and VoiceDesign checkpoints also load cleanly zero-copy when installed.
        for extra in ["Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn", "Qwen3-TTS-12Hz-1.7B-VoiceDesign-hybrid-attn"] {
            let u = modelsDir.appendingPathComponent("\(extra)/model.safetensors")
            if FileManager.default.fileExists(atPath: u.path) {
                let extraEng = try Metal4TalkerEngine(weightsURL: u, runtime: runtime)
                XCTAssertEqual(extraEng.configuration.hiddenSize, 2_048)
                XCTAssertEqual(extraEng.configuration.numLayers, 28)
                XCTAssertEqual(extraEng.configuration.numCodeGroups, 16)
            }
        }

        let eng = try Metal4TalkerEngine(weightsURL: cvURL, runtime: runtime, kvCachePrecision: .fp32)
        XCTAssertTrue(eng.decodeAttentionPipeline(for: .linear) === eng.gqaSDPADecodePipe)
        XCTAssertEqual(eng.configuration.hiddenSize, 2_048)
        XCTAssertEqual(eng.configuration.numLayers, 28)
        XCTAssertEqual(eng.configuration.cpHiddenSize, 1_024)
        XCTAssertEqual(eng.configuration.cpNumLayers, 5)
        XCTAssertEqual(eng.configuration.numCodeGroups, 16)
        XCTAssertTrue(eng.configuration.hasMTPProjection)

        let promptTokens: [Int32] = [
            151_644, 77_091, 198, 9_707, 11, 1_879, 0, 151_645,
            198, 151_644, 77_091, 198, 151_671, 151_672, 151_673, 151_671,
        ]
        let codecInit: [Int32] = [2_148, 2_148, 2_148, 2_154, 2_156, 2_050, 2_157, 3_066, 2_148, 2_149]
            + Array(repeating: 2_148, count: 22)
        let m4Codec = try eng.embedCodec(tokenIDs: codecInit)
        let m4Text32 = try eng.embedTextProjected(tokenIDs: promptTokens + promptTokens)
        let prefill = zip(m4Text32, m4Codec).map(+)

        // Independent strict MLX-CPU-F32 prefill logits golden check
        let (logits0, _) = try eng.talkerForward(inputEmbeddings: prefill, seqLen: 32)
        let expectedRealLogits: [(Int, Float)] = [
            (0, 2.280868), (512, 0.193977), (1_024, 1.722604), (2_150, 0.249459),
        ]
        for (idx, exp) in expectedRealLogits {
            XCTAssertEqual(logits0[idx], exp, accuracy: 1e-3, "Real 1.7B logits mismatch at \(idx)")
        }

        // Independent strict MLX-CPU-F32 6-frame (96-token) greedy rollout check
        eng.resetState()
        let trailingTokens: [Int32] = [9_707, 11, 1_879, 0, 151_671, 151_671, 151_671, 151_671, 151_671, 151_671, 151_671, 151_671]
        let trailAll = try eng.embedTextProjected(tokenIDs: trailingTokens)
        let trailRows: [[Float]] = (0 ..< trailingTokens.count).map { i in
            Array(trailAll[(i * 2_048) ..< ((i + 1) * 2_048)])
        }

        var frames: [[Int32]] = []
        for s in 0 ..< 6 {
            let fr: Metal4TalkerEngine.FrameResult
            if s == 0 {
                fr = try eng.generateFrame(
                    inputEmbeddings: prefill, seqLen: 32,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: 0, allowsEOS: false
                )
            } else {
                fr = try eng.generateFrame(
                    nextTextEmbed: trailRows[s - 1],
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                    stepIndex: s, allowsEOS: false
                )
            }
            frames.append(fr.codes)
        }

        let expectedFirst3: [[Int32]] = [
            [366, 479, 597, 591, 408, 2_035, 192, 1_595, 569, 607, 457, 47, 368, 367, 697, 371],
            [509, 509, 1_522, 1_709, 1_041, 627, 1_876, 609, 24, 122, 369, 803, 351, 1_328, 495, 1_670],
            [955, 1_816, 215, 178, 385, 981, 153, 296, 808, 2_032, 1_750, 1_126, 889, 382, 1_161, 1_689],
        ]
        XCTAssertEqual(Array(frames.prefix(3)), expectedFirst3)
        XCTAssertEqual(frames.map { $0[0] }, [366, 509, 955, 955, 485, 485])

        // Account for the cost moved to the first batch before claiming a
        // single-request startup win. Keep setup separate from GPU inference.
        for attempt in 0 ..< 3 {
            try autoreleasepool {
                let start = Metal4SubmissionProfile.now()
                let profile = Metal4SubmissionProfile(originUptime: start, sampleFrames: false)
                let session = try runtime.observingCompilation(profile) {
                    try eng.makeBatchSession(batchSize: 2)
                }
                let elapsed = (Metal4SubmissionProfile.now() - start) * 1_000
                let counts = try XCTUnwrap(profile.snapshot().compilation)
                XCTAssertEqual(counts.created, attempt == 0 ? 10 : 0)
                XCTAssertEqual(counts.hits, attempt == 0 ? 0 : 10)
                XCTAssertLessThanOrEqual(counts.elapsedMS, elapsed)
                for slot in 0 ..< 2 {
                    let first = try session.prefillSlot(slot, inputEmbeddings: prefill, seqLen: 32, allowsEOS: false)
                    XCTAssertEqual(first.codes, frames[0])
                }
                let step = try session.decodeBatchStep(inputs: [
                    .init(nextTextEmbed: trailRows[0], talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                          stepIndex: 1, allowsEOS: false),
                    .init(nextTextEmbed: trailRows[0], talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                          stepIndex: 1, allowsEOS: false),
                ])
                for result in step { XCTAssertEqual(try XCTUnwrap(result).codes, frames[1]) }
                TestMetal4Runtime.writeRecord(
                    "[BATCH_SETUP] index=\(attempt) created=\(counts.created) hits=\(counts.hits)"
                        + " compileMS=\(counts.elapsedMS) totalMS=\(elapsed)"
                )
            }
        }

        // Verify real 1.7B (headDim=128) 8-simdgroup Split-K FlashDecoding decode (totalKeys >= 64)
        // matches whole-sequence prefill logits within FP32 tolerance.
        eng.resetState()
        let longEmbeds = prefill + prefill + Array(prefill.prefix(8 * 2_048)) // 72 tokens
        let (whole72Logits, _) = try eng.talkerForward(inputEmbeddings: longEmbeds, seqLen: 72)
        eng.resetState()
        _ = try eng.talkerForward(inputEmbeddings: Array(longEmbeds.prefix(68 * 2_048)), seqLen: 68)
        var step72Logits: [Float] = []
        for idx in 68 ..< 72 {
            let row = Array(longEmbeds[(idx * 2_048) ..< ((idx + 1) * 2_048)])
            let (l, _) = try eng.talkerForward(inputEmbeddings: row, seqLen: 1)
            step72Logits = l
        }
        var maxSplitKDiff: Float = 0
        for i in 0 ..< whole72Logits.count {
            maxSplitKDiff = max(maxSplitKDiff, abs(whole72Logits[i] - step72Logits[i]))
        }
        XCTAssertLessThan(maxSplitKDiff, 2e-3, "Real 1.7B Split-K decode (totalKeys=72, D=128) diverged from whole prefill: maxDiff=\(maxSplitKDiff)")
    }

    func testSyntheticHeadDim128SplitKDecodeRotatingAndPrefillPoolResize() throws {
        let runtime = try TestMetal4Runtime.make()
        runtime.drainCompletedSubmissions()
        let baselineResSets = runtime.attachedResidencySetCount

        let url = try Self.writeSyntheticTalker(withMTP: true, seed: 0xD128_5EED, headDim: 128)
        defer { try? FileManager.default.removeItem(at: url) }

        let eng = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [32, 16, 16],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertEqual(eng.configuration.headDim, 128)
        XCTAssertEqual(eng.configuration.hiddenSize, 256)

        // 1. Exact threshold crossing at totalKeys = 63, 64, 65, 72 (D = 128 Split-K vs whole prefill).
        let baseToks: [Int32] = (0 ..< 80).map { Int32(($0 * 7 + 3) % 64) }
        let allEmbeds = try eng.embedTextProjected(tokenIDs: baseToks)
        let hidden = eng.configuration.hiddenSize
        func sliceRows(_ count: Int) -> [Float] { Array(allEmbeds.prefix(count * hidden)) }
        func rowAt(_ i: Int) -> [Float] { Array(allEmbeds[(i * hidden) ..< ((i + 1) * hidden)]) }

        let (whole72, _) = try eng.talkerForward(inputEmbeddings: sliceRows(72), seqLen: 72, cacheMode: .linear)
        eng.resetState()
        _ = try eng.talkerForward(inputEmbeddings: sliceRows(62), seqLen: 62, cacheMode: .linear)
        var stepLogits: [Float] = []
        for idx in 62 ..< 72 {
            let (l, _) = try eng.talkerForward(inputEmbeddings: rowAt(idx), seqLen: 1)
            stepLogits = l
            XCTAssertTrue(l.allSatisfy { $0.isFinite }, "Non-finite D=128 decode logits at totalKeys=\(idx + 1)")
        }
        var maxLinearDiff: Float = 0
        for i in 0 ..< whole72.count {
            maxLinearDiff = max(maxLinearDiff, abs(whole72[i] - stepLogits[i]))
        }
        XCTAssertLessThan(maxLinearDiff, 2e-3, "Synthetic D=128 Split-K (totalKeys=72) diverged from whole prefill: \(maxLinearDiff)")

        // 2. Rotating KV with keep+window >= 64 (keep=16, window=56 -> cap=72) crossing wraparound (72..80).
        let rotMode: Metal4TalkerEngine.KVCacheMode = .rotating(keep: 16, window: 56)
        eng.resetState()
        _ = try eng.talkerForward(inputEmbeddings: sliceRows(68), seqLen: 68, cacheMode: rotMode)
        var rotLastLogits: [Float] = []
        for idx in 68 ..< 80 {
            let (l, _) = try eng.talkerForward(inputEmbeddings: rowAt(idx), seqLen: 1)
            rotLastLogits = l
        }
        // Ground truth: compacted sequence keeping [0..<16] + [24..<80] with exact 3D MRoPE positions.
        var keptEmbeds: [Float] = []
        var keptPos: [Int32] = []
        for pos in (Array(0 ..< 16) + Array(24 ..< 80)) {
            keptEmbeds.append(contentsOf: rowAt(pos))
            keptPos.append(Int32(pos))
        }
        eng.resetState()
        let (expectedRotLogits, _) = try eng.talkerForward(
            inputEmbeddings: keptEmbeds,
            seqLen: 72,
            positionIDs3D: keptPos + keptPos + keptPos,
            cacheMode: .linear
        )
        var maxRotDiff: Float = 0
        for i in 0 ..< expectedRotLogits.count {
            maxRotDiff = max(maxRotDiff, abs(expectedRotLogits[i] - rotLastLogits[i]))
        }
        XCTAssertLessThan(maxRotDiff, 2e-3, "Synthetic D=128 rotating Split-K wraparound diverged: \(maxRotDiff)")

        // 3. PrefillScratchPool growth on both platforms, transient fallback and hibernation.
        let tok520: [Int32] = (0 ..< 520).map { Int32($0 % 64) }
        let emb520 = try eng.embedTextProjected(tokenIDs: tok520)
        eng.resetState()
        let f20 = try eng.generateFrame(inputEmbeddings: Array(emb520.prefix(20 * hidden)), seqLen: 20, allowsEOS: false)
        XCTAssertEqual(f20.codes.count, 4)
        XCTAssertEqual(eng.pooledPrefillRows, 64)
        let smallPool = eng.prefillScratchBytes
        XCTAssertGreaterThan(smallPool, 0)
        eng.trimIdlePrefillScratch()
        XCTAssertEqual(eng.prefillScratchBytes, smallPool, "Do not trim an active request")
        let resAfter20 = runtime.attachedResidencySetCount

        eng.resetState()
        let f200 = try eng.generateFrame(inputEmbeddings: Array(emb520.prefix(200 * hidden)), seqLen: 200, allowsEOS: false)
        XCTAssertEqual(f200.codes.count, 4)
        XCTAssertEqual(eng.pooledPrefillRows, 256)
        XCTAssertEqual(eng.prefillScratchBytes, smallPool * 4)
        eng.resetState()
        let f260 = try eng.generateFrame(inputEmbeddings: Array(emb520.prefix(260 * hidden)), seqLen: 260, allowsEOS: false)
        XCTAssertEqual(f260.codes.count, 4)
        #if os(iOS)
        XCTAssertEqual(eng.pooledPrefillRows, 256)
        XCTAssertEqual(eng.prefillScratchBytes, smallPool * 4)
        #else
        XCTAssertEqual(eng.pooledPrefillRows, 512)
        XCTAssertEqual(eng.prefillScratchBytes, smallPool * 8)
        #endif
        XCTAssertEqual(runtime.attachedResidencySetCount, resAfter20, "Resizing PrefillScratchPool must detach old residency set")

        eng.resetState()
        let f520 = try eng.generateFrame(inputEmbeddings: emb520, seqLen: 520, allowsEOS: false)
        XCTAssertEqual(f520.codes.count, 4)
        XCTAssertEqual(runtime.attachedResidencySetCount, resAfter20, "Oversized prefill must use transient buffers without pinning residency")

        eng.resetState()
        eng.trimIdlePrefillScratch()
        XCTAssertEqual(eng.prefillScratchBytes, 0)
        let smallAgain = try eng.generateFrame(inputEmbeddings: Array(emb520.prefix(20 * hidden)), seqLen: 20, allowsEOS: false)
        XCTAssertEqual(smallAgain.codes, f20.codes)
        XCTAssertEqual(eng.pooledPrefillRows, 64)
        eng.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets, "hibernate must detach PrefillScratchPool residency")
    }

    func testSyntheticF32Norm8ByteAlignedAndOddOutFeaturesMatches16ByteAligned() throws {
        let runtime = try TestMetal4Runtime.make()
        let url16 = try Self.writeSyntheticTalker(
            withMTP: false, seed: 0x0808_2026_F320,
            oddVocab: true, force8ByteDataStart: false
        )
        let url8 = try Self.writeSyntheticTalker(
            withMTP: false, seed: 0x0808_2026_F320,
            oddVocab: true, force8ByteDataStart: true
        )
        defer {
            try? FileManager.default.removeItem(at: url16)
            try? FileManager.default.removeItem(at: url8)
        }
        let eng16 = try Metal4TalkerEngine(weightsURL: url16, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48)
        let eng8 = try Metal4TalkerEngine(weightsURL: url8, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48)
        XCTAssertEqual(eng8.configuration.vocabSize, 65)
        XCTAssertEqual(eng8.configuration.cpVocabSize, 33)

        let hidden = eng16.configuration.hiddenSize
        let prompt: [Float] = (0 ..< (3 * hidden)).map { i in sin(Float(i) * 0.037) * 0.4 }
        let trail: [Float] = (0 ..< hidden).map { i in cos(Float(i) * 0.051) * 0.3 }
        let a0 = try eng16.generateFrame(inputEmbeddings: prompt, seqLen: 3, allowsEOS: false)
        let a1 = try eng16.generateFrame(nextTextEmbed: trail, allowsEOS: false)
        let b0 = try eng8.generateFrame(inputEmbeddings: prompt, seqLen: 3, allowsEOS: false)
        let b1 = try eng8.generateFrame(nextTextEmbed: trail, allowsEOS: false)
        XCTAssertEqual(b0.codes, a0.codes, "8-byte-aligned F32 normW + odd vocab must match 16-byte-aligned")
        XCTAssertEqual(b1.codes, a1.codes, "Decode step with 8-byte-aligned F32 normW + odd vocab must match 16-byte-aligned")

        // Also verify B=2 batch path on 8-byte-aligned F32 weights + odd vocab.
        let before = runtime.validatedPipelineCount
        let profile = Metal4SubmissionProfile(originUptime: Metal4SubmissionProfile.now(), sampleFrames: false)
        let batch = try runtime.observingCompilation(profile) {
            try eng8.makeBatchSession(batchSize: 2, cacheMode: .linear)
        }
        XCTAssertEqual(runtime.validatedPipelineCount, before + 10)
        XCTAssertEqual(profile.snapshot().compilation?.created, 10)
        try runtime.observingCompilation(profile) {
            _ = try eng8.makeBatchSession(batchSize: 3, cacheMode: .linear)
        }
        XCTAssertEqual(profile.snapshot().compilation?.hits, 10)
        XCTAssertEqual(runtime.validatedPipelineCount, before + 10)
        XCTAssertGreaterThan(try XCTUnwrap(profile.snapshot().compilation?.elapsedMS), 0)
        let pf0 = try batch.prefillSlot(0, inputEmbeddings: prompt, seqLen: 3, allowsEOS: false)
        _ = try batch.prefillSlot(1, inputEmbeddings: prompt, seqLen: 3, allowsEOS: false)
        XCTAssertEqual(pf0.codes, b0.codes)
        let stepOuts = try batch.decodeBatchStep(inputs: [
            .init(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false),
            .init(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false),
        ])
        XCTAssertEqual(try XCTUnwrap(stepOuts[0]).codes, b1.codes)
        XCTAssertEqual(try XCTUnwrap(stepOuts[1]).codes, b1.codes)
    }

    func testSyntheticTalkerCPHeadDim128AndNoMTPSuppressFirstEOS() throws {
        let runtime = try TestMetal4Runtime.make()

        // 1. Exercise production cpHeadDim == 128 on both B=1 and B=2 across FP32 and FP16 KV caches.
        let url128 = try Self.writeSyntheticTalker(
            withMTP: false,
            seed: Self.synthASeed ^ 0xC128,
            numTalkerLayers: 1,
            headDim: 128,
            cpHeadDimOverride: 128
        )
        defer { try? FileManager.default.removeItem(at: url128) }

        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            let eng = try Metal4TalkerEngine(
                weightsURL: url128, runtime: runtime,
                mropeSection: [24, 20, 20], codecEosTokenId: 50, codecVocabSize: 48,
                kvCachePrecision: precision
            )
            XCTAssertEqual(eng.configuration.cpHeadDim, 128)
            XCTAssertFalse(eng.configuration.hasMTPProjection)
            let prefill = try eng.embedTextProjected(tokenIDs: [1, 5, 12])
            let trail = try eng.embedTextProjected(tokenIDs: [7])

            let f0 = try eng.generateFrame(
                inputEmbeddings: prefill, seqLen: 3,
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false
            )
            let f1 = try eng.generateFrame(
                nextTextEmbed: trail,
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false
            )
            XCTAssertTrue(f0.entropy.isFinite && f1.entropy.isFinite)

            let batch = try eng.makeBatchSession(batchSize: 2, cacheMode: .linear)
            let bf0 = try batch.prefillSlot(0, inputEmbeddings: prefill, seqLen: 3, allowsEOS: false)
            _ = try batch.prefillSlot(1, inputEmbeddings: prefill, seqLen: 3, allowsEOS: false)
            let stepOuts = try batch.decodeBatchStep(inputs: [
                .init(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false),
                .init(nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false),
            ])
            XCTAssertEqual(bf0.codes, f0.codes, "cpHeadDim=128 (\(precision)) prefill B=2 must match B=1")
            XCTAssertEqual(try XCTUnwrap(stepOuts[0]).codes, f1.codes, "cpHeadDim=128 (\(precision)) decode B=2 slot 0 must match B=1")
            XCTAssertEqual(try XCTUnwrap(stepOuts[1]).codes, f1.codes, "cpHeadDim=128 (\(precision)) decode B=2 slot 1 must match B=1")
        }

        // 2. Exercise suppressFirstEOS redraw path when withMTP == false (zero-blit direct CP hidden reuse).
        let urlNoMTP = try Self.writeSyntheticTalker(
            withMTP: false,
            seed: Self.synthBSeed ^ 0xE051,
            numTalkerLayers: 1,
            boostEOSBias: 30.0
        )
        defer { try? FileManager.default.removeItem(at: urlNoMTP) }
        let engNoMTP = try Metal4TalkerEngine(
            weightsURL: urlNoMTP, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertFalse(engNoMTP.configuration.hasMTPProjection)
        let prompt = try engNoMTP.embedTextProjected(tokenIDs: [1, 5, 12])
        let suppressed = try engNoMTP.generateFrame(
            inputEmbeddings: prompt, seqLen: 3,
            talkerSampling: .greedy(), subtalkerSampling: .greedy(),
            stepIndex: 0, allowsEOS: true, suppressFirstEOS: true
        )
        XCTAssertTrue(suppressed.didSuppressEOS)
        XCTAssertFalse(suppressed.isEOS)
        XCTAssertNotEqual(suppressed.codes[0], 50)
        XCTAssertEqual(suppressed.codes.count, engNoMTP.configuration.numCodeGroups)
    }

    // MARK: - Deterministic Synthetic Safetensors Builder

    private func checkMLX321FrameOrder(_ runtime: Metal4Runtime) throws {
        // Zero output heads isolate the sampling path. The expected IDs use
        // 32 independent reference draws, with 48 primary and 2048 residual bins.
        let url = try Self.writeSyntheticTalker(
            withMTP: true, seed: Self.synthASeed, predictorVocabulary: 2_048, uniformHeads: true
        )
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        )
        let text = [Float](repeating: 0.25, count: engine.configuration.hiddenSize)
        var sequence = MLX321DrawStream(seed: 0)
        let first = sequence.nextFrame()
        let next = sequence.nextFrame()
        func generate(_ step: Int, _ frame: MLX321DrawStream.Frame, seed: UInt64 = 0) throws -> [Int32] {
            try engine.generateFrame(
                inputEmbeddings: step == 0 ? text : nil, nextTextEmbed: step == 0 ? nil : text,
                talkerSampling: .init(seed: seed), subtalkerSampling: .init(seed: 77),
                stepIndex: step, allowsEOS: false, mlx321Frame: frame
            ).codes
        }
        XCTAssertThrowsError(try generate(0, next))
        XCTAssertThrowsError(try generate(0, first, seed: 1))
        XCTAssertEqual(engine.currentPositionOffset, 0)
        XCTAssertEqual(try generate(0, first), [
            5, 570, 1406, 1200, 528, 1863, 1741, 461, 558, 19, 37, 1943, 2006, 12, 1624, 1296
        ])
        XCTAssertEqual(try generate(1, next), [
            47, 1929, 1249, 923, 1927, 301, 578, 1922, 1711, 1911, 1104, 680, 979, 1546, 1250, 1104
        ])
    }

    static func writeSyntheticTalker(
        withMTP: Bool,
        seed: UInt64,
        corruptTensorWithNaN: String? = nil,
        numTalkerLayers: Int = 2,
        denseLinears: Bool = false,
        mixedCPCodecDtypes: Bool = false,
        q8CodecEmbedding: Bool = false,
        boostEOSBias: Float? = nil,
        corruptTensorRow: (name: String, row: Int)? = nil,
        headDim: Int = 16,
        cpHeadDimOverride: Int? = nil,
        predictorVocabulary: Int? = nil,
        talkerVocabulary: Int? = nil,
        uniformHeads: Bool = false,
        oddVocab: Bool = false,
        force8ByteDataStart: Bool = false,
        exactLayout: Bool = false,
        lastLayerAttentionBits: Int = 8,
        predictorHeads: Int? = nil
    ) throws -> URL {
        var st = seed
        func nextU64() -> UInt64 {
            st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return st
        }
        func nextF(_ scale: Float) -> Float {
            let u = Float(UInt32(truncatingIfNeeded: nextU64() >> 40)) / Float(1 << 24)
            return (u * 2.0 - 1.0) * scale
        }
        func toBF16(_ v: Float) -> UInt16 {
            UInt16(truncatingIfNeeded: v.bitPattern >> 16)
        }
        var entries: [(String, String, [Int], Data)] = []
        func addBF16(_ name: String, _ shape: [Int], _ vals: [Float]) {
            var bits = vals.map(toBF16)
            if name == corruptTensorWithNaN, !bits.isEmpty {
                bits[0] = 0x7FC0 // quiet NaN in BF16
            }
            if let cr = corruptTensorRow, cr.name == name, shape.count == 2 {
                let idx = cr.row * shape[1]
                if idx >= 0 && idx < bits.count { bits[idx] = 0x7FC0 }
            }
            entries.append((name, "BF16", shape, bits.withUnsafeBytes { unsafe Data($0) }))
        }
        func addF32(_ name: String, _ shape: [Int], _ vals: [Float]) {
            var copy = vals
            if name == corruptTensorWithNaN, !copy.isEmpty {
                copy[0] = .nan
            }
            if let cr = corruptTensorRow, cr.name == name, shape.count == 2 {
                let idx = cr.row * shape[1]
                if idx >= 0 && idx < copy.count { copy[idx] = .nan }
            }
            entries.append((name, "F32", shape, copy.withUnsafeBytes { unsafe Data($0) }))
        }
        func addNorm(_ name: String, _ dim: Int) {
            let vals = (0 ..< dim).map { _ in 1.0 + nextF(0.15) }
            if withMTP { addBF16(name, [dim], vals) } else { addF32(name, [dim], vals) }
        }
        func addQuant(_ prefix: String, outF: Int, inF: Int, bits: Int, gs: Int, scale: Float, withBias: Bool = false, forceQuant: Bool = false) {
            if denseLinears && !forceQuant {
                let wVals = (0 ..< outF * inF).map { _ in nextF(scale) }
                if withMTP { addBF16("\(prefix).weight", [outF, inF], wVals) } else { addF32("\(prefix).weight", [outF, inF], wVals) }
                if withBias {
                    let bVals = (0 ..< outF).map { _ in nextF(0.05) }
                    if withMTP { addBF16("\(prefix).bias", [outF], bVals) } else { addF32("\(prefix).bias", [outF], bVals) }
                }
                return
            }
            let packedCols = (bits == 4) ? (inF / 8) : (inF / 4)
            let groups = inF / gs
            var wU32 = [UInt32](repeating: 0, count: outF * packedCols)
            for i in 0 ..< wU32.count {
                wU32[i] = UInt32(truncatingIfNeeded: nextU64() >> 32)
            }
            let scScale = scale / Float((1 << bits) - 1)
            let scVals = (0 ..< outF * groups).map { _ in abs(nextF(scScale)) + scScale * 0.25 }
            // Weights with a common offset leave a network that can only answer with
            // one vector or its negative. Center them where outputs are compared.
            let biVals = exactLayout
                ? scVals.map { -$0 * Float((1 << bits) - 1) / 2 }
                : (0 ..< outF * groups).map { _ in -0.5 * scale + nextF(scale * 0.1) }
            entries.append(("\(prefix).weight", "U32", [outF, packedCols], wU32.withUnsafeBytes { unsafe Data($0) }))
            addBF16("\(prefix).scales", [outF, groups], scVals)
            addBF16("\(prefix).biases", [outF, groups], biVals)
            if withBias {
                let bVals = (0 ..< outF).map { _ in nextF(0.05) }
                if withMTP { addBF16("\(prefix).bias", [outF], bVals) } else { addF32("\(prefix).bias", [outF], bVals) }
            }
        }
        func addDenseEmbed(_ prefix: String, vocab: Int, dim: Int, forceF32: Bool? = nil) {
            let vals = (0 ..< vocab * dim).map { _ in nextF(0.25) }
            let useF32 = forceF32 ?? !withMTP
            if useF32 { addF32("\(prefix).weight", [vocab, dim], vals) } else { addBF16("\(prefix).weight", [vocab, dim], vals) }
        }

        // ExactTalker needs groups of 64 and the model's whole-head width.
        let hidden = exactLayout ? 512 : (headDim == 128) ? 256 : 64
        let inter = exactLayout ? 1_024 : (headDim == 128) ? 256 : 128
        let numLayers = numTalkerLayers, numQ = 4, numKV = 2
        let textVocab = 64, vocab = talkerVocabulary ?? (oddVocab ? 65 : 64)
        let cpHidden = exactLayout ? 512 : withMTP ? ((headDim == 128) ? 64 : 32) : hidden
        let cpInter = exactLayout ? 1_024 : (headDim == 128) ? 128 : 64
        let cpLayers = 2
        let cpQ = exactLayout ? 8 : (cpHeadDimOverride == 128) ? 2 : 4
        let cpKV = exactLayout ? 4 : (cpHeadDimOverride == 128) ? 1 : 2
        let cpHeadDim = cpHeadDimOverride ?? (exactLayout ? 128 : (headDim == 128) ? 16 : (withMTP ? 8 : 16))
        let cpVocab = predictorVocabulary ?? (exactLayout ? 2_048 : oddVocab ? 33 : 32), cpHeads = predictorHeads ?? (uniformHeads ? 15 : 3), gs = exactLayout ? 64 : 32
        let headScale: Float = uniformHeads ? 0 : 0.25

        addQuant("talker.model.text_embedding", outF: textVocab, inF: hidden, bits: 8, gs: gs, scale: 0.4, forceQuant: true)
        addQuant("talker.text_projection.linear_fc1", outF: hidden, inF: hidden, bits: 4, gs: gs, scale: 0.2, withBias: true)
        addQuant("talker.text_projection.linear_fc2", outF: hidden, inF: hidden, bits: 4, gs: gs, scale: 0.2, withBias: true)
        if q8CodecEmbedding {
            addQuant("talker.model.codec_embedding", outF: vocab, inF: hidden, bits: 8, gs: gs, scale: 0.25, forceQuant: true)
        } else {
            addDenseEmbed("talker.model.codec_embedding", vocab: vocab, dim: hidden)
        }

        for i in 0 ..< numLayers {
            let p = "talker.model.layers.\(i)"
            addNorm("\(p).input_layernorm.weight", hidden)
            let queryBits = i == numLayers - 1 ? lastLayerAttentionBits : 8
            addQuant("\(p).self_attn.q_proj", outF: numQ * headDim, inF: hidden, bits: queryBits, gs: gs, scale: 0.18)
            addQuant("\(p).self_attn.k_proj", outF: numKV * headDim, inF: hidden, bits: 8, gs: gs, scale: 0.18)
            addQuant("\(p).self_attn.v_proj", outF: numKV * headDim, inF: hidden, bits: 8, gs: gs, scale: 0.18)
            addQuant("\(p).self_attn.o_proj", outF: hidden, inF: numQ * headDim, bits: 8, gs: gs, scale: 0.18)
            addNorm("\(p).self_attn.q_norm.weight", headDim)
            addNorm("\(p).self_attn.k_norm.weight", headDim)
            addNorm("\(p).post_attention_layernorm.weight", hidden)
            addQuant("\(p).mlp.gate_proj", outF: inter, inF: hidden, bits: 4, gs: gs, scale: 0.18)
            addQuant("\(p).mlp.up_proj", outF: inter, inF: hidden, bits: 4, gs: gs, scale: 0.18)
            addQuant("\(p).mlp.down_proj", outF: hidden, inF: inter, bits: 4, gs: gs, scale: 0.18)
        }
        addNorm("talker.model.norm.weight", hidden)
        addQuant("talker.codec_head", outF: vocab, inF: hidden, bits: 4, gs: gs, scale: headScale)
        if let eosBoost = boostEOSBias {
            var biasVals = [Float](repeating: 0.0, count: vocab)
            biasVals[50] = eosBoost
            addF32("talker.codec_head.bias", [vocab], biasVals)
        }

        if withMTP {
            addQuant("talker.code_predictor.small_to_mtp_projection", outF: cpHidden, inF: hidden, bits: 4, gs: gs, scale: 0.2, withBias: true)
        }
        for i in 0 ..< cpLayers {
            let p = "talker.code_predictor.model.layers.\(i)"
            addNorm("\(p).input_layernorm.weight", cpHidden)
            addQuant("\(p).self_attn.q_proj", outF: cpQ * cpHeadDim, inF: cpHidden, bits: 4, gs: gs, scale: 0.2)
            addQuant("\(p).self_attn.k_proj", outF: cpKV * cpHeadDim, inF: cpHidden, bits: 4, gs: gs, scale: 0.2)
            addQuant("\(p).self_attn.v_proj", outF: cpKV * cpHeadDim, inF: cpHidden, bits: 4, gs: gs, scale: 0.2)
            addQuant("\(p).self_attn.o_proj", outF: cpHidden, inF: cpQ * cpHeadDim, bits: 4, gs: gs, scale: 0.2)
            addNorm("\(p).self_attn.q_norm.weight", cpHeadDim)
            addNorm("\(p).self_attn.k_norm.weight", cpHeadDim)
            addNorm("\(p).post_attention_layernorm.weight", cpHidden)
            addQuant("\(p).mlp.gate_proj", outF: cpInter, inF: cpHidden, bits: 4, gs: gs, scale: 0.2)
            addQuant("\(p).mlp.up_proj", outF: cpInter, inF: cpHidden, bits: 4, gs: gs, scale: 0.2)
            addQuant("\(p).mlp.down_proj", outF: cpHidden, inF: cpInter, bits: 4, gs: gs, scale: 0.2)
        }
        addNorm("talker.code_predictor.model.norm.weight", cpHidden)
        for i in 0 ..< cpHeads {
            let forceF32: Bool? = mixedCPCodecDtypes ? (i == 0) : nil
            addDenseEmbed("talker.code_predictor.model.codec_embedding.\(i)", vocab: cpVocab, dim: hidden, forceF32: forceF32)
            addQuant("talker.code_predictor.lm_head.\(i)", outF: cpVocab, inF: cpHidden, bits: 4, gs: gs, scale: headScale)
        }

        var headerMap: [String: Any] = [:]
        var payload = Data()
        for (name, dtype, shape, data) in entries {
            let pad = (16 - (payload.count % 16)) % 16
            if pad > 0 { payload.append(Data(count: pad)) }
            let start = payload.count
            payload.append(data)
            headerMap[name] = ["dtype": dtype, "shape": shape, "data_offsets": [start, payload.count]]
        }
        var headerData = try JSONSerialization.data(withJSONObject: headerMap, options: [.sortedKeys])
        let targetRem = force8ByteDataStart ? 8 : 0
        let hpad = (16 + targetRem - ((8 + headerData.count) % 16)) % 16
        if hpad > 0 { headerData.append(Data(repeating: 0x20, count: hpad)) }
        var fileData = Data()
        var headerLen = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLen) { unsafe fileData.append(contentsOf: $0) }
        fileData.append(headerData)
        fileData.append(payload)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-talker-synth-\(UUID().uuidString).safetensors")
        try fileData.write(to: url)
        return url
    }
}
