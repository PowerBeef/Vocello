import Foundation
import Metal
import XCTest
@testable import VocelloMetal4Core

final class ExactKernelTests: XCTestCase {
    // MARK: - Choices recorded from 3.2.1

    private func rules(_ architecture: String, accelerator: Bool = true) throws -> ExactKernelRules {
        try ExactKernelRules(architecture: architecture, systemHasAccelerator: accelerator)
    }

    func testProductChoicesMatchTheRecorded321Request() throws {
        let mac = try rules("applegpu_g18g")
        XCTAssertEqual(try mac.product(rows: 1, inputs: 2_048, outputs: 6_144), .vector)
        XCTAssertEqual(try mac.product(rows: 2, inputs: 1_024, outputs: 3_072), .wide(rowsPerGroup: 2))
        XCTAssertEqual(try mac.product(rows: 3, inputs: 2_048, outputs: 2_048), .wide(rowsPerGroup: 3))
        XCTAssertEqual(try mac.product(rows: 40, inputs: 2_048, outputs: 2_048), .split(partitions: 4))
        XCTAssertEqual(try mac.product(rows: 55, inputs: 2_048, outputs: 2_048), .split(partitions: 4))
        XCTAssertEqual(try mac.product(rows: 221, inputs: 2_048, outputs: 1_024), .split(partitions: 2))
        for (inputs, outputs) in [(2_048, 2_048), (2_048, 6_144), (6_144, 2_048), (2_048, 3_072)] {
            XCTAssertEqual(try mac.product(rows: 221, inputs: inputs, outputs: outputs), .accelerated(rowBlock: 64))
        }
    }

    func testProductChoicesFollowGPUAndSystem() throws {
        // Nine rows need two groups, so MLX shares each weight read between five.
        XCTAssertEqual(try rules("applegpu_g18g").product(rows: 9, inputs: 2_048, outputs: 2_048), .wide(rowsPerGroup: 5))
        XCTAssertEqual(try rules("applegpu_g18g").product(rows: 32, inputs: 2_048, outputs: 2_048), .wide(rowsPerGroup: 5))
        XCTAssertEqual(try rules("applegpu_g18g").product(rows: 33, inputs: 2_048, outputs: 2_048), .split(partitions: 4))
        XCTAssertEqual(try rules("applegpu_g16g").product(rows: 13, inputs: 2_048, outputs: 2_048), .split(partitions: 8))
        XCTAssertEqual(try rules("applegpu_g14g").product(rows: 3, inputs: 2_048, outputs: 2_048), .vector)
        XCTAssertEqual(try rules("applegpu_g18g").product(rows: 13, inputs: 6_144, outputs: 2_048), .split(partitions: 8))
        // 26.0 and 26.1 have no accelerator path, and phones gained it one generation later.
        XCTAssertEqual(try rules("applegpu_g18g", accelerator: false).product(rows: 221, inputs: 2_048, outputs: 6_144), .steel)
        XCTAssertFalse(try rules("applegpu_g17p").usesAccelerator)
        XCTAssertTrue(try rules("applegpu_g17g").usesAccelerator)
        XCTAssertTrue(try rules("applegpu_g18p").usesAccelerator)
        XCTAssertThrowsError(try rules("unknown"))
        XCTAssertThrowsError(try rules("applegpu_g18g").product(rows: 1, inputs: 128, outputs: 2_048))
        XCTAssertThrowsError(try rules("applegpu_g18g").product(rows: 1, inputs: 2_048, outputs: 2_040))
        XCTAssertThrowsError(try rules("applegpu_g18g").product(rows: 512, inputs: 2_048, outputs: 2_080))
        XCTAssertEqual(try rules("applegpu_g18g", accelerator: false).product(rows: 512, inputs: 2_048, outputs: 2_080), .steel)
    }

    func testAttentionChoices() throws {
        func choice(_ name: String, rows: Int, keys: Int, accelerator: Bool = true) throws -> ExactKernelRules.Attention {
            try rules(name, accelerator: accelerator).attention(rows: rows, keys: keys, queryHeads: 16, keyHeads: 8)
        }
        XCTAssertEqual(try choice("applegpu_g18g", rows: 221, keys: 221), .accelerated)
        XCTAssertEqual(try choice("applegpu_g18g", rows: 221, keys: 221, accelerator: false), .steel)
        XCTAssertEqual(try choice("applegpu_g18g", rows: 8, keys: 8), .vector)
        XCTAssertEqual(try choice("applegpu_g18g", rows: 1, keys: 4_095), .vector)
        XCTAssertEqual(try choice("applegpu_g18p", rows: 1, keys: 4_096), .twoPass(blocks: 32))
        XCTAssertEqual(try choice("applegpu_g18s", rows: 1, keys: 1_023), .vector)
        XCTAssertEqual(try choice("applegpu_g18s", rows: 1, keys: 1_024), .twoPass(blocks: 64))
        XCTAssertEqual(try choice("applegpu_g18d", rows: 1, keys: 1_024), .twoPass(blocks: 128))
    }

