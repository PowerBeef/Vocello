import Foundation
import Metal
@testable import VocelloMetal4Core
import XCTest

final class TalkerBatchAndHibernationTests: XCTestCase {
    private static let synthASeed: UInt64 = 0x5441_4C4B_2026_4501
    private static let synthBSeed: UInt64 = 0x5441_4C4B_2026_4502

    private func requireMetal4Runtime() throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        return try TestMetal4Runtime.make(device: device)
    }

    private func makePromptAndTrails(
        engine: Metal4TalkerEngine,
        seqLen: Int,
        trailCount: Int,
        slotSeed: Int
    ) throws -> (prefill: [Float], trails: [[Float]]) {
        let hidden = engine.configuration.hiddenSize
        let textVocab = engine.configuration.textVocabSize
        let codecVocab = engine.configuration.codecVocabSize
        let textIDs: [Int32] = (0 ..< seqLen).map { i in
            Int32((i * 7 + slotSeed * 13 + 3) % textVocab)
        }
        let codecIDs: [Int32] = (0 ..< seqLen).map { i in
            Int32((i * 5 + slotSeed * 11 + 1) % codecVocab)
        }
        let trailIDs: [Int32] = (0 ..< trailCount).map { i in
            Int32((i * 9 + slotSeed * 17 + 5) % textVocab)
        }
        let textEmb = try engine.embedTextProjected(tokenIDs: textIDs)
        let codecEmb = try engine.embedCodec(tokenIDs: codecIDs)
        let prefill = zip(textEmb, codecEmb).map(+)
        let trailFlat = try engine.embedTextProjected(tokenIDs: trailIDs)
        let trails: [[Float]] = (0 ..< trailCount).map { i in
            Array(trailFlat[(i * hidden) ..< ((i + 1) * hidden)])
        }
        return (prefill, trails)
    }

    private func runSingleStreamReference(
        engine: Metal4TalkerEngine,
        cacheMode: Metal4TalkerEngine.KVCacheMode,
        prefill: [Float],
        seqLen: Int,
        trails: [[Float]],
        talkerSampling: Metal4TalkerEngine.SamplingConfig,
        subtalkerSampling: Metal4TalkerEngine.SamplingConfig,
        allowsEOS: Bool = false
    ) throws -> [Metal4TalkerEngine.FrameResult] {
        engine.resetState()
        var frames: [Metal4TalkerEngine.FrameResult] = []
        frames.reserveCapacity(1 + trails.count)
        let f0 = try engine.generateFrame(
            inputEmbeddings: prefill,
            seqLen: seqLen,
            cacheMode: cacheMode,
            talkerSampling: talkerSampling,
            subtalkerSampling: subtalkerSampling,
            stepIndex: 0,
            allowsEOS: allowsEOS
        )
        frames.append(f0)
        for (idx, trail) in trails.enumerated() {
            let fr = try engine.generateFrame(
                nextTextEmbed: trail,
                talkerSampling: talkerSampling,
                subtalkerSampling: subtalkerSampling,
                stepIndex: idx + 1,
                allowsEOS: allowsEOS
            )
            frames.append(fr)
        }
        return frames
    }

    private func assertFrameBitIdentical(
        _ actual: Metal4TalkerEngine.FrameResult,
        _ expected: Metal4TalkerEngine.FrameResult,
        context: String
    ) {
        XCTAssertEqual(actual.codes, expected.codes, "\(context) codes mismatch")
        XCTAssertEqual(actual.isEOS, expected.isEOS, "\(context) isEOS mismatch")
        XCTAssertEqual(
            actual.entropy.bitPattern,
            expected.entropy.bitPattern,
            "\(context) entropy bits diverged (\(actual.entropy) vs \(expected.entropy))"
        )
        XCTAssertEqual(
            actual.eosProbability.bitPattern,
            expected.eosProbability.bitPattern,
            "\(context) eosProbability bits diverged (\(actual.eosProbability) vs \(expected.eosProbability))"
        )
    }

    // MARK: - B = 1..4 Bit-Identical Parity (MTP + Hybrid Q8/Q4, FP32 & FP16 KV)

    func testBatch1Through4MatchesSingleStreamBitIdenticallyWithMTP() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let seqLens = [4, 6, 8, 10]
        let decodeSteps = 10
        let configs: [(Metal4TalkerEngine.SamplingConfig, Metal4TalkerEngine.SamplingConfig)] = [
            (.greedy(), .greedy()),
            (
                .init(temperature: 0.9, topP: 0.95, topK: 20, minP: 0.0, repetitionPenalty: 1.05, seed: 4_001),
                .init(temperature: 0.85, topP: 0.95, topK: 16, minP: 0.0, repetitionPenalty: 1.0, seed: 5_001)
            ),
            (
                .init(temperature: 0.75, topP: 0.9, topK: 12, minP: 0.02, repetitionPenalty: 1.15, seed: 4_002),
                .init(temperature: 0.75, topP: 0.9, topK: 12, minP: 0.0, repetitionPenalty: 1.0, seed: 5_002)
            ),
            (.greedy(repetitionPenalty: 1.1), .greedy()),
        ]

        for kvPrecision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            let engine = try Metal4TalkerEngine(
                weightsURL: url,
                runtime: runtime,
                mropeSection: [4, 2, 2],
                codecEosTokenId: 50,
                codecVocabSize: 48,
                kvCachePrecision: kvPrecision
            )

            var prompts: [(prefill: [Float], trails: [[Float]])] = []
            var refs: [[Metal4TalkerEngine.FrameResult]] = []
            for slot in 0 ..< 4 {
                let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: decodeSteps, slotSeed: slot)
                prompts.append(data)
                let ref = try runSingleStreamReference(
                    engine: engine,
                    cacheMode: .linear,
                    prefill: data.prefill,
                    seqLen: seqLens[slot],
                    trails: data.trails,
                    talkerSampling: configs[slot].0,
                    subtalkerSampling: configs[slot].1
                )
                refs.append(ref)
            }

            for batchSize in 1 ... 4 {
                let session = try engine.makeBatchSession(batchSize: batchSize, cacheMode: .linear)
                XCTAssertEqual(session.batchSize, batchSize)
                for slot in 0 ..< batchSize {
                    XCTAssertFalse(session.isSlotReadyForDecode(slot))
                    let f0 = try session.prefillSlot(
                        slot,
                        inputEmbeddings: prompts[slot].prefill,
                        seqLen: seqLens[slot],
                        talkerSampling: configs[slot].0,
                        subtalkerSampling: configs[slot].1,
                        stepIndex: 0,
                        allowsEOS: false
                    )
                    XCTAssertTrue(session.isSlotReadyForDecode(slot))
                    XCTAssertEqual(session.positionOffset(forSlot: slot), seqLens[slot])
                    assertFrameBitIdentical(f0, refs[slot][0], context: "KV=\(kvPrecision) B=\(batchSize) slot=\(slot) frame=0")
                }

                for step in 0 ..< decodeSteps {
                    let rowInputs = (0 ..< batchSize).map { slot in
                        Metal4TalkerBatchSession.RowDecodeInput(
                            nextTextEmbed: prompts[slot].trails[step],
                            talkerSampling: configs[slot].0,
                            subtalkerSampling: configs[slot].1,
                            stepIndex: step + 1,
                            allowsEOS: false
                        )
                    }
                    let outs = try session.decodeBatchStep(inputs: rowInputs)
                    XCTAssertEqual(outs.count, batchSize)
                    for slot in 0 ..< batchSize {
                        let actual = try XCTUnwrap(outs[slot])
                        XCTAssertEqual(session.positionOffset(forSlot: slot), seqLens[slot] + step + 1)
                        assertFrameBitIdentical(
                            actual,
                            refs[slot][step + 1],
                            context: "KV=\(kvPrecision) B=\(batchSize) slot=\(slot) frame=\(step + 1)"
                        )
                    }
                }
                session.resetAll()
                for slot in 0 ..< batchSize {
                    XCTAssertFalse(session.isSlotReadyForDecode(slot))
                    XCTAssertEqual(session.positionOffset(forSlot: slot), 0)
                }
            }
        }
    }

    // MARK: - Unfused QKV / Dense Linears / Unfused MLP / No MTP / Mixed CP Codec Dtypes

    func testBatch4WithoutMTPDenseLinearsAndMixedCPCodecDtypesMatchesB1() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: false,
            seed: Self.synthBSeed,
            denseLinears: true,
            mixedCPCodecDtypes: true
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertFalse(engine.configuration.hasMTPProjection)

        let seqLens = [5, 7, 6, 9]
        let decodeSteps = 6
        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 4 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: decodeSteps, slotSeed: 20 + slot)
            prompts.append(data)
            let sampling = Metal4TalkerEngine.SamplingConfig(
                temperature: slot.isMultiple(of: 2) ? 0.0 : 0.85,
                topP: 0.92,
                topK: 16,
                minP: 0.0,
                repetitionPenalty: 1.05,
                seed: UInt64(9_000 + slot)
            )
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: .linear,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: sampling,
                subtalkerSampling: sampling
            ))
        }

        let session = try engine.makeBatchSession(batchSize: 4, cacheMode: .linear)
        for slot in 0 ..< 4 {
            let sampling = Metal4TalkerEngine.SamplingConfig(
                temperature: slot.isMultiple(of: 2) ? 0.0 : 0.85,
                topP: 0.92,
                topK: 16,
                minP: 0.0,
                repetitionPenalty: 1.05,
                seed: UInt64(9_000 + slot)
            )
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: sampling,
                subtalkerSampling: sampling,
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "Dense/NoMTP slot=\(slot) frame=0")
        }

        for step in 0 ..< decodeSteps {
            let inputs = (0 ..< 4).map { slot in
                let sampling = Metal4TalkerEngine.SamplingConfig(
                    temperature: slot.isMultiple(of: 2) ? 0.0 : 0.85,
                    topP: 0.92,
                    topK: 16,
                    minP: 0.0,
                    repetitionPenalty: 1.05,
                    seed: UInt64(9_000 + slot)
                )
                return Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[step],
                    talkerSampling: sampling,
                    subtalkerSampling: sampling,
                    stepIndex: step + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 4 {
                assertFrameBitIdentical(
                    try XCTUnwrap(outs[slot]),
                    refs[slot][step + 1],
                    context: "Dense/NoMTP slot=\(slot) frame=\(step + 1)"
                )
            }
        }
    }

    // MARK: - Continuous Batching: Inactive Slot Preservation & Mid-Run Recycling

    func testContinuousBatchingInactiveSlotPreservationAndMidRunSlotRecycling() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )

        let seqLens = [5, 7, 9, 11]
        let totalSteps = 10
        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 4 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: totalSteps, slotSeed: 40 + slot)
            prompts.append(data)
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: .linear,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: .greedy(repetitionPenalty: 1.08),
                subtalkerSampling: .greedy()
            ))
        }

        // Replacement prompt to recycle into slot 1 mid-run.
        let recycledSeqLen = 6
        let recycledSteps = 4
        let recycled = try makePromptAndTrails(engine: engine, seqLen: recycledSeqLen, trailCount: recycledSteps, slotSeed: 99)
        let recycledRef = try runSingleStreamReference(
            engine: engine,
            cacheMode: .linear,
            prefill: recycled.prefill,
            seqLen: recycledSeqLen,
            trails: recycled.trails,
            talkerSampling: .init(temperature: 0.8, topP: 0.95, topK: 16, minP: 0.0, repetitionPenalty: 1.05, seed: 7_777),
            subtalkerSampling: .greedy()
        )

        let session = try engine.makeBatchSession(batchSize: 4, cacheMode: .linear)
        for slot in 0 ..< 4 {
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: .greedy(repetitionPenalty: 1.08),
                subtalkerSampling: .greedy(),
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "CB prefill slot=\(slot)")
        }

        // Phase A: All 4 slots active for 3 steps.
        for step in 0 ..< 3 {
            let inputs = (0 ..< 4).map { slot in
                Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[step],
                    talkerSampling: .greedy(repetitionPenalty: 1.08),
                    subtalkerSampling: .greedy(),
                    stepIndex: step + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 4 {
                assertFrameBitIdentical(try XCTUnwrap(outs[slot]), refs[slot][step + 1], context: "CB PhaseA slot=\(slot) step=\(step)")
            }
        }

        // Phase B: Slot 1 pauses (inactive) for 3 steps while slots 0, 2, 3 advance; slot 1 offset must stay frozen.
        let slot1OffsetBeforePause = session.positionOffset(forSlot: 1)
        for step in 3 ..< 6 {
            let inputs: [Metal4TalkerBatchSession.RowDecodeInput] = (0 ..< 4).map { slot in
                if slot == 1 { return .inactive }
                return Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[step],
                    talkerSampling: .greedy(repetitionPenalty: 1.08),
                    subtalkerSampling: .greedy(),
                    stepIndex: step + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            XCTAssertNil(outs[1])
            XCTAssertEqual(session.positionOffset(forSlot: 1), slot1OffsetBeforePause)
            for slot in [0, 2, 3] {
                assertFrameBitIdentical(try XCTUnwrap(outs[slot]), refs[slot][step + 1], context: "CB PhaseB slot=\(slot) step=\(step)")
            }
        }

        // Phase C: Recycle slot 1 with a brand-new segment without disturbing slots 0, 2, 3!
        try session.resetSlot(1)
        XCTAssertFalse(session.isSlotReadyForDecode(1))
        XCTAssertEqual(session.positionOffset(forSlot: 1), 0)
        let recycledF0 = try session.prefillSlot(
            1,
            inputEmbeddings: recycled.prefill,
            seqLen: recycledSeqLen,
            talkerSampling: .init(temperature: 0.8, topP: 0.95, topK: 16, minP: 0.0, repetitionPenalty: 1.05, seed: 7_777),
            subtalkerSampling: .greedy(),
            stepIndex: 0,
            allowsEOS: false
        )
        assertFrameBitIdentical(recycledF0, recycledRef[0], context: "CB Recycled slot=1 frame=0")

        // Phase D: Resume all 4 slots simultaneously for 4 more steps!
        for rStep in 0 ..< recycledSteps {
            let mainStep = 6 + rStep
            let inputs: [Metal4TalkerBatchSession.RowDecodeInput] = (0 ..< 4).map { slot in
                if slot == 1 {
                    return Metal4TalkerBatchSession.RowDecodeInput(
                        nextTextEmbed: recycled.trails[rStep],
                        talkerSampling: .init(temperature: 0.8, topP: 0.95, topK: 16, minP: 0.0, repetitionPenalty: 1.05, seed: 7_777),
                        subtalkerSampling: .greedy(),
                        stepIndex: rStep + 1,
                        allowsEOS: false
                    )
                }
                return Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[mainStep],
                    talkerSampling: .greedy(repetitionPenalty: 1.08),
                    subtalkerSampling: .greedy(),
                    stepIndex: mainStep + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            assertFrameBitIdentical(try XCTUnwrap(outs[1]), recycledRef[rStep + 1], context: "CB PhaseD recycled slot=1 step=\(rStep)")
            for slot in [0, 2, 3] {
                assertFrameBitIdentical(try XCTUnwrap(outs[slot]), refs[slot][mainStep + 1], context: "CB PhaseD slot=\(slot) step=\(mainStep)")
            }
        }
    }

    func testDynamicActiveSpanTailCompactionAndGapMasksBitIdentical() throws {
        XCTAssertNil(Metal4TalkerBatchSession.activeSlots(in: 0))
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }
        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            try checkActiveIntervals(runtime: runtime, url: url, precision: precision, mode: .linear)
            try checkActiveIntervals(runtime: runtime, url: url, precision: precision, mode: .rotating(keep: 3, window: 6))
        }
    }

    private func checkActiveIntervals(
        runtime: Metal4Runtime, url: URL,
        precision: Metal4TalkerEngine.KVCachePrecision, mode: Metal4TalkerEngine.KVCacheMode
    ) throws {
        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: precision
        )

        let seqLens = [4, 6, 5, 7]
        // Start together, exercise all 15 nonempty masks and resume all four original
        // histories after sparse steps. Every slot advances nine times, including wraps.
        let schedule = [15] + Array(1 ... 15)
        let maxSteps = 9
        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        let sampling = Metal4TalkerEngine.SamplingConfig(
            temperature: 0.75, topP: 0.92, topK: 20, minP: 0.0, repetitionPenalty: 1.07, seed: 2026
        )
        for slot in 0 ..< 4 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: maxSteps, slotSeed: 120 + slot)
            prompts.append(data)
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: mode,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: sampling,
                subtalkerSampling: sampling
            ))
        }

        let session = try engine.makeBatchSession(batchSize: 4, cacheMode: mode)
        for slot in 0 ..< 4 {
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: sampling,
                subtalkerSampling: sampling,
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "Span prefill slot=\(slot)")
        }

        var slotSteps = [0, 0, 0, 0]
        for (phase, bits) in schedule.enumerated() {
            let mask = seqLens.indices.map { bits & (1 << $0) != 0 }
            let lower = try XCTUnwrap(mask.firstIndex(of: true))
            let upper = try XCTUnwrap(mask.lastIndex(of: true))
            XCTAssertEqual(Metal4TalkerBatchSession.activeSlots(in: UInt32(bits)), lower ..< (upper + 1))
            let inputs: [Metal4TalkerBatchSession.RowDecodeInput] = (0 ..< 4).map { slot in
                guard mask[slot] else { return .inactive }
                let st = slotSteps[slot]
                return Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[st],
                    talkerSampling: sampling,
                    subtalkerSampling: sampling,
                    stepIndex: st + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 4 {
                if mask[slot] {
                    let st = slotSteps[slot]
                    assertFrameBitIdentical(
                        try XCTUnwrap(outs[slot]),
                        refs[slot][st + 1],
                        context: "Span phase=\(phase) slot=\(slot) step=\(st)"
                    )
                    slotSteps[slot] += 1
                } else {
                    XCTAssertNil(outs[slot], "Inactive slot \(slot) in phase \(phase) must return nil")
                }
                XCTAssertEqual(session.positionOffset(forSlot: slot), seqLens[slot] + slotSteps[slot])
            }
        }
        XCTAssertEqual(slotSteps, [9, 9, 9, 9])
    }

    func testDynamicActiveSpanUnfusedDenseAndNoMTPBitIdentical() throws {
        let runtime = try requireMetal4Runtime()
        // Exercises activeSpan < batchSize across unfused dense linear, no-MTP blit copy,
        // !useFusedSum (cpEmbedCode0NextOff + cpEmbedAccumOffs), talkerSwigluCntBuf, and cpSwigluCntBuf.
        let url = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: false,
            seed: Self.synthBSeed,
            denseLinears: true,
            mixedCPCodecDtypes: true
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )

        let seqLens = [3, 5, 4]
        let maxSteps = 4
        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 3 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: maxSteps, slotSeed: 150 + slot)
            prompts.append(data)
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: .linear,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: .greedy(repetitionPenalty: 1.05),
                subtalkerSampling: .greedy()
            ))
        }

        let session = try engine.makeBatchSession(batchSize: 3, cacheMode: .linear)
        for slot in 0 ..< 3 {
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: .greedy(repetitionPenalty: 1.05),
                subtalkerSampling: .greedy(),
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "UnfusedSpan prefill slot=\(slot)")
        }

        let schedule: [[Bool]] = [
            [true, true, true],   // activeSpan = 3
            [true, true, false],  // activeSpan = 2
            [true, false, false], // activeSpan = 1
            [true, true, true],   // activeSpan = 3 (slot 2 resumes untouched!)
        ]
        var slotSteps = [0, 0, 0]
        for (phase, mask) in schedule.enumerated() {
            let inputs: [Metal4TalkerBatchSession.RowDecodeInput] = (0 ..< 3).map { slot in
                guard mask[slot] else { return .inactive }
                let st = slotSteps[slot]
                return Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[st],
                    talkerSampling: .greedy(repetitionPenalty: 1.05),
                    subtalkerSampling: .greedy(),
                    stepIndex: st + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 3 {
                if mask[slot] {
                    let st = slotSteps[slot]
                    assertFrameBitIdentical(
                        try XCTUnwrap(outs[slot]),
                        refs[slot][st + 1],
                        context: "UnfusedSpan phase=\(phase) slot=\(slot) step=\(st)"
                    )
                    slotSteps[slot] += 1
                } else {
                    XCTAssertNil(outs[slot])
                }
            }
        }
    }

    // MARK: - Linear KV Cache Growth With Independent Slot Stride Repacking

    func testLinearKVCacheGrowthPreservesShortAndLongSlotsBitIdentically() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        for precision in [Metal4TalkerEngine.KVCachePrecision.fp32, .fp16] {
            try checkLinearKVGrowth(runtime: runtime, url: url, precision: precision)
        }
    }

    private func checkLinearKVGrowth(
        runtime: Metal4Runtime, url: URL, precision: Metal4TalkerEngine.KVCachePrecision
    ) throws {
        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: precision
        )

        // Prefill the short slot first so the long slot fits without reserving
        // headroom. Its third decode must repack the live rows of both slots.
        let seqLens = [23, 510]
        let decodeSteps = 8
        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 2 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: decodeSteps, slotSeed: 60 + slot)
            prompts.append(data)
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: .linear,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy()
            ))
        }

        let session = try engine.makeBatchSession(batchSize: 2, cacheMode: .linear)
        for slot in 0 ..< 2 {
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy(),
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "KV \(precision) prefill slot=\(slot)")
        }

        let initial = session.kvCapacity
        XCTAssertEqual(initial, 512)
        func history() throws -> [[Data]] {
            try seqLens.indices.map { slot in
                try TalkerMetal4Tests.kvPrefix(
                    session.kvBuffersForTesting, config: engine.configuration,
                    capacity: session.kvCapacity, rows: seqLens[slot] + 2, slot: slot
                )
            }
        }
        var beforeGrowth: [[Data]] = []
        var steps = [0, 0]
        for step in 0 ..< decodeSteps {
            // Only slot one is active when the history stride changes.
            let inputs: [Metal4TalkerBatchSession.RowDecodeInput] = (0 ..< 2).map { slot in
                if step == 2 && slot == 0 { return .inactive }
                return Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[steps[slot]],
                    talkerSampling: .greedy(),
                    subtalkerSampling: .greedy(),
                    stepIndex: steps[slot] + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            if step < 2 {
                XCTAssertEqual(session.kvCapacity, initial)
                if step == 1 { beforeGrowth = try history() }
            } else {
                XCTAssertGreaterThan(session.kvCapacity, initial)
                XCTAssertEqual(try history(), beforeGrowth)
            }
            for slot in 0 ..< 2 {
                if step == 2 && slot == 0 {
                    XCTAssertNil(outs[slot])
                    XCTAssertEqual(session.positionOffset(forSlot: slot), seqLens[slot] + steps[slot])
                    continue
                }
                steps[slot] += 1
                XCTAssertEqual(session.positionOffset(forSlot: slot), seqLens[slot] + steps[slot])
                assertFrameBitIdentical(
                    try XCTUnwrap(outs[slot]),
                    refs[slot][steps[slot]],
                    context: "KV \(precision) slot=\(slot) step=\(steps[slot])"
                )
            }
        }
    }

    // MARK: - Rotating Pinned-Prefix KV Wraparound & Prefill Fail-Closed

    func testRotatingPinnedPrefixKVWraparoundAndPrefillFailClosed() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )

        let mode: Metal4TalkerEngine.KVCacheMode = .rotating(keep: 3, window: 6) // capacity = 9
        let session = try engine.makeBatchSession(batchSize: 2, cacheMode: mode)

        // Prefill > keep + window must fail closed!
        let oversized = try makePromptAndTrails(engine: engine, seqLen: 10, trailCount: 1, slotSeed: 70)
        XCTAssertThrowsError(try session.prefillSlot(0, inputEmbeddings: oversized.prefill, seqLen: 10)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for rotating prefill > keep+window, got \(error)")
            }
        }

        // Slot 0 starts at 4 (wraps at step 6), slot 1 starts at 7 (wraps at step 3).
        let seqLens = [4, 7]
        let decodeSteps = 12
        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 2 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: decodeSteps, slotSeed: 71 + slot)
            prompts.append(data)
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: mode,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy()
            ))
        }

        for slot in 0 ..< 2 {
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: .greedy(),
                subtalkerSampling: .greedy(),
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "Rotating prefill slot=\(slot)")
        }

        for step in 0 ..< decodeSteps {
            let inputs = (0 ..< 2).map { slot in
                Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[step],
                    talkerSampling: .greedy(),
                    subtalkerSampling: .greedy(),
                    stepIndex: step + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 2 {
                assertFrameBitIdentical(
                    try XCTUnwrap(outs[slot]),
                    refs[slot][step + 1],
                    context: "Rotating slot=\(slot) step=\(step + 1)"
                )
            }
        }
    }

    // MARK: - Fail-Closed Validation & Mid-Step Atomic Rollback

    func testFailClosedValidationAndAtomicRollback() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )

        // Invalid batch sizes fail closed.
        XCTAssertThrowsError(try engine.makeBatchSession(batchSize: 0))
        XCTAssertThrowsError(try engine.makeBatchSession(batchSize: 5))

        let session = try engine.makeBatchSession(batchSize: 2, cacheMode: .linear)
        let data0 = try makePromptAndTrails(engine: engine, seqLen: 4, trailCount: 4, slotSeed: 80)
        let data1 = try makePromptAndTrails(engine: engine, seqLen: 5, trailCount: 4, slotSeed: 81)
        let ref0 = try runSingleStreamReference(
            engine: engine,
            cacheMode: .linear,
            prefill: data0.prefill,
            seqLen: 4,
            trails: data0.trails,
            talkerSampling: .greedy(),
            subtalkerSampling: .greedy()
        )

        // Invalid slot indices, wrong input count, all-inactive, unprefilled slot.
        XCTAssertThrowsError(try session.resetSlot(-1))
        XCTAssertThrowsError(try session.resetSlot(2))
        XCTAssertThrowsError(try session.prefillSlot(2, inputEmbeddings: data0.prefill, seqLen: 4))
        XCTAssertThrowsError(try session.decodeBatchStep(inputs: [.inactive]))
        XCTAssertThrowsError(try session.decodeBatchStep(inputs: [.inactive, .inactive]))
        XCTAssertThrowsError(try session.decodeBatchStep(inputs: [
            .init(nextTextEmbed: data0.trails[0]),
            .inactive,
        ]))

        // Prefill both slots cleanly.
        _ = try session.prefillSlot(0, inputEmbeddings: data0.prefill, seqLen: 4, allowsEOS: false)
        _ = try session.prefillSlot(1, inputEmbeddings: data1.prefill, seqLen: 5, allowsEOS: false)

        // Invalid nextTextEmbed length, NaN nextTextEmbed, negative stepIndex fail closed without mutating state.
        XCTAssertThrowsError(try session.decodeBatchStep(inputs: [
            .init(nextTextEmbed: [Float](repeating: 0, count: 4)),
            .inactive,
        ]))
        var nanTrail = data0.trails[0]
        nanTrail[0] = .nan
        XCTAssertThrowsError(try session.decodeBatchStep(inputs: [
            .init(nextTextEmbed: nanTrail),
            .inactive,
        ]))
        XCTAssertThrowsError(try session.decodeBatchStep(inputs: [
            .init(nextTextEmbed: data0.trails[0], stepIndex: -1),
            .inactive,
        ]))

        // Trigger genuine GPU-stage non-finite failure during decodeBatchStep on slot 1 while slot 0 is valid:
        // find a stochastic seed for slot 1 whose step-1 CP codebook-1 token differs from both slots' step-0 token,
        // corrupt ONLY that single row in codec_embedding.0, verify both prefills succeed, step 1 fails closed
        // with atomic rollback of BOTH slots, and a subsequent valid step on slot 0 still matches B=1 bit-for-bit!
        let badSeedSampling = Metal4TalkerEngine.SamplingConfig(
            temperature: 1.5, topP: 1.0, topK: 32, minP: 0.0, repetitionPenalty: 1.0, seed: 31_337
        )
        let ref1Stoch = try runSingleStreamReference(
            engine: engine,
            cacheMode: .linear,
            prefill: data1.prefill,
            seqLen: 5,
            trails: data1.trails,
            talkerSampling: .greedy(),
            subtalkerSampling: badSeedSampling
        )
        let prefillTokens: Set<Int32> = [ref0[0].codes[1], ref1Stoch[0].codes[1], ref0[1].codes[1]]
        let targetBadRow: Int32
        var chosenSubSampling = badSeedSampling
        if !prefillTokens.contains(ref1Stoch[1].codes[1]) {
            targetBadRow = ref1Stoch[1].codes[1]
        } else {
            var found: (Int32, Metal4TalkerEngine.SamplingConfig)?
            for candidateSeed: UInt64 in 31_338 ... 31_400 {
                let s = Metal4TalkerEngine.SamplingConfig(
                    temperature: 1.5, topP: 1.0, topK: 32, minP: 0.0, repetitionPenalty: 1.0, seed: candidateSeed
                )
                let r = try runSingleStreamReference(
                    engine: engine, cacheMode: .linear, prefill: data1.prefill, seqLen: 5,
                    trails: Array(data1.trails.prefix(1)), talkerSampling: .greedy(), subtalkerSampling: s
                )
                if !prefillTokens.contains(r[1].codes[1]) && r[0].codes[1] != r[1].codes[1] {
                    found = (r[1].codes[1], s)
                    break
                }
            }
            let picked = try XCTUnwrap(found, "Failed to find distinct step-1 CP token for rollback test")
            targetBadRow = picked.0
            chosenSubSampling = picked.1
        }
        let step1NaNURL = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: true,
            seed: Self.synthASeed,
            corruptTensorRow: (name: "talker.code_predictor.model.codec_embedding.0.weight", row: Int(targetBadRow))
        )
        defer { try? FileManager.default.removeItem(at: step1NaNURL) }
        let step1NaNEng = try Metal4TalkerEngine(
            weightsURL: step1NaNURL,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let rollbackSession = try step1NaNEng.makeBatchSession(batchSize: 2, cacheMode: .linear)
        _ = try rollbackSession.prefillSlot(0, inputEmbeddings: data0.prefill, seqLen: 4, allowsEOS: false)
        _ = try rollbackSession.prefillSlot(
            1, inputEmbeddings: data1.prefill, seqLen: 5,
            talkerSampling: .greedy(), subtalkerSampling: chosenSubSampling, allowsEOS: false
        )
        XCTAssertThrowsError(try rollbackSession.decodeBatchStep(inputs: [
            .init(nextTextEmbed: data0.trails[0], stepIndex: 1, allowsEOS: false),
            .init(
                nextTextEmbed: data1.trails[0],
                talkerSampling: .greedy(),
                subtalkerSampling: chosenSubSampling,
                stepIndex: 1,
                allowsEOS: false
            ),
        ])) { error in
            guard case .gpuExecutionFailed? = error as? Metal4Error else {
                return XCTFail("Expected gpuExecutionFailed on GPU NaN CP logits, got \(error)")
            }
        }
        // Offsets must remain untouched at 4 and 5, and a subsequent valid step on slot 0 must match B=1 bit-for-bit!
        XCTAssertEqual(rollbackSession.positionOffset(forSlot: 0), 4)
        XCTAssertEqual(rollbackSession.positionOffset(forSlot: 1), 5)
        let recovered = try rollbackSession.decodeBatchStep(inputs: [
            .init(nextTextEmbed: data0.trails[0], stepIndex: 1, allowsEOS: false),
            .inactive,
        ])
        assertFrameBitIdentical(try XCTUnwrap(recovered[0]), ref0[1], context: "Post-rollback slot=0")
        XCTAssertNil(recovered[1])
        XCTAssertEqual(rollbackSession.positionOffset(forSlot: 0), 5)
        XCTAssertEqual(rollbackSession.positionOffset(forSlot: 1), 5)

        // Verify inactive slot with extreme out-of-UInt32-range stepIndex and topK does NOT trap!
        let extremeInactive = Metal4TalkerBatchSession.RowDecodeInput(
            nextTextEmbed: [],
            talkerSampling: .init(temperature: 1.0, topP: 1.0, topK: Int.max, minP: 0.0, repetitionPenalty: 1.0, seed: 1),
            subtalkerSampling: .init(temperature: 1.0, topP: 1.0, topK: Int.max, minP: 0.0, repetitionPenalty: 1.0, seed: 2),
            stepIndex: Int.max,
            allowsEOS: true,
            isActive: false
        )
        let extremeOut = try rollbackSession.decodeBatchStep(inputs: [
            .init(nextTextEmbed: data0.trails[1], stepIndex: 2, allowsEOS: false),
            extremeInactive,
        ])
        assertFrameBitIdentical(try XCTUnwrap(extremeOut[0]), ref0[2], context: "Extreme-inactive slot=0")
        XCTAssertNil(extremeOut[1])

        // Verify rotating-KV wraparound rollback in decodeBatchStep:
        // Slot 0 (seqLen=4) stays unwrapped on step 1; Slot 1 (seqLen=8) wraps on step 1 (keep=3, window=5 -> cap=8)
        // and hits NaN in CP -> Slot 1 is invalidated (offset=0, not ready), Slot 0 rolls back cleanly!
        let rotMode: Metal4TalkerEngine.KVCacheMode = .rotating(keep: 3, window: 5)
        let rotData0 = try makePromptAndTrails(engine: engine, seqLen: 4, trailCount: 2, slotSeed: 82)
        let rotData1 = try makePromptAndTrails(engine: engine, seqLen: 8, trailCount: 2, slotSeed: 83)
        let rotRef0 = try runSingleStreamReference(
            engine: engine, cacheMode: rotMode, prefill: rotData0.prefill, seqLen: 4,
            trails: rotData0.trails, talkerSampling: .greedy(), subtalkerSampling: .greedy()
        )
        var rotTargetRow: Int32?
        var rotChosenSub = badSeedSampling
        for candidateSeed: UInt64 in 41_000 ... 41_100 {
            let s = Metal4TalkerEngine.SamplingConfig(
                temperature: 1.5, topP: 1.0, topK: 32, minP: 0.0, repetitionPenalty: 1.0, seed: candidateSeed
            )
            let r = try runSingleStreamReference(
                engine: engine, cacheMode: rotMode, prefill: rotData1.prefill, seqLen: 8,
                trails: Array(rotData1.trails.prefix(1)), talkerSampling: .greedy(), subtalkerSampling: s
            )
            if r[1].codes[1] != r[0].codes[1] && r[1].codes[1] != rotRef0[0].codes[1] && r[1].codes[1] != rotRef0[1].codes[1] {
                rotTargetRow = r[1].codes[1]
                rotChosenSub = s
                break
            }
        }
        let rotBadRow = try XCTUnwrap(rotTargetRow, "Failed to find distinct rotating-wrap CP token")
        let rotNaNURL = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: true,
            seed: Self.synthASeed,
            corruptTensorRow: (name: "talker.code_predictor.model.codec_embedding.0.weight", row: Int(rotBadRow))
        )
        defer { try? FileManager.default.removeItem(at: rotNaNURL) }
        let rotNaNEng = try Metal4TalkerEngine(
            weightsURL: rotNaNURL,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        // Repeat with only slot one active. A failed wrap must invalidate the original
        // slot even when its staged row index is zero.
        for pauseFirst in [false, true] {
            let rotSession = try rotNaNEng.makeBatchSession(batchSize: 2, cacheMode: rotMode)
            _ = try rotSession.prefillSlot(0, inputEmbeddings: rotData0.prefill, seqLen: 4, allowsEOS: false)
            _ = try rotSession.prefillSlot(
                1, inputEmbeddings: rotData1.prefill, seqLen: 8,
                talkerSampling: .greedy(), subtalkerSampling: rotChosenSub, allowsEOS: false
            )
            XCTAssertThrowsError(try rotSession.decodeBatchStep(inputs: [
                pauseFirst ? .inactive : .init(nextTextEmbed: rotData0.trails[0], stepIndex: 1, allowsEOS: false),
                .init(
                    nextTextEmbed: rotData1.trails[0],
                    talkerSampling: .greedy(),
                    subtalkerSampling: rotChosenSub,
                    stepIndex: 1,
                    allowsEOS: false
                ),
            ])) { error in
                guard case .gpuExecutionFailed? = error as? Metal4Error else {
                    return XCTFail("Expected gpuExecutionFailed on rotating wraparound NaN, got \(error)")
                }
            }
            // Slot 1 wrapped and was invalidated; Slot 0 did NOT wrap and must roll back intact!
            XCTAssertFalse(rotSession.isSlotReadyForDecode(1))
            XCTAssertEqual(rotSession.positionOffset(forSlot: 1), 0)
            XCTAssertTrue(rotSession.isSlotReadyForDecode(0))
            XCTAssertEqual(rotSession.positionOffset(forSlot: 0), 4)
            let rotRecovered = try rotSession.decodeBatchStep(inputs: [
                .init(nextTextEmbed: rotData0.trails[0], stepIndex: 1, allowsEOS: false),
                .inactive,
            ])
            assertFrameBitIdentical(try XCTUnwrap(rotRecovered[0]), rotRef0[1], context: "Post-rotating-rollback slot=0")
            XCTAssertNil(rotRecovered[1])
        }

        // Corrupt weight NaN prefill fails closed and leaves slot unready.
        let nanURL = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: true,
            seed: Self.synthASeed,
            corruptTensorWithNaN: "talker.model.norm.weight"
        )
        defer { try? FileManager.default.removeItem(at: nanURL) }
        let nanEng = try Metal4TalkerEngine(
            weightsURL: nanURL,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        let nanSession = try nanEng.makeBatchSession(batchSize: 2, cacheMode: .linear)
        XCTAssertThrowsError(try nanSession.prefillSlot(0, inputEmbeddings: data0.prefill, seqLen: 4))
        XCTAssertFalse(nanSession.isSlotReadyForDecode(0))
        XCTAssertEqual(nanSession.positionOffset(forSlot: 0), 0)
    }

    // MARK: - BF16 Dense Batch GEMV, 3D MRoPE Prefill, and allowsEOS / reinsertsEOSAfterFiltering

    func testBatch4BF16DenseLinearsEOSReinsertAnd3DMRoPEMatchesB1() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: true,
            seed: Self.synthASeed,
            denseLinears: true,
            boostEOSBias: 20.0
        )
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )

        let seqLen = 6
        let decodeSteps = 3
        // Non-trivial 3D MRoPE positions [3, seqLen] (distinct T, H, W axes)
        let pos3D: [Int32] = [
            0, 1, 2, 3, 4, 5,
            0, 0, 2, 2, 4, 4,
            0, 3, 1, 5, 2, 6,
        ]
        let eosReinsertSampling = Metal4TalkerEngine.SamplingConfig(
            temperature: 0.8,
            topP: 0.9,
            topK: 4,
            minP: 0.0,
            repetitionPenalty: 1.0,
            seed: 12_345,
            reinsertsEOSAfterFiltering: true
        )

        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 4 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLen, trailCount: decodeSteps, slotSeed: 120 + slot)
            prompts.append(data)
            engine.resetState()
            var slotRef: [Metal4TalkerEngine.FrameResult] = []
            let samp = (slot == 1) ? eosReinsertSampling : .greedy()
            let f0 = try engine.generateFrame(
                inputEmbeddings: data.prefill,
                seqLen: seqLen,
                positionIDs3D: pos3D,
                cacheMode: .linear,
                talkerSampling: samp,
                subtalkerSampling: .greedy(),
                stepIndex: 0,
                allowsEOS: false
            )
            slotRef.append(f0)
            for s in 0 ..< decodeSteps {
                let allowEOS = (s == decodeSteps - 1)
                let fr = try engine.generateFrame(
                    nextTextEmbed: data.trails[s],
                    talkerSampling: samp,
                    subtalkerSampling: .greedy(),
                    stepIndex: s + 1,
                    allowsEOS: allowEOS
                )
                slotRef.append(fr)
            }
            refs.append(slotRef)
        }

        let session = try engine.makeBatchSession(batchSize: 4, cacheMode: .linear)
        for slot in 0 ..< 4 {
            let samp = (slot == 1) ? eosReinsertSampling : .greedy()
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLen,
                positionIDs3D: pos3D,
                talkerSampling: samp,
                subtalkerSampling: .greedy(),
                stepIndex: 0,
                allowsEOS: false
            )
            XCTAssertFalse(f0.isEOS)
            assertFrameBitIdentical(f0, refs[slot][0], context: "BF16Dense+3DMRoPE slot=\(slot) frame=0")
        }

        for s in 0 ..< decodeSteps {
            let allowEOS = (s == decodeSteps - 1)
            let inputs = (0 ..< 4).map { slot in
                Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[s],
                    talkerSampling: (slot == 1) ? eosReinsertSampling : .greedy(),
                    subtalkerSampling: .greedy(),
                    stepIndex: s + 1,
                    allowsEOS: allowEOS
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 4 {
                let fr = try XCTUnwrap(outs[slot])
                if allowEOS {
                    XCTAssertTrue(fr.isEOS, "Boosted EOS bias must emit EOS when allowsEOS=true (slot \(slot))")
                }
                assertFrameBitIdentical(fr, refs[slot][s + 1], context: "BF16Dense+EOS slot=\(slot) step=\(s + 1)")
            }
        }
    }

    // MARK: - Fast Idle/Background Hibernation & Wake Across All Five Engines

    func testHibernateAndWakeAcrossAllFiveEnginesAndRuntimeDrain() throws {
        let runtime = try requireMetal4Runtime()
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        runtime.drainCompletedSubmissions()
        let baselineResSets = runtime.attachedResidencySetCount

        // 1. TalkerEngine (+ BatchSession cascading hibernate + auto-wake + validation-before-wake)
        let talkerURL = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: Self.synthASeed)
        defer { try? FileManager.default.removeItem(at: talkerURL) }
        let talkerMapped = try MappedSafetensors(url: talkerURL, device: runtime.device)
        let talker = try Metal4TalkerEngine(
            mapped: talkerMapped,
            runtime: runtime,
            mropeSection: [4, 2, 2],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp32
        )
        XCTAssertEqual(talkerMapped.activeResidentOwnerCount, 1)
        XCTAssertFalse(talkerMapped.isAdvisedDontNeed)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets + 1)

        let prompt = try makePromptAndTrails(engine: talker, seqLen: 6, trailCount: 2, slotSeed: 1)
        let preTalker = try talker.generateFrame(inputEmbeddings: prompt.prefill, seqLen: 6, allowsEOS: false)
        XCTAssertFalse(talker.isHibernated)
        XCTAssertEqual(talker.currentPositionOffset, 6)
        XCTAssertGreaterThan(runtime.attachedResidencySetCount, baselineResSets + 1)

        // Create a live batch session with active KV cache, then hibernate the engine -> cascades to session!
        let batchSession = try talker.makeBatchSession(batchSize: 2, cacheMode: .linear)
        let batchPre = try batchSession.prefillSlot(0, inputEmbeddings: prompt.prefill, seqLen: 6, allowsEOS: false)
        assertFrameBitIdentical(batchPre, preTalker, context: "BatchSession pre-hibernate")
        XCTAssertTrue(batchSession.isSlotReadyForDecode(0))
        XCTAssertFalse(batchSession.isHibernated)

        talker.hibernate()
        XCTAssertTrue(talker.isHibernated)
        XCTAssertTrue(batchSession.isHibernated, "Engine hibernate must cascade to live batch sessions")
        XCTAssertFalse(batchSession.isSlotReadyForDecode(0))
        XCTAssertEqual(talker.currentPositionOffset, 0, "Talker hibernate must reset active KV state")
        XCTAssertEqual(talkerMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(talkerMapped.isAdvisedDontNeed)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets, "All Talker + Batch residency sets must detach on hibernate")

        // Idempotent second hibernate
        talker.hibernate()
        XCTAssertTrue(talker.isHibernated)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        // Bad embedding input must fail closed WITHOUT waking a hibernated engine (Minor #6).
        XCTAssertThrowsError(try talker.embedTextRaw(tokenIDs: [-1]))
        XCTAssertThrowsError(try talker.embedTextProjected(tokenIDs: [999_999]))
        XCTAssertThrowsError(try talker.embedCodec(tokenIDs: [-5]))
        XCTAssertThrowsError(try talker.makeBatchSession(batchSize: 0))
        XCTAssertTrue(talker.isHibernated, "Invalid inputs must not wake a hibernated engine")
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        // Inference automatically wakes and reproduces bit-identical frame.
        let postTalker = try talker.generateFrame(inputEmbeddings: prompt.prefill, seqLen: 6, allowsEOS: false)
        XCTAssertFalse(talker.isHibernated)
        XCTAssertEqual(talkerMapped.activeResidentOwnerCount, 1)
        XCTAssertFalse(talkerMapped.isAdvisedDontNeed)
        assertFrameBitIdentical(postTalker, preTalker, context: "Talker post-hibernate auto-wake")

        // BatchSession auto-wakes both itself and a hibernated Talker engine on prefillSlot!
        talker.hibernate()
        XCTAssertTrue(talker.isHibernated)
        XCTAssertTrue(batchSession.isHibernated)
        let batchPost = try batchSession.prefillSlot(0, inputEmbeddings: prompt.prefill, seqLen: 6, allowsEOS: false)
        XCTAssertFalse(talker.isHibernated)
        XCTAssertFalse(batchSession.isHibernated)
        assertFrameBitIdentical(batchPost, preTalker, context: "BatchSession auto-wake")
        batchSession.hibernate()
        talker.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        // 2. MimiDecoder (assert streaming state reset + residency detach)
        let decURL = try MimiCodecMetal4Tests.makeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: decURL) }
        let decMapped = try MappedSafetensors(url: decURL, device: runtime.device)
        let decoder = try Metal4MimiDecoder(mapped: decMapped, runtime: runtime)
        let codes: [Int32] = (0 ..< (3 * 4)).map { Int32($0 % 32) }
        let preDec = try decoder.decode(codes: codes, frameCount: 3)
        _ = try decoder.streamingStep(codes: codes, frameCount: 3)
        XCTAssertNotNil(decoder.snapshotStreamingState(), "Streaming decode must allocate state")
        decoder.hibernate()
        XCTAssertTrue(decoder.isHibernated)
        XCTAssertNil(decoder.snapshotStreamingState(), "MimiDecoder hibernate must clear streaming state")
        XCTAssertEqual(decMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(decMapped.isAdvisedDontNeed)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)
        let postDec = try decoder.decode(codes: codes, frameCount: 3)
        XCTAssertFalse(decoder.isHibernated)
        XCTAssertEqual(decMapped.activeResidentOwnerCount, 1)
        XCTAssertFalse(decMapped.isAdvisedDontNeed)
        XCTAssertEqual(postDec, preDec, "MimiDecoder post-hibernate output diverged")
        decoder.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        // 3. MimiEncoder
        let encURL = try MimiCodecMetal4Tests.makeSyntheticEncoderSafetensors()
        defer { try? FileManager.default.removeItem(at: encURL) }
        let encMapped = try MappedSafetensors(url: encURL, device: runtime.device)
        let encoder = try Metal4MimiEncoder(mapped: encMapped, runtime: runtime, validNumQuantizers: 4, headDim: 16)
        let encPCM: [Float] = (0 ..< 160).map { sin(Float($0) * 0.05) * 0.3 }
        let preEnc = try encoder.encode(monoPCM: encPCM)
        encoder.hibernate()
        XCTAssertTrue(encoder.isHibernated)
        XCTAssertEqual(encMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(encMapped.isAdvisedDontNeed)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)
        let postEnc = try encoder.encode(monoPCM: encPCM)
        XCTAssertFalse(encoder.isHibernated)
        XCTAssertEqual(postEnc, preEnc, "MimiEncoder post-hibernate codes diverged")
        encoder.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        // 4. SpeakerEncoder (zero-copy)
        let spkURL = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 16,
            hiddenChannels: 16,
            seChannels: 8,
            attnChannels: 8,
            torchLayout: false
        )
        defer { try? FileManager.default.removeItem(at: spkURL) }
        let spkMapped = try MappedSafetensors(url: spkURL, device: runtime.device)
        let speaker = try Metal4SpeakerEncoder(mapped: spkMapped, runtime: runtime)
        let spkPCM: [Float] = (0 ..< 2_048).map { sin(Float($0) * 0.03) * 0.25 }
        let preSpk = try speaker.extractEmbedding(monoPCM: spkPCM)
        speaker.hibernate()
        XCTAssertTrue(speaker.isHibernated)
        XCTAssertEqual(spkMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(spkMapped.isAdvisedDontNeed)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)
        speaker.wake()
        XCTAssertFalse(speaker.isHibernated)
        XCTAssertEqual(spkMapped.activeResidentOwnerCount, 1)
        XCTAssertFalse(spkMapped.isAdvisedDontNeed)
        let postSpk = try speaker.extractEmbedding(monoPCM: spkPCM)
        XCTAssertEqual(postSpk, preSpk, "SpeakerEncoder post-hibernate embedding diverged")
        speaker.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        // 5. AudioSealGenerator
        let asURL = try AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors()
        defer { try? FileManager.default.removeItem(at: asURL) }
        let audioSeal = try Metal4AudioSealGenerator(weightsURL: asURL, runtime: runtime)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets + 1)
        let asPCM: [Float] = (0 ..< 640).map { cos(Float($0) * 0.04) * 0.2 }
        let preAS = try audioSeal.watermark(pcm: asPCM)
        // Weights residency set + pooled AudioSeal scratch residency set are both resident once warmed.
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets + 2)
        audioSeal.hibernate()
        XCTAssertTrue(audioSeal.isHibernated)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)
        let postAS = try audioSeal.watermark(pcm: asPCM)
        XCTAssertFalse(audioSeal.isHibernated)
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets + 2)
        XCTAssertEqual(postAS, preAS, "AudioSeal post-hibernate watermark diverged")
        audioSeal.hibernate()
        XCTAssertEqual(runtime.attachedResidencySetCount, baselineResSets)

        runtime.drainCompletedSubmissions()
        XCTAssertFalse(runtime.hasInFlightSubmissions)
    }

    func testSharedMappedSafetensorsHibernationProtectsAwakeSiblingAndStagedSpeakerEncoder() throws {
        let runtime = try requireMetal4Runtime()
        let decURL = try MimiCodecMetal4Tests.makeSyntheticDecoderSafetensors()
        defer { try? FileManager.default.removeItem(at: decURL) }

        // Two engines sharing one MappedSafetensors (models MimiDecoder + MimiEncoder sharing speech_tokenizer/model.safetensors).
        let sharedMapped = try MappedSafetensors(url: decURL, device: runtime.device)
        let siblingA = try Metal4MimiDecoder(mapped: sharedMapped, runtime: runtime)
        let siblingB = try Metal4MimiDecoder(mapped: sharedMapped, runtime: runtime)
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 2)
        XCTAssertFalse(sharedMapped.isAdvisedDontNeed)

        let codes: [Int32] = (0 ..< (2 * 4)).map { Int32($0 % 32) }
        let expected = try siblingB.decode(codes: codes, frameCount: 2)

        // Hibernating siblingA MUST NOT advise MADV_DONTNEED while siblingB is awake!
        siblingA.hibernate()
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 1)
        XCTAssertFalse(sharedMapped.isAdvisedDontNeed, "Awake sibling must protect shared mapping from MADV_DONTNEED")
        XCTAssertEqual(try siblingB.decode(codes: codes, frameCount: 2), expected)

        // Once siblingB also hibernates (1 -> 0), MADV_DONTNEED fires cleanly!
        siblingB.hibernate()
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(sharedMapped.isAdvisedDontNeed)

        // Waking siblingA transitions 0 -> 1 and clears MADV_DONTNEED.
        siblingA.wake()
        XCTAssertEqual(sharedMapped.activeResidentOwnerCount, 1)
        XCTAssertFalse(sharedMapped.isAdvisedDontNeed)
        XCTAssertEqual(try siblingA.decode(codes: codes, frameCount: 2), expected)

        // Staged (!usesZeroCopy) SpeakerEncoder must NOT fault unused file pages on wake() or evict an awake sibling!
        let torchSpkURL = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 16,
            hiddenChannels: 16,
            seChannels: 8,
            attnChannels: 8,
            torchLayout: true
        )
        defer { try? FileManager.default.removeItem(at: torchSpkURL) }
        let stagedMapped = try MappedSafetensors(url: torchSpkURL, device: runtime.device)
        let stagedSpeaker = try Metal4SpeakerEncoder(mapped: stagedMapped, runtime: runtime)
        XCTAssertGreaterThan(stagedSpeaker.stagedWeightBytes, 0)
        XCTAssertEqual(stagedMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(stagedMapped.isAdvisedDontNeed, "Standalone fully-staged speaker encoder should advise MADV_DONTNEED on init")

        let spkPCM: [Float] = (0 ..< 2_048).map { sin(Float($0) * 0.03) * 0.25 }
        let emb1 = try stagedSpeaker.extractEmbedding(monoPCM: spkPCM)
        stagedSpeaker.hibernate()
        stagedSpeaker.wake()
        XCTAssertEqual(stagedMapped.activeResidentOwnerCount, 0)
        XCTAssertTrue(stagedMapped.isAdvisedDontNeed, "Waking a fully-staged SpeakerEncoder must not fault unused mapped pages")
        let emb2 = try stagedSpeaker.extractEmbedding(monoPCM: spkPCM)
        XCTAssertEqual(emb2, emb1)
    }

    // MARK: - Real Installed CustomVoice 1.7B B = 4 Bit-Exact Parity + Hibernation

    func testRealInstalledCustomVoiceBatch4MatchesB1BitIdentically() throws {
        let modelsDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models")
        let cvURL = modelsDir.appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/model.safetensors")
        guard FileManager.default.fileExists(atPath: cvURL.path) else {
            throw XCTSkip("Installed CustomVoice-hybrid-attn checkpoint not present on this machine.")
        }

        let runtime = try requireMetal4Runtime()
        let engine = try Metal4TalkerEngine(weightsURL: cvURL, runtime: runtime, kvCachePrecision: .fp16)

        // Include both short (<64) and long (>=64) prefill lengths to exercise both
        // single-simdgroup and 8-simdgroup Split-K FlashDecoding (D=128) in the same B=4 batch.
        let seqLens = [12, 24, 68, 84]
        let decodeSteps = 6
        let configs: [(Metal4TalkerEngine.SamplingConfig, Metal4TalkerEngine.SamplingConfig)] = [
            (.greedy(), .greedy()),
            (
                .init(temperature: 0.9, topP: 1.0, topK: 50, minP: 0.0, repetitionPenalty: 1.05, seed: 40_001),
                .init(temperature: 0.9, topP: 1.0, topK: 50, minP: 0.0, repetitionPenalty: 1.0, seed: 50_001)
            ),
            (
                .init(temperature: 0.7, topP: 0.9, topK: 30, minP: 0.0, repetitionPenalty: 1.1, seed: 40_002),
                .init(temperature: 0.8, topP: 0.95, topK: 40, minP: 0.0, repetitionPenalty: 1.0, seed: 50_002)
            ),
            (.greedy(repetitionPenalty: 1.05), .greedy()),
        ]

        var prompts: [(prefill: [Float], trails: [[Float]])] = []
        var refs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 4 {
            let data = try makePromptAndTrails(engine: engine, seqLen: seqLens[slot], trailCount: decodeSteps, slotSeed: 100 + slot)
            prompts.append(data)
            refs.append(try runSingleStreamReference(
                engine: engine,
                cacheMode: .linear,
                prefill: data.prefill,
                seqLen: seqLens[slot],
                trails: data.trails,
                talkerSampling: configs[slot].0,
                subtalkerSampling: configs[slot].1
            ))
        }

        let session = try engine.makeBatchSession(batchSize: 4, cacheMode: .linear)
        for slot in 0 ..< 4 {
            let f0 = try session.prefillSlot(
                slot,
                inputEmbeddings: prompts[slot].prefill,
                seqLen: seqLens[slot],
                talkerSampling: configs[slot].0,
                subtalkerSampling: configs[slot].1,
                stepIndex: 0,
                allowsEOS: false
            )
            assertFrameBitIdentical(f0, refs[slot][0], context: "Real1.7B B=4 slot=\(slot) frame=0")
        }
        for step in 0 ..< decodeSteps {
            let inputs = (0 ..< 4).map { slot in
                Metal4TalkerBatchSession.RowDecodeInput(
                    nextTextEmbed: prompts[slot].trails[step],
                    talkerSampling: configs[slot].0,
                    subtalkerSampling: configs[slot].1,
                    stepIndex: step + 1,
                    allowsEOS: false
                )
            }
            let outs = try session.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 4 {
                assertFrameBitIdentical(
                    try XCTUnwrap(outs[slot]),
                    refs[slot][step + 1],
                    context: "Real1.7B B=4 slot=\(slot) frame=\(step + 1)"
                )
            }
        }
        session.resetAll()

        // Verify real 1.7B hibernation + auto-wake reproduces exact Frame 0.
        engine.hibernate()
        XCTAssertTrue(engine.isHibernated)
        let postWake = try engine.generateFrame(
            inputEmbeddings: prompts[0].prefill,
            seqLen: seqLens[0],
            talkerSampling: configs[0].0,
            subtalkerSampling: configs[0].1,
            stepIndex: 0,
            allowsEOS: false
        )
        XCTAssertFalse(engine.isHibernated)
        assertFrameBitIdentical(postWake, refs[0][0], context: "Real1.7B post-hibernate auto-wake")
    }

    func testSyntheticHeadDim128BatchSplitKAndRotatingWraparoundMatchesB1BitIdentically() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: true, seed: 0xB128_0001, headDim: 128)
        defer { try? FileManager.default.removeItem(at: url) }

        let engine = try Metal4TalkerEngine(
            weightsURL: url,
            runtime: runtime,
            mropeSection: [32, 16, 16],
            codecEosTokenId: 50,
            codecVocabSize: 48,
            kvCachePrecision: .fp16
        )

        // 1. Mixed <64 and >=64 slots in the same B=2 linear batch (headDim == 128, FP16 KV).
        let linearLens = [20, 68]
        let linearSteps = 5
        var linearPrompts: [(prefill: [Float], trails: [[Float]])] = []
        var linearRefs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 2 {
            let data = try makePromptAndTrails(engine: engine, seqLen: linearLens[slot], trailCount: linearSteps, slotSeed: 200 + slot)
            linearPrompts.append(data)
            linearRefs.append(try runSingleStreamReference(
                engine: engine, cacheMode: .linear, prefill: data.prefill, seqLen: linearLens[slot], trails: data.trails,
                talkerSampling: .greedy(), subtalkerSampling: .greedy()
            ))
        }
        let linSession = try engine.makeBatchSession(batchSize: 2, cacheMode: .linear)
        for slot in 0 ..< 2 {
            let f0 = try linSession.prefillSlot(slot, inputEmbeddings: linearPrompts[slot].prefill, seqLen: linearLens[slot], allowsEOS: false)
            assertFrameBitIdentical(f0, linearRefs[slot][0], context: "Synth D=128 linear B=2 slot=\(slot) frame=0")
        }
        for step in 0 ..< linearSteps {
            let inputs = (0 ..< 2).map { slot in
                Metal4TalkerBatchSession.RowDecodeInput(nextTextEmbed: linearPrompts[slot].trails[step], stepIndex: step + 1, allowsEOS: false)
            }
            let outs = try linSession.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 2 {
                assertFrameBitIdentical(try XCTUnwrap(outs[slot]), linearRefs[slot][step + 1], context: "Synth D=128 linear B=2 slot=\(slot) step=\(step + 1)")
            }
        }
        linSession.resetAll()

        // 2. Rotating KV with keep+window >= 64 (keep=16, window=56 -> cap=72) crossing wraparound in B=2.
        let rotMode: Metal4TalkerEngine.KVCacheMode = .rotating(keep: 16, window: 56)
        let rotLens = [68, 70]
        let rotSteps = 6
        var rotPrompts: [(prefill: [Float], trails: [[Float]])] = []
        var rotRefs: [[Metal4TalkerEngine.FrameResult]] = []
        for slot in 0 ..< 2 {
            let data = try makePromptAndTrails(engine: engine, seqLen: rotLens[slot], trailCount: rotSteps, slotSeed: 220 + slot)
            rotPrompts.append(data)
            rotRefs.append(try runSingleStreamReference(
                engine: engine, cacheMode: rotMode, prefill: data.prefill, seqLen: rotLens[slot], trails: data.trails,
                talkerSampling: .greedy(), subtalkerSampling: .greedy()
            ))
        }
        let rotSession = try engine.makeBatchSession(batchSize: 2, cacheMode: rotMode)
        for slot in 0 ..< 2 {
            let f0 = try rotSession.prefillSlot(slot, inputEmbeddings: rotPrompts[slot].prefill, seqLen: rotLens[slot], allowsEOS: false)
            assertFrameBitIdentical(f0, rotRefs[slot][0], context: "Synth D=128 rotating B=2 slot=\(slot) frame=0")
        }
        for step in 0 ..< rotSteps {
            let inputs = (0 ..< 2).map { slot in
                Metal4TalkerBatchSession.RowDecodeInput(nextTextEmbed: rotPrompts[slot].trails[step], stepIndex: step + 1, allowsEOS: false)
            }
            let outs = try rotSession.decodeBatchStep(inputs: inputs)
            for slot in 0 ..< 2 {
                assertFrameBitIdentical(try XCTUnwrap(outs[slot]), rotRefs[slot][step + 1], context: "Synth D=128 rotating B=2 slot=\(slot) step=\(step + 1)")
            }
        }
        rotSession.hibernate()
        engine.hibernate()
        // F-02: wake prefetch ranges must exactly match coalesced active non-text_embedding Talker ranges.
        let expectedRanges = engine.mapped.coalescedPageAlignedRanges(
            engine.mapped.tensors.values.compactMap { view in
                guard view.name.hasPrefix("talker."),
                      !view.name.hasPrefix("talker.model.text_embedding.") else {
                    return nil
                }
                return view.byteOffset ..< (view.byteOffset + view.byteLength)
            }
        )
        XCTAssertFalse(engine.wakePrefetchByteRanges.isEmpty)
        XCTAssertEqual(engine.wakePrefetchByteRanges, expectedRanges)
    }
}
