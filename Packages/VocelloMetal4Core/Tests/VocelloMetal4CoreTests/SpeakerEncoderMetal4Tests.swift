import Foundation
import Metal
@testable import VocelloMetal4Core
import XCTest

final class SpeakerEncoderMetal4Tests: XCTestCase {
    private func requireMetal4Runtime() throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        return try TestMetal4Runtime.make(device: device)
    }

    private func cosine(_ a: [Float], _ b: [Float]) -> Double {
        var dot = 0.0
        var na = 0.0
        var nb = 0.0
        for i in 0 ..< min(a.count, b.count) {
            let x = Double(a[i])
            let y = Double(b[i])
            dot += x * y
            na += x * x
            nb += y * y
        }
        return dot / max(sqrt(na * nb), 1e-30)
    }

    func testMelFrontendMatchesContractGoldenValuesAndRejectsInvalidInputs() throws {
        XCTAssertEqual(Metal4SpeakerMelFrontend.featureVersion, "qwen-speaker-mel-v1")
        XCTAssertEqual(Metal4SpeakerMelFrontend.sampleRate, 24_000)
        XCTAssertEqual(Metal4SpeakerMelFrontend.fftSize, 1_024)
        XCTAssertEqual(Metal4SpeakerMelFrontend.hopLength, 256)
        XCTAssertEqual(Metal4SpeakerMelFrontend.reflectPadding, 384)
        XCTAssertEqual(Metal4SpeakerMelFrontend.melBinCount, 128)
        XCTAssertEqual(Metal4SpeakerMelFrontend.minimumFrequency, 0)
        XCTAssertEqual(Metal4SpeakerMelFrontend.maximumFrequency, 12_000)

        let window = Metal4SpeakerMelFrontend.periodicHannWindow()
        XCTAssertEqual(window.count, 1_024)
        XCTAssertEqual(window[0], 0, accuracy: 1e-7)
        XCTAssertEqual(window[256], 0.5, accuracy: 1e-6)
        XCTAssertEqual(window[512], 1.0, accuracy: 1e-7)
        XCTAssertEqual(window[768], 0.5, accuracy: 1e-6)
        XCTAssertGreaterThan(window[1_023], 0)

        let frontend = try Metal4SpeakerMelFrontend()
        // Short audio (<= 384 samples) fails closed; exact 385-sample boundary succeeds with 1 frame.
        XCTAssertThrowsError(try frontend.extract(monoPCM: [Float](repeating: 0, count: 384)))
        let (minFeat, minFrames) = try frontend.extract(monoPCM: [Float](repeating: 0.01, count: 385))
        XCTAssertEqual(minFrames, 1)
        XCTAssertEqual(minFeat.count, 128)
        XCTAssertTrue(minFeat.allSatisfy(\.isFinite))

        // Non-finite inputs (NaN / Inf / overflow-to-Inf) fail closed.
        var nanPCM = [Float](repeating: 0.1, count: 1_024)
        nanPCM[50] = .nan
        XCTAssertThrowsError(try frontend.extract(monoPCM: nanPCM)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for NaN PCM, got \(error)")
            }
        }
        var infPCM = [Float](repeating: 0.1, count: 1_024)
        infPCM[10] = .infinity
        XCTAssertThrowsError(try frontend.extract(monoPCM: infPCM))
        let overflowPCM = [Float](repeating: 1e38, count: 1_024)
        XCTAssertThrowsError(try frontend.extract(monoPCM: overflowPCM))

        let sampleCount = 2_048
        let first: [Float] = (0 ..< sampleCount).map { i in
            let t = Float(i) / Float(Metal4SpeakerMelFrontend.sampleRate)
            return Float(0.4) * sin(2 * Float.pi * Float(440) * t)
                + Float(0.1) * cos(2 * Float.pi * Float(880) * t)
        }
        let negated = first.map { -$0 }

        let (featA, framesA) = try frontend.extract(monoPCM: first)
        let (featB, framesB) = try frontend.extract(monoPCM: negated)
        XCTAssertEqual(framesA, 8)
        XCTAssertEqual(framesB, 8)
        XCTAssertEqual(featA.count, 8 * 128)
        XCTAssertTrue(featA.allSatisfy(\.isFinite))
        XCTAssertEqual(featA, featB, "Magnitude mel must be invariant to sign inversion")

        // Exact 9 golden cells from Qwen3SpeakerMelFrontendTests (NumPy/librosa Slaney reference).
        let golden: [(index: Int, value: Float)] = [
            (0, -1.3832518),
            (1, -1.3714788),
            (63, -4.3432070),
            (64, -4.4610415),
            (127, -7.0807137),
            (128, -3.1574974),
            (511, -11.512925),
            (512, -8.540497),
            (1_023, -6.9307680),
        ]
        for expected in golden {
            XCTAssertEqual(
                featA[expected.index],
                expected.value,
                accuracy: 1e-3,
                "Mel golden cell \(expected.index) mismatch"
            )
        }
    }

    func testSpeakerEncoderRequiresSixBindingsBeforeMappingOrDispatch() throws {
        let narrow = try TestMetal4Runtime.make(maxArgumentBuffers: 5)
        let url = try writeSyntheticSpeakerEncoder(
            encDim: 128, hiddenChannels: 64, seChannels: 32, attnChannels: 32, torchLayout: false
        )
        let mapped = try MappedSafetensors(url: url, device: narrow.device)
        let count = narrow.attachedResidencySetCount
        XCTAssertThrowsError(try Metal4SpeakerEncoder(weightsURL: url.appendingPathExtension("absent"), runtime: narrow)) {
            guard case Metal4Error.invalidInput = $0 else { return XCTFail("Expected a capacity error before opening the file") }
        }
        XCTAssertThrowsError(try Metal4SpeakerEncoder(mapped: mapped, runtime: narrow)) {
            guard case Metal4Error.invalidInput = $0 else { return XCTFail("Expected a mapped encoder capacity error") }
        }
        XCTAssertEqual(narrow.attachedResidencySetCount, count)
        try narrow.requireIdle()

        let minimum = try TestMetal4Runtime.make(device: narrow.device, maxArgumentBuffers: 6)
        let encoder = try Metal4SpeakerEncoder(weightsURL: url, runtime: minimum)
        let pcm = (0 ..< 8_192).map { 0.3 * sin(Float($0) * 0.04) }
        let embedding = try encoder.extractEmbedding(monoPCM: pcm)
        XCTAssertEqual(embedding.count, 128)
        XCTAssertTrue(embedding.allSatisfy(\.isFinite))
    }

    private func comparePooling(
        _ model: Metal4SpeakerEncoder, lengths: [Int], runtime: Metal4Runtime, report: Bool = true
    ) throws {
        for length in lengths {
            try autoreleasepool {
                let count = model.configuration.melDim * length
                var features = [Float](repeating: -2, count: count)
                if length > 5 {
                    for i in features.indices {
                        features[i] = Float((i &* 1_103_515_245 &+ 12_345) >> 17 & 0x7fff) / 2_048 - 12
                    }
                }
                let pairs = length == 4_620 ? 4 : 1
                var reference: [UInt32]?
                for pair in 0 ..< pairs {
                    var allocations: [Bool: Int] = [:]
                    for compact in [!pair.isMultiple(of: 2), pair.isMultiple(of: 2)] {
                        func run() throws -> [Float] {
                            try model.encode(melFeatures: features, frameCount: length, compactPooling: compact)
                        }
                        let id = "speaker frames=\(length) pair=\(pair) candidate=\(compact)"
                        let result = try TestMetal4Runtime.workspace(
                            runtime, id, report: report, created: { allocations[compact] = $0 }, operation: run
                        )
                        XCTAssertTrue(result.allSatisfy(\.isFinite))
                        XCTAssertEqual(result.count, model.configuration.embeddingDimension)
                        let bits = result.map(\.bitPattern)
                        if let reference { XCTAssertTrue(bits == reference, id) } else { reference = bits }
                    }
                    // The view eliminates separate mean, std, ASP input, hidden and logits allocations.
                    XCTAssertEqual(try XCTUnwrap(allocations[false]) - XCTUnwrap(allocations[true]), 5)
                    if pair == 0 {
                        var actual = 0
                        let routed = try TestMetal4Runtime.workspace(
                            runtime, "speaker", report: false, created: { actual = $0 }
                        ) {
                            try model.encode(melFeatures: features, frameCount: length)
                        }
                        let selected = runtime.capabilities.supportsApple10 && length >= 256
                        XCTAssertEqual(actual, try XCTUnwrap(allocations[selected]))
                        XCTAssertTrue(routed.map(\.bitPattern) == reference)
                    }
                }
            }
        }
    }

    func testSyntheticSpeakerEncoderMLXCPUGoldenFallbacksAndFailClosedGuards() throws {
        let runtime = try requireMetal4Runtime()

        // 1. Missing tensor fails closed.
        let missingURL = try writeSyntheticSpeakerEncoder(
            encDim: 128, hiddenChannels: 64, seChannels: 32, attnChannels: 32,
            torchLayout: false, omitting: "speaker_encoder.fc.weight"
        )
        XCTAssertThrowsError(try Metal4SpeakerEncoder(weightsURL: missingURL, runtime: runtime)) { error in
            guard case .missingTensor(let name)? = error as? Metal4Error else {
                return XCTFail("Expected Metal4Error.missingTensor, got \(error)")
            }
            XCTAssertEqual(name, "speaker_encoder.fc.weight")
        }

        // 2. Native BF16 zero-copy vs PyTorch F32 staged fallback vs unaligned BF16 MLX-layout staged fallback.
        let nativeURL = try writeSyntheticSpeakerEncoder(
            encDim: 128, hiddenChannels: 64, seChannels: 32, attnChannels: 32,
            torchLayout: false
        )
        let torchURL = try writeSyntheticSpeakerEncoder(
            encDim: 128, hiddenChannels: 64, seChannels: 32, attnChannels: 32,
            torchLayout: true
        )
        let unalignedMLXURL = try writeSyntheticSpeakerEncoder(
            encDim: 128, hiddenChannels: 64, seChannels: 32, attnChannels: 32,
            torchLayout: false, misalignFirstTensorBy2Bytes: true
        )

        let nativeEnc = try Metal4SpeakerEncoder(weightsURL: nativeURL, runtime: runtime)
        let torchEnc = try Metal4SpeakerEncoder(weightsURL: torchURL, runtime: runtime)
        let unalignedEnc = try Metal4SpeakerEncoder(weightsURL: unalignedMLXURL, runtime: runtime)
        XCTAssertEqual(nativeEnc.stagedWeightBytes, 0, "Aligned BF16 MLX-layout weights must load 100% zero-copy")
        XCTAssertGreaterThan(torchEnc.stagedWeightBytes, 0, "PyTorch F32 fallback must stage converted BF16 weights")
        XCTAssertGreaterThan(unalignedEnc.stagedWeightBytes, 0, "Unaligned BF16 MLX-layout fallback must stage")
        XCTAssertEqual(nativeEnc.configuration.embeddingDimension, 128)
        for model in [nativeEnc, torchEnc, unalignedEnc] {
            try comparePooling(model, lengths: [5, 7, 16, 31, 32, 33, 255, 256, 257], runtime: runtime, report: false)
        }
        XCTAssertThrowsError(try nativeEnc.encode(
            melFeatures: [Float](repeating: -2, count: 5 * 128), frameCount: 5, compactPooling: true
        ) { throw CancellationError() }) { XCTAssertTrue($0 is CancellationError) }

        let pcm: [Float] = (0 ..< 8_192).map { i in
            let t = Float(i) / 24_000.0
            return 0.3 * sin(2 * .pi * 220 * t) + 0.12 * cos(2 * .pi * 550 * t)
        }
        let embA = try nativeEnc.extractEmbedding(monoPCM: pcm)
        let embA2 = try nativeEnc.extractEmbedding(monoPCM: pcm)
        let embB = try torchEnc.extractEmbedding(monoPCM: pcm)
        let embC = try unalignedEnc.extractEmbedding(monoPCM: pcm)

        XCTAssertEqual(embA.count, 128)
        XCTAssertTrue(embA.allSatisfy(\.isFinite))
        XCTAssertEqual(embA, embA2, "ECAPA-TDNN embedding must be bit-deterministic")
        XCTAssertGreaterThan(cosine(embA, embB), 0.999999, "Native BF16 and staged PyTorch fallback must agree")
        XCTAssertGreaterThan(cosine(embA, embC), 0.999999, "Native BF16 and unaligned MLX-layout fallback must agree")

        // Independent strict-IEEE MLX-CPU ground-truth golden samples (RefSpeakerEncoder on seed 0xEC4A_2026_4000_0002;
        // full-embedding cos = 1.00000000, maxAbsErr = 1.281e-6). Catches any Res2Net/SE/ASP/reflectPad regression in CI.
        let mlxCPUGolden: [(index: Int, value: Float)] = [
            (0, -0.01876948),
            (1, -0.39280486),
            (31, -0.07964618),
            (64, 0.17188826),
            (95, -0.07634149),
            (127, -0.01118762),
        ]
        for expected in mlxCPUGolden {
            XCTAssertEqual(
                embA[expected.index],
                expected.value,
                accuracy: 1e-4,
                "Synthetic ECAPA MLX-CPU golden component \(expected.index) mismatch"
            )
        }

        // 3. Fail-closed validation on malformed/overflow/short/non-finite encode() inputs.
        XCTAssertThrowsError(try nativeEnc.encode(melFeatures: [], frameCount: 0))
        XCTAssertThrowsError(try nativeEnc.encode(melFeatures: [], frameCount: Int.min))
        XCTAssertThrowsError(try nativeEnc.encode(melFeatures: [], frameCount: Int.max))
        // Short sequences 1..4 frames violate Res2Net dilation=4 length preservation; 5 frames succeeds.
        for shortFrames in 1 ... 4 {
            let shortMel = [Float](repeating: -2.0, count: shortFrames * 128)
            XCTAssertThrowsError(try nativeEnc.encode(melFeatures: shortMel, frameCount: shortFrames))
        }
        let minValidMel = [Float](repeating: -2.0, count: 5 * 128)
        let minEmb = try nativeEnc.encode(melFeatures: minValidMel, frameCount: 5)
        XCTAssertEqual(minEmb.count, 128)
        XCTAssertTrue(minEmb.allSatisfy(\.isFinite))

        // Non-finite mel features must fail closed (never silently masked to 0 by ReLU).
        var nanMel = minValidMel
        nanMel[17] = .nan
        XCTAssertThrowsError(try nativeEnc.encode(melFeatures: nanMel, frameCount: 5)) { error in
            guard case .invalidInput? = error as? Metal4Error else {
                return XCTFail("Expected invalidInput for NaN mel features, got \(error)")
            }
        }
    }

    func testRealInstalledBaseSpeakerEncoderMatchesMLXCPUGoldenZeroCopyAndDeterminism() throws {
        let runtime = try requireMetal4Runtime()
        let baseURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models/Qwen3-TTS-12Hz-1.7B-Base-hybrid-attn/model.safetensors")
        guard FileManager.default.fileExists(atPath: baseURL.path) else {
            throw XCTSkip("Installed 1.7B-Base model.safetensors not present on this host")
        }

        let enc = try Metal4SpeakerEncoder(weightsURL: baseURL, runtime: runtime)
        XCTAssertEqual(enc.stagedWeightBytes, 0, "Real Base speaker_encoder weights must load 100% zero-copy")
        XCTAssertEqual(enc.configuration.melDim, 128)
        XCTAssertEqual(enc.configuration.hiddenChannels, 512)
        XCTAssertEqual(enc.configuration.mfaChannels, 1_536)
        XCTAssertEqual(enc.configuration.embeddingDimension, 2_048)
        try comparePooling(enc, lengths: [5, 31, 32, 33, 100, 255, 256, 257, 4_620, 5_625], runtime: runtime)

        let sigA: [Float] = (0 ..< 48_000).map { i in
            let t = Float(i) / 24_000.0
            return 0.3 * sin(2 * .pi * 160 * t) + 0.15 * sin(2 * .pi * 480 * t)
        }
        let sigB: [Float] = (0 ..< 48_000).map { i in
            let t = Float(i) / 24_000.0
            return 0.25 * sin(2 * .pi * 340 * t) + 0.2 * cos(2 * .pi * 1_900 * t)
        }

        let embA1 = try enc.extractEmbedding(monoPCM: sigA)
        let embA2 = try enc.extractEmbedding(monoPCM: sigA)
        let embB = try enc.extractEmbedding(monoPCM: sigB)

        XCTAssertEqual(embA1.count, 2_048)
        XCTAssertTrue(embA1.allSatisfy(\.isFinite))
        XCTAssertEqual(embA1, embA2, "Real Base ECAPA-TDNN must be bit-deterministic")

        // Independent strict-IEEE MLX-CPU ground-truth canaries on real 1.7B-Base/model.safetensors
        // (full 2048-D embedding cos = 1.00000000, maxAbsErr = 1.335e-5 vs MLX-CPU).
        let realMLXCPUGolden: [(index: Int, value: Float)] = [
            (0, -0.14688726),
            (1, -0.05359204),
            (127, -0.10064952),
            (512, -0.18096869),
            (1_024, -0.02898528),
            (2_047, -0.13851792),
        ]
        for expected in realMLXCPUGolden {
            XCTAssertEqual(
                embA1[expected.index],
                expected.value,
                accuracy: 1e-4,
                "Real Base ECAPA MLX-CPU golden component \(expected.index) mismatch"
            )
        }

        let normA = sqrt(embA1.reduce(0.0) { $0 + Double($1) * Double($1) })
        XCTAssertGreaterThan(normA, 1.0)
        XCTAssertLessThan(cosine(embA1, embB), 0.999, "Distinct signals should produce distinct speaker embeddings")
    }

    // MARK: - Synthetic ECAPA-TDNN Safetensors Fixture Writer (all 76 shipping tensors)

    private func writeSyntheticSpeakerEncoder(
        encDim: Int,
        hiddenChannels: Int,
        seChannels: Int,
        attnChannels: Int,
        torchLayout: Bool,
        misalignFirstTensorBy2Bytes: Bool = false,
        omitting omitted: String? = nil
    ) throws -> URL {
        let url = try Self.makeSyntheticSpeakerEncoder(
            encDim: encDim,
            hiddenChannels: hiddenChannels,
            seChannels: seChannels,
            attnChannels: attnChannels,
            torchLayout: torchLayout,
            misalignFirstTensorBy2Bytes: misalignFirstTensorBy2Bytes,
            omitting: omitted
        )
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    static func makeSyntheticSpeakerEncoder(
        encDim: Int,
        hiddenChannels: Int,
        seChannels: Int,
        attnChannels: Int,
        torchLayout: Bool,
        misalignFirstTensorBy2Bytes: Bool = false,
        omitting omitted: String? = nil
    ) throws -> URL {
        var state: UInt64 = 0xEC4A_2026_4000_0002
        func nextBF16Float(scale: Float) -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            let u = Float(UInt32(truncatingIfNeeded: state >> 40)) / Float(1 << 24)
            let v = (u * 2.0 - 1.0) * scale
            // Quantize to exact BF16 value so BF16 and F32 fixtures carry identical numerical weights.
            let bf16Bits = UInt32(v.bitPattern >> 16) << 16
            return Float(bitPattern: bf16Bits)
        }

        var entries: [(name: String, dtype: String, shape: [Int], data: Data)] = []
        func appendTensor(_ name: String, shape: [Int], values: [Float]) {
            if name == omitted { return }
            if torchLayout {
                let data = values.withUnsafeBytes { unsafe Data($0) }
                entries.append((name, "F32", shape, data))
            } else {
                let bits = values.map { UInt16(truncatingIfNeeded: $0.bitPattern >> 16) }
                let data = bits.withUnsafeBytes { unsafe Data($0) }
                entries.append((name, "BF16", shape, data))
            }
        }

        func addConv(_ suffix: String, cOut: Int, k: Int, cIn: Int, scale: Float = 0.03) {
            var mlxVals = [Float](repeating: 0, count: cOut * k * cIn)
            for i in 0 ..< mlxVals.count {
                mlxVals[i] = nextBF16Float(scale: scale)
            }
            if torchLayout {
                var torchVals = [Float](repeating: 0, count: mlxVals.count)
                for co in 0 ..< cOut {
                    for ci in 0 ..< cIn {
                        for ki in 0 ..< k {
                            torchVals[(co * cIn + ci) * k + ki] = mlxVals[(co * k + ki) * cIn + ci]
                        }
                    }
                }
                appendTensor("speaker_encoder.\(suffix).weight", shape: [cOut, cIn, k], values: torchVals)
            } else {
                appendTensor("speaker_encoder.\(suffix).weight", shape: [cOut, k, cIn], values: mlxVals)
            }
            var biasVals = [Float](repeating: 0, count: cOut)
            for i in 0 ..< cOut {
                biasVals[i] = nextBF16Float(scale: 0.01)
            }
            appendTensor("speaker_encoder.\(suffix).bias", shape: [cOut], values: biasVals)
        }

        let melDim = 128
        let chunkC = hiddenChannels / 8
        let mfaC = hiddenChannels * 3

        addConv("blocks.0.conv", cOut: hiddenChannels, k: 5, cIn: melDim)
        for s in 1 ... 3 {
            addConv("blocks.\(s).tdnn1.conv", cOut: hiddenChannels, k: 1, cIn: hiddenChannels)
            for r in 0 ..< 7 {
                addConv("blocks.\(s).res2net_block.blocks.\(r).conv", cOut: chunkC, k: 3, cIn: chunkC)
            }
            addConv("blocks.\(s).tdnn2.conv", cOut: hiddenChannels, k: 1, cIn: hiddenChannels)
            addConv("blocks.\(s).se_block.conv1", cOut: seChannels, k: 1, cIn: hiddenChannels)
            addConv("blocks.\(s).se_block.conv2", cOut: hiddenChannels, k: 1, cIn: seChannels)
        }
        addConv("mfa.conv", cOut: mfaC, k: 1, cIn: mfaC)
        addConv("asp.tdnn.conv", cOut: attnChannels, k: 1, cIn: mfaC * 3)
        addConv("asp.conv", cOut: mfaC, k: 1, cIn: attnChannels)
        addConv("fc", cOut: encDim, k: 1, cIn: mfaC * 2)

        // Assemble 16B-aligned safetensors file (optionally offsetting the first tensor by 2 bytes to test staging).
        var headerMap: [String: Any] = [:]
        var payload = Data()
        for (idx, entry) in entries.enumerated() {
            if idx == 0 && misalignFirstTensorBy2Bytes {
                payload.append(Data(count: 2))
            } else {
                let pad = (16 - (payload.count % 16)) % 16
                if pad > 0 { payload.append(Data(count: pad)) }
            }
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
        let headerPad = (16 - ((8 + headerData.count) % 16)) % 16
        if headerPad > 0 {
            headerData.append(Data(repeating: 0x20, count: headerPad))
        }
        var fileData = Data()
        var headerLenLE = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLenLE) { unsafe fileData.append(contentsOf: $0) }
        fileData.append(headerData)
        fileData.append(payload)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloM4ECAPA-\(UUID().uuidString).safetensors")
        try fileData.write(to: url)
        return url
    }
}