    func testOnlyAcceleratedPromptRowsLosePhasePrecision() throws {
        XCTAssertEqual(try rules("applegpu_g18g").phaseFactorMask(rows: 221), 0xFFFF_E000)
        XCTAssertEqual(try rules("applegpu_g18g").phaseFactorMask(rows: 1), .max)
        XCTAssertEqual(try rules("applegpu_g18g", accelerator: false).phaseFactorMask(rows: 221), .max)
        XCTAssertEqual(try rules("applegpu_g17p").phaseFactorMask(rows: 221), .max)
    }

    func testBF16RoundingIsNearestEven() {
        XCTAssertEqual(ExactTalker.bfloat16(1), 0x3F80)
        XCTAssertEqual(ExactTalker.bfloat16(-0.0), 0x8000)
        XCTAssertEqual(ExactTalker.bfloat16(Float(bitPattern: 0x3F80_8000)), 0x3F80)
        XCTAssertEqual(ExactTalker.bfloat16(Float(bitPattern: 0x3F81_8000)), 0x3F82)
        XCTAssertEqual(ExactTalker.bfloat16(Float(bitPattern: 0x3F80_8001)), 0x3F81)
        XCTAssertEqual(ExactTalker.bfloat16(.infinity), 0x7F80)
    }

    /// Kernels from the product bundle would run and round differently.
    func testExactBundleLookupNeverReturnsTheProductBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("exact-lookup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func add(_ name: String) throws -> URL {
            let folder = root.appendingPathComponent("\(name).bundle/Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("default.metallib")
            try Data([1]).write(to: url)
            return url.resolvingSymlinksInPath()
        }
        func find(_ name: String) -> URL? {
            Metal4Runtime.findPrecompiledMetallibURL(bundleName: name, candidateBundles: [], siblingDirectories: [root])?
                .resolvingSymlinksInPath()
        }
        let product = try add("VocelloMetal4Shaders")
        XCTAssertNil(find(ExactKernelLibrary.baseBundle))
        let base = try add(ExactKernelLibrary.baseBundle)
        XCTAssertEqual(find(ExactKernelLibrary.baseBundle), base)
        XCTAssertNil(find(ExactKernelLibrary.acceleratorBundle))
        XCTAssertEqual(find("VocelloMetal4Shaders"), product)
    }

    // MARK: - Kernels

