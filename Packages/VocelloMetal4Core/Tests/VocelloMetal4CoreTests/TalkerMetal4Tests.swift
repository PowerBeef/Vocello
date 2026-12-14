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
            var position = 0
            for (count, capacity) in [(8, 128), (120, 128), (1, 256), (127, 256), (1, 512), (255, 512), (1, 1_024)] {
                let width = dynamic.configuration.hiddenSize
                let inputs = (0 ..< count * width).map { Float(($0 + position) % 37 - 18) / 128 }
                let a = try control.talkerForward(inputEmbeddings: inputs, seqLen: count)
                let b = try dynamic.talkerForward(inputEmbeddings: inputs, seqLen: count)
                position += count
                XCTAssertEqual(dynamic.allocatedKVCapacity, capacity)
                XCTAssertEqual(dynamic.currentPositionOffset, position)
                XCTAssertTrue(a.lastLogits.elementsEqual(b.lastLogits) { $0.bitPattern == $1.bitPattern })
                XCTAssertTrue(a.lastHidden.elementsEqual(b.lastHidden) { $0.bitPattern == $1.bitPattern })
                func prefix(_ model: Metal4TalkerEngine) throws -> [Data] {
                    try Self.kvPrefix(model.kvBuffersForTesting, config: model.configuration,
                                      capacity: model.allocatedKVCapacity, rows: position)
                }
                XCTAssertEqual(try prefix(dynamic), try prefix(control))
            }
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
        let batch = try eng8.makeBatchSession(batchSize: 2, cacheMode: .linear)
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
        oddVocab: Bool = false,
        force8ByteDataStart: Bool = false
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
            let biVals = (0 ..< outF * groups).map { _ in -0.5 * scale + nextF(scale * 0.1) }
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

        let hidden = (headDim == 128) ? 256 : 64
        let inter = (headDim == 128) ? 256 : 128
        let numLayers = numTalkerLayers, numQ = 4, numKV = 2
        let textVocab = 64, vocab = oddVocab ? 65 : 64
        let cpHidden = withMTP ? ((headDim == 128) ? 64 : 32) : hidden
        let cpInter = (headDim == 128) ? 128 : 64
        let cpLayers = 2
        let cpQ = (cpHeadDimOverride == 128) ? 2 : 4
        let cpKV = (cpHeadDimOverride == 128) ? 1 : 2
        let cpHeadDim = cpHeadDimOverride ?? ((headDim == 128) ? 16 : (withMTP ? 8 : 16))
        let cpVocab = oddVocab ? 33 : 32, cpHeads = 3, gs = 32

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
            addQuant("\(p).self_attn.q_proj", outF: numQ * headDim, inF: hidden, bits: 8, gs: gs, scale: 0.18)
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
        addQuant("talker.codec_head", outF: vocab, inF: hidden, bits: 4, gs: gs, scale: 0.25)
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
            addQuant("talker.code_predictor.lm_head.\(i)", outF: cpVocab, inF: cpHidden, bits: 4, gs: gs, scale: 0.25)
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