    /// Standalone SwiftPM has no shader bundles, and Metal cannot resolve includes
    /// from source, so expand them and compile as MLX compiled its own.
    private static func source(_ url: URL, _ seen: inout Set<URL>) throws -> String {
        guard seen.insert(url.standardizedFileURL).inserted else { return "" }
        return try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n").map { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("#include \"") else { return text == "#pragma once" ? "" : line }
            let name = text.dropFirst(10).prefix { $0 != "\"" }
            return try source(url.deletingLastPathComponent().appendingPathComponent(String(name)), &seen)
        }.joined(separator: "\n")
    }

    private static func libraries(_ device: any MTLDevice, _ folder: String) throws -> [any MTLLibrary] {
        let root = TestMetal4Runtime.shaderSourceDirectoryURL.deletingLastPathComponent()
            .appendingPathComponent("ExactKernels/\(folder)", isDirectory: true)
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .fast
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "metal" }
            .sorted { $0.path < $1.path }
            .map { url in
                var seen: Set<URL> = []
                return try device.makeLibrary(source: source(url, &seen), options: options)
            }
    }

    @MainActor private static var shared: (Metal4Runtime, [any MTLLibrary], [any MTLLibrary], ExactKernelRules)?

    @MainActor
    private func library(accelerator: Bool) throws -> ExactKernelLibrary {
        if Self.shared == nil {
            let runtime = try TestMetal4Runtime.make()
            guard let rules = try? ExactKernelRules(device: runtime.device) else {
                throw XCTSkip("Exact kernels do not know this GPU")
            }
            Self.shared = (
                runtime, try Self.libraries(runtime.device, "Base"),
                rules.usesAccelerator ? try Self.libraries(runtime.device, "Accelerator") : [], rules
            )
        }
        let (runtime, base, fast, rules) = try XCTUnwrap(Self.shared)
        if accelerator, !rules.usesAccelerator { throw XCTSkip("This Mac has no accelerator path") }
        return try ExactKernelLibrary(
            runtime: runtime,
            rules: try ExactKernelRules(architecture: runtime.device.architecture.name, systemHasAccelerator: accelerator),
            base: base, accelerator: fast
        )
    }

    /// Every partial sum here is a small whole number, which BF16 holds exactly.
    /// All kernels must then agree with the CPU, so a wrong grid, stride or
    /// binding cannot hide behind rounding.
    @MainActor
    private func checkProduct(
        _ library: ExactKernelLibrary, bits: Int, rows: Int, inputs: Int, outputs: Int
    ) throws -> ExactKernelRules.Product {
        let runtime = library.runtime
        let perWord = 32 / bits, groups = inputs / 64
        func code(_ row: Int, _ column: Int) -> Int { (row * 7 + column * 3 + column / 64) % 13 }
        func active(_ row: Int) -> [Int] { (0 ..< 8).map { ($0 * inputs / 8 + row * 37 + $0 * 5) % inputs } }
        var words = [UInt32](repeating: 0, count: outputs * inputs / perWord)
        for row in 0 ..< outputs {
            for column in 0 ..< inputs {
                words[(row * inputs + column) / perWord] |= UInt32(code(row, column)) << UInt32(column % perWord * bits)
            }
        }
        var x = [UInt16](repeating: 0, count: rows * inputs)
        for row in 0 ..< rows { for column in active(row) { x[row * inputs + column] = 0x3F80 } }
        let weight = try runtime.makeSharedBuffer(copying: words)
        let scales = try runtime.makeSharedBuffer(copying: [UInt16](repeating: 0x3F80, count: outputs * groups))
        let biases = try runtime.makeSharedBuffer(copying: [UInt16](repeating: 0, count: outputs * groups))
        let input = try runtime.makeSharedBuffer(copying: x)
        let output = try runtime.makeSharedBuffer(byteCount: rows * outputs * 2)
        typealias Encoding = Metal4TalkerEngine.LinearEncoding
        let encoding: Encoding = bits == 4
            ? .q4(weightAddr: weight.gpuAddress, scalesAddr: scales.gpuAddress, biasesAddr: biases.gpuAddress, groupSize: 64)
            : .q8(weightAddr: weight.gpuAddress, scalesAddr: scales.gpuAddress, biasesAddr: biases.gpuAddress, groupSize: 64)
        let weights = Metal4TalkerEngine.LinearWeights(
            encoding: encoding, addBiasAddr: 0, addBiasIsBF16: false, inFeatures: inputs, outFeatures: outputs
        )
        let parameters = try ExactParameters(runtime)
        let linear = try ExactTalker.Linear(library, parameters, weights, rows: rows)
        let parts = try runtime.makeSharedBuffer(byteCount: linear.partBytes)
        try runtime.submitAndWait(
            temporaryBuffers: [weight, scales, biases, input, output, parts, parameters.buffer]
        ) { encoder, table in
            linear.product.encode(encoder, table, ExactTalker.Linear.addresses(weights) + [
                input.gpuAddress, linear.sum == nil ? output.gpuAddress : parts.gpuAddress,
            ])
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            linear.sum?.encode(encoder, table, [parts.gpuAddress, output.gpuAddress])
        }
        let values = unsafe UnsafeBufferPointer(
            start: output.contents().assumingMemoryBound(to: UInt16.self), count: rows * outputs
        )
        var wrong = 0
        for row in 0 ..< rows {
            let columns = active(row)
            for out in 0 ..< outputs {
                let expected = columns.reduce(0) { $0 + code(out, $1) }
                if unsafe values[row * outputs + out] != ExactTalker.bfloat16(Float(expected)) { wrong += 1 }
            }
        }
        let choice = try library.rules.product(rows: rows, inputs: inputs, outputs: outputs)
        XCTAssertEqual(wrong, 0, "\(choice) q\(bits) \(rows)x\(inputs)x\(outputs)")
        return choice
    }

    @MainActor
    func testEveryProductRouteComputesTheProduct() throws {
        let library = try library(accelerator: false)
        var seen = Set<String>()
        for (bits, rows, inputs, outputs) in [
            (4, 1, 2_048, 2_048), (8, 1, 2_048, 1_024), (4, 3, 2_048, 2_048), (8, 12, 2_048, 1_024),
            (4, 40, 2_048, 2_048), (8, 100, 2_048, 1_024), (8, 221, 2_048, 1_024), (4, 70, 6_144, 2_048),
            (4, 150, 2_048, 6_144), (8, 270, 2_048, 2_048),
        ] {
            let choice = try checkProduct(library, bits: bits, rows: rows, inputs: inputs, outputs: outputs)
            seen.insert(String("\(choice)".prefix { $0 != "(" }))
        }
        XCTAssertTrue(seen.isSuperset(of: ["vector", "split", "steel"]), "\(seen)")
        XCTAssertEqual(seen.contains("wide"), library.rules.generation >= 15)
    }

    @MainActor
    func testAcceleratorProductsComputeTheProduct() throws {
        let library = try library(accelerator: true)
        for (bits, rows, inputs, outputs) in [(4, 150, 2_048, 6_144), (8, 270, 2_048, 2_048), (4, 221, 6_144, 2_048)] {
            let choice = try checkProduct(library, bits: bits, rows: rows, inputs: inputs, outputs: outputs)
            XCTAssertEqual(choice, .accelerated(rowBlock: 64))
        }
    }

    /// The joined rotation must round each product and the sum to BF16 separately.
    @MainActor
    func testJoinedRotationKeepsEverySeparateRounding() throws {
        let library = try library(accelerator: false)
        let runtime = library.runtime
        let (rows, heads, dim, capacity, first) = (5, 4, 128, 9, 3)
        var state: UInt64 = 7
        func values(_ count: Int) -> [UInt16] {
            (0 ..< count).map { _ in
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return UInt16(0x3F00 + (state >> 40) & 0xFF) | (state >> 50 & 1 == 1 ? 0x8000 : 0)
            }
        }
        func float(_ value: UInt16) -> Float { Float(bitPattern: UInt32(value) << 16) }
        let x = values(rows * heads * dim), cosine = values(rows * dim), sine = values(rows * dim)
        let buffers = try [x, cosine, sine].map { try runtime.makeSharedBuffer(copying: $0) }
        let output = try runtime.makeSharedBuffer(byteCount: heads * capacity * dim * 2)
        let parameters = try ExactParameters(runtime)
        let dispatch = try ExactDispatch(
            library.pipeline("vocello_exact_rotate"),
            [(4, try parameters.add([UInt32(heads), UInt32(dim), UInt32(capacity), UInt32(first)]))],
            threads: (dim, rows, heads), per: (dim, 1, 1)
        )
        try runtime.submitAndWait(temporaryBuffers: buffers + [output, parameters.buffer]) { encoder, table in
            dispatch.encode(encoder, table, buffers.map(\.gpuAddress) + [output.gpuAddress])
        }
        let actual = unsafe UnsafeBufferPointer(
            start: output.contents().assumingMemoryBound(to: UInt16.self), count: heads * capacity * dim
        )
        var wrong = 0
        for head in 0 ..< heads {
            for row in 0 ..< rows {
                for i in 0 ..< dim {
                    let source = (row * heads + head) * dim, phase = row * dim + i
                    let direct = ExactTalker.bfloat16(float(x[source + i]) * float(cosine[phase]))
                    let turned = ExactTalker.bfloat16(float(x[source + (i + dim / 2) % dim]) * float(sine[phase]))
                    let expected = ExactTalker.bfloat16(float(direct) + float(turned))
                    if unsafe actual[(head * capacity + first + row) * dim + i] != expected { wrong += 1 }
                }
            }
        }
        XCTAssertEqual(wrong, 0)
    }

    // MARK: - Talker

    @MainActor
    private func talkerEngine(_ runtime: Metal4Runtime, lastLayerAttentionBits: Int = 8) throws -> Metal4TalkerEngine {
        let url = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: true, seed: 0xE4AC_7321, headDim: 128, exactLayout: true,
            lastLayerAttentionBits: lastLayerAttentionBits
        )
        defer { try? FileManager.default.removeItem(at: url) }
        return try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [24, 20, 20],
            codecEosTokenId: 50, codecVocabSize: 48, kvCachePrecision: .fp32
        )
    }

    /// The FP32 engine is a separate implementation of the same layers. Agreement
    /// within BF16 error covers the mask, layouts and rotary signs. The steps cross
    /// a cache growth, which must not change a single bit. A missing barrier depends
    /// on GPU timing, so this cannot be relied on to find one.
    @MainActor
    func testTalkerFollowsTheFP32EngineAndCacheGrowthChangesNothing() throws {
        let plain = try library(accelerator: false)
        let digests = [try checkTalker(plain)]
            + (try ExactKernelRules(device: plain.runtime.device).usesAccelerator
                ? [try checkTalker(try library(accelerator: true))] : [])
        // The tolerance cannot see a lost rounding. These come from the code that
        // reproduced the recorded 3.2.1 request on this GPU. Others choose other kernels.
        if plain.runtime.device.architecture.name == "applegpu_g18g" {
            XCTAssertEqual(digests, [15_085_926_092_204_301_322, 1_577_325_743_316_644_410])
        }
    }

    /// Returns a digest of every score and state.
    @MainActor
    private func checkTalker(_ library: ExactKernelLibrary) throws -> UInt64 {
        var digest: UInt64 = 0xCBF2_9CE4_8422_2325
        let engine = try talkerEngine(library.runtime)
        let hidden = engine.configuration.hiddenSize
        XCTAssertEqual(hidden, 512)
        var state: UInt64 = 11
        let embeddings: [UInt16] = (0 ..< 272 * hidden).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return ExactTalker.bfloat16(Float(Int32(truncatingIfNeeded: state >> 32)) / Float(1 << 31))
        }
        func rows(_ range: Range<Int>) -> [UInt16] { Array(embeddings[range.lowerBound * hidden ..< range.upperBound * hidden]) }
        func float(_ value: UInt16) -> Float { Float(bitPattern: UInt32(value) << 16) }

        // Prompts that take the wide vector, split and tiled products.
        for prompt in [6, 40, 260] {
            let growing = try ExactTalker(engine: engine, library: library, cacheStep: prompt)
            let roomy = try ExactTalker(engine: engine, library: library, cacheStep: 1_024)
            engine.resetState()
            for (index, range) in ([0 ..< prompt] + (prompt ..< prompt + 12).map { $0 ..< $0 + 1 }).enumerated() {
                let input = rows(range)
                let first = try growing.run(embeddings: input, rows: range.count)
                let second = try roomy.run(embeddings: input, rows: range.count)
                XCTAssertEqual(first.logits, second.logits, "prompt \(prompt), pass \(index)")
                XCTAssertEqual(first.hidden, second.hidden, "prompt \(prompt), pass \(index)")
                for value in first.hidden + first.logits { digest = (digest ^ UInt64(value)) &* 0x100_0000_01B3 }
                let (reference, _) = try engine.talkerForward(
                    inputEmbeddings: input.map(float), seqLen: range.count, cacheMode: .linear
                )
                let expected = Array(reference.suffix(first.logits.count))
                let scale = expected.map(abs).max() ?? 0
                let error = zip(first.logits, expected).map { abs(float($0) - $1) }.max() ?? .infinity
                XCTAssertGreaterThan(scale, 0)
                XCTAssertLessThan(error, scale * 0.05, "prompt \(prompt), pass \(index)")
            }
            XCTAssertEqual(growing.offset, prompt + 12)
            growing.reset()
            XCTAssertEqual(try growing.run(embeddings: rows(0 ..< prompt), rows: prompt).logits.count, 64)
        }
        return digest
    }

    @MainActor
    func testTalkerRefusesInputsItCannotReproduce() throws {
        let library = try library(accelerator: false)
        let mixed = try talkerEngine(library.runtime, lastLayerAttentionBits: 4)
        XCTAssertThrowsError(try ExactTalker(engine: mixed, library: library)) { error in
            guard case Metal4Error.invalidInput(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("every layer"), reason)
        }
        let talker = try ExactTalker(engine: try talkerEngine(library.runtime), library: library)
        let row = [UInt16](repeating: 0x3F80, count: 512)
        XCTAssertThrowsError(try talker.run(embeddings: row, rows: 2))
        _ = try talker.run(embeddings: row, rows: 1)
        XCTAssertThrowsError(try talker.run(embeddings: row + row, rows: 2))
        XCTAssertEqual(talker.offset, 1)
    }
}
