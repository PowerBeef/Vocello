import Foundation
import Metal
import Synchronization
import XCTest
@testable import VocelloMetal4Core

final class ExactKernelTests: XCTestCase {
    private typealias Rules = ExactKernelRules

    // MARK: - Choices recorded from 3.2.1

    func testProductChoicesMatchTheRecorded321Request() throws {
        XCTAssertEqual(try Rules.product(rows: 1, inputs: 2_048, outputs: 6_144), .vector)
        XCTAssertEqual(try Rules.product(rows: 2, inputs: 1_024, outputs: 3_072), .wide(rowsPerGroup: 2))
        XCTAssertEqual(try Rules.product(rows: 3, inputs: 2_048, outputs: 2_048), .wide(rowsPerGroup: 3))
        XCTAssertEqual(try Rules.product(rows: 40, inputs: 2_048, outputs: 2_048), .split(partitions: 4))
        XCTAssertEqual(try Rules.product(rows: 55, inputs: 2_048, outputs: 2_048), .split(partitions: 4))
        XCTAssertEqual(try Rules.product(rows: 221, inputs: 2_048, outputs: 1_024), .split(partitions: 2))
        for (inputs, outputs) in [(2_048, 2_048), (2_048, 6_144), (6_144, 2_048), (2_048, 3_072)] {
            XCTAssertEqual(try Rules.product(rows: 221, inputs: inputs, outputs: outputs), .accelerated(rowBlock: 64))
        }
    }

    /// From the pinned MLX source.
    func testProductChoicesPastTheRecordedRequest() throws {
        // Nine rows need two groups, so MLX shares each weight read between five.
        XCTAssertEqual(try Rules.product(rows: 9, inputs: 2_048, outputs: 2_048), .wide(rowsPerGroup: 5))
        XCTAssertEqual(try Rules.product(rows: 32, inputs: 2_048, outputs: 2_048), .wide(rowsPerGroup: 5))
        XCTAssertEqual(try Rules.product(rows: 33, inputs: 2_048, outputs: 2_048), .split(partitions: 4))
        // A larger matrix has other kernels from fewer rows on.
        XCTAssertEqual(try Rules.product(rows: 24, inputs: 2_048, outputs: 3_072), .wide(rowsPerGroup: 5))
        XCTAssertEqual(try Rules.product(rows: 25, inputs: 2_048, outputs: 3_072), .split(partitions: 4))
        XCTAssertEqual(try Rules.product(rows: 12, inputs: 6_144, outputs: 2_048), .wide(rowsPerGroup: 4))
        XCTAssertEqual(try Rules.product(rows: 13, inputs: 6_144, outputs: 2_048), .split(partitions: 8))
        XCTAssertThrowsError(try Rules.product(rows: 1, inputs: 128, outputs: 2_048))
        XCTAssertThrowsError(try Rules.product(rows: 1, inputs: 2_048, outputs: 2_040))
        XCTAssertThrowsError(try Rules.product(rows: 512, inputs: 2_048, outputs: 2_080))
    }

    func testAttentionChoices() {
        func choice(rows: Int, keys: Int, keyHeads: Int = 8) -> Rules.Attention {
            Rules.attention(rows: rows, keys: keys, queryHeads: 16, keyHeads: keyHeads)
        }
        XCTAssertEqual(choice(rows: 221, keys: 221), .accelerated)
        XCTAssertEqual(choice(rows: 9, keys: 5_000), .accelerated)
        XCTAssertEqual(choice(rows: 8, keys: 8), .vector)
        XCTAssertEqual(choice(rows: 1, keys: 4_095), .vector)
        XCTAssertEqual(choice(rows: 1, keys: 4_096), .twoPass(blocks: 32))
        XCTAssertEqual(choice(rows: 2, keys: 4_096), .twoPass(blocks: 64))
        // The speech decoder has a key head for every query head.
        XCTAssertEqual(choice(rows: 8, keys: 5_000, keyHeads: 16), .vector)
    }

    /// Every shape here appears in the recorded 3.2.1 decodes except the last few.
    func testDecoderChoicesMatchTheRecorded321Requests() throws {
        XCTAssertEqual(try Rules.denseProduct(rows: 1, inputs: 1_024, outputs: 512), .vector)
        for (rows, inputs, outputs) in [(2, 1_024, 512), (25, 512, 1_024), (100, 1_024, 4_096), (12, 2_048, 1_024)] {
            XCTAssertEqual(try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs), .whole)
        }
        XCTAssertEqual(
            try Rules.denseProduct(rows: 32, inputs: 4_096, outputs: 1_024), .split(block: 64, inputBlock: 256, part: 2_048)
        )
        // The first upsampling of a step of four frames, then of eight.
        XCTAssertEqual(
            try Rules.denseProduct(rows: 136, inputs: 24_576, outputs: 768), .split(block: 64, inputBlock: 256, part: 4_096)
        )
        XCTAssertEqual(
            try Rules.denseProduct(rows: 264, inputs: 24_576, outputs: 768), .split(block: 128, inputBlock: 512, part: 4_096)
        )
        XCTAssertTrue(try Rules.convolutionBlocks(rows: 8, inputs: 256, outputs: 512) == (32, 64))
        XCTAssertTrue(try Rules.convolutionBlocks(rows: 7_680, inputs: 96, outputs: 96) == (32, 64))
        XCTAssertTrue(try Rules.convolutionBlocks(rows: 48_000, inputs: 96, outputs: 1) == (64, 8))
        XCTAssertThrowsError(try Rules.denseProduct(rows: 8, inputs: 500, outputs: 1_024))
        XCTAssertThrowsError(try Rules.convolutionBlocks(rows: 8, inputs: 256, outputs: 24))
    }

    /// Every shape here appears in a recorded 3.2.1 watermark until the split of short windows.
    func testWatermarkChoicesMatchTheRecorded321Requests() throws {
        for (rows, inputs, outputs, block) in [
            (23_040, 1, 32, (32, 32)), (23_040, 32, 16, (32, 8)), (23_040, 16, 32, (32, 32)), (11_520, 32, 64, (32, 64)),
            (11_520, 64, 32, (64, 64)), (8_000, 64, 32, (32, 32)), (2_880, 64, 128, (32, 64)), (302, 512, 128, (32, 64)),
            (23_040, 32, 1, (32, 8)),
        ] {
            XCTAssertTrue(try Rules.convolutionBlocks(rows: rows, inputs: inputs, outputs: outputs) == block, "\(rows) \(inputs) \(outputs)")
        }
        XCTAssertEqual(
            try Rules.denseProduct(rows: 584, inputs: 8_192, outputs: 256), .split(block: 64, inputBlock: 256, part: 4_096)
        )
        for (rows, inputs, outputs) in [(302, 512, 2_048), (2_885, 2_560, 128), (11_524, 1_024, 64), (23_042, 256, 32)] {
            XCTAssertEqual(try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs), .whole)
        }
        // A last window of 25 frames or less makes MLX split the second upsampling too.
        for (frames, splits) in [(25, true), (26, false)] {
            XCTAssertEqual(
                try Rules.denseProduct(rows: (frames * 8 - 1) * 5 + 10, inputs: 2_560, outputs: 128),
                splits ? .split(block: 64, inputBlock: 256, part: 2_048) : .whole
            )
        }
        // The third splits only in a reading of three frames or less.
        for (frames, splits) in [(3, true), (4, false)] {
            XCTAssertEqual(
                try Rules.denseProduct(rows: (frames * 40 - 1) * 4 + 8, inputs: 1_024, outputs: 64),
                splits ? .split(block: 64, inputBlock: 256, part: 512) : .whole
            )
        }
        XCTAssertThrowsError(try Rules.convolutionBlocks(rows: 8, inputs: 2, outputs: 32))
    }

    /// Every shape here appears in a recorded 3.2.1 voice analysis until the longer samples.
    func testVoiceAnalysisChoicesMatchTheRecorded321Requests() throws {
        XCTAssertEqual([325_444, 436_800, 373_444].map(ExactSpeakerEncoder.rows), [1_271, 1_706, 1_458])
        for (rows, inputs, outputs, block) in [
            (325_444, 1, 64, (32, 64)), (325_444, 64, 32, (64, 64)), (325_444, 32, 64, (32, 64)), (81_361, 64, 128, (64, 64)),
            (16_273, 128, 256, (64, 64)), (2_713, 256, 512, (32, 64)), (340, 1_024, 512, (32, 64)), (170, 512, 256, (32, 64)),
            (1_271, 128, 512, (32, 64)), (1_271, 64, 64, (32, 64)), (1, 512, 128, (32, 64)), (1, 3_072, 2_048, (32, 64)),
        ] {
            XCTAssertTrue(try Rules.convolutionBlocks(rows: rows, inputs: inputs, outputs: outputs) == block, "\(rows) \(inputs) \(outputs)")
        }
        for (rows, inputs, outputs) in [
            (1_271, 513, 128), (340, 512, 512), (340, 512, 1_536), (340, 512, 2_048), (170, 256, 2_048),
        ] {
            XCTAssertEqual(try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs), .whole)
        }
        XCTAssertEqual(Rules.attention(rows: 340, keys: 340, queryHeads: 8, keyHeads: 8), .accelerated)
        // The mel filters split below 2.8 seconds and the end of a transformer layer below 41.
        for (rows, inputs, outputs, part) in [(256, 513, 128, 256), (340, 2_048, 512, 1_024), (1_023, 2_048, 512, 1_024)] {
            XCTAssertEqual(
                try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs), .split(block: 64, inputBlock: 256, part: part)
            )
        }
        for (rows, inputs, outputs) in [(257, 513, 128), (1_024, 2_048, 512)] {
            XCTAssertEqual(try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs), .whole)
        }
    }

    /// The last part can be shorter.
    func testPartsCoverEveryInput() throws {
        XCTAssertTrue(try Rules.denseProduct(rows: 256, inputs: 513, outputs: 128).parts(of: 513) == (256, 3))
        XCTAssertTrue(try Rules.denseProduct(rows: 136, inputs: 24_576, outputs: 768).parts(of: 24_576) == (4_096, 6))
        XCTAssertTrue(try Rules.denseProduct(rows: 300, inputs: 513, outputs: 128).parts(of: 513) == (513, 1))
    }

    func testOnlyRecentGPUsHaveAccelerators() {
        for name in ["applegpu_g17g", "applegpu_g17s", "applegpu_g18p", "applegpu_g18g", "applegpu_g20d"] {
            XCTAssertTrue(ExactKernelLibrary.hasAccelerators(architecture: name), name)
        }
        for name in ["applegpu_g13g", "applegpu_g16s", "applegpu_g9p", "applegpu_g17p", "unknown", ""] {
            XCTAssertFalse(ExactKernelLibrary.hasAccelerators(architecture: name), name)
        }
    }

    func testWatermarkWindowsFollow321() {
        typealias Window = ExactAudioSeal.Window
        XCTAssertEqual(Window.covering(80), [Window(written: 0 ..< 80, read: 0 ..< 80)])
        XCTAssertEqual(Window.covering(81), [
            Window(written: 0 ..< 64, read: 0 ..< 72), Window(written: 64 ..< 81, read: 56 ..< 81),
        ])
        XCTAssertEqual(Window.covering(302).map(\.read), [0 ..< 72, 56 ..< 136, 120 ..< 200, 184 ..< 264, 248 ..< 302])
    }

    func testDecoderStepsFollow321() {
        XCTAssertEqual(ExactMimiDecoder.referenceSteps(170), [25, 25, 25, 25, 25, 25, 20])
        XCTAssertEqual(ExactMimiDecoder.takeSteps(39, first: .usual, builtInVoice: false), [4, 8, 8, 8, 8, 3])
        XCTAssertEqual(ExactMimiDecoder.takeSteps(14, first: .usual, builtInVoice: true), [4, 4, 4, 2])
        XCTAssertEqual(ExactMimiDecoder.takeSteps(23, first: .unnamed, builtInVoice: false), [5, 10, 8])
        XCTAssertEqual(ExactMimiDecoder.takeSteps(12, first: .unnamed, builtInVoice: true), [5, 5, 2])
        XCTAssertEqual(ExactMimiDecoder.takeSteps(3, first: .usual, builtInVoice: false), [3])
        XCTAssertEqual(ExactMimiDecoder.takeSteps(0, first: .usual, builtInVoice: false), [])
    }

    func testOnlyPromptRowsLosePhasePrecision() {
        XCTAssertEqual(Rules.phaseFactorMask(rows: 221), 0xFFFF_E000)
        XCTAssertEqual(Rules.phaseFactorMask(rows: 1), .max)
    }

    func testBF16RoundingIsNearestEven() {
        XCTAssertEqual(ExactLayerBuilder.bfloat16(1), 0x3F80)
        XCTAssertEqual(ExactLayerBuilder.bfloat16(-0.0), 0x8000)
        XCTAssertEqual(ExactLayerBuilder.bfloat16(Float(bitPattern: 0x3F80_8000)), 0x3F80)
        XCTAssertEqual(ExactLayerBuilder.bfloat16(Float(bitPattern: 0x3F81_8000)), 0x3F82)
        XCTAssertEqual(ExactLayerBuilder.bfloat16(Float(bitPattern: 0x3F80_8001)), 0x3F81)
        XCTAssertEqual(ExactLayerBuilder.bfloat16(.infinity), 0x7F80)
    }

    /// The first three are the published Random123 vectors. The rest is the start
    /// of the seed 0 chain that the recorded 3.2.1 warm-up drew.
    func testRandomStateDrawsTheMLXKeys() {
        XCTAssertTrue(ExactRandomState.hash((0, 0), (0, 0)) == (0x6B20_0159, 0x99BA_4EFE))
        XCTAssertTrue(ExactRandomState.hash((.max, .max), (.max, .max)) == (0x1CB9_96FC, 0xBB00_2BE7))
        XCTAssertTrue(ExactRandomState.hash((0x1319_8A2E, 0x0370_7344), (0x243F_6A88, 0x85A3_08D3)) == (0xC492_3A9C, 0x483D_F7A0))
        var state = ExactRandomState(seed: 0)
        XCTAssertEqual((0 ..< 3).map { _ in state.next() }, [0x1AF9_771E, 0x475A_240E, 0xAFCA_C3A2])
        XCTAssertTrue(ExactRandomState(seed: 0x1_0000_0002).key == (1, 2))
    }

    func testCompiledDrawsKeepSevenDigits() {
        let exact = ExactSampler.Constants.arrays, source = ExactSampler.Constants.source
        XCTAssertEqual(exact.range.divisor, 4_294_967_296)
        XCTAssertEqual(exact.range.ceiling.bitPattern, 0x3F7F_FFFF)
        XCTAssertEqual(source.range.divisor, 4_294_967_040)
        XCTAssertEqual(source.range.ceiling.bitPattern, 0x3F7F_FFFE)
        XCTAssertEqual(source.temperature(0.9), 0.9)
        XCTAssertEqual(exact.temperature(1.0 / 3).bitPattern, 0x3EAA_AAAB)
        XCTAssertEqual(source.temperature(1.0 / 3).bitPattern, 0x3EAA_AAAA)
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

    // MARK: - Compilers of older GPUs

    /// The shaders are built on one Mac, and another GPU can refuse what its compiler accepts. Those for M1
    /// and M2 refuse a structure with BF16 vectors in threadgroup memory, for example. Apple's translator
    /// compiles for a GPU by its name, so this finds it before a user does. They must also allow as many
    /// threads in a group as this GPU. Nothing runs here. The kernels for the accelerators are left out: the
    /// translator refuses them even for GPUs that run them.
    @MainActor
    func testCompilersOfOlderGPUsAcceptEveryKernel() throws {
        let runtime = try TestMetal4Runtime.make()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("exact-older-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func run(_ tool: String, _ arguments: [String]) throws -> (accepted: Bool, message: String) {
            let process = Process(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
            process.arguments = [tool] + arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errors
            try process.run()
            let message = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return (process.terminationStatus == 0, message)
        }

        // Compiled as the products compile it.
        let files = try FileManager.default.contentsOfDirectory(at: Self.kernels("Base"), includingPropertiesForKeys: nil)
        func build(for system: String) throws -> URL {
            let base = folder.appendingPathComponent("\(system).metallib")
            let built = try run("metal", [
                "-target", "air64-apple-\(system)26.0", "-std=metal4.0", "-fmetal-math-mode=safe",
                "-fmetal-math-fp32-functions=fast", "-o", base.path,
            ] + files.filter { $0.pathExtension == "metal" }.map(\.path))
            XCTAssertTrue(built.accepted, built.message)
            return base
        }
        let mac = try build(for: "macos"), library = try runtime.device.makeLibrary(URL: mac)

        /// The kernel with every combination of its switches, or with none and all of them if it has many.
        /// Its numbers are those of the engine: a transform of 1,024 samples and attention in 64 blocks.
        func variants(_ name: String) throws -> [(function: String?, pipeline: String)] {
            func pipeline(_ function: String, _ constants: [ExactKernelLibrary.Constant] = []) throws -> String {
                let state = try runtime.makePipeline(named: name, in: library, constants: constants, requiredThreads: 32)
                return """
                {"compute_function": "alias:\(function)", \
                "max_total_threads_per_threadgroup": \(state.maxTotalThreadsPerThreadgroup)}
                """
            }
            let numbers = [2: 8, 3: 1_024, 6: 3, 12: 1, 26: 64]
            let constants = try XCTUnwrap(library.makeFunction(name: name)).functionConstantsDictionary.values
                .sorted { $0.index < $1.index }
            if constants.isEmpty { return [(nil, try pipeline("Base#\(name)"))] }
            let switches = constants.count { $0.type == .bool }
            return try (switches > 5 ? [0, 1 << switches - 1] : Array(0 ..< 1 << switches)).map { choice in
                var rest = choice, chosen: [ExactKernelLibrary.Constant] = []
                let values = constants.map { constant in
                    var (type, value) = ("Int", "\(numbers[constant.index] ?? 0)")
                    if constant.type == .bool {
                        chosen.append(.flag(constant.index, rest % 2 == 1))
                        (type, value, rest) = ("Bool", "\(rest % 2 == 1)", rest / 2)
                    } else {
                        chosen.append(.integer(constant.index, Int32(numbers[constant.index] ?? 0)))
                    }
                    // The tool wants each type before its value.
                    return """
                    {"id_type": "FunctionConstantIndex", "id": {"data": \(constant.index)}, \
                    "value_type": "Constant\(type)", "value": {"data": \(value)}}
                    """
                }
                let label = "\(name)_\(choice)"
                return (
                    """
                    {"label": "\(label)", "function": "alias:Base#\(name)", "specialized_name": "\(label)", \
                    "constant_values": [\(values.joined(separator: ","))]}
                    """,
                    try pipeline("\(label)#\(label)", chosen)
                )
            }
        }
        /// The kernels among these that a compiler refuses. It does not name them, so halve the list.
        func refused(_ names: ArraySlice<String>, in base: URL, _ target: [String]) throws -> [String] {
            let variants = try names.flatMap(variants)
            let script = folder.appendingPathComponent("kernels.mtlp-json")
            try Data("""
            {"libraries": {"paths": [{"label": "Base", "path": "\(base.path)"}], \
            "specialized_functions": [\(variants.compactMap(\.function).joined(separator: ","))]}, \
            "pipelines": {"compute_pipelines": [\(variants.map(\.pipeline).joined(separator: ","))]}}
            """.utf8).write(to: script)
            let native = folder.appendingPathComponent("native.metallib")
            let result = try run("metal-tt", target + [script.path, "-o", native.path])
            if result.accepted { return [] }
            guard names.count > 1 else { return names.map { "\($0): \(result.message)" } }
            let middle = names.startIndex + names.count / 2
            return try refused(names[..<middle], in: base, target) + refused(names[middle...], in: base, target)
        }
        // MLX's file brings these two along. The engine uses neither, and they show that a refusal is seen.
        let unused = ["argmax_bfloat16", "argmin_bfloat16"]
        let names = library.functionNames.filter { !unused.contains($0) && !$0.hasPrefix("vjp_") }
        XCTAssertGreaterThan(names.count, 100)
        // M1 to M4, in Macs and iPads, and iPhones before the A19. The later GPUs have accelerators.
        let chips = ["g13g", "g14g", "g15g", "g16g"], phones = ["g15p", "g16p", "g17p"]
        for (system, base, gpus) in [("macos", mac, chips), ("ios", try build(for: "ios"), chips + phones)] {
            let target = gpus.flatMap { ["-arch", "applegpu_\($0)"] } + ["-\(system)-version-min", "26.0"]
            XCTAssertEqual(try refused(unused[...], in: base, target).count, 2, system)
            XCTAssertEqual(try refused(names[...], in: base, target), [], system)
        }
    }

    // MARK: - Kernels

    /// Standalone SwiftPM has no shader bundles, and Metal cannot resolve includes
    /// from source, so expand them and compile as MLX compiled its own.
    private static func source(_ url: URL, _ seen: inout Set<URL>) throws -> String {
        guard seen.insert(url.standardizedFileURL).inserted else { return "" }
        return try expand(String(contentsOf: url, encoding: .utf8), in: url.deletingLastPathComponent(), &seen)
    }

    private static func expand(_ text: String, in folder: URL, _ seen: inout Set<URL>) throws -> String {
        try text.components(separatedBy: "\n").map { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("#include \"") else { return text == "#pragma once" ? "" : line }
            let name = text.dropFirst(10).prefix { $0 != "\"" }
            return try source(folder.appendingPathComponent(String(name)), &seen)
        }.joined(separator: "\n")
    }

    /// Steps that MLX ran on their own and Vocello runs only inside its joined kernels. The tests
    /// compare the two.
    private static let separateSteps = [
        """
        #include <metal_stdlib>
        #include "../Upstream/utils.h"
        #include "../ExactMaths.h"
        #include "../Upstream/unary_ops.h"

        using namespace metal;

        #pragma METAL fp contract(off)

        /// x + share * sin(x * rate)^2.
        kernel void separate_snake(
            device const float* x [[buffer(0)]],
            device const float* rate [[buffer(1)]],
            device const float* share [[buffer(2)]],
            device float* out [[buffer(3)]],
            constant uint& width [[buffer(4)]],
            uint i [[thread_position_in_grid]]) {
            uint channel = i % width;
            float phase = x[i] * rate[channel];
            float wave = Sin()(phase);
            float once = share[channel] * wave;
            float twice = once * wave;
            out[i] = x[i] + twice;
        }

        /// The gates of a recurrent layer, after MLX's product. Each input holds the input, forget, value
        /// and output gates one after the other.
        kernel void separate_gates(
            device const float* projected [[buffer(0)]],
            device const float* recurrent [[buffer(1)]],
            device float* cell [[buffer(2)]],
            device float* out [[buffer(3)]],
            uint i [[thread_position_in_grid]],
            uint width [[threads_per_grid]]) {
            float take = Sigmoid()(projected[i] + recurrent[i]);
            float keep = Sigmoid()(projected[width + i] + recurrent[width + i]);
            float value = Tanh()(projected[2 * width + i] + recurrent[2 * width + i]);
            float show = Sigmoid()(projected[3 * width + i] + recurrent[3 * width + i]);
            float kept = keep * cell[i];
            float added = take * value;
            float next = kept + added;
            cell[i] = next;
            out[i] = show * Tanh()(next);
        }

        /// exp(|x|) and tanh(x), one after the other.
        kernel void separate_functions(
            device const float* x [[buffer(0)]],
            device float* out [[buffer(1)]],
            uint i [[thread_position_in_grid]],
            uint count [[threads_per_grid]]) {
            out[i] = metal::exp(metal::abs(x[i]));
            out[count + i] = Tanh()(x[i]);
        }
        """,
        """
        #include "../Upstream/utils.h"
        #include "../ExactMaths.h"
        #include "../Upstream/sort.h"
        #include "../Upstream/searchsorted.h"
        #include "../Upstream/reduce_utils.h"
        #include "../Upstream/reduce.h"
        #include "../Upstream/scan.h"

        // The sort, sum, running sum and search of a draw are MLX's own. The kernels between them join
        // what MLX did for each score.
        instantiate_kernel("carg_block_sort_float32_uint32_bn512_tn4", block_sort, float, uint32_t, true, 512, 4)
        instantiate_kernel("sort_mbsort_float32_uint32_bn512_tn4", mb_block_sort, float, uint32_t, true, 512, 4)
        instantiate_kernel("partition_mbsort_float32_uint32_bn512_tn4", mb_block_partition, float, uint32_t, true, 512, 4)
        instantiate_kernel("merge_mbsort_float32_uint32_bn512_tn4", mb_block_merge, float, uint32_t, true, 512, 4)
        instantiate_kernel("all_reduce_sumfloat32", all_reduce, float, float, Sum<float>, int64_t)
        instantiate_kernel(
            "contig_scan_exclusive_sum_float32_float32", contiguous_scan, float, float, CumSum<float>, 4, false, false)

        #pragma METAL fp contract(off)

        kernel void separate_scores(
            device const bfloat* logits [[buffer(0)]],
            device const uchar* flags [[buffer(1)]],
            device float* scores [[buffer(2)]],
            device float* negated [[buffer(3)]],
            constant float2& temperatureAndPenalty [[buffer(4)]],
            uint i [[thread_position_in_grid]]) {
            float x = static_cast<float>(logits[i]), penalty = temperatureAndPenalty.y;
            if (flags[i] & 1) { x = -INFINITY; }
            if (flags[i] & 2) { x = x < 0 ? x * penalty : x / penalty; }
            x = x / temperatureAndPenalty.x;
            scores[i] = x;
            negated[i] = -x;
        }

        /// exp(x - best) for the kept tokens and zero for the others.
        kernel void separate_probabilities(
            device const float* scores [[buffer(0)]],
            device const uint* order [[buffer(1)]],
            device float* probabilities [[buffer(2)]],
            constant uint& kept [[buffer(3)]],
            uint rank [[thread_position_in_grid]]) {
            float best = scores[order[0]];
            uint token = order[rank];
            float x = rank < kept ? scores[token] : -INFINITY;
            bool infinite = best == INFINITY || best == -INFINITY;
            probabilities[token] = infinite ? float(x == best) : metal::precise::exp(x - best);
        }

        struct SearchParams {
            uint count;
            float divisor;
            float ceiling;
        };

        kernel void separate_search(
            device const float* running [[buffer(0)]],
            device const float* total [[buffer(1)]],
            device uint* token [[buffer(2)]],
            device float* point [[buffer(3)]],
            device const uint* bits [[buffer(4)]],
            constant SearchParams& p [[buffer(5)]],
            uint i [[thread_position_in_grid]]) {
            float uniform = metal::min(static_cast<float>(bits[i]) / p.divisor, p.ceiling);
            float value = uniform * total[0];
            point[i] = value;
            token[i] = searchsorted_impl<float, true>(running, value, p.count, 1) - 1;
        }
        """,
    ]

    private static func kernels(_ folder: String) -> URL {
        TestMetal4Runtime.shaderSourceDirectoryURL.deletingLastPathComponent()
            .appendingPathComponent("ExactKernels/\(folder)", isDirectory: true)
    }

    private static var options: MTLCompileOptions {
        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .fast
        return options
    }

    private static func libraries(_ device: any MTLDevice, _ folder: String) throws -> [any MTLLibrary] {
        let root = kernels(folder), options = options
        let libraries = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "metal" }
            .sorted { $0.path < $1.path }
            .map { url in
                var seen: Set<URL> = []
                return try device.makeLibrary(source: source(url, &seen), options: options)
            }
        guard folder == "Base" else { return libraries }
        return try libraries + separateSteps.map { steps in
            var seen: Set<URL> = []
            return try device.makeLibrary(source: expand(steps, in: root, &seen), options: options)
        }
    }

    private struct Shared {
        let runtime: Metal4Runtime
        let base: [any MTLLibrary]
        /// Empty on systems and GPUs without neural accelerators.
        let accelerator: [any MTLLibrary]
    }

    @MainActor private static var kept: Shared?

    @MainActor
    private func shared() throws -> Shared {
        if let kept = Self.kept { return kept }
        let runtime = try TestMetal4Runtime.make()
        var accelerator: [any MTLLibrary] = []
        if #available(macOS 26.2, *), ExactKernelLibrary.hasAccelerators(architecture: runtime.device.architecture.name) {
            accelerator = try Self.libraries(runtime.device, "Accelerator")
        }
        let shared = Shared(runtime: runtime, base: try Self.libraries(runtime.device, "Base"), accelerator: accelerator)
        Self.kept = shared
        return shared
    }

    /// The kernels for the neural accelerators, or those in ordinary arithmetic.
    @MainActor
    func library(accelerator: Bool) throws -> ExactKernelLibrary {
        let shared = try shared()
        if accelerator, shared.accelerator.isEmpty { throw XCTSkip("This Mac has no neural accelerators") }
        let library = try ExactKernelLibrary(
            runtime: shared.runtime, base: shared.base, accelerator: accelerator ? shared.accelerator : []
        )
        // The rule comes from this GPU. Others may add in another way, and the engine then leaves them alone.
        if accelerator, !library.usesAccelerators, shared.runtime.device.architecture.name != "applegpu_g18g" {
            throw XCTSkip("The neural accelerators of this Mac do not add as those of the reference")
        }
        XCTAssertEqual(library.usesAccelerators, accelerator)
        return library
    }

    /// The kernels of a GPU whose own maths functions give other bits than those of the reference.
    @MainActor
    private func portableLibrary() throws -> ExactKernelLibrary {
        let shared = try shared()
        shared.runtime.allowsGPUMaths = false
        defer { shared.runtime.allowsGPUMaths = true }
        let library = try ExactKernelLibrary(runtime: shared.runtime, base: shared.base, accelerator: shared.accelerator)
        XCTAssertTrue(library.usesPortableMaths)
        // The kernels for the accelerators have no portable maths.
        XCTAssertFalse(library.usesAccelerators)
        return library
    }

    /// With the accelerators where they can be used, then without, and last with portable maths functions.
    @MainActor
    func everyPath() throws -> [ExactKernelLibrary] {
        let others = [try library(accelerator: false), try portableLibrary()]
        do {
            return [try library(accelerator: true)] + others
        } catch is XCTSkip {
            return others
        }
    }

    /// With the accelerators where they can be used. Call it on its own, because an assertion such as
    /// `XCTUnwrap` reports the skip of a Mac without Metal 4 as a failure.
    @MainActor
    func preferredPath() throws -> ExactKernelLibrary { try everyPath()[0] }

    /// The tolerances of the comparisons below cannot see another rounding. These digests come from the code
    /// that reproduced 3.2.1 on a Mac with neural accelerators, the reference for every GPU, with or without them.
    @MainActor
    private func checkDigests(
        _ digests: [UInt64], _ expected: [UInt64], _ library: ExactKernelLibrary, file: StaticString = #filePath, line: UInt = #line
    ) {
        let path = library.usesAccelerators ? "with accelerators" : library.usesPortableMaths ? "with portable maths" : "without accelerators"
        XCTAssertEqual(digests, expected, "\(library.runtime.device.architecture.name) \(path)", file: file, line: line)
    }

    /// The BF16 result of a quantized product.
    @MainActor
    private func multiply(
        _ library: ExactKernelLibrary, bits: Int, rows: Int, inputs: Int, outputs: Int,
        codes: [UInt32], scales: [UInt16], biases: [UInt16], x: [UInt16]
    ) throws -> [UInt16] {
        let runtime = library.runtime
        let weight = try runtime.makeSharedBuffer(copying: codes), input = try runtime.makeSharedBuffer(copying: x)
        let scales = try runtime.makeSharedBuffer(copying: scales), biases = try runtime.makeSharedBuffer(copying: biases)
        let output = try runtime.makeSharedBuffer(byteCount: rows * outputs * 2)
        typealias Encoding = Metal4TalkerEngine.LinearEncoding
        let encoding: Encoding = bits == 4
            ? .q4(weightAddr: weight.gpuAddress, scalesAddr: scales.gpuAddress, biasesAddr: biases.gpuAddress, groupSize: 64)
            : .q8(weightAddr: weight.gpuAddress, scalesAddr: scales.gpuAddress, biasesAddr: biases.gpuAddress, groupSize: 64)
        let weights = Metal4TalkerEngine.LinearWeights(
            encoding: encoding, addBiasAddr: 0, addBiasIsBF16: false, inFeatures: inputs, outFeatures: outputs
        )
        let parameters = try ExactParameters(runtime)
        let linear = try ExactLinear(library, parameters, weights, rows: rows)
        let parts = try runtime.makeSharedBuffer(byteCount: linear.partBytes)
        try runtime.submitAndWait(
            temporaryBuffers: [weight, scales, biases, input, output, parts, parameters.buffer]
        ) { encoder, table in
            linear.product.encode(encoder, table, ExactLinear.addresses(weights) + [
                input.gpuAddress, linear.sum == nil ? output.gpuAddress : parts.gpuAddress,
            ])
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            linear.sum?.encode(encoder, table, [parts.gpuAddress, output.gpuAddress])
        }
        return output.read(rows * outputs)
    }

    /// Every partial sum here is a small whole number, which BF16 holds exactly.
    /// All kernels must then agree with the CPU, so a wrong grid, stride or
    /// binding cannot hide behind rounding.
    @MainActor
    private func checkProduct(
        _ library: ExactKernelLibrary, bits: Int, rows: Int, inputs: Int, outputs: Int
    ) throws -> Rules.Product {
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
        let values = try multiply(
            library, bits: bits, rows: rows, inputs: inputs, outputs: outputs, codes: words,
            scales: [UInt16](repeating: 0x3F80, count: outputs * groups), biases: [UInt16](repeating: 0, count: outputs * groups), x: x
        )
        var wrong = 0
        for row in 0 ..< rows {
            let columns = active(row)
            for out in 0 ..< outputs {
                let expected = columns.reduce(0) { $0 + code(out, $1) }
                if values[row * outputs + out] != ExactLayerBuilder.bfloat16(Float(expected)) { wrong += 1 }
            }
        }
        let choice = try Rules.product(rows: rows, inputs: inputs, outputs: outputs)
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
        XCTAssertEqual(seen, ["vector", "wide", "split", "accelerated"])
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
                    let direct = ExactLayerBuilder.bfloat16(float(x[source + i]) * float(cosine[phase]))
                    let turned = ExactLayerBuilder.bfloat16(float(x[source + (i + dim / 2) % dim]) * float(sine[phase]))
                    let expected = ExactLayerBuilder.bfloat16(float(direct) + float(turned))
                    if unsafe actual[(head * capacity + first + row) * dim + i] != expected { wrong += 1 }
                }
            }
        }
        XCTAssertEqual(wrong, 0)
    }

    // MARK: - Without accelerators

    /// Accelerators that add in another way would give other samples, so the engine leaves them alone.
    @MainActor
    func testAcceleratorsThatAddInAnotherWayAreLeftAlone() throws {
        let fast = try library(accelerator: true), shared = try shared()
        XCTAssertNoThrow(try fast.pipeline("vocello_exact_upsample_accelerated", (0 ..< 4).map { .flag($0, true) }, threads: nil))
        var seen: Set<URL> = []
        let check = try Self.source(Self.kernels("Accelerator").appendingPathComponent("ExactCheckAccelerator.metal"), &seen)
        // The rule stands for the reference, so another rule stands for other accelerators.
        func engine(_ rule: String, _ other: String) throws -> ExactKernelLibrary {
            XCTAssertEqual(check.components(separatedBy: rule).count, 2, rule)
            let changed = try shared.runtime.device.makeLibrary(
                source: check.replacingOccurrences(of: rule, with: other), options: Self.options
            )
            return try ExactKernelLibrary(runtime: shared.runtime, base: shared.base, accelerator: [changed] + shared.accelerator)
        }
        // Another order, other bits of a factor, a check that compares nothing and one that cannot be built.
        for (rule, other) in [
            ("sum + (pairs.x + pairs.y)", "(sum + pairs.x) + pairs.y"), ("& 0xFFFFE000u", "& 0xFFFFF000u"),
            ("as_type<uint>(expected), 1)", "as_type<uint>(expected), 0)"),
            ("max_total_threads_per_threadgroup(32)", "max_total_threads_per_threadgroup(16)"),
        ] {
            let library = try engine(rule, other)
            XCTAssertFalse(library.usesAccelerators, other)
            XCTAssertNoThrow(try library.pipeline("vocello_exact_product", [.flag(0, false), .flag(1, true)], threads: nil))
            XCTAssertThrowsError(try library.pipeline("vocello_exact_upsample_accelerated", (0 ..< 4).map { .flag($0, true) }, threads: nil))
        }
        // So does a check that the GPU does not finish in time. The engine can go on. If this thread is held up,
        // a check can be done before anyone waits for it.
        let runtime = try TestMetal4Runtime.make()
        XCTAssertTrue(try (0 ..< 3).contains { _ in
            let library = try ExactKernelLibrary(
                runtime: runtime, base: shared.base, accelerator: shared.accelerator, acceleratorTimeoutMS: 0
            )
            XCTAssertFalse(library.usesPortableMaths)
            return !library.usesAccelerators
        })
        XCTAssertNoThrow(try runtime.requireIdle())
        // A comparison can leave good ones out.
        runtime.allowsNeuralAccelerators = false
        let without = try ExactKernelLibrary(runtime: runtime, base: shared.base, accelerator: shared.accelerator)
        XCTAssertFalse(without.usesAccelerators)
        XCTAssertFalse(without.usesPortableMaths)
        // A library without the check is a broken product.
        XCTAssertThrowsError(try ExactKernelLibrary(runtime: shared.runtime, base: shared.base, accelerator: shared.base))
    }

    // MARK: - Maths functions

    /// Reads one number from every result of a function, for all 2^32 inputs, with the GPU's own function and with
    /// the portable one. Numbers below 2^-126 count as zero, because GPUs differ there. Angles end at 2^21.
    private static let everyResult = """
    #include <metal_stdlib>
    #include "../ExactMaths.h"
    #undef exp
    #undef exp2
    #undef log
    #undef sin
    #undef cos
    #undef tanh
    #undef pow

    METAL_FUNC uint2 mixed(float value, uint input) {
        uint bits = metal::isnan(value) ? 0x7FC00000u : as_type<uint>(value);
        if ((bits & 0x7F800000u) == 0) { bits &= 0x80000000u; }
        uint2 h = uint2(bits, bits ^ 0x5BD1E995u) + input * uint2(0x9E3779B1u, 0x85EBCA77u);
        h = (h ^ h >> 15) * uint2(0xC2B2AE3Du, 0x27D4EB2Fu);
        return h ^ h >> 13;
    }

    kernel void every_result(
        device metal::atomic_uint* sums [[buffer(0)]], constant uint& function [[buffer(1)]],
        uint thread_index [[thread_position_in_grid]]) {
        uint2 given = 0, portable = 0;
        for (uint n = 0; n < 256; n++) {
            const uint bits = thread_index * 256 + n;
            const float x = as_type<float>(bits);
            if ((bits & 0x7F800000u) == 0 && (bits & 0x7FFFFFu) != 0) { continue; }
            if (function >= 3 && function <= 6 && !(metal::abs(x) < 0x1p21f)) { continue; }
            float a, b;
            switch (function) {
                case 0: a = metal::fast::exp2(x); b = exact_portable_exp2(x); break;
                case 1: a = metal::fast::exp(x); b = exact_portable_exp(x); break;
                case 2: a = metal::precise::exp(x); b = exact_portable_precise_exp(x); break;
                case 3: a = metal::fast::sin(x); b = exact_portable_sin(x); break;
                case 4: a = metal::precise::sin(x); b = exact_portable_precise_sin(x); break;
                case 5: a = metal::fast::cos(x); b = exact_portable_cos(x); break;
                case 6: a = metal::precise::cos(x); b = exact_portable_cos(x); break;
                case 7: a = metal::precise::tanh(x); b = exact_portable_tanh(x); break;
                case 8: a = metal::precise::log(x); b = exact_portable_log(x); break;
                case 9: a = metal::fast::pow(1e4f, x); b = exact_portable_pow(1e4f, x); break;
                case 11: {
                    // Every divisor from 2^-100 to 2^100, each with another dividend from 1 to 2.
                    if (!(x >= 0x1p-100f && x < 0x1p100f)) { continue; }
                    const float dividend = as_type<float>(0x3F800000u | (bits * 0x9E3779B1u) >> 9);
                    a = metal::fast::divide(dividend, x);
                    b = exact_portable_quotient(dividend, x);
                    break;
                }
                default: a = metal::fast::pow(1e6f, x); b = exact_portable_pow(1e6f, x); break;
            }
            given += mixed(a, bits);
            portable += mixed(b, bits);
        }
        for (uint k = 0; k < 2; k++) {
            metal::atomic_fetch_add_explicit(&sums[k], given[k], metal::memory_order_relaxed);
            metal::atomic_fetch_add_explicit(&sums[2 + k], portable[k], metal::memory_order_relaxed);
        }
    }
    """

    /// The numbers come from the functions of an M6. The portable ones must give them on every GPU.
    @MainActor
    func testPortableMathsFunctionsGiveEveryBitOfTheReference() throws {
        let expected: [(name: String, sum: UInt64)] = [
            ("fast exp2", 8_558_664_082_015_205_479), ("fast exp", 10_228_545_394_321_210_206),
            ("precise exp", 6_537_165_066_816_917_024), ("fast sin", 12_968_705_033_050_218_412),
            ("precise sin", 11_612_856_055_259_266_430), ("fast cos", 6_253_140_803_112_032_670),
            ("precise cos", 6_253_140_803_112_032_670), ("precise tanh", 7_411_225_762_557_855_950),
            ("precise log", 12_108_691_555_815_483_363), ("pow of 10,000", 8_729_160_304_094_592_372),
            ("pow of 1,000,000", 336_011_188_778_520_550), ("quotient", 17_280_930_678_960_080_704),
        ]
        let runtime = try shared().runtime, usesOwn = try !library(accelerator: false).usesPortableMaths
        var seen: Set<URL> = []
        let source = try Self.expand(Self.everyResult, in: Self.kernels("Base"), &seen)
        let state = try runtime.makePipeline(
            named: "every_result", in: runtime.device.makeLibrary(source: source, options: Self.options), requiredThreads: 256
        )
        for (function, (name, sum)) in expected.enumerated() {
            let sums = try runtime.makeSharedBuffer(copying: [UInt32](repeating: 0, count: 4))
            let parameters = try ExactParameters(runtime)
            let dispatch = try ExactDispatch(
                state, [(1, try parameters.add(UInt32(function)))], threads: (1 << 24, 1, 1), per: (256, 1, 1)
            )
            try runtime.submitAndWait(temporaryBuffers: [sums, parameters.buffer]) { encoder, table in
                dispatch.encode(encoder, table, [sums.gpuAddress])
            }
            let read = sums.read(2) as [UInt64]
            XCTAssertEqual(read[1], sum, "\(name), portable")
            if usesOwn { XCTAssertEqual(read[0], sum, "\(name) of this GPU") }
        }
    }

    /// Functions with other bits would give other samples, so the engine leaves them out.
    @MainActor
    func testMathsFunctionsWithOtherBitsAreLeftOut() throws {
        let shared = try shared()
        guard try !library(accelerator: false).usesPortableMaths else {
            throw XCTSkip("The maths functions of this GPU do not give the bits of the reference")
        }
        var seen: Set<URL> = []
        let check = try Self.source(Self.kernels("Base").appendingPathComponent("ExactCheckMaths.metal"), &seen)
        // One result in about a million, one function, a check that compares nothing and one that cannot be built.
        for (rule, other) in [
            ("exact_portable_tanh(curve),", "exact_portable_tanh(curve) + (i == 77777 ? 0x1p-20f : 0.0f),"),
            ("exact_portable_pow(base, exponent),", "metal::precise::pow(base, exponent),"),
            ("exact_portable_quotient(exponent, size)};", "exponent * (1.0f / size)};"),
            ("as_type<uint>(portable[f]), 1)", "as_type<uint>(portable[f]), 0)"),
            ("max_total_threads_per_threadgroup(32)", "max_total_threads_per_threadgroup(16)"),
        ] {
            XCTAssertEqual(check.components(separatedBy: rule).count, 2, rule)
            let changed = try shared.runtime.device.makeLibrary(
                source: check.replacingOccurrences(of: rule, with: other), options: Self.options
            )
            let library = try ExactKernelLibrary(
                runtime: shared.runtime, base: [changed] + shared.base, accelerator: shared.accelerator
            )
            XCTAssertTrue(library.usesPortableMaths, other)
            XCTAssertFalse(library.usesAccelerators, other)
            // Two kernels with maths functions and one without.
            for name in ["vocello_exact_snake_table", "vocello_exact_swiglu", "vocello_exact_product"] {
                XCTAssertNoThrow(try library.pipeline(name, name.hasSuffix("product") ? [.flag(0, false), .flag(1, true)] : [], threads: nil))
            }
        }
        // So does a check that the GPU does not finish in time. See the test of the accelerators.
        let runtime = try TestMetal4Runtime.make()
        XCTAssertTrue(try (0 ..< 3).contains { _ in
            try ExactKernelLibrary(runtime: runtime, base: shared.base, accelerator: [], mathsTimeoutMS: 0).usesPortableMaths
        })
        XCTAssertNoThrow(try runtime.requireIdle())
        // A library without the check is a broken product.
        XCTAssertThrowsError(try ExactKernelLibrary(runtime: shared.runtime, base: shared.accelerator, accelerator: []))
    }

    /// Where both kinds of functions give the same bits, a kernel that lost the portable ones passes every other test.
    @MainActor
    func testKernelsRunThePortableMathsFunctions() throws {
        let shared = try shared()
        let switched = shared.base.flatMap { library in
            library.functionNames.filter { name in
                library.makeFunction(name: name)?.functionConstantsDictionary.values.contains { $0.index == 1_000 } ?? false
            }
        }
        let expected = [
            "rope_bfloat16", "rope_float32",
            "block_softmax_float32", "looped_softmax_float32", "fft_mem_1024_float_float2", "generate_bluestein_twiddles",
            "sdpa_vector_bfloat16_t_128_128", "sdpa_vector_float_64_64", "sdpa_vector_2pass_1_bfloat16_t_128_128",
            "sdpa_vector_2pass_2_bfloat16_t_128",
        ] + [
            "activate", "attention_bfloat16", "attention_float32", "convolve", "convolve_shared", "gelu", "inverse_frequencies",
            "log_mel", "pad", "recur", "rotary_table", "rotary_table_float", "sample", "silu", "snake_table", "swiglu",
            "swiglu_float", "upsample", "upsample_shared",
        ].map { "vocello_exact_\($0)" }
        XCTAssertEqual(switched.filter { !$0.hasPrefix("separate_") }.sorted(), expected.sorted())

        // The engine sets the switch: a changed portable function shows, and only where the engine asks for these.
        var seen: Set<URL> = []
        let rule = "exponent == 1.0f ? base : exact_portable_exp2"
        let source = try Self.source(Self.kernels("Base").appendingPathComponent("ExactLayers.metal"), &seen)
        XCTAssertEqual(source.components(separatedBy: rule).count, 2)
        let changed = try shared.runtime.device.makeLibrary(
            source: source.replacingOccurrences(of: rule, with: "exponent == 1.0f ? base : 2.0f * exact_portable_exp2"),
            options: Self.options
        )
        func frequencies(gpuMaths: Bool, _ base: [any MTLLibrary]) throws -> [Float] {
            let runtime = shared.runtime
            runtime.allowsGPUMaths = gpuMaths
            defer { runtime.allowsGPUMaths = true }
            let library = try ExactKernelLibrary(runtime: runtime, base: base, accelerator: [])
            let output = try runtime.makeSharedBuffer(byteCount: 64 * 4), parameters = try ExactParameters(runtime)
            let dispatch = try ExactDispatch(
                library.pipeline("vocello_exact_inverse_frequencies"),
                [(1, try parameters.add(Float(1_000_000))), (2, try parameters.add(UInt32(64)))], threads: (64, 1, 1), per: (64, 1, 1)
            )
            try runtime.submitAndWait(temporaryBuffers: [output, parameters.buffer]) { encoder, table in
                dispatch.encode(encoder, table, [output.gpuAddress])
            }
            return output.read(64)
        }
        let reference = try frequencies(gpuMaths: false, shared.base)
        XCTAssertEqual(reference.first, 1)
        XCTAssertEqual(try frequencies(gpuMaths: false, [changed] + shared.base), reference.map { $0 / 2 })
        if try !library(accelerator: false).usesPortableMaths {
            XCTAssertEqual(try frequencies(gpuMaths: true, [changed] + shared.base), reference)
        }
    }

    // MARK: - Fast math

    /// The kernels that MLX ships with fast math, as MLX has them or in the strict math of the engine, so that they write
    /// FP32. They read FP32 too, or with `reading16` the BF16 that the engine gives them. BF16 results would hide nearly
    /// every other order. The names stay those of the engine.
    @MainActor
    private func fastKernels(of321 original: Bool, reading16: Bool = false, changing: (String) -> String = { $0 }) throws -> ExactKernelLibrary {
        let shared = try shared(), root = Self.kernels("Base")
        let files = original
            ? ["rms_norm.metal", "layer_norm.metal", "rope.metal", "sdpa_vector.h"]
            : ["ExactNorm.metal", "ExactLayerNorm.metal", "ExactRotary.metal", "ExactVectorAttention.metal"]
        let extra = try files.enumerated().map { number, file in
            var seen: Set<URL> = []
            var text = "#include \"\(original ? "../Upstream/" : "")\(file)\"\n"
            if original { text = "#pragma METAL fp math_mode(fast)\n#include <metal_stdlib>\n#include \"../Upstream/utils.h\"\n" + text }
            if number == 3 {
                let type = reading16 ? "bfloat16_t" : "float"
                if original || !reading16 {
                    text += """
                    instantiate_kernel("sdpa_vector_\(type)_128_128", sdpa_vector, \(type), 128, 128)
                    instantiate_kernel("sdpa_vector_2pass_1_\(type)_128_128", sdpa_vector_2pass_1, \(type), 128, 128)
                    instantiate_kernel("sdpa_vector_2pass_2_\(type)_128", sdpa_vector_2pass_2, \(type), 128)

                    """
                }
                if original { text += "instantiate_kernel(\"sdpa_vector_float_64_64\", sdpa_vector, float, 64, 64)\n" }
            }
            var changes = [
                // The engine only turns forward, so it has no switch for that.
                ("constant bool forward [[function_constant(1)]];", "constant bool forward = true;"),
            ]
            if reading16 {
                changes += [
                    ("device T* out", "device float* out"), ("const device T* partials", "const device float* partials"),
                    ("static_cast<T>(o[i])", "o[i]"), ("static_cast<T>(rx", "(rx"),
                    ("w[w_stride * i] * static_cast<T>(thread_x[i] * local_inv_mean[0])", "thread_x[i] * local_inv_mean[0]"),
                ]
            } else {
                changes += [("instantiate_rms(float32, float)", ""), ("instantiate_rms(bfloat16, bfloat16_t)", "instantiate_rms(bfloat16, float)")]
            }
            let source = try changes.reduce(Self.expand(text, in: root, &seen)) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
            return try shared.runtime.device.makeLibrary(source: changing(source), options: Self.options)
        }
        return try ExactKernelLibrary(runtime: shared.runtime, base: extra + shared.base, accelerator: [])
    }

    /// Fast math leaves the order of a sum to each compiler, so the engine has these kernels in strict math. They must
    /// give the recorded digits on every GPU. The digits come from an M6, where MLX's own kernels are compared too.
    @MainActor
    func testStrictKernelsGiveTheDigitsOfFastMath() throws {
        let shared = try shared(), runtime = shared.runtime
        let isReference = runtime.device.architecture.name == "applegpu_g18g"

        /// The engine's kernels, the same with the portable functions, and MLX's on the GPU of the reference.
        func paths(reading16: Bool) throws -> [ExactKernelLibrary] {
            let strict = try fastKernels(of321: false, reading16: reading16)
            runtime.allowsGPUMaths = false
            defer { runtime.allowsGPUMaths = true }
            let portable = try fastKernels(of321: false, reading16: reading16)
            runtime.allowsGPUMaths = true
            XCTAssertTrue(portable.usesPortableMaths)
            return try [strict, portable] + (isReference ? [fastKernels(of321: true, reading16: reading16)] : [])
        }
        let libraries = [try paths(reading16: false), try paths(reading16: true)]
        var noise = Noise(57), digests: [UInt64] = []

        /// The results of each library for one dispatch, or two that follow each other.
        func results(
            _ libraries: [ExactKernelLibrary], _ given: [any MTLBuffer], mask: (any MTLBuffer)? = nil, outputs: [Int], reading16: Bool,
            _ make: (ExactLayerBuilder) throws -> [ExactDispatch]
        ) throws -> [[[UInt32]]] {
            try libraries.map { library in
                let parameters = try ExactParameters(runtime)
                let layers = ExactLayerBuilder(
                    library: library, parameters: parameters, epsilon: 1e-6, scalar: reading16 ? .bfloat16 : .float32
                )
                let made = try outputs.map { try runtime.makeSharedBuffer(byteCount: $0 * 4) }
                let steps = try make(layers)
                let buffers = given + made + [parameters.buffer] + (mask.map { [$0] } ?? [])
                try runtime.submitAndWait(temporaryBuffers: buffers) { encoder, table in
                    let pass = ExactPass(encoder: encoder, table: table)
                    pass.run(steps[0], (given + made.prefix(steps.count == 2 ? 3 : 1)).map(\.gpuAddress))
                    if steps.count == 2 {
                        pass.barrier()
                        pass.run(steps[1], made.map(\.gpuAddress))
                    }
                }
                return zip(made, outputs).map { $0.read($1) as [UInt32] }
            }
        }
        func buffers(_ inputs: [[Float]], reading16: Bool) throws -> [any MTLBuffer] {
            try inputs.map {
                reading16 ? try runtime.makeSharedBuffer(copying: $0.map(ExactLayerBuilder.bfloat16)) : try runtime.makeSharedBuffer(copying: $0)
            }
        }
        func check(
            _ name: String, _ inputs: [[Float]], outputs: [Int], reading: [Bool] = [false, true], maskedRows: Int? = nil,
            _ make: (ExactLayerBuilder, (any MTLBuffer)?) throws -> [ExactDispatch]
        ) throws {
            for reading16 in reading {
                // As the engine has it: allowed places hold negative zero.
                let mask = try maskedRows.map { rows in
                    try buffers([(0 ..< rows * rows).map { $0 % rows > $0 / rows ? -1e9 : -0.0 }], reading16: reading16)[0]
                }
                let found = try results(
                    libraries[reading16 ? 1 : 0], buffers(inputs, reading16: reading16), mask: mask, outputs: outputs, reading16: reading16
                ) { try make($0, mask) }
                for (path, result) in zip(["portable", "MLX"], found.dropFirst()) {
                    XCTAssertTrue(result == found[0], "\(name), \(reading16 ? "BF16" : "FP32"), \(path)")
                }
                // Results with all digits of FP32. Of eight masked rows the first one sees only itself.
                let last = found[0].last ?? []
                XCTAssertGreaterThan(last.count { $0 & 0xFFFF != 0 }, last.count * 3 / 4, name)
                digests.append(found[0].reduce(0xCBF2_9CE4_8422_2325) { Self.digest($0, $1) })
            }
        }

        for width in [128, 1_024, 2_048] {
            try check("RMS \(width)", [noise.spread(65_536), noise.spread(width)], outputs: [65_536]) { layers, _ in
                [try layers.norm(rows: 65_536 / width, width: width)]
            }
        }
        for width in [512, 1_024] {
            try check(
                "layer norm \(width)", [noise.spread(262_144), noise.spread(width), noise.floats(width, 0.3)], outputs: [262_144],
                reading: [false]
            ) { layers, _ in [try layers.layerNorm(rows: 262_144 / width, width: width, epsilon: 1e-6)] }
        }
        for (dim, base, pairs) in [(64, Float(10_000), false), (64, 10_000, true), (128, 1_000_000, false)] {
            try check("rotary step \(dim), pairs \(pairs)", [noise.spread(4 * 512 * dim)], outputs: [4 * 512 * dim]) { layers, _ in
                [try layers.rotary(heads: 4, dim: dim, rows: 512, first: 3, stride: 512, base: base, pairs: pairs)]
            }
        }
        for (dim, keyHeads, rows, keys, isMasked) in [
            (64, 16, 8, 72, false), (64, 16, 1, 250, false), (64, 16, 8, 8, true),
            (128, 8, 1, 700, false), (128, 8, 8, 31, false), (128, 8, 2, 17, false), (128, 8, 8, 8, true),
        ] {
            for size in [Float(1), 3] {
                let inputs = [
                    noise.floats(16 * rows * dim, size), noise.floats(keyHeads * keys * dim, size), noise.spread(keyHeads * keys * dim),
                ]
                // Only the decoder has 64 values for each head, in FP32.
                try check(
                    "attention \(dim), \(rows) rows, \(keys) keys, mask \(isMasked)", inputs, outputs: [16 * rows * dim],
                    reading: dim == 64 ? [false] : [false, true], maskedRows: isMasked ? rows : nil
                ) { layers, mask in
                    [try layers.vectorAttention(
                        heads: 16, keyHeads: keyHeads, dim: dim, rows: rows, keys: keys, capacity: keys, mask: mask, causal: mask == nil
                    ).product]
                }
            }
        }
        for (keys, blocks) in [(1_100, 32), (2_500, 64)] {
            let inputs = [noise.floats(16 * 128, 2), noise.floats(8 * keys * 128, 2), noise.spread(8 * keys * 128)]
            try check("two passes, \(keys) keys", inputs, outputs: [16 * blocks * 128, 16 * blocks, 16 * blocks, 16 * 128]) { layers, _ in
                let passes = try layers.twoPassAttention(heads: 16, keyHeads: 8, dim: 128, keys: keys, capacity: keys, blocks: blocks)
                return [passes.first, passes.second]
            }
        }
        checkDigests(digests, [
            10_047_742_769_859_464_335, 12_500_814_590_620_268_682, 16_820_815_203_178_642_348, 16_786_419_417_421_681_586,
            8_285_138_977_974_939_648, 449_053_138_759_259_973, 13_539_856_936_861_679_853, 18_367_865_893_869_521_228,
            12_770_850_735_902_920_016, 17_257_289_061_374_226_119, 5_478_585_488_086_073_403, 16_780_943_622_505_115_319,
            14_306_027_393_803_253_726, 6_181_120_318_232_149_939, 16_996_507_999_921_531_833, 6_322_490_563_673_744_173,
            1_859_823_929_818_181_388, 4_174_727_801_219_033_715, 18_352_362_443_947_663_249, 236_576_162_090_804_531,
            13_822_337_519_646_112_948, 15_027_296_798_541_781_212, 6_358_147_847_468_309_363, 98_444_332_099_713_808,
            11_751_578_441_780_701_157, 7_461_927_771_426_103_905, 9_896_378_103_849_496_723, 3_341_452_949_307_932_195,
            18_426_293_657_649_413_565, 5_748_112_954_287_104_786, 11_653_833_294_420_282_021, 1_181_148_366_765_518_229,
            13_408_726_431_087_945_385, 2_494_544_947_309_146_437, 16_544_115_838_819_201_589, 12_714_109_571_891_797_855,
            5_033_470_385_195_073_276, 6_819_882_483_723_280_914, 8_808_174_364_413_187_319, 6_595_372_409_803_665_894,
        ], libraries[0][0])

        // The attention divides with the portable quotient where the engine asks for that, and only there.
        let rule = "return a * exact_portable_inverse(b);", keys = 40
        let given = try buffers(
            [noise.floats(16 * 128, 1), noise.floats(8 * keys * 128, 1), noise.floats(8 * keys * 128, 1)], reading16: false
        )
        func attention(portable: Bool, _ changing: @escaping (String) -> String) throws -> [Float] {
            runtime.allowsGPUMaths = !portable
            defer { runtime.allowsGPUMaths = true }
            return try results([fastKernels(of321: false, changing: changing)], given, outputs: [16 * 128], reading16: false) {
                [try $0.vectorAttention(heads: 16, keyHeads: 8, dim: 128, rows: 1, keys: keys, capacity: keys, mask: nil).product]
            }[0][0].map(Float.init(bitPattern:))
        }
        func doubled(_ source: String) -> String { source.replacingOccurrences(of: rule, with: "return 2.0f * a * exact_portable_inverse(b);") }
        let reference = try attention(portable: true) { $0 }
        XCTAssertEqual(try attention(portable: true, doubled), reference.map { $0 * 2 })
        if !libraries[0][0].usesPortableMaths { XCTAssertEqual(try attention(portable: false, doubled), reference) }

        // Another width would divide differently on another GPU.
        let layers = ExactLayerBuilder(library: libraries[0][0], parameters: try ExactParameters(runtime), epsilon: 1e-6)
        XCTAssertThrowsError(try layers.norm(rows: 1, width: 96))
        XCTAssertThrowsError(try layers.layerNorm(rows: 1, width: 768, epsilon: 1e-6))
        XCTAssertThrowsError(try layers.rotary(heads: 4, dim: 96, rows: 1, first: 0, stride: 1, base: 10_000))

        // No kernel that calculates may go back to fast math.
        for file in try FileManager.default.contentsOfDirectory(at: Self.kernels("Base"), includingPropertiesForKeys: nil)
        where file.pathExtension == "metal" && file.lastPathComponent != "ExactSearch.metal" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for other in ["math_mode(fast)", "Upstream/sdpa_vector.h", "Upstream/layer_norm.metal", "Upstream/rope.metal"] {
                XCTAssertFalse(text.contains(other), "\(file.lastPathComponent): \(other)")
            }
        }
    }

    @MainActor
    func testQuantizedProductsAreTheSameWithoutAccelerators() throws {
        let both = [try library(accelerator: true), try library(accelerator: false)]
        var noise = Noise(51)
        for (bits, rows, inputs, outputs) in [
            // MLX has smaller tiles for few rows.
            (4, 150, 2_048, 6_144), (8, 270, 2_048, 2_048), (8, 130, 6_144, 2_048), (4, 20, 512, 16_384), (8, 32, 512, 16_384),
        ] {
            XCTAssertEqual(
                try Rules.product(rows: rows, inputs: inputs, outputs: outputs), .accelerated(rowBlock: rows > 32 ? 64 : 32)
            )
            let codes = (0 ..< outputs * inputs * bits / 32).map { _ in noise.next() }
            let (scales, biases, x) = (
                noise.halves(outputs * inputs / 64), noise.halves(outputs * inputs / 64), noise.halves(rows * inputs)
            )
            let results = try both.map {
                try multiply(
                    $0, bits: bits, rows: rows, inputs: inputs, outputs: outputs, codes: codes, scales: scales, biases: biases, x: x
                )
            }
            XCTAssertTrue(results[0] == results[1], "\(bits) bits, \(rows)x\(inputs)x\(outputs)")
            XCTAssertGreaterThan(Set(results[0]).count, 1_000)
        }
    }

    /// The order in which the ordinary kernels add, on the CPU. A factor loses its low 13 bits. Of every 16 inputs
    /// four sums join the sum so far, each of two neighbours and the two that lie eight further.
    private static func sum(_ a: [Float], _ b: [Float], part: Int) -> Float {
        // Nothing is lost here, because the factors have eleven digits.
        let products = zip(a, b).map { Float(bitPattern: $0.bitPattern & 0xFFFF_E000) * Float(bitPattern: $1.bitPattern & 0xFFFF_E000) }
            + [Float](repeating: 0, count: 15)
        var total: Float = 0
        for first in stride(from: 0, to: a.count, by: part) {
            var sum: Float = 0
            for k in stride(from: first, to: min(first + part, a.count), by: 16) {
                for q in stride(from: k, to: k + 8, by: 2) {
                    sum += (products[q] + products[q + 1]) + (products[q + 8] + products[q + 9])
                }
            }
            total += sum
        }
        return total
    }

    @MainActor
    func testDenseProductsAreTheSameWithoutAccelerators() throws {
        let paths = try everyPath()
        var noise = Noise(52), seen: Set<String> = []
        for (rows, inputs, outputs, biased, transposed) in [
            (100, 1_024, 4_096, true, true), (800, 1_152, 96, false, true), (300, 513, 128, false, false),
            // These add up two, three and six parts.
            (37, 1_152, 96, true, true), (70, 4_096, 1_024, true, true), (200, 513, 128, false, false), (264, 24_576, 768, false, true),
        ] {
            let x = noise.spread(rows * inputs), weight = noise.spread(outputs * inputs), bias = noise.spread(outputs)
            let results = try paths.map {
                try multiply(
                    $0, rows: rows, inputs: inputs, outputs: outputs, x: x, weight: weight, bias: biased ? bias : nil,
                    transposed: transposed
                ).map(\.bitPattern)
            }
            let choice = try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs), part = choice.parts(of: inputs).size
            seen.insert("\(choice)")
            XCTAssertTrue(results.allSatisfy { $0 == results[0] }, "\(choice) \(rows)x\(inputs)x\(outputs)")
            for row in [0, rows / 2, rows - 1] {
                for output in stride(from: row % 7, to: outputs, by: 13) {
                    let sum = Self.sum(
                        Array(x[row * inputs ..< (row + 1) * inputs]),
                        (0 ..< inputs).map { weight[transposed ? output * inputs + $0 : $0 * outputs + output] }, part: part
                    )
                    let expected = biased ? sum + bias[output] : sum
                    XCTAssertEqual(results[0][row * outputs + output], expected.bitPattern, "\(choice), row \(row), output \(output)")
                }
            }
        }
        XCTAssertEqual(seen.count, 5, "\(seen)")
    }

    /// 3.2.1 gave its accelerators a mask in the Talker and the speech decoder. A causal attention gives the
    /// same values without one, and so does the one in ordinary arithmetic.
    @MainActor
    func testBlockAttentionIsTheSameWithoutAcceleratorsOrMask() throws {
        let fast = try library(accelerator: true), plain = try library(accelerator: false), runtime = fast.runtime
        var noise = Noise(53)
        for (scalar, dim, heads, keyHeads, rows, keys) in [
            (ExactScalar.bfloat16, 128, 16, 8, 9, 9), (.bfloat16, 128, 16, 8, 200, 200), (.bfloat16, 128, 4, 2, 64, 290),
            (.float32, 64, 16, 16, 32, 100), (.float32, 64, 16, 16, 100, 100), (.float32, 64, 8, 8, 700, 700),
        ] {
            let capacity = keys + 7, isHalf = scalar == .bfloat16
            func buffer(_ values: [Float]) throws -> any MTLBuffer {
                isHalf ? try runtime.makeSharedBuffer(copying: values.map(ExactLayerBuilder.bfloat16)) : try runtime.makeSharedBuffer(copying: values)
            }
            let inputs = try [
                noise.floats(heads * rows * dim, 1), noise.floats(keyHeads * capacity * dim, 1), noise.spread(keyHeads * capacity * dim),
            ].map(buffer)
            let mask = try buffer((0 ..< rows * keys).map { $0 % keys > $0 / keys + keys - rows ? -1e9 : -0.0 })
            func attend(_ library: ExactKernelLibrary, masked: Bool = false) throws -> [UInt16] {
                let parameters = try ExactParameters(runtime)
                let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: 0, scalar: scalar)
                var attention = try layers.blockAttention(
                    heads: heads, keyHeads: keyHeads, dim: dim, rows: rows, keys: keys, capacity: capacity
                )
                if masked {
                    let name = scalar.blockName
                    attention = try ExactDispatch(
                        library.pipeline("steel_attention_\(name)_bq64_bk32_bd\(dim)_wm4_wn1_mask\(name)", [
                            .flag(200, rows.isMultiple(of: 64)), .flag(201, keys.isMultiple(of: 32)),
                            .flag(300, true), .flag(301, false), .flag(302, false),
                        ], threads: nil),
                        attention.parameters + [(5, try parameters.add([Int64(0), 0, Int64(keys)])), (6, mask.gpuAddress)],
                        groups: ((rows + 63) / 64, heads, 1), per: (32, 4, 1)
                    )
                }
                let count = rows * heads * dim * (isHalf ? 1 : 2), output = try runtime.makeSharedBuffer(byteCount: count * 2)
                try runtime.submitAndWait(temporaryBuffers: inputs + [mask, output, parameters.buffer]) { encoder, table in
                    attention.encode(encoder, table, (inputs + [output]).map(\.gpuAddress))
                }
                return output.read(count)
            }
            let masked = try attend(fast, masked: true), name = "\(scalar), \(rows) rows, \(keys) keys"
            XCTAssertGreaterThan(Set(masked).count, 1_000, name)
            XCTAssertTrue(masked == (try attend(fast)), name)
            XCTAssertTrue(masked == (try attend(plain)), name)
        }
    }

    // MARK: - Speech decoder

    /// Small whole numbers, which even the accelerator's shortened factors hold exactly.
    private static func whole(_ index: Int) -> Float { Float((index &* 7 &+ index / 64 &* 3) % 13 - 6) }

    @MainActor
    private func run(
        _ library: ExactKernelLibrary, _ inputs: [[Float]], outputs count: Int, spare: [any MTLBuffer] = [],
        _ body: (ExactPass, ExactLayerBuilder, [UInt64], UInt64) throws -> Void
    ) throws -> [Float] {
        let runtime = library.runtime
        let buffers = try inputs.map { try runtime.makeSharedBuffer(copying: $0) }
        let output = try runtime.makeSharedBuffer(byteCount: count * 4)
        let parameters = try ExactParameters(runtime)
        try runtime.submitAndWait(temporaryBuffers: buffers + spare + [output, parameters.buffer]) { encoder, table in
            try body(
                ExactPass(encoder: encoder, table: table),
                ExactLayerBuilder(library: library, parameters: parameters, epsilon: 1e-5, scalar: .float32),
                buffers.map(\.gpuAddress), output.gpuAddress
            )
        }
        return unsafe Array(UnsafeBufferPointer(start: output.contents().assumingMemoryBound(to: Float.self), count: count))
    }

    /// The FP32 result of a product, by default in the order of most weights.
    @MainActor
    private func multiply(
        _ library: ExactKernelLibrary, rows: Int, inputs: Int, outputs: Int, x: [Float], weight: [Float], bias: [Float]?,
        transposed: Bool = true
    ) throws -> [Float] {
        let choice = try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs)
        let parts = [Float](repeating: .nan, count: rows * outputs * choice.parts(of: inputs).count)
        return try run(library, [x, weight, bias ?? [.nan], parts], outputs: rows * outputs) { pass, layers, arrays, out in
            let product = try ExactDenseProduct(
                library, layers.parameters, choice, rows: rows, inputs: inputs, outputs: outputs, biased: bias != nil,
                transposed: transposed
            )
            XCTAssertLessThanOrEqual(product.partBytes, parts.count * 4)
            product.encode(
                pass, x: arrays[0], weight: arrays[1], bias: bias == nil ? nil : arrays[2], out: out, parts: arrays[3]
            )
        }
    }

    @MainActor
    func testDecoderProductsComputeTheProduct() throws {
        for library in try everyPath() {
            var seen = Set<String>()
            for (rows, inputs, outputs, biased) in [
                (1, 1_024, 512, true), (1, 512, 1_024, false), (3, 512, 1_024, false), (25, 1_024, 512, true),
                (130, 1_024, 4_096, true), (300, 1_152, 96, false), (6, 4_096, 1_024, true), (70, 4_096, 1_024, false),
                // Over 384 rows, and the split that the first upsampling of eight frames takes.
                (800, 1_152, 96, false), (272, 24_576, 768, false),
            ] {
                let gap = inputs > 4_096 ? 97 : 5
                let x = (0 ..< rows * inputs).map { $0 % gap == 0 ? Self.whole($0) : 0 }
                let weight = (0 ..< outputs * inputs).map { Self.whole($0 &* 3) }
                let bias = (0 ..< outputs).map { Self.whole($0 + 1) }
                let actual = try multiply(
                    library, rows: rows, inputs: inputs, outputs: outputs, x: x, weight: weight, bias: biased ? bias : nil
                )
                var wrong = 0
                for row in 0 ..< rows {
                    let columns = (0 ..< inputs).filter { x[row * inputs + $0] != 0 }
                    for output in 0 ..< outputs {
                        var expected = biased ? bias[output] : 0
                        for column in columns { expected += x[row * inputs + column] * weight[output * inputs + column] }
                        if actual[row * outputs + output] != expected { wrong += 1 }
                    }
                }
                let choice = try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs)
                XCTAssertEqual(wrong, 0, "\(choice) \(rows)x\(inputs)x\(outputs), accelerators \(library.usesAccelerators)")
                seen.insert(String("\(choice)".prefix { $0 != "(" }))
            }
            XCTAssertEqual(seen, ["vector", "whole", "split"])
        }
    }

    /// The watermark multiplies the rows of a reading in blocks of 256 with the kernel of the whole
    /// product. These values round, so another kernel or row block would show.
    @MainActor
    func testTiledProductsMatchTheWholeProduct() throws {
        for library in try everyPath() {
            for (rows, inputs, outputs, tile) in [(600, 512, 2_048, 256), (800, 1_152, 96, 256), (1_300, 1_152, 96, 128)] {
                let choice = try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs)
                var noise = Noise(3)
                let x = noise.floats(rows * inputs, 1), weight = noise.floats(outputs * inputs, 0.05)
                let parts = [Float](repeating: .nan, count: rows * outputs * choice.parts(of: inputs).count)
                func multiply(_ tile: Int) throws -> [Float] {
                    try run(library, [x, weight, parts], outputs: rows * outputs) { pass, layers, arrays, out in
                        for first in stride(from: 0, to: rows, by: tile) {
                            let product = try ExactDenseProduct(
                                library, layers.parameters, choice, rows: min(tile, rows - first), inputs: inputs,
                                outputs: outputs, biased: false
                            )
                            XCTAssertLessThanOrEqual(product.partBytes, parts.count * 4)
                            product.encode(
                                pass, x: arrays[0] + UInt64(first * inputs * 4), weight: arrays[1], bias: nil,
                                out: out + UInt64(first * outputs * 4), parts: arrays[2]
                            )
                        }
                    }
                }
                let whole = try multiply(rows)
                XCTAssertTrue(whole.allSatisfy(\.isFinite))
                XCTAssertTrue(whole == (try multiply(tile)), "\(choice) \(rows) rows")
            }
        }
    }

    /// The filter is ordered `[output, tap, input]`, as MLX prepares it.
    @MainActor
    func testConvolutionsReadTheirPast() throws {
        let library = try library(accelerator: false)
        for (rows, inputs, outputs, taps, dilation) in [
            (8, 256, 512, 1, 1), (4, 512, 1_024, 3, 1), (70, 96, 96, 7, 3), (33, 192, 192, 7, 9),
            (8_200, 96, 1, 7, 1), (8_200, 96, 96, 1, 1),
        ] {
            let source = rows + (taps - 1) * dilation
            let x = (0 ..< source * inputs).map { $0 % 7 == 0 ? Self.whole($0) : 0 }
            let filter = (0 ..< outputs * taps * inputs).map { Self.whole($0 &* 5) }
            let actual = try run(library, [x, filter], outputs: rows * outputs) { pass, layers, arrays, out in
                pass.run(
                    try layers.convolution(rows: rows, inputs: inputs, outputs: outputs, taps: taps, dilation: dilation),
                    arrays + [out]
                )
            }
            var wrong = 0
            for row in 0 ..< rows {
                for output in 0 ..< outputs {
                    var expected: Float = 0
                    for tap in 0 ..< taps {
                        let from = (row + tap * dilation) * inputs, weights = (output * taps + tap) * inputs
                        for input in stride(from: (7 - from % 7) % 7, to: inputs, by: 7) {
                            expected += x[from + input] * filter[weights + input]
                        }
                    }
                    if actual[row * outputs + output] != expected { wrong += 1 }
                }
            }
            XCTAssertEqual(wrong, 0, "\(rows) rows, \(inputs) to \(outputs), \(taps) taps, dilation \(dilation)")
        }
    }

    /// The shapes of the watermark: samples as one input, few channels and strides.
    @MainActor
    func testConvolutionsSkipRows() throws {
        let library = try library(accelerator: false)
        for (rows, inputs, outputs, taps, step) in [
            (300, 1, 32, 7, 1), (300, 32, 16, 3, 1), (300, 16, 32, 1, 1), (70, 32, 64, 4, 2), (33, 64, 128, 8, 4),
            (9, 128, 256, 10, 5), (5, 256, 512, 16, 8), (8_200, 64, 32, 3, 1), (100, 64, 32, 3, 1), (300, 32, 1, 7, 1),
            (300, 1, 64, 7, 1), (9_000, 1, 64, 7, 1),
        ] {
            let source = (rows - 1) * step + taps
            let x = (0 ..< source * inputs).map(Self.whole)
            let filter = (0 ..< outputs * taps * inputs).map { Self.whole($0 &* 5) }
            let actual = try run(library, [x, filter], outputs: rows * outputs) { pass, layers, arrays, out in
                pass.run(
                    try layers.convolution(rows: rows, inputs: inputs, outputs: outputs, taps: taps, stride: step), arrays + [out]
                )
            }
            var wrong = 0
            for row in 0 ..< rows {
                let from = row * step * inputs
                for output in 0 ..< outputs {
                    let expected = (0 ..< taps * inputs).reduce(Float(0)) {
                        $0 + x[from + $1] * filter[output * taps * inputs + $1]
                    }
                    if actual[row * outputs + output] != expected { wrong += 1 }
                }
            }
            XCTAssertEqual(wrong, 0, "\(rows) rows, \(inputs) to \(outputs), \(taps) taps, stride \(step)")
        }
    }

    @MainActor
    func testWatermarkStepsFollowTheirFormulas() throws {
        let library = try library(accelerator: false)
        // Zeros stay zeros, and only values that are not positive change.
        let x: [Float] = [2, -1, 0, 0.5, -20, -0.1]
        for (elu, function) in [(UInt32(0), { $0 }), (1, expm1), (2, { exp($0) - 1 })] as [(UInt32, (Float) -> Float)] {
            let padded = try run(library, [x], outputs: 11) { pass, layers, arrays, out in
                pass.run(try ExactDispatch(
                    library.pipeline("vocello_exact_pad"),
                    [(2, try layers.parameters.add([3, UInt32(x.count), elu]))],
                    threads: (11, 1, 1), per: (11, 1, 1)
                ), arrays + [out])
            }
            let values = x.map { $0 > 0 ? $0 : function($0) }
            // Subtracting from exp(x) leaves a multiple of 2^-24. Only expm1 has more digits.
            if elu > 0 {
                let place = padded[3 + x.count - 1] * Float(1 << 24)
                XCTAssertEqual(place == place.rounded(), elu == 2, "\(place)")
            }
            for (actual, expected) in zip(padded, [0, 0, 0] + values + [0, 0]) {
                XCTAssertEqual(actual, expected, accuracy: abs(expected) * 1e-6)
            }
        }

        // Every FP16 value, in the FP32 that the array before it already has.
        let wide = (0 ... UInt16.max).map { Float(Float16(bitPattern: $0)) }.filter { !$0.isNaN }
        let widened = try run(library, [Self.halves(wide)], outputs: wide.count) { pass, layers, arrays, out in
            try pass.order([.vector(from: arrays[0], to: out, count: wide.count)], library, layers.parameters)
        }
        XCTAssertTrue(widened.map(\.bitPattern) == wide.map(\.bitPattern))
    }

    /// FP16 values, two in the place of each FP32 value.
    private static func halves(_ values: [Float]) -> [Float] {
        let bits = values.map { UInt32(Float16($0).bitPattern) } + [0]
        return stride(from: 0, to: values.count, by: 2).map { Float(bitPattern: bits[$0] | bits[$0 + 1] << 16) }
    }

    /// The joined kernel must give the bits of MLX's product and of the gates after it.
    @MainActor
    func testJoinedRecurrenceMatchesItsSeparateSteps() throws {
        let library = try library(accelerator: false), width = 512
        // This GPU may take numbers below 2^-126 for zero in the separate steps. That can still change a sum below
        // 2^-100. The next test is about such numbers.
        func large(_ values: [Float]) -> [Float] { values.map { abs($0) < 0x1p-100 ? 0 : $0 } }
        var noise = Noise(21)
        for size in [Float(0.05), 1, 30] {
            let weight = noise.floats(4 * width * width, size).map { Float(Float16($0)) }
            let before = noise.floats(width, 0.9), projected = noise.floats(4 * width, 2), cell = noise.floats(width, 1.5)
            let made = try recur(library, weight, before, projected, cell)
            let actual = made.row + made.cell.map { $0 / Self.raise }
            let expected = try separateRecur(library, weight, before, projected, cell)
            XCTAssertTrue(large(actual) == large(expected), "weights up to \(size)")
            let tolerance = 1e-6 + Double(size) * 1e-5
            for i in 0 ..< width {
                func share(_ value: Double) -> Double { 1 / (1 + exp(-value)) }
                let gates = (0 ..< 4).map { gate in
                    let row = (gate * width + i) * width
                    return (0 ..< width).reduce(Double(projected[gate * width + i])) {
                        $0 + Double(weight[row + $1]) * Double(before[$1])
                    }
                }
                let next = share(gates[1]) * Double(cell[i]) + share(gates[0]) * tanh(gates[2])
                XCTAssertEqual(Double(actual[width + i]), next, accuracy: tolerance)
                XCTAssertEqual(Double(actual[i]), share(gates[3]) * tanh(next), accuracy: tolerance)
            }
        }
    }

    /// The joined kernel holds its cells and the row for the next step times this number.
    private static let raise: Float = 0x1p64

    /// One row of the joined kernel, and its cell as the kernel holds it.
    @MainActor
    private func recur(
        _ library: ExactKernelLibrary, _ weight: [Float], _ before: [Float], _ projected: [Float], _ cell: [Float]
    ) throws -> (row: [Float], cell: [Float]) {
        let width = before.count
        let inputs = [Self.halves(weight), before.map { $0 * Self.raise }, projected, cell.map { $0 * Self.raise }]
        let made = try run(library, inputs, outputs: 3 * width) { pass, _, arrays, out in
            func part(_ index: Int) -> UInt64 { out + UInt64(index * width * 4) }
            pass.run(
                try ExactDispatch(library.pipeline("vocello_exact_copy"), threads: (width, 1, 1), per: (256, 1, 1)),
                [arrays[3], part(1)]
            )
            pass.barrier()
            pass.run(
                try ExactDispatch(library.pipeline("vocello_exact_recur", threads: nil), groups: (width, 1, 1), per: (32, 1, 1)),
                [arrays[0], arrays[1], arrays[2], part(1), part(0), part(2)]
            )
        }
        let row = Array(made[..<width])
        XCTAssertTrue(Self.bits(made[(2 * width)...]) == Self.bits(row.map { $0 * Self.raise }), "The row for the next step")
        return (row, Array(made[width ..< 2 * width]))
    }

    /// The same row from MLX's product and the gates after it, then its cell.
    @MainActor
    private func separateRecur(
        _ library: ExactKernelLibrary, _ weight: [Float], _ before: [Float], _ projected: [Float], _ cell: [Float]
    ) throws -> [Float] {
        let width = before.count
        let made = try run(library, [weight, before, projected, cell], outputs: 6 * width) { pass, layers, arrays, out in
            func part(_ index: Int) -> UInt64 { out + UInt64(index * width * 4) }
            pass.run(
                try ExactDispatch(library.pipeline("vocello_exact_copy"), threads: (width, 1, 1), per: (256, 1, 1)),
                [arrays[3], part(1)]
            )
            try ExactDenseProduct(
                library, layers.parameters, .vector, rows: 1, inputs: width, outputs: 4 * width, biased: false
            ).encode(pass, x: arrays[1], weight: arrays[0], bias: nil, out: part(2), parts: 0)
            pass.barrier()
            pass.run(
                try ExactDispatch(library.pipeline("separate_gates"), threads: (width, 1, 1), per: (256, 1, 1)),
                [arrays[2], part(2), part(1), part(0)]
            )
        }
        return Array(made[..<(2 * width)])
    }

    /// exp(|x|) and tanh(x) as this GPU gives them.
    @MainActor
    private func functions(_ library: ExactKernelLibrary, _ x: [Float]) throws -> (exp: [Float], tanh: [Float]) {
        let both = try run(library, [x], outputs: 2 * x.count) { pass, _, arrays, out in
            pass.run(
                try ExactDispatch(library.pipeline("separate_functions"), threads: (x.count, 1, 1), per: (256, 1, 1)),
                [arrays[0], out]
            )
        }
        return (Array(both[..<x.count]), Array(both[x.count...]))
    }

    private static func bits(_ values: some Sequence<Float>) -> [UInt32] { values.map(\.bitPattern) }

    /// Some GPUs take numbers below 2^-126 for zero. The M6 of the reference keeps them, as IEEE 754 says and
    /// as the CPU does. The gates often close that far, and then such a number can decide how a sum rounds.
    @MainActor
    func testRecurrenceKeepsNumbersThatSomeGPUsDrop() throws {
        let library = try library(accelerator: false), width = 512
        func gate(_ x: Float, _ exp: Float) -> Float { x < 0 ? 1 / (1 + exp) : 1 - 1 / (1 + exp) }

        // Every input whose gate is below 2^-126. The other gates keep a cell of 20, and its tanh is 1.
        let closing = (Float(-87).bitPattern ..< Float(-89).bitPattern).map(Float.init(bitPattern:)), count = closing.count
        let inputs = stride(from: 0, to: count, by: width).flatMap { first in
            [0, 100, 0].flatMap { [Float](repeating: $0, count: width) } + closing[first ..< first + width]
        }
        let zeros = [Float](repeating: 0, count: 2 * width * width), full = [Float](repeating: 20, count: width)
        let closed = try run(
            library, [zeros, inputs, full.map { $0 * Self.raise }, full], outputs: 2 * count + width
        ) { pass, _, arrays, out in
            let joined = try ExactDispatch(
                library.pipeline("vocello_exact_recur", threads: nil), groups: (width, 1, 1), per: (32, 1, 1)
            )
            let separate = try ExactDispatch(library.pipeline("separate_gates"), threads: (width, 1, 1), per: (256, 1, 1))
            for first in stride(from: 0, to: count, by: width) {
                let input = arrays[1] + UInt64(4 * first * 4)
                pass.run(joined, [
                    arrays[0], arrays[0], input, arrays[2], out + UInt64(first * 4), out + UInt64(2 * count * 4),
                ])
                pass.run(separate, [input, arrays[0], arrays[3], out + UInt64((count + first) * 4)])
                pass.barrier()
            }
        }
        let expected = zip(closing, try functions(library, closing).exp).map(gate)
        XCTAssertEqual(expected.count(where: \.isSubnormal), 181_703)
        XCTAssertTrue(Self.bits(closed[..<count]) == Self.bits(expected))
        // If this GPU keeps such numbers, as the one of the reference does, MLX's own steps have to give them too, here
        // and below.
        let separate = closed[count ..< 2 * count], keeps = separate.contains(where: \.isSubnormal)
        XCTAssertTrue(keeps || library.runtime.device.architecture.name != "applegpu_g18g")
        XCTAssertTrue(!keeps || Self.bits(separate) == Self.bits(expected))

        enum Kind {
            /// Each lane of the kernel starts with two small numbers and then gets large ones.
            case mixed
            /// Every sum stays below 2^-126.
            case smallest
            /// Every second product takes the one before away and leaves what its rounding had lost.
            case cancelling
        }
        var noise = Noise(22), below = 0
        /// A number of any size in this range, or sometimes zero. Below 2^-126 it has fewer digits.
        func small(_ powers: ClosedRange<Int>) -> Float {
            let power = powers.lowerBound + Int(noise.next()) % powers.count
            return noise.next() % 16 == 0 ? 0 : Float(sign: .plus, exponent: power, significand: noise.floats(1, 2)[0])
        }
        // Few digits in the weights bring many products to the middle between two FP32 numbers.
        for (kind, digits) in [
            (Kind.mixed, Float(8)), (.mixed, 2_048), (.smallest, 8), (.smallest, 2_048), (.cancelling, 2_048),
        ] {
            var weight = noise.floats(4 * width * width, digits).enumerated().map { index, value in
                Float(Float16(value.rounded() / digits * (kind == .cancelling ? 1_024 : index % 3 == 0 ? 0x1p-13 : 1)))
            }
            var before = (0 ..< width).map { column in
                switch kind {
                case .mixed: column % 4 < 2 ? small(-149 ... -1) : noise.floats(1, 1)[0]
                case .smallest: small(-149 ... -136)
                case .cancelling: small(-115 ... -109)
                }
            }
            if kind == .cancelling {
                for column in stride(from: 1, to: width, by: 2) { before[column] = before[column - 1] }
                for index in stride(from: 1, to: weight.count, by: 2) { weight[index] = -weight[index - 1] }
            }
            // Gates from open to closed, with many near the limit. Small sums pass through open ones.
            let projected = (0 ..< 4 * width).map { index -> Float in
                switch (index / width, noise.next() % 4) {
                case (2, _): kind == .mixed ? noise.floats(1, 2)[0] : 0
                case (0, _) where kind != .mixed, (3, _) where kind != .mixed: 100
                case (_, 0): noise.floats(1, 100)[0]
                case (_, 1): 0
                default: noise.floats(1, 2, around: -88)[0]
                }
            }
            let cell = (0 ..< width).map { $0 % 2 == 0 ? 0 : small(-149 ... -1) }

            let sums = (0 ..< 4 * width).map { row -> Float in
                var lanes = [Float](repeating: 0, count: 32)
                for column in 0 ..< width {
                    lanes[column / 4 % 32].addProduct(weight[row * width + column], before[column])
                }
                for half in [16, 8, 4, 2, 1] {
                    for lane in 0 ..< half { lanes[lane] += lanes[lane + half] }
                }
                return lanes[0]
            }
            func tanh(_ x: [Float], _ made: [Float]) -> [Float] {
                zip(x, made).map { abs($0) < .leastNormalMagnitude ? $0 : $1 }
            }
            let x = zip(projected, sums).map { $0 + $1 }, made = try functions(library, x)
            let gates = zip(x, made.exp).map(gate), values = tanh(x, made.tanh)
            let next = (0 ..< width).map { unit -> Float in
                let kept = gates[width + unit] * cell[unit], added = gates[unit] * values[2 * width + unit]
                return kept + added
            }
            let row = zip(gates[(3 * width)...], tanh(next, try functions(library, next).tanh)).map { $0 * $1 }

            let actual = try recur(library, weight, before, projected, cell)
            XCTAssertTrue(Self.bits(actual.row) == Self.bits(row), "\(kind), \(digits) digits")
            XCTAssertTrue(Self.bits(actual.cell) == Self.bits(next.map { $0 * Self.raise }), "\(kind), \(digits) digits")
            if keeps {
                let separate = try separateRecur(library, weight, before, projected, cell)
                XCTAssertTrue(Self.bits(separate) == Self.bits(row + next), "MLX's steps, \(kind), \(digits) digits")
            }
            below += (sums + row + next).count(where: \.isSubnormal)
        }
        XCTAssertGreaterThan(below, 4_000)
    }

    /// The product's watermark is a separate implementation of the same network, in
    /// FP16 and FP32. Agreement within its error covers layouts, padding and windows.
    /// The recorded 3.2.1 requests, which are private, are the evidence of parity.
    @MainActor
    func testWatermarkFollowsTheProductEngine() async throws {
        for library in try everyPath() {
            checkDigests([try await checkWatermarkFollowsTheProductEngine(library)], [11_577_016_217_784_719_554], library)
        }
    }

    /// Returns a digest of the results.
    @MainActor
    private func checkWatermarkFollowsTheProductEngine(_ library: ExactKernelLibrary) async throws -> UInt64 {
        let url = try AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(latentTaps: 7, start: 2)
        defer { try? FileManager.default.removeItem(at: url) }
        let exact = try ExactAudioSeal(weightsURL: url, library: library)
        let product = try Metal4AudioSealGenerator(weightsURL: url, runtime: library.runtime)
        XCTAssertEqual(try exact.mark([]), [])
        var digest: UInt64 = 0xCBF2_9CE4_8422_2325
        // Short windows that split more upsamplings, a full one, then five windows. The last
        // reading has 257 frames, which leaves the recurrent layers a block of one row, a
        // last window of nine frames and a partial frame.
        var noise = Noise(35)
        for count in [1, 3_217, 25_600, 82_225] {
            let pcm = noise.floats(count, 0.3)
            let marked = try exact.mark(pcm)
            XCTAssertEqual(marked.count, count)
            XCTAssertTrue(marked == (try exact.mark(pcm)), "Two passes differ")
            digest = Self.digest(digest, marked.map(\.bitPattern))
            let other = try product.watermark(pcm: pcm)
            let peak = zip(other, pcm).map { abs($0 - $1) }.max() ?? 0
            XCTAssertGreaterThan(peak, 1e-4)
            let error = zip(marked, other).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThan(error, peak * 0.01, "\(count) samples")
        }
        // A cancelled reading leaves nothing behind.
        let pcm = noise.floats(3_217, 0.3), marked = try exact.mark(pcm)
        let cancelled = Task { try exact.mark(pcm) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled watermark finished")
        } catch is CancellationError {}
        XCTAssertTrue(marked == (try exact.mark(pcm)))
        // It sleeps between two readings and wakes by itself.
        let awake = library.runtime.attachedResidencySetCount
        for _ in 0 ..< 2 {
            exact.hibernate()
            exact.hibernate()
            XCTAssertTrue(exact.isHibernated)
            XCTAssertEqual(library.runtime.attachedResidencySetCount, awake - 1)
            XCTAssertTrue(marked == (try exact.watermark(pcm: pcm)))
            XCTAssertFalse(exact.isHibernated)
            XCTAssertEqual(library.runtime.attachedResidencySetCount, awake)
        }
        XCTAssertThrowsError(try exact.watermark(pcm: pcm + [.nan]))
        return digest
    }

    /// Another layer, another type or an odd address is refused at once, in both halves of the network.
    @MainActor
    func testWatermarkRefusesOtherFiles() throws {
        let library = try library(accelerator: false), layer = "conv.conv.inner_conv"
        let files = try [
            ("the shipped layers", AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(latentTaps: 7)),
            ("a short filter", AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(latentTaps: 3)),
            ("a narrow decoder", AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(
                latentTaps: 7, corruptShapeFor: "decoder.model.0.\(layer).weight"
            )),
            ("BF16", AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(
                latentTaps: 7, overrideDtypeFor: ("decoder.model.15.\(layer).weight", "BF16")
            )),
            ("odd addresses", AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(latentTaps: 7, start: 1)),
        ]
        defer { for (_, url) in files { try? FileManager.default.removeItem(at: url) } }
        for (index, (name, url)) in files.enumerated() {
            let make = { try ExactAudioSeal(weightsURL: url, library: library) }
            if index == 0 { XCTAssertNoThrow(try make(), name) } else { XCTAssertThrowsError(try make(), name) }
        }
    }

    // MARK: - Voice analysis

    /// A part must read its own rows and round as the whole does. MLX's kernels for few
    /// and for many rows agree on these shapes, so this does not show which one ran.
    @MainActor
    func testPartsOfAConvolutionMatchTheWhole() throws {
        let library = try library(accelerator: false)
        for (rows, inputs, outputs, taps, step) in [(8_400, 64, 32, 3, 1), (8_400, 32, 64, 1, 1), (8_400, 128, 256, 10, 5)] {
            var noise = Noise(8)
            let x = noise.floats(((rows - 1) * step + taps) * inputs, 1), filter = noise.floats(outputs * taps * inputs, 0.1)
            func convolve(_ part: Int) throws -> [Float] {
                try run(library, [x, filter], outputs: rows * outputs) { pass, layers, arrays, out in
                    for first in stride(from: 0, to: rows, by: part) {
                        pass.run(try layers.convolution(
                            rows: min(part, rows - first), inputs: inputs, outputs: outputs, taps: taps, stride: step, whole: rows
                        ), [arrays[0].floats(first * step * inputs), arrays[1], out.floats(first * outputs)])
                    }
                }
            }
            let whole = try convolve(rows)
            XCTAssertTrue(whole.contains { $0 != 0 } && whole.allSatisfy(\.isFinite))
            XCTAssertTrue(whole == (try convolve(1_920)), "\(inputs) to \(outputs), \(taps) taps")
        }
    }

    @MainActor
    func testVoiceAnalysisSumsFollowTheirFormulas() throws {
        for library in try everyPath() { try checkVoiceAnalysisSums(library) }
    }

    @MainActor
    private func checkVoiceAnalysisSums(_ library: ExactKernelLibrary) throws {
        let spare = try library.runtime.makeSharedBuffer(byteCount: 32 * 1_536 * 4)
        // Few rows have a kernel of their own. Then one pass over the rows of a column, then two.
        for (rows, width) in [(5, 1_536), (31, 512), (32, 512), (65, 512), (256, 1_536), (257, 512), (1_300, 1_536)] {
            let x = (0 ..< rows * width).map(Self.whole)
            let actual = try run(library, [x], outputs: width, spare: [spare]) { pass, layers, arrays, out in
                try Steps(pass: pass, layers: layers, parts: spare).means(of: arrays[0], to: out, rows, width)
            }
            let expected = (0 ..< width).map { column in
                stride(from: column, to: x.count, by: width).reduce(Float(0)) { $0 + x[$1] } * Float(1 / Double(rows))
            }
            XCTAssertEqual(actual, expected, "\(rows) by \(width)")
        }
        // One thread adds a narrow row from its first value to its last.
        for (rows, width) in [(4, 64), (1_536, 5), (1_537, 8), (1_536, 37), (2_049, 64)] {
            var noise = Noise(UInt64(width))
            let x = noise.floats(rows * width, 1)
            let actual = try run(library, [x], outputs: rows) { pass, layers, arrays, out in
                pass.run(try layers.rowSums(rows: rows, width: width), arrays + [out])
            }
            XCTAssertTrue(
                actual == (0 ..< rows).map { row in x[row * width ..< (row + 1) * width].reduce(0, +) }, "\(rows) by \(width)"
            )
        }
        // The width decides how many threads share a wider row.
        for (rows, width) in [(4, 512), (1_536, 65), (2_048, 256), (1_536, 700), (1_537, 1_271), (1_536, 5_000)] {
            let x = (0 ..< rows * width).map(Self.whole)
            let actual = try run(library, [x], outputs: rows) { pass, layers, arrays, out in
                pass.run(try layers.rowSums(rows: rows, width: width), arrays + [out])
            }
            XCTAssertEqual(actual, (0 ..< rows).map { row in x[row * width ..< (row + 1) * width].reduce(0, +) }, "\(rows) by \(width)")
        }
        // One block up to 4,096 values, then a loop.
        for width in [65, 1_271, 4_096, 4_097, 5_622] {
            var noise = Noise(UInt64(width))
            let x = noise.floats(3 * width, 4)
            let actual = try run(library, [x], outputs: x.count) { pass, layers, arrays, out in
                pass.run(try layers.softmax(rows: 3, width: width), arrays + [out])
            }
            for row in 0 ..< 3 {
                let powers = x[row * width ..< (row + 1) * width].map { exp(Double($0)) }, total = powers.reduce(0, +)
                let error = zip(actual[(row * width)...], powers).map { abs(Double($0) * total / $1 - 1) }.max() ?? 1
                XCTAssertLessThan(error, 1e-5, "\(width) values")
            }
        }
        // The first of several equal values wins, wherever they are.
        var x = [Float](repeating: 3, count: 4 * 2_048)
        for (row, places) in [[2_047], [5, 6, 1_900], [0, 2_047], [513, 1_025]].enumerated() {
            for place in places { x[row * 2_048 + place] = -2 }
        }
        let places = try run(library, [x], outputs: 4) { pass, layers, arrays, out in
            pass.run(try layers.smallest(rows: 4, width: 2_048), arrays + [out])
        }
        XCTAssertEqual(places.map(\.bitPattern), [2_047, 5, 0, 513])

        // The mel filters are stored by input. A short sample splits them in three parts.
        for (rows, parts) in [(256, 3), (300, 1), (600, 1)] {
            let (inputs, outputs) = (513, 128)
            XCTAssertEqual(try Rules.denseProduct(rows: rows, inputs: inputs, outputs: outputs).parts(of: inputs).count, parts)
            let x = (0 ..< rows * inputs).map(Self.whole), weight = (0 ..< inputs * outputs).map { Self.whole($0 &* 3) }
            let actual = try multiply(
                library, rows: rows, inputs: inputs, outputs: outputs, x: x, weight: weight, bias: nil, transposed: false
            )
            var wrong = 0
            for row in 0 ..< rows {
                for output in 0 ..< outputs {
                    let expected = (0 ..< inputs).reduce(Float(0)) { $0 + x[row * inputs + $1] * weight[$1 * outputs + output] }
                    if actual[row * outputs + output] != expected { wrong += 1 }
                }
            }
            XCTAssertEqual(wrong, 0, "\(rows) rows")
        }
    }

    /// The product's encoder is a separate implementation of the same network. Agreement
    /// within its error covers layouts, padding and order. The recorded 3.2.1 requests,
    /// which are private, are the evidence of parity.
    @MainActor
    func testSpeakerEncoderFollowsTheProductEngine() async throws {
        for library in try everyPath() {
            checkDigests(try await checkSpeakerEncoderFollowsTheProductEngine(library), [
                15_651_584_788_425_936_565, 15_379_273_744_348_471_709, 7_938_424_638_562_313_754,
            ], library)
        }
    }

    /// The weights are read as BF16, so a file with another type of the same size must be refused.
    @MainActor
    func testSpeakerEncoderRefusesWeightsOfAnotherType() throws {
        let library = try library(accelerator: false)
        let url = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 2_048, hiddenChannels: 512, seChannels: 128, attnChannels: 128, torchLayout: false
        )
        defer { try? FileManager.default.removeItem(at: url) }
        var file = try Data(contentsOf: url)
        file.replaceSubrange(try XCTUnwrap(file.range(of: Data("\"BF16\"".utf8))), with: Data("\"F16\" ".utf8))
        try file.write(to: url)
        let weights = try MappedSafetensors(url: url, device: library.runtime.device)
        XCTAssertThrowsError(try ExactSpeakerEncoder(weights: weights, library: library)) { error in
            guard case Metal4Error.invalidSafetensors = error else { return XCTFail("\(error)") }
        }
    }

    /// Returns a digest of the results for each list of lengths.
    @MainActor
    private func checkSpeakerEncoderFollowsTheProductEngine(_ library: ExactKernelLibrary) async throws -> [UInt64] {
        let url = try SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
            encDim: 2_048, hiddenChannels: 512, seChannels: 128, attnChannels: 128, torchLayout: false
        )
        defer { try? FileManager.default.removeItem(at: url) }
        let weights = try MappedSafetensors(url: url, device: library.runtime.device)
        let exact = try ExactSpeakerEncoder(weights: weights, library: library)
        let product = try Metal4SpeakerEncoder(mapped: weights, runtime: library.runtime)
        var noise = Noise(12)
        // 65 rows, more than one tile of the pooling, and the other softmax. Then the shortest sample, 31 and
        // 64 rows, which have other sums, and more than a minute. Last 8,203 rows, which take larger tiles.
        let digests = try [
            [16_640, 70_000, 200_001, 1_100_000], [1_280, 8_100, 16_639, 1_464_000], [2_100_000],
        ].map { counts in
            var digest: UInt64 = 0xCBF2_9CE4_8422_2325
            for count in counts {
                let pcm = noise.floats(count, 0.4)
                let vector = try exact.embed(pcm)
                XCTAssertEqual(vector.count, ExactSpeakerEncoder.width)
                XCTAssertTrue(vector == (try exact.embed(pcm)), "Two passes differ")
                digest = Self.digest(digest, vector.map(\.bitPattern))
                let other = try product.extractEmbedding(monoPCM: pcm)
                let peak = other.map(abs).max() ?? 0
                XCTAssertGreaterThan(peak, 1e-3)
                let error = zip(vector, other).map { abs($0 - $1) }.max() ?? .infinity
                XCTAssertLessThan(error, peak * 1e-3, "\(count) samples")
            }
            return digest
        }
        for refused in [noise.floats(1_279, 0.4), noise.floats(16_640, 0.4) + [.nan], [Float](repeating: 0, count: 2_880_001)] {
            XCTAssertThrowsError(try exact.embed(refused))
        }
        let pcm = noise.floats(16_640, 0.4)
        let cancelled = Task { try exact.embed(pcm) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled analysis finished")
        } catch is CancellationError {}
        return digests
    }

    /// Weights in the shapes of the real encoder.
    static func writeSyntheticEncoder() throws -> URL {
        var weights = SyntheticWeights("encoder.", block: 1_024 * 512 * 16, seed: 0xC0DE)
        weights.layer("encoder.layers.0.conv", [64, 1, 7], 0.5, bias: 64)
        for (index, rate) in [4, 5, 6, 8].enumerated() {
            let width = 64 << index, name = "encoder.layers"
            weights.layer("\(name).\(1 + 3 * index).block.1.conv", [width / 2, width, 3], 0.1, bias: width / 2)
            weights.layer("\(name).\(1 + 3 * index).block.3.conv", [width, width / 2, 1], 0.1, bias: width)
            weights.layer("\(name).\(3 + 3 * index).conv", [2 * width, width, 2 * rate], bias: 2 * width)
        }
        weights.layer("encoder.layers.14.conv", [512, 1_024, 3], bias: 512)
        for index in 0 ..< 8 {
            let name = "encoder_transformer.layers.\(index)"
            for part in ["input_layernorm", "post_attention_layernorm"] {
                weights.add("\(name).\(part).weight", [512], 0.2, around: 1)
                weights.add("\(name).\(part).bias", [512])
            }
            for part in ["self_attn_layer_scale", "mlp_layer_scale"] { weights.add("\(name).\(part).scale", [512], 0.2, around: 1) }
            for part in ["q", "k", "v", "o"] { weights.layer("\(name).self_attn.\(part)_proj", [512, 512]) }
            weights.layer("\(name).mlp.fc1", [2_048, 512])
            weights.layer("\(name).mlp.fc2", [512, 2_048])
        }
        weights.layer("downsample.conv", [512, 512, 4])
        for (kind, count) in [("semantic", 1), ("acoustic", 15)] {
            let name = "quantizer.\(kind)_residual_vector_quantizer"
            weights.layer("\(name).input_proj", [256, 512, 1])
            for index in 0 ..< count {
                weights.add("\(name).layers.\(index).codebook.embed_sum", [2_048, 256])
                weights.add("\(name).layers.\(index).codebook.cluster_usage", [2_048], 0.02, around: 0.05)
            }
        }
        return try weights.write()
    }

    @MainActor
    func testSpeechEncoderFollowsTheProductEngine() async throws {
        for library in try everyPath() {
            checkDigests(try await checkSpeechEncoderFollowsTheProductEngine(library), [
                14_784_594_240_374_777_773, 1_400_500_102_621_235_414,
            ], library)
        }
    }

    /// Returns a digest of the results for each list of lengths.
    @MainActor
    private func checkSpeechEncoderFollowsTheProductEngine(_ library: ExactKernelLibrary) async throws -> [UInt64] {
        let url = try Self.writeSyntheticEncoder()
        defer { try? FileManager.default.removeItem(at: url) }
        let weights = try MappedSafetensors(url: url, device: library.runtime.device)
        let exact = try ExactMimiEncoder(weights: weights, library: library)
        let product = try Metal4MimiEncoder(mapped: weights, runtime: library.runtime)
        var noise = Noise(13)
        // 18 rows, a part of one sample that also makes the rows odd, and more than 1,023 rows, which end a
        // transformer layer with another product. Then one frame, two frames, the most rows for the attention
        // of few rows, and more than a minute.
        let digests = try [[16_640, 92_161, 1_100_000], [1_280, 1_921, 7_680, 1_464_000]].map { counts in
            var digest: UInt64 = 0xCBF2_9CE4_8422_2325
            for count in counts {
                let pcm = noise.floats(count, 0.4)
                let codes = try exact.encode(pcm)
                XCTAssertEqual(codes.count, (count + 1_919) / 1_920)
                XCTAssertTrue(codes == (try exact.encode(pcm)), "Two passes differ")
                digest = Self.digest(digest, codes.flatMap(\.self))
                let other = try product.encode(monoPCM: pcm)
                XCTAssertEqual(other.codes.count, codes.count * 16)
                let expected = other.codes.map { UInt32(bitPattern: $0) }
                // Two entries can be almost as near, so rounding may choose the other one.
                let same = codes.enumerated().filter { $0.element == Array(expected[$0.offset * 16 ..< $0.offset * 16 + 16]) }.count
                XCTAssertGreaterThan(Double(same), Double(codes.count) * 0.9, "\(count) samples")
                XCTAssertGreaterThan(Set(codes.flatMap(\.self)).count, codes.count)
            }
            return digest
        }
        for refused in [noise.floats(1_279, 0.4), noise.floats(16_640, 0.4) + [.nan], [Float](repeating: 0, count: 2_880_001)] {
            XCTAssertThrowsError(try exact.encode(refused))
        }
        let pcm = noise.floats(16_640, 0.4), codes = try exact.encode(pcm)
        let cancelled = Task { try exact.encode(pcm) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled analysis finished")
        } catch is CancellationError {}
        XCTAssertTrue(codes == (try exact.encode(pcm)))
        return digests
    }

    /// A filter `[output, tap, input]` in the order of a model file: `[output, input, tap]`, or
    /// `[input, output, tap]` for an upsampling.
    private static func filed(
        _ filter: [Float], _ outputs: Int, _ taps: Int, _ inputs: Int, transposed: Bool
    ) -> [Float] {
        (0 ..< filter.count).map { index in
            let (pair, tap) = (index / taps, index % taps)
            let (output, input) = transposed ? (pair % outputs, pair / outputs) : (pair / inputs, pair % inputs)
            return filter[(output * taps + tap) * inputs + input]
        }
    }

    /// The steps after a convolution or an upsampling as 3.2.1 ran them, a kernel for each. `result` is their
    /// input and ends as the activation. The new signal goes to `kept`.
    private struct Steps: ExactFloatSteps {
        let pass: ExactPass
        let layers: ExactLayerBuilder
        var parts: (any MTLBuffer)?

        func finish(
            _ result: UInt64, bias: UInt64, adding signal: UInt64?, kept: UInt64, rate: UInt64, share: UInt64,
            _ rows: Int, _ width: Int
        ) throws {
            try addBias(bias, to: result, rows, width)
            if let signal { try each("vocello_exact_add_float", [signal, result, result], rows * width) }
            try copy(result, kept, rows * width)
            try each(
                "separate_snake", [result, rate, share, result], rows * width,
                [(4, try parameters.add(UInt32(width)))]
            )
        }
    }

    /// A joined kernel must round after every step of 3.2.1. Noise shows it when it does not.
    @MainActor
    func testJoinedConvolutionsMatchTheirSeparateSteps() throws {
        let library = try library(accelerator: false)
        var noise = Noise(41)
        // One SIMD group for up to 32 rows, then four with a part of them idle, several such groups, MLX's
        // kernel for many rows, and one tap.
        for (rows, inputs, outputs, taps, dilation) in [
            (3, 64, 128, 3, 1), (32, 96, 96, 7, 9), (40, 96, 96, 7, 9), (130, 32, 64, 7, 3), (8_200, 64, 48, 7, 1),
            (300, 64, 64, 1, 1),
        ] {
            let count = rows * outputs
            let filter = noise.floats(outputs * taps * inputs, 0.2)
            let arrays = [
                noise.floats((rows + (taps - 1) * dilation) * inputs, 2), filter,
                Self.filed(filter, outputs, taps, inputs, transposed: false), noise.floats(outputs, 0.1),
                noise.floats(count, 2), noise.floats(outputs, 2, around: 3), noise.floats(outputs, 0.4, around: 0.5),
            ]
            for adds in [false, true] {
                let expected = try run(library, arrays, outputs: 2 * count) { pass, layers, arrays, out in
                    let steps = Steps(pass: pass, layers: layers)
                    steps.step(
                        try layers.convolution(rows: rows, inputs: inputs, outputs: outputs, taps: taps, dilation: dilation),
                        [arrays[0], arrays[1], out.floats(count)]
                    )
                    try steps.finish(
                        out.floats(count), bias: arrays[3], adding: adds ? arrays[4] : nil, kept: out,
                        rate: arrays[5], share: arrays[6], rows, outputs
                    )
                }
                let (signal, activated) = (Array(expected[..<count]), Array(expected[count...]))
                XCTAssertTrue(expected.allSatisfy(\.isFinite) && signal != activated)
                for (keeps, activates) in [(true, false), (true, true), (false, true)] {
                    let actual = try run(library, arrays, outputs: 2 * count) { pass, layers, arrays, out in
                        try Steps(pass: pass, layers: layers).copy(arrays[4], out, count)
                        let finish = ExactFinish(
                            signal: out, adds: adds, keeps: keeps,
                            activation: activates ? .init(rate: arrays[5], share: arrays[6], out: out.floats(count)) : nil
                        )
                        pass.run(
                            try layers.joinedConvolution(
                                rows: rows, inputs: inputs, outputs: outputs, taps: taps, dilation: dilation, finish: finish
                            ),
                            finish.arrays(arrays[0], arrays[2], arrays[3])
                        )
                    }
                    let name = "\(rows) rows, \(inputs) to \(outputs), \(taps) taps, adds \(adds), keeps \(keeps)"
                    XCTAssertTrue(Array(actual[..<count]) == (keeps ? signal : arrays[4]), name)
                    XCTAssertTrue(Array(actual[count...]) == (activates ? activated : [Float](repeating: 0, count: count)), name)
                }
            }
        }
    }

    /// MLX laid out the input of every output row, with zeros in most places, and multiplied that. The joined
    /// kernels skip the zeros. They must still add in its order and in its parts, with and without accelerators.
    @MainActor
    func testJoinedUpsamplingsMatchTheirSeparateSteps() throws {
        var passes: Set<Bool> = [], digests: Set<UInt64> = []
        for library in try everyPath() {
            var noise = Noise(43), digest: UInt64 = 0xCBF2_9CE4_8422_2325
            let spare = try library.runtime.makeSharedBuffer(byteCount: 8 << 20)
            for (inputs, outputs, taps, step) in [
                (128, 64, 16, 8), (256, 128, 10, 5), (192, 96, 6, 3), (64, 32, 6, 3), (128, 64, 2, 2), (128, 128, 2, 2),
            ] {
                let filter = noise.floats(outputs * taps * inputs, 0.2), width = taps * inputs
                let filed = Self.filed(filter, outputs, taps, inputs, transposed: true)
                let bias = noise.floats(outputs, 0.1)
                let rate = noise.floats(outputs, 2, around: 3), share = noise.floats(outputs, 0.4, around: 0.5)
                // The kernel computes one row more than MLX counted. With 62 rows that would change the parts.
                for rows in [1, 5, 11, 40, 62] {
                    // Rows of zeros on both sides stand for those that are not there.
                    let none = [Float](repeating: 0, count: inputs), x = none + noise.floats(rows * inputs, 2) + none
                    let made = (rows - 1) * step + taps, count = made * outputs
                    let choice = try Rules.denseProduct(rows: made, inputs: width, outputs: outputs)
                    let laid = (0 ..< made * taps).flatMap { index -> ArraySlice<Float> in
                        // An input row adds to `taps` output rows, one for each tap.
                        let place = index / taps - index % taps
                        guard place >= 0, place.isMultiple(of: step), place / step < rows else { return none[...] }
                        return x[(place / step + 1) * inputs ..< (place / step + 2) * inputs]
                    }
                    let arrays = [laid, filter, filed, bias, rate, share, x]
                    let expected = try run(library, arrays, outputs: 2 * count, spare: [spare]) { pass, layers, arrays, out in
                        let steps = Steps(pass: pass, layers: layers, parts: spare)
                        try steps.multiply(
                            choice, arrays[0], arrays[1], nil, out.floats(count), made, inputs: width, outputs: outputs
                        )
                        try steps.finish(
                            out.floats(count), bias: arrays[3], adding: nil, kept: out, rate: arrays[4], share: arrays[5],
                            made, outputs
                        )
                    }
                    XCTAssertTrue(expected.allSatisfy(\.isFinite) && expected[..<count] != expected[count...])
                    digest = Self.digest(digest, expected.map(\.bitPattern))
                    for isOrdered in [true, false] {
                        // All rows, then those after the first input row, which a later step already knows.
                        for known in [0, 1] where rows > known {
                            let fresh = made / step - known
                            let actual = try run(library, arrays, outputs: 2 * count) { pass, layers, arrays, out in
                                let layer = ExactUpsampling(
                                    inputs: inputs, outputs: outputs, taps: taps, stride: step,
                                    filter: arrays[isOrdered ? 1 : 2], bias: arrays[3], isOrdered: isOrdered
                                )
                                if !isOrdered, taps > step { passes.insert(layer.takesBothRows(choice.parts(of: width))) }
                                let finish = ExactFinish(
                                    signal: out, activation: .init(rate: arrays[4], share: arrays[5], out: out.floats(count))
                                )
                                pass.run(
                                    try layers.joinedUpsampling(layer, rows: fresh, counted: rows, finish: finish),
                                    finish.arrays(arrays[6].floats((1 + known) * inputs), layer.filter, layer.bias)
                                )
                            }
                            let skipped = known * step * outputs, name = "\(choice) \(rows) rows, \(inputs) to \(outputs)"
                            for start in [0, count] {
                                XCTAssertTrue(
                                    actual[start ..< start + count - skipped] == expected[start + skipped ..< start + count],
                                    "\(name), \(taps) taps, ordered \(isOrdered), known \(known)"
                                )
                                // Nothing is written after them.
                                XCTAssertTrue(actual[start + count - skipped ..< start + count].allSatisfy { $0 == 0 }, name)
                            }
                        }
                    }
                }
            }
            digests.insert(digest)
        }
        XCTAssertEqual(passes, [true, false])
        XCTAssertEqual(digests.count, 1, "The accelerators give other values")
    }

    /// The joined kernels cover the layers of the two networks. Other shapes would give wrong values or trap.
    @MainActor
    func testJoinedKernelsRefuseOtherShapes() throws {
        let library = try library(accelerator: false), parameters = try ExactParameters(library.runtime)
        let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: 0, scalar: .float32)
        let finish = ExactFinish(signal: 0)
        func convolution(inputs: Int = 64, outputs: Int = 64, taps: Int = 7, dilation: Int = 1) throws {
            _ = try layers.joinedConvolution(
                rows: 8, inputs: inputs, outputs: outputs, taps: taps, dilation: dilation, finish: finish
            )
        }
        func upsampling(
            inputs: Int = 128, outputs: Int = 64, taps: Int = 16, stride: Int = 8, rows: Int = 5, isOrdered: Bool = false
        ) throws {
            let layer = ExactUpsampling(
                inputs: inputs, outputs: outputs, taps: taps, stride: stride, filter: 0, bias: 0, isOrdered: isOrdered
            )
            _ = try layers.joinedUpsampling(layer, rows: rows, counted: rows, finish: finish)
        }
        XCTAssertNoThrow(try convolution())
        XCTAssertNoThrow(try upsampling())
        XCTAssertThrowsError(try convolution(inputs: 24))
        XCTAssertThrowsError(try convolution(outputs: 24))
        XCTAssertThrowsError(try convolution(taps: 8))
        XCTAssertThrowsError(try convolution(dilation: 0))
        XCTAssertThrowsError(try upsampling(outputs: 48))
        XCTAssertThrowsError(try upsampling(taps: 12))
        XCTAssertThrowsError(try upsampling(taps: 1, stride: 1))
        XCTAssertThrowsError(try upsampling(taps: 4, stride: 2))
        XCTAssertNoThrow(try upsampling(taps: 4, stride: 2, isOrdered: true))
        XCTAssertThrowsError(try upsampling(taps: 18, stride: 9))
        XCTAssertNoThrow(try upsampling(taps: 18, stride: 9, isOrdered: true))
        XCTAssertThrowsError(try upsampling(rows: 0))
    }

    struct Noise {
        private var state: UInt64
        init(_ seed: UInt64) { state = seed }
        mutating func next() -> UInt32 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt32(truncatingIfNeeded: state >> 32)
        }
        mutating func floats(_ count: Int, _ size: Float, around middle: Float = 0) -> [Float] {
            (0 ..< count).map { _ in middle + size * Float(Int32(bitPattern: next())) / Float(1 << 31) }
        }
        mutating func halves(_ count: Int) -> [UInt16] { spread(count).map(ExactLayerBuilder.bfloat16) }
        /// Values from 2^-8 to 2^4 that have all their digits, and a few zeros.
        mutating func spread(_ count: Int) -> [Float] {
            (0 ..< count).map { _ in
                let bits = next(), exponent = 119 + (next() >> 16) % 12
                return exponent == 119 && bits >> 30 == 0 ? 0 : Float(bitPattern: bits & 0x807F_FFFF | exponent << 23)
            }
        }
    }

    /// A file of noise in the shapes of a real network. The large tensors are parts of
    /// one block, which keeps the file small.
    private struct SyntheticWeights {
        let prefix: String
        private let block: Int
        private var noise: Noise
        private var values: [Float]
        private var header: [String: Any] = [:]

        init(_ prefix: String, block: Int, seed: UInt64) {
            (self.prefix, self.block, noise) = (prefix, block, Noise(seed))
            values = noise.floats(block, 0.03)
        }

        mutating func add(_ name: String, _ shape: [Int], _ size: Float = 0.01, around middle: Float = 0) {
            let count = shape.reduce(1, *)
            var start = header.count * 4_096 % max(1, block - count)
            if count < 65_536 {
                values += [Float](repeating: 0, count: (64 - values.count % 64) % 64)
                start = values.count
                values += noise.floats(count, size, around: middle)
            }
            header[prefix + name] = ["dtype": "F32", "shape": shape, "data_offsets": [start * 4, (start + count) * 4]]
        }

        mutating func layer(_ name: String, _ weight: [Int], _ size: Float = 0.01, bias: Int? = nil) {
            add("\(name).weight", weight, size)
            if let bias { add("\(name).bias", [bias]) }
        }

        func write() throws -> URL {
            var text = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
            text.append(Data(repeating: 0x20, count: (64 - (8 + text.count) % 64) % 64))
            var file = withUnsafeBytes(of: UInt64(text.count).littleEndian) { unsafe Data($0) }
            file.append(text)
            values.withUnsafeBytes { unsafe file.append(contentsOf: $0) }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("weights-\(UUID().uuidString).safetensors")
            try file.write(to: url)
            return url
        }
    }

    /// Weights in the shapes of the real decoder, in 80 MB instead of 457.
    static func writeSyntheticDecoder() throws -> URL {
        var weights = SyntheticWeights("decoder.", block: 1_536 * 768 * 16, seed: 0x5EED)
        func snake(_ name: String, _ width: Int) {
            for part in ["alpha", "beta"] { weights.add("\(name).\(part)", [width], 0.5) }
        }

        for book in 0 ..< 16 {
            let name = book == 0 ? "quantizer.rvq_first.vq.layers.0" : "quantizer.rvq_rest.vq.layers.\(book - 1)"
            weights.add("\(name)._codebook.embedding_sum", [2_048, 256])
            weights.add("\(name)._codebook.cluster_usage", [2_048], 0.02, around: 0.05)
        }
        for part in ["rvq_first", "rvq_rest"] { weights.layer("quantizer.\(part).output_proj", [512, 256, 1]) }
        weights.layer("pre_conv.conv", [1_024, 512, 3], bias: 1_024)
        weights.layer("pre_transformer.input_proj", [512, 1_024], bias: 512)
        for index in 0 ..< 8 {
            let name = "pre_transformer.layers.\(index)"
            for part in ["input_layernorm.weight", "post_attention_layernorm.weight"] { weights.add("\(name).\(part)", [512], 0.2, around: 1) }
            for part in ["self_attn_layer_scale", "mlp_layer_scale"] { weights.add("\(name).\(part).scale", [512], 0.2, around: 1) }
            for part in ["q", "k", "v"] { weights.layer("\(name).self_attn.\(part)_proj", [1_024, 512]) }
            weights.layer("\(name).self_attn.o_proj", [512, 1_024])
            for part in ["gate", "up"] { weights.layer("\(name).mlp.\(part)_proj", [1_024, 512]) }
            weights.layer("\(name).mlp.down_proj", [512, 1_024])
        }
        weights.add("pre_transformer.norm.weight", [512], 0.2, around: 1)
        weights.layer("pre_transformer.output_proj", [1_024, 512], bias: 1_024)
        for index in 0 ..< 2 {
            let name = "upsample.\(index)"
            weights.layer("\(name).0.conv", [1_024, 1_024, 2], bias: 1_024)
            weights.add("\(name).1.dwconv.conv.weight", [1_024, 1, 7], 0.4)
            weights.add("\(name).1.dwconv.conv.bias", [1_024])
            weights.add("\(name).1.norm.weight", [1_024], 0.2, around: 1)
            weights.add("\(name).1.norm.bias", [1_024])
            weights.add("\(name).1.gamma", [1_024], 0.2, around: 0.5)
            weights.layer("\(name).1.pwconv1", [4_096, 1_024], bias: 4_096)
            weights.layer("\(name).1.pwconv2", [1_024, 4_096], bias: 1_024)
        }
        let widths = [1_536, 768, 384, 192, 96]
        weights.layer("decoder.0.conv", [1_536, 1_024, 7], bias: 1_536)
        for (index, rate) in [8, 5, 4, 3].enumerated() {
            let (name, wide, narrow) = ("decoder.\(index + 1).block", widths[index], widths[index + 1])
            snake("\(name).0", wide)
            weights.layer("\(name).1.conv", [wide, narrow, 2 * rate], bias: narrow)
            for unit in 2 ... 4 {
                for part in ["act1", "act2"] { snake("\(name).\(unit).\(part)", narrow) }
                weights.layer("\(name).\(unit).conv1.conv", [narrow, narrow, 7], bias: narrow)
                weights.layer("\(name).\(unit).conv2.conv", [narrow, narrow, 1], bias: narrow)
            }
        }
        snake("decoder.5", 96)
        weights.add("decoder.6.conv.weight", [1, 96, 7], 0.01)
        weights.add("decoder.6.conv.bias", [1])
        return try weights.write()
    }

    /// The network only looks back, so the same codes in other steps must give the same
    /// audio up to rounding. A lost row, a wrong mask or a wrong cache place would not.
    /// The recorded 3.2.1 requests, which are private, are the evidence of parity.
    @MainActor
    func testDecoderStepsCarryTheirState() throws {
        for library in try everyPath() {
            checkDigests([try checkDecoderStepsCarryTheirState(library)], [9_563_138_260_588_341_320], library)
        }
    }

    /// Returns a digest of the results.
    @MainActor
    private func checkDecoderStepsCarryTheirState(_ library: ExactKernelLibrary) throws -> UInt64 {
        let runtime = library.runtime
        let url = try Self.writeSyntheticDecoder()
        defer { try? FileManager.default.removeItem(at: url) }
        func decoder(cacheStep: Int) throws -> ExactMimiDecoder {
            let weights = try MappedSafetensors(
                file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: "decoder."
            )
            return try ExactMimiDecoder(weights: weights, library: library, cacheStep: cacheStep)
        }
        var noise = Noise(9)
        let frames = (0 ..< 60).map { _ in (0 ..< 16).map { _ in noise.next() % 2_048 } }
        func decode(_ decoder: ExactMimiDecoder, _ steps: [Int]) throws -> [Float] {
            try steps.flatMap { try decoder.decode(Array(frames[decoder.offset ..< decoder.offset + $0])) }
        }

        let growing = try decoder(cacheStep: 20), roomy = try decoder(cacheStep: 256)
        let steps = [25, 3, 4, 8, 8, 1, 1, 10]
        let audio = try decode(growing, steps)
        XCTAssertEqual(audio.count, 60 * ExactMimiDecoder.samplesPerFrame)
        XCTAssertTrue(audio == (try decode(roomy, steps)), "Cache growth changed the audio")
        let peak = audio.map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.01)
        XCTAssertLessThan(peak, 1)

        growing.reset()
        let other = try decode(growing, [4, 8, 8, 8, 8, 8, 8, 8])
        let error = zip(audio, other).map { abs($0 - $1) }.max() ?? .infinity
        XCTAssertLessThan(error, peak * 0.01)

        // A step that cannot start leaves the state alone.
        roomy.reset()
        let start = try decode(roomy, [25])
        XCTAssertTrue(start == Array(audio[..<start.count]), "Reset kept something")
        for refused in [[], Array(frames[..<26]), [[UInt32](repeating: 2_048, count: 16)], [[1]]] {
            XCTAssertThrowsError(try roomy.decode(refused))
        }
        try roomy.begin(Array(frames[25 ..< 28]))
        XCTAssertThrowsError(try decode(roomy, [4]))
        let next = try roomy.finish()
        XCTAssertTrue(roomy.hasFinished)
        XCTAssertTrue(try roomy.finish().isEmpty)
        XCTAssertTrue(next == Array(audio[start.count ..< start.count + next.count]), "A refused step changed the state")
        // Neither does a step that is still running when the decoder starts again.
        try roomy.begin(Array(frames[28 ..< 32]))
        roomy.reset()
        XCTAssertTrue(try decode(roomy, [25]) == start, "Reset kept something")

        return Self.digest(0xCBF2_9CE4_8422_2325, audio.map(\.bitPattern))
    }

    /// Without streaming, a voice sample and its take are decoded as one list.
    @MainActor
    func testDecoderTakesAWholeListInFixedSteps() async throws {
        for library in try everyPath() { try await checkDecoderTakesAWholeList(library) }
    }

    @MainActor
    private func checkDecoderTakesAWholeList(_ library: ExactKernelLibrary) async throws {
        let runtime = library.runtime
        let url = try Self.writeSyntheticDecoder()
        defer { try? FileManager.default.removeItem(at: url) }
        let weights = try MappedSafetensors(file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: "decoder.")
        var noise = Noise(37)
        func codes(_ count: Int) -> [[UInt32]] { (0 ..< count).map { _ in (0 ..< 16).map { _ in noise.next() % 2_048 } } }
        let decoder = try ExactMimiDecoder(weights: weights, library: library)
        let plain = try ExactMimiDecoder(weights: weights, library: library)
        let frame = ExactMimiDecoder.samplesPerFrame
        var otherwise = false
        // Voices that end inside a step, at the end of one, and before a last step of one frame.
        for (voice, take, steps) in [(0, 30, [25, 5]), (7, 12, [19]), (31, 26, [25, 25, 7]), (25, 26, [25, 25, 1])] {
            let voice = codes(voice), take = codes(take)
            let before = runtime.ownershipForTesting.committed
            let whole = try decoder.decodeWhole(take, voice: voice)
            XCTAssertEqual(runtime.ownershipForTesting.committed - before, UInt64(steps.count))
            XCTAssertEqual(decoder.offset, 0)
            plain.reset()
            var joined: [Float] = []
            for count in steps { joined += try plain.decode(Array((voice + take)[plain.offset ..< plain.offset + count])) }
            XCTAssertEqual(joined.count, (voice.count + take.count) * frame)
            XCTAssertTrue(whole == Array(joined[(voice.count * frame)...]), "Wrong steps or cut after \(voice.count) frames of voice")

            XCTAssertTrue(try decoder.decode([take[0]]) == plain.decodeWhole([take[0]]), "A take left its state behind")
            decoder.reset()

            // Streaming the same codes takes other steps, but says the same thing.
            try plain.start(voice: voice)
            var streamed: [Float] = []
            for count in ExactMimiDecoder.takeSteps(take.count, first: .usual, builtInVoice: false) {
                streamed += try plain.decode(Array(take[(streamed.count / frame)...].prefix(count)))
            }
            XCTAssertEqual(whole.count, streamed.count)
            let error = zip(whole, streamed).map { abs($0 - $1) }.max() ?? .infinity
            let peak = streamed.map(abs).max() ?? 0
            XCTAssertGreaterThan(peak, 0)
            XCTAssertLessThan(error, peak * 0.01, "The take starts in the wrong place")
            otherwise = otherwise || whole != streamed
        }
        XCTAssertTrue(otherwise, "Other steps never round differently, so these takes cannot tell them apart")
        XCTAssertEqual(try decoder.decodeWhole([], voice: codes(3)), [])

        // A failure or a cancellation leaves nothing behind, and recent voices stay.
        let voice = codes(26), take = codes(9)
        let first = try decoder.decodeWhole(take)
        try decoder.start(voice: voice)
        hold(decoder)
        var wrong = take
        wrong[8][3] = 2_048
        XCTAssertThrowsError(try decoder.decodeWhole(wrong, voice: voice))
        XCTAssertEqual(decoder.offset, 0)
        let cancelled = Task { try decoder.decodeWhole(take, voice: voice) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled take finished")
        } catch is CancellationError {}
        XCTAssertEqual(decoder.offset, 0)
        // One step, without the reset that `decodeWhole` begins with.
        XCTAssertTrue(try decoder.decode(take) == first, "A failure left its state behind")
        let before = runtime.ownershipForTesting.committed
        try decoder.start(voice: voice)
        XCTAssertEqual(runtime.ownershipForTesting.committed, before, "The voice was decoded again")
    }

    /// Under memory pressure the system takes the memory of recent voices back at once. A test that counts
    /// the steps of a voice holds that memory until the next take.
    private func hold(_ decoder: ExactMimiDecoder) {
        for voice in decoder.voices where voice.state.setPurgeableState(.nonVolatile) == .empty {
            voice.state.setPurgeableState(.empty)
        }
    }

    /// A take after a known voice sounds as if the sample had been decoded again.
    @MainActor
    func testDecoderKeepsRecentVoices() async throws {
        for library in try everyPath() { try await checkDecoderKeepsRecentVoices(library) }
    }

    @MainActor
    private func checkDecoderKeepsRecentVoices(_ library: ExactKernelLibrary) async throws {
        let runtime = library.runtime
        let url = try Self.writeSyntheticDecoder()
        defer { try? FileManager.default.removeItem(at: url) }
        let weights = try MappedSafetensors(file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: "decoder.")
        var noise = Noise(31)
        func codes(_ count: Int) -> [[UInt32]] { (0 ..< count).map { _ in (0 ..< 16).map { _ in noise.next() % 2_048 } } }
        // The first needs a second growth of the cache, the second one step.
        let long = codes(45), short = codes(7), third = codes(26), take = codes(12)
        func speak(_ decoder: ExactMimiDecoder) throws -> [Float] {
            try decoder.decode(Array(take[..<4])) + decoder.decode(Array(take[4...]))
        }
        let plain = try ExactMimiDecoder(weights: weights, library: library)
        func expected(_ voice: [[UInt32]]) throws -> [Float] {
            plain.reset()
            for count in ExactMimiDecoder.referenceSteps(voice.count) {
                _ = try plain.decode(Array(voice[plain.offset ..< plain.offset + count]))
            }
            return try speak(plain)
        }
        /// Starts a take, checks its sound and returns the number of steps that the voice took.
        func steps(_ decoder: ExactMimiDecoder, _ voice: [[UInt32]], line: UInt = #line) throws -> UInt64 {
            let want = try expected(voice), before = runtime.ownershipForTesting.committed
            try decoder.start(voice: voice)
            hold(decoder)
            let used = runtime.ownershipForTesting.committed - before
            XCTAssertEqual(decoder.offset, voice.count, line: line)
            XCTAssertTrue(try speak(decoder) == want, "The voice changed the take", line: line)
            return used
        }

        let two = try ExactMimiDecoder(
            weights: weights, library: library, cacheStep: 20, voiceLimits: .init(voices: 2, bytes: 1 << 30)
        )
        XCTAssertFalse(try expected(long) == expected(short), "The voice has no effect on the take")
        XCTAssertEqual(try steps(two, long), 2)
        XCTAssertEqual(try steps(two, long), 0)
        XCTAssertEqual(try steps(two, short), 1)
        XCTAssertEqual(try steps(two, []), 0)
        XCTAssertEqual(try steps(two, long), 0)
        XCTAssertEqual(try steps(two, third), 2)
        XCTAssertEqual(try steps(two, long), 0, "The voice used last was dropped")
        XCTAssertEqual(try steps(two, short), 1, "The oldest voice was kept")
        two.trim()
        XCTAssertEqual(try steps(two, short), 1)

        // Keys and values of 8 layers and the history, for both voices together.
        let both = (long.count + short.count) * 65_536 + 2 * 540_928
        for (bytes, again) in [(both, UInt64(0)), (both - 1, 2), (1, 2)] {
            let tight = try ExactMimiDecoder(weights: weights, library: library, voiceLimits: .init(voices: 4, bytes: bytes))
            XCTAssertEqual(try steps(tight, long), 2)
            XCTAssertEqual(try steps(tight, long), 0, "The newest voice stays")
            XCTAssertEqual(try steps(tight, short), 1)
            XCTAssertEqual(try steps(tight, long), again, "Wrong limit in bytes: \(bytes)")
        }

        // A voice that fails or is cancelled is not kept, and leaves nothing behind.
        var wrong = third
        wrong[25][0] = 2_048
        for _ in 0 ..< 2 {
            XCTAssertThrowsError(try two.start(voice: wrong))
            XCTAssertEqual(two.offset, 0)
        }
        XCTAssertTrue(try speak(two) == expected([]))
        for (voice, again) in [(third, UInt64(2)), (short, 0)] {
            let cancelled = Task { try two.start(voice: voice) }
            cancelled.cancel()
            do {
                try await cancelled.value
                XCTFail("A cancelled voice finished")
            } catch is CancellationError {}
            XCTAssertEqual(two.offset, 0)
            XCTAssertEqual(try steps(two, voice), again)
        }

        // The system may take the memory of a kept voice back. The sample is then decoded again, once.
        // Here two new voices and a known one are not held.
        two.trim()
        for voice in [third, short, short] { try two.start(voice: voice) }
        XCTAssertEqual(two.voices.map(\.codes.count), [third.count, short.count])
        XCTAssertFalse(two.voices.contains { $0.state.setPurgeableState(.keepCurrent) == .nonVolatile })
        two.voices[1].state.setPurgeableState(.empty)
        XCTAssertEqual(try steps(two, short), 1)
        XCTAssertEqual(try steps(two, short), 0)
        XCTAssertEqual(two.voices.map(\.codes.count), [third.count, short.count])
    }

    /// The Talker attends to 4,096 keys or more in two passes. Another partition of the same sums may
    /// only round differently.
    @MainActor
    func testAttentionInTwoPassesFollowsOnePass() throws {
        let library = try library(accelerator: false), runtime = library.runtime
        // The default runtime must have the places that the kernels bind.
        let folder = TestMetal4Runtime.shaderSourceDirectoryURL
        XCTAssertGreaterThanOrEqual(
            try Metal4Runtime(shaderSourceDirectoryURL: folder).maxArgumentBuffers, ExactKernelLibrary.argumentBuffers
        )
        let narrow = try TestMetal4Runtime.make(maxArgumentBuffers: ExactKernelLibrary.argumentBuffers - 1)
        XCTAssertThrowsError(try ExactKernelLibrary(runtime: narrow, base: [], accelerator: [])) { error in
            guard case Metal4Error.invalidInput = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try ExactTalker(engine: try talkerEngine(narrow), library: library)) { error in
            guard case Metal4Error.invalidInput(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("runtime"), reason)
        }
        // A pipeline has the threads that it asks for, also on a GPU that allows more by itself.
        let add = try library.pipeline("vocello_exact_add")
        XCTAssertEqual(add.maxTotalThreadsPerThreadgroup, 256)
        XCTAssertThrowsError(try ExactDispatch(add, threads: (512, 1, 1), per: (512, 1, 1)))
        let (keys, capacity, dim, heads, keyHeads) = (4_100, 4_352, 128, 16, 8), count = heads * dim
        var noise = Noise(21)
        func random(_ count: Int) throws -> any MTLBuffer {
            let values = (0 ..< count).map { _ in Float(noise.next() % 2_001) / 1_000 - 1 }
            return try runtime.makeSharedBuffer(copying: values.map(ExactLayerBuilder.bfloat16))
        }
        let cached = try [random(keyHeads * capacity * dim), random(keyHeads * capacity * dim)]
        let inputs = [try random(count)] + cached, parameters = try ExactParameters(runtime)
        let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: 0, scalar: .bfloat16)
        let one = try layers.vectorAttention(
            heads: heads, keyHeads: keyHeads, dim: dim, rows: 1, keys: keys, capacity: capacity, mask: nil
        )
        let two = try [32, 64].map {
            try layers.twoPassAttention(heads: heads, keyHeads: keyHeads, dim: dim, keys: keys, capacity: capacity, blocks: $0)
        }
        let outputs = try (0 ..< 3).map { _ in try runtime.makeSharedBuffer(byteCount: count * 2) }
        let partial = try [64 * count * 2, 64 * heads * 4, 64 * heads * 4].map { try runtime.makeSharedBuffer(byteCount: $0) }
        try runtime.submitAndWait(temporaryBuffers: inputs + outputs + partial + [parameters.buffer]) { encoder, table in
            let pass = ExactPass(encoder: encoder, table: table)
            pass.run(one.product, (inputs + [outputs[0]]).map(\.gpuAddress))
            for (passes, output) in zip(two, outputs.dropFirst()) {
                pass.run(passes.first, (inputs + partial).map(\.gpuAddress))
                pass.barrier()
                pass.run(passes.second, (partial + [output]).map(\.gpuAddress))
                pass.barrier()
            }
        }
        let results = outputs.map { (buffer: any MTLBuffer) -> [Float] in
            (buffer.read(count) as [UInt16]).map { Float(bitPattern: UInt32($0) << 16) }
        }
        let peak = results[0].map(abs).max() ?? 0
        XCTAssertGreaterThan(peak, 0.01)
        for result in results.dropFirst() {
            let error = zip(results[0], result).map { abs($0 - $1) }.max() ?? .infinity
            XCTAssertLessThan(error, peak * 0.02)
        }
        checkDigests(results.dropFirst().map { Self.digest(0xCBF2_9CE4_8422_2325, $0.map(\.bitPattern)) }, [
            17_367_271_536_488_858_405, 12_693_474_711_238_066_981,
        ], library)
    }

    /// The analysis of a very short voice sample has no mask. A row must still see only itself and the
    /// rows before it.
    @MainActor
    func testCausalRowsSeeWhatAMaskWouldAllow() throws {
        let library = try library(accelerator: false), (heads, dim) = (8, 64)
        var noise = Noise(22)
        for rows in [1, 2, 8] {
            let inputs = (0 ..< 3).map { _ in noise.floats(heads * rows * dim, 1) }
            func attend(_ mask: (any MTLBuffer)?, causal: Bool) throws -> [Float] {
                try run(library, inputs, outputs: heads * rows * dim, spare: mask.map { [$0] } ?? []) { pass, layers, arrays, out in
                    pass.run(try layers.vectorAttention(
                        heads: heads, keyHeads: heads, dim: dim, rows: rows, keys: rows, capacity: rows, mask: mask, causal: causal
                    ).product, arrays + [out])
                }
            }
            let causal = try attend(nil, causal: true)
            XCTAssertTrue(causal == (try attend(ExactMimiDecoder.causalMask(library.runtime, rows: rows, keys: rows), causal: false)))
            XCTAssertEqual(causal == (try attend(nil, causal: false)), rows == 1, "\(rows) rows")
        }
    }

    // MARK: - Talker

    /// - Parameter speaker: a speaker encoder that goes into the same file, as in the Clone model.
    @MainActor
    func talkerEngine(
        _ runtime: Metal4Runtime, lastLayerAttentionBits: Int = 8, vocabulary: Int = 64, endToken: Int = 50,
        predictorHeads: Int? = nil, adding speaker: URL? = nil
    ) throws -> Metal4TalkerEngine {
        let url = try TalkerMetal4Tests.writeSyntheticTalker(
            withMTP: true, seed: 0xE4AC_7321, headDim: 128, talkerVocabulary: vocabulary, exactLayout: true,
            lastLayerAttentionBits: lastLayerAttentionBits, predictorHeads: predictorHeads
        )
        defer { try? FileManager.default.removeItem(at: url) }
        if let speaker { try Qwen3SynthesizerMetal4Tests.mergeSafetensors(from: [url, speaker], to: url) }
        return try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime, mropeSection: [24, 20, 20],
            codecEosTokenId: endToken, codecVocabSize: min(vocabulary - 16, 2_048), kvCachePrecision: .fp32
        )
    }

    /// The FP32 engine is a separate implementation of the same layers. Agreement
    /// within BF16 error covers the mask, layouts and rotary signs. The steps cross
    /// a cache growth, which must not change a single bit. A missing barrier depends
    /// on GPU timing, so this cannot be relied on to find one.
    @MainActor
    func testTalkerFollowsTheFP32EngineAndCacheGrowthChangesNothing() throws {
        for library in try everyPath() { checkDigests([try checkTalker(library)], [1_577_325_743_316_644_410], library) }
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
            return ExactLayerBuilder.bfloat16(Float(Int32(truncatingIfNeeded: state >> 32)) / Float(1 << 31))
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

    /// From 4,096 rows on, the attention of a step has other kernels.
    @MainActor
    func testTalkerContinuesPastTheLimitOfOnePass() throws {
        let prompt = 4_093, count = prompt + 6
        for library in try everyPath() {
            let engine = try talkerEngine(library.runtime), hidden = engine.configuration.hiddenSize
            let heads = engine.configuration
            XCTAssertEqual(
                [4_095, 4_096].map { Rules.attention(rows: 1, keys: $0, queryHeads: heads.numQHeads, keyHeads: heads.numKVHeads) },
                [.vector, .twoPass(blocks: 32)]
            )
            var noise = Noise(12), digest: UInt64 = 0xCBF2_9CE4_8422_2325
            let embeddings = noise.floats(count * hidden, 1).map(ExactLayerBuilder.bfloat16)
            func float(_ value: UInt16) -> Float { Float(bitPattern: UInt32(value) << 16) }
            let talker = try ExactTalker(engine: engine, library: library)
            for range in [0 ..< prompt] + (prompt ..< count).map({ $0 ..< $0 + 1 }) {
                let input = Array(embeddings[range.lowerBound * hidden ..< range.upperBound * hidden])
                let output = try talker.run(embeddings: input, rows: range.count)
                digest = Self.digest(Self.digest(digest, output.hidden), output.logits)
                let (reference, _) = try engine.talkerForward(
                    inputEmbeddings: input.map(float), seqLen: range.count, cacheMode: .linear
                )
                let expected = Array(reference.suffix(output.logits.count)), scale = expected.map(abs).max() ?? 0
                XCTAssertGreaterThan(scale, 0)
                let error = zip(output.logits, expected).map { abs(float($0) - $1) }.max() ?? .infinity
                XCTAssertLessThan(error, scale * 0.05, "\(range.upperBound) rows")
            }
            checkDigests([digest], [5_218_946_345_086_779_188], library)
        }
    }

    /// Every submission adds to the sum that the one before it left, many times. Without
    /// their order the GPU would run them at once and lose additions.
    @MainActor
    func testChainedSubmissionsRunInOrderWithoutAWait() throws {
        // A runtime of its own, because the number of submissions cannot be lowered again.
        let runtime = try TestMetal4Runtime.make(), count = 1 << 20, rounds = 24
        let library = try ExactKernelLibrary(runtime: runtime, base: shared().base, accelerator: [])
        XCTAssertEqual(runtime.maxInFlightSubmissions, 2)
        XCTAssertEqual(runtime.commandSlotCount, 3)
        try runtime.allowInFlightSubmissions(4)
        XCTAssertEqual(runtime.maxInFlightSubmissions, 4)
        XCTAssertEqual(runtime.commandSlotCount, 5)
        try runtime.allowInFlightSubmissions(2)
        XCTAssertEqual(runtime.maxInFlightSubmissions, 4)
        let sum = try runtime.makeSharedBuffer(byteCount: count * 4), one = try runtime.makeSharedBuffer(copying: [Float](repeating: 1, count: count))
        let other = try runtime.makeSharedBuffer(byteCount: count * 4)
        let add = try ExactDispatch(library.pipeline("vocello_exact_add_float"), threads: (count, 1, 1), per: (256, 1, 1))
        let chain = try runtime.makeChain("Test")
        struct Refused: Error {}
        func submit(
            _ target: any MTLBuffer, _ chain: Metal4Runtime.Chain?, fails: Bool = false
        ) throws -> Metal4Runtime.SubmissionTicket {
            try runtime.submitAsync(temporaryBuffers: [target, one], chain: chain) { encoder, table in
                if fails { throw Refused() }
                let pass = ExactPass(encoder: encoder, table: table)
                for _ in 0 ..< rounds {
                    pass.run(add, [target.gpuAddress, one.gpuAddress, target.gpuAddress])
                    pass.barrier()
                }
            }
        }
        XCTAssertNil(chain.last)
        for index in 0 ..< 12 {
            _ = try submit(sum, chain)
            // Work outside the chain may run at any time.
            if index == 5 { _ = try submit(other, nil) }
            // A submission that was never made leaves the chain as it was.
            if index == 8 { XCTAssertThrowsError(try submit(sum, chain, fails: true)) { XCTAssertTrue($0 is Refused) } }
        }
        let last = try XCTUnwrap(chain.last)
        try runtime.waitForSubmission(last)
        XCTAssertTrue(runtime.hasCompleted(last))
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        let total: [Float] = sum.read(count), once: [Float] = other.read(count)
        XCTAssertTrue(total.allSatisfy { $0 == Float(12 * rounds) })
        XCTAssertTrue(once.allSatisfy { $0 == Float(rounds) })

        let foreign = try TestMetal4Runtime.make().makeChain("Other")
        XCTAssertThrowsError(try submit(sum, foreign))
        XCTAssertNil(foreign.last)
    }

    /// The old and the new cache may never be there together, also while the GPU does other work.
    @MainActor
    func testCacheGrowsOneBufferAtATime() throws {
        let library = try library(accelerator: false), runtime = library.runtime, step = 64, used = 8 * step
        let cache = ExactKeyValueCache(runtime, layers: 6, heads: 4, rowBytes: 64, step: step)
        let sets = runtime.attachedResidencySetCount
        let rows = (0 ..< cache.byteCount(rows: used)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 9) }
        try autoreleasepool { try cache.restore(rows: used, from: runtime.makeSharedBuffer(copying: rows)) }
        XCTAssertEqual(cache.capacity, used)

        // This lasts longer than the growth and does not touch the cache.
        let count = 1 << 19, other = try runtime.makeSharedBuffer(byteCount: 2 * count * 4)
        let copy = try ExactDispatch(library.pipeline("vocello_exact_copy"), threads: (count, 1, 1), per: (256, 1, 1))
        let ticket = try runtime.submitAsync(temporaryBuffers: [other]) { encoder, table in
            let pass = ExactPass(encoder: encoder, table: table)
            for _ in 0 ..< 400 {
                pass.run(copy, [other.gpuAddress, other.gpuAddress.floats(count)])
                pass.barrier()
            }
        }
        let observed = Mutex<[Int]>([])
        try runtime.observingBuffers({ _, bytes in observed.withLock { $0.append(bytes) } }) {
            try cache.reserve(used + 1, keeping: used)
        }
        XCTAssertFalse(runtime.hasCompleted(ticket), "The other work ended before the cache had grown")
        try runtime.waitForSubmission(ticket)
        XCTAssertEqual(cache.capacity, used + step)
        // The start, every new buffer and the end.
        let sizes = observed.withLock { $0 }
        XCTAssertEqual(sizes.count, 2 + cache.keys.count + cache.values.count)
        let most = try XCTUnwrap(sizes.max()) - sizes[0]
        XCTAssertLessThan(most, rows.count / 2, "The old cache is still there")
        let saved = try runtime.makeSharedBuffer(byteCount: rows.count)
        cache.copy(rows: used, to: saved)
        XCTAssertTrue(saved.read(rows.count) as [UInt8] == rows)

        // Without memory nothing is left, and the cache says so until its owner starts again.
        XCTAssertThrowsError(try cache.reserve(1 << 40, keeping: used))
        XCTAssertEqual(cache.capacity, 0)
        XCTAssertTrue(cache.keys.isEmpty && cache.values.isEmpty)
        XCTAssertEqual(runtime.attachedResidencySetCount, sets)
        XCTAssertThrowsError(try cache.reserve(used + 1, keeping: used))
        try cache.reserve(1, keeping: 0)
        XCTAssertEqual(cache.capacity, step)
    }

    /// Reading or filling a buffer leaves it in the caller's autorelease pool, so every
    /// part needs a pool of its own. Otherwise a long reading keeps all its temporary buffers.
    @MainActor
    func testEveryPartReleasesItsTemporaryBuffers() throws {
        let library = try library(accelerator: false), runtime = library.runtime
        let engine = try talkerEngine(runtime, vocabulary: 3_072, endToken: 2_150)
        let files = try [
            Self.writeSyntheticDecoder(), Self.writeSyntheticEncoder(),
            AudioSealMetal4Tests.makeSyntheticAudioSealSafetensors(latentTaps: 7),
            SpeakerEncoderMetal4Tests.makeSyntheticSpeakerEncoder(
                encDim: 2_048, hiddenChannels: 512, seChannels: 128, attnChannels: 128, torchLayout: false
            ),
        ]
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        let prompt = try ExactPrompt(engine: engine, library: library, config: Self.promptConfig)
        let talker = try ExactTalker(engine: engine, library: library)
        let predictor = try ExactPredictor(engine: engine, library: library, settings: .init())
        let generator = try ExactGenerator(
            engine: engine, library: library, config: Self.promptConfig, settings: .init(maximumFrames: 8)
        )
        let decoder = try ExactMimiDecoder(
            weights: MappedSafetensors(file: SafetensorsFile(url: files[0]), device: runtime.device, tensorPrefix: "decoder."),
            library: library
        )
        let codecWeights = try MappedSafetensors(url: files[1], device: runtime.device)
        let speakerWeights = try MappedSafetensors(url: files[3], device: runtime.device)
        let encoder = try ExactMimiEncoder(weights: codecWeights, library: library)
        let seal = try ExactAudioSeal(weightsURL: files[2], library: library)
        let speaker = try ExactSpeakerEncoder(weights: speakerWeights, library: library)

        let input = clone(frames: 5, language: 46, speaker: nil), start = try prompt.build(input)
        let row = [UInt16](repeating: 0x3F80, count: engine.configuration.hiddenSize)
        var noise = Noise(21)
        let codes = (0 ..< 8).map { _ in (0 ..< 16).map { _ in noise.next() % 2_048 } }, sample = noise.floats(16_640, 0.4)
        // Making a part may keep its small parameters, but never its weights.
        let small = 64 << 10, weights = 1 << 20
        let parts: [(name: String, limit: Int, run: () throws -> Void)] = [
            ("new encoder", weights, { _ = try ExactMimiEncoder(weights: codecWeights, library: library) }),
            ("new watermark", weights, { _ = try ExactAudioSeal(weightsURL: files[2], library: library) }),
            ("new speaker", weights, { _ = try ExactSpeakerEncoder(weights: speakerWeights, library: library) }),
            ("prompt", small, { _ = try prompt.build(input) }),
            ("prefill", small, {
                talker.reset()
                _ = try talker.run(embeddings: start.embeddings, rows: start.rows)
            }),
            ("frame", small, { _ = try talker.run(embeddings: row, rows: 1) }),
            ("predictor", small, { _ = try predictor.run(hidden: row, firstCode: row, bits: [1, 2, 3]) }),
            ("generator", small, { _ = try generator.run(input, seed: 7) }),
            ("decoder", small, {
                decoder.reset()
                // Another step size needs another workspace.
                _ = try decoder.decode(codes) + decoder.decode(Array(codes[..<3]))
            }),
            ("new voice", small, {
                decoder.trim()
                try decoder.start(voice: codes)
            }),
            ("known voice", small, { try decoder.start(voice: codes) }),
            ("watermark", small, { _ = try seal.mark(sample) }),
            ("speaker", small, { _ = try speaker.embed(sample) }),
            ("voice codes", small, { _ = try encoder.encode(sample) }),
        ]
        // The driver can free the last buffers a moment after the GPU is done.
        func settledSize() -> Int {
            let deadline = ContinuousClock.now + .seconds(1)
            var size = runtime.device.currentAllocatedSize, unchanged = 0
            while unchanged < 8, ContinuousClock.now < deadline {
                Thread.sleep(forTimeInterval: 0.01)
                let next = runtime.device.currentAllocatedSize
                unchanged = next == size ? unchanged + 1 : 0
                size = next
            }
            return size
        }
        for part in parts {
            let growth = try autoreleasepool {
                // Each command slot keeps memory of its own.
                for _ in 0 ..< runtime.commandSlotCount { try part.run() }
                let before = settledSize()
                for _ in 0 ..< 8 { try part.run() }
                return settledSize() - before
            }
            XCTAssertLessThan(growth, part.limit, part.name)
        }

        // A watermark that is kept for the next reading holds its mapped file and no copy of the weights.
        let before = settledSize()
        let file = try MappedSafetensors(url: files[2], device: runtime.device), mapped = settledSize() - before
        let kept = try ExactAudioSeal(weightsURL: files[2], library: library)
        _ = try autoreleasepool { try kept.mark(sample) }
        XCTAssertLessThan(settledSize() - before - mapped, mapped + weights)
        withExtendedLifetime((file, kept)) {}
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

    // MARK: - Sampler

    private static func digest<T: BinaryInteger>(_ digest: UInt64, _ values: [T]) -> UInt64 {
        values.reduce(digest) { ($0 ^ UInt64(truncatingIfNeeded: $1)) &* 0x100_0000_01B3 }
    }

    /// The draw as MLX ran it, up to its two sums. Its sort takes 1,025 to 2,048 scores in one block and
    /// up to 4,096 in two.
    private struct SeparateDraw {
        let scores, negated, order, probabilities, total, running: any MTLBuffer
        /// Sorted values, their tokens, the split points and the merged values of a sort in two blocks.
        let blocks: [any MTLBuffer]
        private let score, probability, sum, scan: ExactDispatch
        private let sort: [ExactDispatch]
        var buffers: [any MTLBuffer] { [scores, negated, order, probabilities, total, running] + blocks }

        init(
            _ library: ExactKernelLibrary, _ p: ExactParameters, vocabulary: Int, _ settings: ExactSampler.Settings,
            _ constants: ExactSampler.Constants
        ) throws {
            func make(_ count: Int) throws -> any MTLBuffer { try library.runtime.makeSharedBuffer(byteCount: count * 4) }
            (scores, negated, order) = try (make(vocabulary), make(vocabulary), make(vocabulary))
            (probabilities, total, running) = try (make(vocabulary), make(1), make(vocabulary))
            blocks = try vocabulary <= 2_048 ? [] : [make(vocabulary), make(vocabulary), make(3), make(vocabulary)]
            let threads = (vocabulary, 1, 1), quarter = (vocabulary / 4, 1, 1), group = (512, 1, 1)
            let count = try p.add(Int32(vocabulary)), one = try p.add(Int32(1)), two = try p.add(Int32(2))
            let size = try p.add(UInt64(vocabulary)), unused = try p.add(Int32.max)
            score = try ExactDispatch(
                library.pipeline("separate_scores"),
                [(4, try p.add([constants.temperature(settings.temperature), settings.repetitionPenalty]))],
                threads: threads, per: (256, 1, 1)
            )
            sort = try blocks.isEmpty ? [
                ExactDispatch(
                    library.pipeline("carg_block_sort_float32_uint32_bn512_tn4", threads: nil),
                    [(2, count), (3, one), (4, one), (5, unused), (6, unused)], groups: (1, 1, 1), per: group
                ),
            ] : [
                ExactDispatch(
                    library.pipeline("sort_mbsort_float32_uint32_bn512_tn4", threads: nil),
                    [(3, count), (4, one), (5, one), (6, one), (7, size)], groups: (2, 1, 1), per: group
                ),
                ExactDispatch(
                    library.pipeline("partition_mbsort_float32_uint32_bn512_tn4"),
                    [(3, count), (4, two), (5, two)], groups: (1, 1, 1), per: (3, 1, 1)
                ),
                ExactDispatch(
                    library.pipeline("merge_mbsort_float32_uint32_bn512_tn4", threads: nil),
                    [(5, count), (6, two), (7, two)], groups: (2, 1, 1), per: group
                ),
            ]
            probability = try ExactDispatch(
                library.pipeline("separate_probabilities"), [(3, try p.add(UInt32(min(settings.topK, vocabulary))))],
                threads: threads, per: (256, 1, 1)
            )
            sum = try ExactDispatch(
                library.pipeline("all_reduce_sumfloat32", threads: 1_024), [(2, size), (3, size)], threads: quarter, per: quarter
            )
            scan = try ExactDispatch(
                library.pipeline("contig_scan_exclusive_sum_float32_float32", threads: 1_024), [(2, size)], threads: quarter, per: quarter
            )
        }

        func encode(_ pass: ExactPass, logits: any MTLBuffer, flags: any MTLBuffer) {
            func run(_ dispatch: ExactDispatch, _ buffers: [any MTLBuffer]) { pass.run(dispatch, buffers.map(\.gpuAddress)) }
            run(score, [logits, flags, scores, negated])
            pass.barrier()
            if blocks.isEmpty {
                run(sort[0], [negated, order])
            } else {
                run(sort[0], [negated, blocks[0], blocks[1]])
                pass.barrier()
                run(sort[1], [blocks[2], blocks[0], blocks[1]])
                pass.barrier()
                run(sort[2], [blocks[2], blocks[0], blocks[1], blocks[3], order])
            }
            pass.barrier()
            run(probability, [scores, order, probabilities])
            pass.barrier()
            run(sum, [probabilities, total])
            run(scan, [probabilities, running])
            pass.barrier()
        }
    }

    /// Both sorts against the CPU. Scores come in quarter steps, so most of them tie
    /// and the top-k edge falls inside a tie: the lower token must win.
    @MainActor
    func testSamplerKeepsTheFirstOfEveryTieAndDrawsFromTheRunningSum() throws {
        let library = try library(accelerator: false)
        let runtime = library.runtime
        var state: UInt64 = 5
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int(state >> 40)
        }
        enum Row { case ordinary, suppressed, infinite }
        var digests: [UInt64] = []
        for (vocabulary, constants, penalty) in [(2_048, ExactSampler.Constants.source, Float(1)), (3_072, .arrays, 1.05)] {
            let settings = ExactSampler.Settings(temperature: 0.9, topK: 50, repetitionPenalty: penalty)
            var digest: UInt64 = 0xCBF2_9CE4_8422_2325
            let parameters = try ExactParameters(runtime)
            let sampler = try ExactSampler(library, parameters, vocabulary: vocabulary, settings: settings, constants: constants)
            let steps = try SeparateDraw(library, parameters, vocabulary: vocabulary, settings, constants)
            let draws: [(UInt32, Row)] = [
                (0, .ordinary), (.max, .ordinary), (0x1234_5678, .ordinary), (0x8000_0000, .ordinary),
                (0xF000_0001, .ordinary), (0x9000_0000, .suppressed), (0x9000_0000, .infinite),
            ]
            for (draw, kind) in draws {
                let raw = (0 ..< vocabulary).map { token in
                    let value = Float(next() % 41 - 20) / 4
                    return kind == .infinite && token % 40 == 7 ? Float.infinity : value
                }
                let flags = (0 ..< vocabulary).map { _ in
                    let flag = UInt8([1, 2, 3, 0, 0, 0, 0, 0][next() % 8])
                    return kind == .suppressed ? flag | 1 : flag
                }
                let logits = try runtime.makeSharedBuffer(copying: raw.map(ExactLayerBuilder.bfloat16))
                let marks = try runtime.makeSharedBuffer(copying: flags), bits = try runtime.makeSharedBuffer(copying: [draw])
                let out = try runtime.makeSharedBuffer(byteCount: 8)
                try runtime.submitAndWait(
                    temporaryBuffers: steps.buffers + [logits, marks, bits, out, parameters.buffer]
                ) { encoder, table in
                    let pass = ExactPass(encoder: encoder, table: table)
                    steps.encode(pass, logits: logits, flags: marks)
                    sampler.encode(
                        pass, logits: logits.gpuAddress, flags: marks.gpuAddress, bits: bits.gpuAddress,
                        token: out.gpuAddress, point: out.gpuAddress + 4
                    )
                }
                let scores = zip(raw, flags).map { value, flag in
                    var x = flag & 1 == 1 ? -Float.infinity : value
                    if flag & 2 == 2 { x = x < 0 ? x * settings.repetitionPenalty : x / settings.repetitionPenalty }
                    return x / settings.temperature
                }
                XCTAssertEqual(steps.scores.read(vocabulary), scores)
                let order = (0 ..< vocabulary).sorted { (scores[$0], $1) > (scores[$1], $0) }
                XCTAssertEqual(steps.order.read(vocabulary) as [UInt32], order.map(UInt32.init), "\(vocabulary)")
                XCTAssertEqual(scores[order[49]], scores[order[50]], "the edge must fall inside a tie")

                let probabilities: [Float] = steps.probabilities.read(vocabulary)
                let kept = Set(order.prefix(50)), best = scores[order[0]]
                for token in 0 ..< vocabulary {
                    // An infinite best score shares the weight between its equals. When
                    // everything is suppressed, that is the whole vocabulary.
                    let score = kept.contains(token) ? scores[token] : -.infinity
                    let expected: Float = best.isInfinite ? (score == best ? 1 : 0) : exp(score - best)
                    XCTAssertEqual(probabilities[token], expected, accuracy: expected * 3e-7)
                }
                let running: [Float] = steps.running.read(vocabulary), total = (steps.total.read(1) as [Float])[0]
                let sum = probabilities.reduce(0, +)
                XCTAssertEqual(total, sum, accuracy: sum * 1e-5)
                XCTAssertEqual(running[0], 0)
                XCTAssertEqual(running[vocabulary - 1] + probabilities[vocabulary - 1], sum, accuracy: sum * 1e-5)
                let point = min(Float(draw) / constants.range.divisor, constants.range.ceiling) * total
                XCTAssertEqual((out.read(2) as [Float])[1], point)
                let token = Int((out.read(1) as [UInt32])[0])
                XCTAssertEqual(token, (running.firstIndex { $0 > point } ?? vocabulary) - 1)
                digest = Self.digest(digest, (probabilities + running + [total, point]).map(\.bitPattern))
            }
            digests.append(digest)
        }
        // The order of the FP32 additions decides these.
        checkDigests(digests, [1_174_566_153_410_243_195, 14_328_330_929_664_190_056], library)
        XCTAssertThrowsError(try ExactSampler(
            library, ExactParameters(runtime), vocabulary: 2_048, settings: .init(repetitionPenalty: 1.05), constants: .source
        ))
    }

    /// Scores and flags that are hard to draw from: ties, zeros of both signs, tiny numbers, infinite
    /// ones and some that are no numbers.
    private static func hardRows(_ vocabulary: Int, seed: UInt64) -> [(name: String, logits: [UInt16], flags: [UInt8])] {
        var noise = Noise(seed)
        func unit() -> Float { Float(noise.next()) / 4_294_967_296 }
        // A few high scores over a wide floor, as a model gives them.
        func score() -> Float { -12 + 9 * unit() + (unit() > 0.98 ? 14 * unit() : 0) }
        func zero() -> Float { noise.next() % 2 == 0 ? -0.0 : 0 }
        let kinds: [(String, (Int) -> Float)] = [
            ("model", { _ in score() }), ("ties", { _ in Float(noise.next() % 41) / 4 - 5 }), ("equal", { _ in -1.5 }),
            ("narrow", { _ in unit() * 0.02 }), ("one high", { $0 == vocabulary - 3 ? 40 : -10 }),
            ("zeros at the edge", { _ in noise.next() % 60 == 0 ? 1 : zero() }),
            // BF16 numbers below the smallest normal one, of both signs.
            ("tiny", { _ in Float(bitPattern: ((noise.next() % 2) << 15 | noise.next() % 0x90) << 16) }),
            ("infinite", { $0 % 40 == 7 ? .infinity : score() }), ("many infinite", { $0 % 7 == 3 ? .infinity : score() }),
            ("minus infinite", { $0 % 3 == 0 ? -.infinity : score() }), ("some no numbers", { $0 % 50 == 9 ? .nan : score() }),
            ("no numbers", { _ in .nan }),
        ]
        let flags: [(String, () -> UInt8)] = [
            ("plain", { 0 }), ("spoken and suppressed", { [1, 2, 3, 0, 0, 0, 0, 0][Int(noise.next() % 8)] }),
            ("few allowed", { noise.next() % 100 == 0 ? 0 : 1 }), ("none allowed", { 1 }),
        ]
        return kinds.enumerated().flatMap { index, kind in
            // All flags for the scores of a model, two kinds of them for the others.
            (index == 0 ? flags : [flags[0], flags[1 + index % 3]]).map { flag in
                (
                    "\(kind.0), \(flag.0)", (0 ..< vocabulary).map { UInt16(kind.1($0).bitPattern >> 16) },
                    (0 ..< vocabulary).map { _ in flag.1() }
                )
            }
        }
    }

    /// One kernel does the whole draw. It must give the token and the point of MLX's steps, also from
    /// random bits next to a step of the running sum, where one other last bit changes the token.
    @MainActor
    func testJoinedDrawMatchesItsSeparateSteps() throws {
        let library = try library(accelerator: false), runtime = library.runtime, count = 160
        var noise = Noise(5)
        let settings: [(Int, ExactSampler.Constants, ExactSampler.Settings)] = [
            (2_048, .source, .init()), (3_072, .arrays, .init(repetitionPenalty: 1.05)),
            (2_048, .source, .init(temperature: 0.37, topK: 1)),
            (3_072, .arrays, .init(temperature: 1.6, topK: 1_000, repetitionPenalty: 1.3)),
            (1_152, .arrays, .init(topK: 5_000, repetitionPenalty: 0.8)), (4_096, .arrays, .init(topK: 7)),
        ]
        for (index, (vocabulary, constants, setting)) in settings.enumerated() {
            let range = constants.range
            for row in Self.hardRows(vocabulary, seed: UInt64(17 + index)) {
                try autoreleasepool {
                    let p = try ExactParameters(runtime)
                    let steps = try SeparateDraw(library, p, vocabulary: vocabulary, setting, constants)
                    let logits = try runtime.makeSharedBuffer(copying: row.logits)
                    let flags = try runtime.makeSharedBuffer(copying: row.flags)
                    try runtime.submitAndWait(temporaryBuffers: steps.buffers + [logits, flags, p.buffer]) { encoder, table in
                        steps.encode(ExactPass(encoder: encoder, table: table), logits: logits, flags: flags)
                    }
                    let running: [Float] = steps.running.read(vocabulary), total = (steps.total.read(1) as [Float])[0]
                    var draws: [UInt32] = [0, 1, .max, .max - 1, 0x8000_0000]
                    var edges = (1 ..< vocabulary).filter { running[$0] != running[$0 - 1] && total.isFinite }
                    while !edges.isEmpty, draws.count < count - 40 {
                        let edge = running[edges.remove(at: Int(noise.next()) % edges.count)]
                        let middle = Double(edge) / Double(total) * Double(range.divisor), size = max(1, middle / 16_777_216)
                        for step in -2 ... 2 { draws.append(UInt32(min(max(middle + Double(step) * size, 0), 4_294_967_295))) }
                    }
                    while draws.count < count { draws.append(noise.next()) }

                    let bits = try runtime.makeSharedBuffer(copying: draws)
                    // The tokens, then the points.
                    let expected = try runtime.makeSharedBuffer(byteCount: count * 8)
                    let actual = try runtime.makeSharedBuffer(byteCount: count * 8)
                    let sampler = try ExactSampler(library, p, vocabulary: vocabulary, settings: setting, constants: constants)
                    let search = try ExactDispatch(
                        library.pipeline("separate_search"),
                        [(5, try p.add([UInt32(vocabulary), range.divisor.bitPattern, range.ceiling.bitPattern]))],
                        threads: (count, 1, 1), per: (32, 1, 1)
                    )
                    try runtime.submitAndWait(
                        temporaryBuffers: steps.buffers + [logits, flags, bits, expected, actual, p.buffer]
                    ) { encoder, table in
                        let pass = ExactPass(encoder: encoder, table: table)
                        pass.run(search, [
                            steps.running.gpuAddress, steps.total.gpuAddress, expected.gpuAddress,
                            expected.gpuAddress.floats(count), bits.gpuAddress,
                        ])
                        for draw in 0 ..< count {
                            sampler.encode(
                                pass, logits: logits.gpuAddress, flags: flags.gpuAddress, bits: bits.gpuAddress.floats(draw),
                                token: actual.gpuAddress.floats(draw), point: actual.gpuAddress.floats(count + draw)
                            )
                        }
                    }
                    let name = "\(vocabulary), \(setting.topK) kept, \(row.name)"
                    XCTAssertEqual(actual.read(count) as [UInt32], expected.read(count), name)
                    // Points that are no numbers have no fixed bits.
                    func points(_ buffer: any MTLBuffer) -> [UInt32] {
                        (buffer.read(count, atByte: count * 4) as [Float]).map { $0.isNaN ? 0x7FC0_0000 : $0.bitPattern }
                    }
                    XCTAssertEqual(points(actual), points(expected), name)
                }
            }
        }
    }

    // MARK: - Predictor

    /// The predictor uses MLX's many-row rotary kernel for one row too, because the
    /// single-row kernel cannot write into the cache. Both must give the same bits.
    @MainActor
    func testBothRotaryKernelsAgreeForOneRow() throws {
        let library = try library(accelerator: false), runtime = library.runtime
        guard runtime.device.architecture.name == "applegpu_g18g" else {
            throw XCTSkip("MLX's kernel has fast math, so it gives the digits of the reference only on its GPU")
        }
        var seen: Set<URL> = []
        let source = try Self.expand(
            "#pragma METAL fp math_mode(fast)\n#include <metal_stdlib>\n#include \"../Upstream/rope.metal\"\n", in: Self.kernels("Base"), &seen
        )
        let mlx = try ExactKernelLibrary(
            runtime: runtime, base: [runtime.device.makeLibrary(source: source, options: Self.options)] + shared().base, accelerator: []
        )
        let (heads, dim, stride, base) = (8, 128, 17, Float(1_000_000))
        var state: UInt64 = 3
        let x: [UInt16] = (0 ..< heads * dim).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return ExactLayerBuilder.bfloat16(Float(Int32(truncatingIfNeeded: state >> 32)) / Float(1 << 28))
        }
        let input = try runtime.makeSharedBuffer(copying: x)
        let parameters = try ExactParameters(runtime)
        let layers = ExactLayerBuilder(library: library, parameters: parameters, epsilon: 1e-6)
        for position in 0 ..< stride {
            let single = try ExactDispatch(
                mlx.pipeline("rope_single_bfloat16", [.flag(1, true), .flag(2, false), .flag(3, false)], threads: 1_024),
                [
                    (2, try parameters.add(Int32(position))), (3, try parameters.add(Float(1))),
                    (4, try parameters.add(Int64(dim))), (10, try parameters.add(log2(base))),
                ],
                threads: (dim / 2, heads, 1), per: (dim / 2, heads, 1)
            )
            let many = try layers.rotary(heads: heads, dim: dim, rows: 1, first: position, stride: stride, base: base)
            let one = try runtime.makeSharedBuffer(byteCount: heads * dim * 2)
            let cache = try runtime.makeSharedBuffer(byteCount: heads * stride * dim * 2)
            try runtime.submitAndWait(temporaryBuffers: [input, one, cache, parameters.buffer]) { encoder, table in
                single.encode(encoder, table, [input.gpuAddress, one.gpuAddress])
                many.encode(encoder, table, [input.gpuAddress, cache.gpuAddress])
            }
            let a = unsafe UnsafeBufferPointer(start: one.contents().assumingMemoryBound(to: UInt16.self), count: heads * dim)
            let b = unsafe UnsafeBufferPointer(
                start: cache.contents().assumingMemoryBound(to: UInt16.self), count: heads * stride * dim
            )
            var wrong = 0
            for head in 0 ..< heads {
                for i in 0 ..< dim where unsafe a[head * dim + i] != b[head * stride * dim + i] { wrong += 1 }
            }
            XCTAssertEqual(wrong, 0, "position \(position)")
            XCTAssertEqual(unsafe Array(a) == x, position == 0)
        }
    }

    /// With one kept token both engines pick the best code. The separate FP32
    /// predictor must pick the same one, or one within BF16 error of it: here a
    /// single code differs, by two BF16 steps. The CPU checks the embedding sum exactly.
    @MainActor
    func testPredictorFollowsTheFP32EngineAndAddsItsEmbeddings() throws {
        let library = try library(accelerator: false)
        let engine = try talkerEngine(library.runtime)
        let shape = engine.configuration, width = shape.hiddenSize
        func float(_ value: UInt16) -> Float { Float(bitPattern: UInt32(value) << 16) }
        func row(_ table: Metal4TalkerEngine.EmbeddingWeights, _ index: Int) -> [UInt16] {
            guard case .dense(let address, isF32: false) = table.encoding else { return [] }
            let start = Int(address - engine.mapped.buffer.gpuAddress) + index * width * 2
            return unsafe Array(UnsafeBufferPointer(
                start: engine.mapped.buffer.contents().advanced(by: start).assumingMemoryBound(to: UInt16.self), count: width
            ))
        }
        let greedy = try ExactPredictor(engine: engine, library: library, settings: .init(topK: 1))
        let drawing = try ExactPredictor(engine: engine, library: library, settings: .init())
        var state = ExactRandomState(seed: 9), digest: UInt64 = 0xCBF2_9CE4_8422_2325, drawn = Set<UInt32>()
        var (compared, agreed) = (0, 0)
        for frame in 0 ..< 6 {
            let hidden = (0 ..< width).map { _ in ExactLayerBuilder.bfloat16(Float(Int32(bitPattern: state.next())) / Float(1 << 31)) }
            let first = row(engine.codecEmbedding, frame * 7), bits = (0 ..< greedy.passes).map { _ in state.next() }
            let best = try greedy.run(hidden: hidden, firstCode: first, bits: bits)
            let expected = try engine.runCodePredictor(talkerHidden: hidden.map(float), code0: Int32(frame * 7))
            // After a different code the passes no longer have the same input.
            for (pass, code) in best.codes.enumerated() {
                let scores = greedy.trace(pass: pass).logits.map(float), top = scores.max() ?? 0
                XCTAssertEqual(scores[Int(code)], top)
                XCTAssertLessThan(top - scores[Int(expected[pass])], top * 0.05, "frame \(frame), pass \(pass)")
                compared += 1
                guard Int32(code) == expected[pass] else { break }
                agreed += 1
            }
            let output = try drawing.run(hidden: hidden, firstCode: first, bits: bits)
            XCTAssertEqual(output.codes, try drawing.run(hidden: hidden, firstCode: first, bits: bits).codes)
            var total = first
            for (pass, code) in output.codes.enumerated() {
                total = zip(total, row(engine.cpCodecEmbeddings[pass], Int(code))).map { ExactLayerBuilder.bfloat16(float($0) + float($1)) }
                let trace = drawing.trace(pass: pass)
                digest = Self.digest(Self.digest(digest, trace.logits), [trace.point.bitPattern])
            }
            XCTAssertEqual(output.embedding, total)
            digest = Self.digest(Self.digest(digest, output.codes), output.embedding)
            drawn.formUnion(output.codes)
        }
        XCTAssertGreaterThan(drawn.count, 12)
        XCTAssertGreaterThanOrEqual(agreed, compared - 1)
        checkDigests([digest], [9_150_727_048_637_856_913], library)
    }

    @MainActor
    func testPredictorRefusesDrawsItCannotReproduce() throws {
        let library = try library(accelerator: false)
        let engine = try talkerEngine(library.runtime)
        for settings in [
            ExactSampler.Settings(repetitionPenalty: 1.05), .init(topK: 2_048), .init(topK: 0), .init(temperature: 0),
        ] {
            XCTAssertThrowsError(try ExactPredictor(engine: engine, library: library, settings: settings), "\(settings)")
        }
        let predictor = try ExactPredictor(engine: engine, library: library, settings: .init())
        let row = [UInt16](repeating: 0x3F80, count: 512)
        XCTAssertThrowsError(try predictor.run(hidden: row, firstCode: row, bits: [1]))
        XCTAssertThrowsError(try predictor.run(hidden: [], firstCode: row, bits: [1, 2, 3]))
    }

    // MARK: - Prompt and free generation

    private static let promptConfig = Metal4Qwen3Config(
        ttsPadTokenId: 61, ttsBosTokenId: 62, ttsEosTokenId: 63,
        talkerConfig: .init(
            codecThinkId: 40, codecNothinkId: 41, codecThinkBosId: 42, codecThinkEosId: 43, codecPadId: 44, codecBosId: 45
        )
    )

    private func clone(text: Int = 40, frames: Int, language: Int32?, speaker: [Float]?) -> ExactPrompt.Request {
        ExactPrompt.Request(
            role: Self.role, text: .clone(script(text), codes: Self.codes(frames)), language: language,
            speaker: speaker.map { .values($0) }
        )
    }

    private static let role: [Int32] = [1, 2, 3]
    /// What follows the script in an assistant turn.
    private static let ending: [Int32] = [9, 3, 1, 2, 3]

    private func script(_ count: Int) -> [Int32] { (0 ..< count).map { Int32($0 * 7 % 60) } }

    private static func codes(_ frames: Int) -> [[Int32]] {
        (0 ..< frames).map { frame in (0 ..< 4).map { Int32((frame * 4 + $0) * 13 % 40) } }
    }

    /// A row of a code embedding table, straight from the mapped file.
    private static func codeRow(_ engine: Metal4TalkerEngine, group: Int, _ index: Int) throws -> [UInt16] {
        let width = engine.configuration.hiddenSize
        let weights = group == 0 ? engine.codecEmbedding : engine.cpCodecEmbeddings[group - 1]
        let address = try XCTUnwrap(weights.bfloatTable(width: width))
        return engine.mapped.buffer.read(width, atByte: Int(address - engine.mapped.buffer.gpuAddress) + index * width * 2)
    }

    /// The CPU adds the tables on its own, so a row in the wrong place, a missing
    /// addition or a different order of additions cannot pass. The text rows follow
    /// the FP32 engine within BF16 error.
    @MainActor
    func testPromptPlacesAndAddsEveryRow() throws {
        for library in try everyPath() {
            checkDigests([
                try checkPrompt(library, text: 40, route: .split(partitions: 8)),
                try checkPrompt(library, text: 520, route: .accelerated(rowBlock: 64)),
            ], [6_920_195_912_087_687_111, 2_707_513_096_388_628_885], library)
        }
    }

    /// Returns a digest of the prompts built with this many text tokens.
    @MainActor
    private func checkPrompt(_ library: ExactKernelLibrary, text count: Int, route: Rules.Product) throws -> UInt64 {
        var digest: UInt64 = 0xCBF2_9CE4_8422_2325
        let engine = try talkerEngine(library.runtime)
        let width = engine.configuration.hiddenSize, frames = 5
        XCTAssertEqual(try Rules.product(rows: count, inputs: width, outputs: width), route)
        func float(_ value: UInt16) -> Float { Float(bitPattern: UInt32(value) << 16) }
        func sum(_ a: [UInt16], _ b: [UInt16]) -> [UInt16] { zip(a, b).map(ExactLayerBuilder.sum) }
        func table(_ group: Int, _ index: Int32) throws -> [UInt16] { try Self.codeRow(engine, group: group, Int(index)) }
        func close(_ row: [UInt16], _ expected: [Float], _ label: String) {
            let scale = expected.map(abs).max() ?? 0
            let error = zip(row, expected).map { abs(float($0) - $1) }.max() ?? .infinity
            XCTAssertLessThan(error, scale * 0.05, label)
        }
        let prompt = try ExactPrompt(engine: engine, library: library, config: Self.promptConfig)
        // BF16 holds each of these exactly.
        let speaker = (0 ..< width).map { Float($0) / Float(width) - 0.5 }

        let codes = Self.codes(frames)
        for (language, voice) in [(Int32(46), speaker), (nil, speaker), (nil, nil)] as [(Int32?, [Float]?)] {
            let input = clone(text: count, frames: frames, language: language, speaker: voice)
            let output = try prompt.build(input)
            let opening: [Int32] = language.map { [40, 42, $0, 43] } ?? [41, 42, 43]
            let prefix = opening.count + (voice == nil ? 0 : 1) + 1
            XCTAssertEqual(output.rows, 3 + prefix + count + 2 + frames)
            XCTAssertEqual(output.embeddings.count, output.rows * width)
            func row(_ index: Int) -> [UInt16] { Array(output.embeddings[index * width ..< (index + 1) * width]) }

            for (index, code) in opening.enumerated() {
                XCTAssertEqual(row(3 + index), sum(output.pad, try table(0, code)), "opening \(index)")
            }
            if let voice {
                XCTAssertEqual(row(3 + opening.count), sum(output.pad, voice.map { UInt16($0.bitPattern >> 16) }))
            }
            let voiceRow = 3 + prefix + count + 1
            XCTAssertEqual(row(voiceRow), sum(try table(0, 45), output.pad))
            XCTAssertTrue(output.following.isEmpty)
            for frame in 0 ..< frames {
                var total = try table(0, codes[frame][0])
                for group in 1 ..< 4 { total = sum(total, try table(group, codes[frame][group])) }
                XCTAssertEqual(row(voiceRow + 1 + frame), sum(total, output.pad), "frame \(frame)")
            }

            let reference = try engine.embedTextProjected(tokenIDs: Self.role + script(count) + [63, 62, 61])
            func text(_ index: Int, plus code: Int32? = nil) throws -> [Float] {
                let added = try code.map { try table(0, $0).map(float) } ?? [Float](repeating: 0, count: width)
                return zip(reference[index * width ..< (index + 1) * width], added).map { $0 + $1 }
            }
            for index in 0 ..< 3 { close(row(index), try text(index), "role \(index)") }
            for index in 0 ... count { close(row(3 + prefix + index), try text(3 + index, plus: 44), "text \(index)") }
            close(row(2 + prefix), try text(count + 4, plus: 44), "start")
            close(output.pad, try text(count + 5), "pad")
            digest = Self.digest(digest, output.embeddings)
        }
        return digest
    }

    /// A script given before the speech must stand where the text of a Clone stands,
    /// without the turn's ending. A streamed one leaves its first token on the codec
    /// start and hands over the others in order, then the end of the text.
    @MainActor
    func testPromptLaysOutTheModesWithoutATranscript() throws {
        let library = try library(accelerator: false)
        let engine = try talkerEngine(library.runtime), width = engine.configuration.hiddenSize
        let prompt = try ExactPrompt(engine: engine, library: library, config: Self.promptConfig)
        func rows(_ values: [UInt16]) -> [[UInt16]] {
            stride(from: 0, to: values.count, by: width).map { Array(values[$0 ..< $0 + width]) }
        }
        func sum(_ a: [UInt16], _ b: [UInt16]) -> [UInt16] { zip(a, b).map(ExactLayerBuilder.sum) }
        // A script alone, or an instruction without the role behind it, takes another
        // kernel than the longer list. So projecting the wrong list changes the rows.
        let text = script(28), turn = Self.role + text + Self.ending, instruction = Array(script(30).reversed())
        func kernel(_ rows: Int) throws -> Rules.Product { try Rules.product(rows: rows, inputs: width, outputs: width) }
        XCTAssertNotEqual(try kernel(text.count), try kernel(turn.count))
        XCTAssertNotEqual(try kernel(instruction.count), try kernel(instruction.count + Self.role.count))
        func build(_ text: ExactPrompt.Request.Text, instruction: [Int32] = [], speaker: ExactPrompt.Request.Speaker? = .token(17)) throws -> ExactPrompt.Output {
            try prompt.build(.init(instruction: instruction, role: Self.role, text: text, language: 46, speaker: speaker))
        }
        let clone = rows(try build(.clone(turn, codes: Self.codes(1))).embeddings)
        let whole = try build(.whole(turn)), streamed = try build(.streamed(turn))
        let opening = 3 + 4 + 1 + 1

        XCTAssertEqual(whole.rows, opening + text.count + 2)
        XCTAssertTrue(whole.following.isEmpty)
        let wholeRows = rows(whole.embeddings)
        XCTAssertEqual(Array(wholeRows[..<opening]), Array(clone[..<opening]))
        XCTAssertEqual(Array(wholeRows[opening ..< opening + text.count]), Array(clone[opening + 3 ..< opening + 3 + text.count]))
        // The end of the text, then the codec start.
        XCTAssertEqual(Array(wholeRows.suffix(2)), Array(clone[opening + turn.count ..< opening + turn.count + 2]))

        XCTAssertEqual(streamed.rows, opening + 1)
        let start = try Self.codeRow(engine, group: 0, 45), codecPad = try Self.codeRow(engine, group: 0, 44)
        XCTAssertEqual(Array(rows(streamed.embeddings)[..<opening]), Array(clone[..<opening]))
        let later = rows(streamed.following)
        XCTAssertEqual(later.count, text.count)
        for (index, row) in later.enumerated() {
            XCTAssertEqual(sum(row, codecPad), wholeRows[opening + 1 + index], "later text \(index)")
        }
        // The first token never appears among the later rows. Moved to the end, it does.
        let turned = try build(.streamed(Self.role + text.dropFirst() + text.prefix(1) + Self.ending))
        XCTAssertEqual(rows(streamed.embeddings).last, sum(rows(turned.following)[text.count - 2], start))

        // An instruction moves every other row down and changes none of them.
        let instructed = try build(.whole(turn), instruction: instruction)
        XCTAssertEqual(instructed.rows, instruction.count + whole.rows)
        XCTAssertEqual(Array(rows(instructed.embeddings)[instruction.count...]), wholeRows)
        let read = rows(try build(.clone(instruction, codes: Self.codes(1))).embeddings)
        for index in instruction.indices {
            XCTAssertEqual(sum(rows(instructed.embeddings)[index], codecPad), read[opening + index], "instruction \(index)")
        }
        // A Built-in Voice adds a row of the codec table. Voice Design has no such row.
        XCTAssertEqual(wholeRows[opening - 2], sum(whole.pad, try Self.codeRow(engine, group: 0, 17)))
        let design = rows(try build(.whole(turn), speaker: nil).embeddings)
        XCTAssertEqual(design, Array(wholeRows[..<(opening - 2)]) + Array(wholeRows[(opening - 1)...]))

        // A script of one token leaves only the end for the first frame.
        let single = Self.role + text.prefix(1) + Self.ending
        let short = try build(.streamed(single)), shortWhole = rows(try build(.whole(single)).embeddings)
        XCTAssertEqual(short.rows, opening + 1)
        XCTAssertEqual(shortWhole.count, opening + 3)
        XCTAssertEqual(sum(short.following, codecPad), shortWhole[opening + 1])
        let made = [whole.embeddings, streamed.embeddings, streamed.following, instructed.embeddings]
        checkDigests([made.reduce(0xCBF2_9CE4_8422_2325) { Self.digest($0, $1) }], [5_407_507_536_547_474_981], library)

        for bad in [Self.role + Self.ending, [1, 2, 4] + text + Self.ending, Self.role + text + [9, 3, 1, 2, 4], []] {
            XCTAssertThrowsError(try build(.whole(bad)))
            XCTAssertThrowsError(try build(.streamed(bad)))
        }
        XCTAssertThrowsError(try build(.whole(turn), instruction: [64]))
        XCTAssertThrowsError(try build(.whole(turn), speaker: .token(64)))
        XCTAssertThrowsError(try build(.clone(text, codes: Self.codes(1)), instruction: instruction))
    }

    @MainActor
    func testPromptRefusesInputsOutsideTheModel() throws {
        let library = try library(accelerator: false)
        let prompt = try ExactPrompt(engine: try talkerEngine(library.runtime), library: library, config: Self.promptConfig)
        let good = clone(frames: 2, language: nil, speaker: nil)
        func refuses(role: [Int32]? = nil, text: [Int32]? = nil, language: Int32? = nil, speaker: [Float]? = nil, codes: [[Int32]]? = nil) {
            let input = ExactPrompt.Request(
                role: role ?? Self.role, text: .clone(text ?? script(40), codes: codes ?? Self.codes(2)), language: language,
                speaker: speaker.map { .values($0) }
            )
            XCTAssertThrowsError(try prompt.build(input))
        }
        refuses(role: [1, 2])
        refuses(text: [])
        refuses(text: [64])
        refuses(text: [-1])
        refuses(language: 64)
        refuses(speaker: [1])
        refuses(speaker: [Float](repeating: .nan, count: 512))
        refuses(codes: [])
        refuses(codes: [[1, 2, 3]])
        refuses(codes: [[1, 2], [3, 4]])
        refuses(codes: [[1, 2, 3, 2_048]])
        refuses(codes: [[64, 2, 3, 4]])
        XCTAssertEqual(try prompt.build(good).rows, 3 + 4 + 41 + 1 + 2)
    }

    /// The GPU keeps the flags from one frame to the next.
    @MainActor
    func testMarksSuppressControlTokensAndPenaliseSpokenCodes() throws {
        let library = try library(accelerator: false), runtime = library.runtime
        for end in [2_150, 7] {
            var expected = ExactGenerator.marks(3_072, end: end)
            XCTAssertEqual(expected.indices.filter { expected[$0] != 0 }, Array(Set(2_048 ..< 3_072).union([end])).sorted())
            let flags = try runtime.makeSharedBuffer(copying: expected)
            for (token, canEnd) in [(9, false), (9, false), (0, true), (end, true), (3_071, true)] {
                let parameters = try ExactParameters(runtime)
                let mark = try ExactDispatch(
                    library.pipeline("vocello_exact_mark"),
                    [(2, try parameters.add([UInt32(end), canEnd ? 1 : 0]))], threads: (1, 1, 1), per: (1, 1, 1)
                )
                let drawn = try parameters.add(UInt32(token))
                try runtime.submitAndWait(temporaryBuffers: [flags, parameters.buffer]) { encoder, table in
                    mark.encode(encoder, table, [drawn, flags.gpuAddress])
                }
                expected[token] |= 2
                if canEnd { expected[end] &= ~1 }
                XCTAssertEqual(flags.read(3_072), expected)
            }
        }
    }

    /// The test feeds the drawn codes back on its own: the CPU adds their tables and
    /// the pad, and the predictor gets the keys in the order that 3.2.1 split them.
    @MainActor
    func testGeneratorRunsFromItsSeedAndStopsAtTheEndToken() throws {
        for library in try everyPath() { try checkGenerator(library) }
    }

    @MainActor
    private func checkGenerator(_ library: ExactKernelLibrary) throws {
        func generator(end: Int = 2_150, frames: Int = 8) throws -> ExactGenerator {
            try ExactGenerator(
                engine: try talkerEngine(library.runtime, vocabulary: 3_072, endToken: end), library: library,
                config: Self.promptConfig, settings: .init(maximumFrames: frames)
            )
        }
        let input = clone(frames: 5, language: 46, speaker: nil)
        let free = try generator()
        let first = try free.run(input, seed: 7)
        XCTAssertFalse(first.ended)
        XCTAssertEqual(first.frames.count, 8)
        XCTAssertTrue(first.frames.allSatisfy { $0.count == 4 && $0.allSatisfy { $0 < 2_048 } })
        XCTAssertNotEqual(try free.run(input, seed: 8).frames, first.frames)
        XCTAssertEqual(try free.run(input, seed: 7).frames, first.frames)

        // Each frame must read only what this path produced. A streamed script adds
        // its next token to each frame until it ends, then the pad.
        let engine = try talkerEngine(library.runtime, vocabulary: 3_072, endToken: 2_150)
        let prompt = try ExactPrompt(engine: engine, library: library, config: Self.promptConfig)
        let talker = try ExactTalker(engine: engine, library: library)
        let predictor = try ExactPredictor(engine: engine, library: library, settings: .init())
        let streamed = ExactPrompt.Request(
            role: Self.role, text: .streamed(Self.role + script(4) + Self.ending), language: 46, speaker: .token(17)
        )
        let streamedFrames = try free.run(streamed, seed: 7).frames
        XCTAssertEqual(streamedFrames.count, 8)
        for (request, frames, texts) in [(input, first.frames, 0), (streamed, streamedFrames, 4)] {
            let start = try prompt.build(request), width = engine.configuration.hiddenSize
            XCTAssertEqual(start.following.count, texts * width)
            talker.reset()
            var random = ExactRandomState(seed: 7), row = start.embeddings
            for (index, frame) in frames.enumerated() {
                let state = try talker.run(embeddings: row, rows: index == 0 ? start.rows : 1)
                _ = random.next()
                let rest = try predictor.run(
                    hidden: state.hidden, firstCode: Self.codeRow(engine, group: 0, Int(frame[0])),
                    bits: (0 ..< 3).map { _ in random.next() }
                )
                XCTAssertEqual(rest.codes, Array(frame[1...]), "frame \(index)")
                let text = index < texts ? Array(start.following[index * width ..< (index + 1) * width]) : start.pad
                row = zip(rest.embedding, text).map(ExactLayerBuilder.sum)
            }
        }

        // Name a drawn code as the end token. The speech ends there or never draws it.
        let codes = first.frames.map { $0[0] }
        let stop = try XCTUnwrap((2 ..< codes.count).first { !codes[..<$0].contains(codes[$0]) })
        let ended = try generator(end: Int(codes[stop])).run(input, seed: 7)
        XCTAssertEqual(ended.ended, ended.frames.count < 8)
        XCTAssertFalse(ended.frames.contains { $0[0] == codes[stop] })
        // Another end token changes which tokens can be drawn, but not the ones drawn here.
        XCTAssertEqual(ended.frames, Array(first.frames[..<stop]))
        // Neither of the first two frames can end the speech.
        for frame in 0 ..< 2 {
            let early = try generator(end: Int(codes[frame]), frames: 2).run(input, seed: 7)
            XCTAssertFalse(early.ended)
            XCTAssertEqual(early.frames.count, 2)
        }
        checkDigests([Self.digest(0xCBF2_9CE4_8422_2325, first.frames.flatMap { $0 })], [11_301_300_676_930_001_107], library)

        var grown: [[UInt32]] = []
        // Frames that wait on the GPU change nothing, nor does a take that was left in the middle.
        try free.start(streamed, seed: 3)
        for _ in 0 ..< 3 { XCTAssertNotNil(try free.next()) }
        try free.start(input, seed: 7)
        for (index, frame) in first.frames.enumerated() { XCTAssertEqual(try free.next(ahead: index % 3), frame) }
        XCTAssertNil(try free.next())
        XCTAssertNil(try free.next())
        XCTAssertFalse(free.ended)
        XCTAssertEqual(try generator(frames: 0).run(input, seed: 7).frames, [])

        // The key and value cache has to grow in this take while the frame before is still on the GPU.
        let long = clone(text: 112, frames: 5, language: 46, speaker: nil)
        XCTAssertEqual(try prompt.build(long).rows, ExactTalker.cacheStep - 1)
        for wait in [0, 1] {
            try free.start(long, seed: 7)
            let frames = try (0 ..< 8).map { _ in try XCTUnwrap(free.next(ahead: wait)) }
            if wait == 0 { grown = frames } else { XCTAssertEqual(frames, grown) }
        }
    }

    /// Neither the decoder nor the frames beside it may change what the other computes.
    @MainActor
    func testSpeechDecodesBesideItsFrames() async throws {
        for library in try everyPath() { try await checkSpeech(library) }
    }

    @MainActor
    private func checkSpeech(_ library: ExactKernelLibrary) async throws {
        let runtime = library.runtime, url = try Self.writeSyntheticDecoder()
        defer { try? FileManager.default.removeItem(at: url) }
        let weights = try MappedSafetensors(file: SafetensorsFile(url: url), device: runtime.device, tensorPrefix: "decoder.")
        // Both caches grow while the other part works, this one several times and the Talker's in the Clone.
        let decoder = try ExactMimiDecoder(weights: weights, library: library, cacheStep: 8)
        func generator(end: Int) throws -> ExactGenerator {
            try ExactGenerator(
                engine: try talkerEngine(runtime, vocabulary: 3_072, endToken: end, predictorHeads: 15), library: library,
                config: Self.promptConfig, settings: .init(maximumFrames: 23)
            )
        }
        let voice = (0 ..< 6).map { frame in (0 ..< 16).map { Int32((frame * 16 + $0) * 13 % 40) } }
        let turn = Self.role + script(4) + Self.ending
        func request(_ text: ExactPrompt.Request.Text, _ speaker: ExactPrompt.Request.Speaker?) -> ExactPrompt.Request {
            ExactPrompt.Request(role: Self.role, text: text, language: 46, speaker: speaker)
        }
        let requests = [
            request(.whole(turn), .token(17)), request(.streamed(turn), nil), request(.clone(script(100), codes: voice), nil),
        ]
        /// Speaks every request and compares it with frames and decoding steps that ran alone.
        func check(_ generator: ExactGenerator) throws -> (speech: ExactSpeech, outputs: [ExactGenerator.Output]) {
            let speech = try ExactSpeech(generator: generator, decoder: decoder, firstStep: .usual)
            XCTAssertEqual(runtime.maxInFlightSubmissions, ExactGenerator.framesInFlight + 1)
            let outputs = try requests.map { request in
                let alone = try generator.run(request, seed: 5)
                if case .clone = request.text { try decoder.start(voice: voice.map { $0.map(UInt32.init) }) } else { decoder.reset() }
                let builtIn = if case .token = request.speaker { true } else { false }
                var next = 0
                let expected = try ExactMimiDecoder.takeSteps(alone.frames.count, first: .usual, builtInVoice: builtIn).map { count in
                    defer { next += count }
                    return try decoder.decode(Array(alone.frames[next ..< next + count]))
                }
                var heard: [[Float]] = []
                let output = try speech.run(request, seed: 5) { heard.append($0) }
                XCTAssertEqual(output.frames, alone.frames)
                XCTAssertEqual(output.ended, alone.ended)
                XCTAssertTrue(heard == expected, "The samples differ beside the frames")
                XCTAssertFalse(runtime.hasInFlightSubmissions)
                return output
            }
            return (speech, outputs)
        }
        let (speech, whole) = try check(generator(end: 2_150))
        XCTAssertEqual(whole.map(\.frames.count), [23, 23, 23])
        XCTAssertFalse(whole.contains(where: \.ended))
        // Name a drawn code as the end token. The GPU then makes one more frame while the decoder finishes.
        let codes = whole[1].frames.map { $0[0] }
        let stop = try XCTUnwrap((6 ..< codes.count).first { !codes[..<$0].contains(codes[$0]) })
        let ended = try check(generator(end: Int(codes[stop]))).outputs
        XCTAssertTrue(ended.allSatisfy { $0.ended == ($0.frames.count < 23) })
        // Another end token changes which tokens can be drawn. The earlier frames stay, here at least.
        XCTAssertEqual(ended[1].frames, Array(whole[1].frames[..<stop]))

        // A take that ends early leaves nothing behind.
        struct Enough: Error {}
        let clone = requests[2]
        var complete: [[Float]] = []
        try _ = speech.run(clone, seed: 5) { complete.append($0) }
        var heard = 0
        XCTAssertThrowsError(try speech.run(clone, seed: 5) { _ in
            heard += 1
            if heard == 2 { throw Enough() }
        }) { XCTAssertTrue($0 is Enough) }
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        // In the second step frames are on the GPU, in the last one nothing is.
        for last in [2, complete.count] {
            let cancelled = Task {
                var heard = 0
                _ = try speech.run(clone, seed: 5) { _ in
                    heard += 1
                    if heard == last { unsafe withUnsafeCurrentTask { task in unsafe task?.cancel() } }
                }
            }
            do {
                try await cancelled.value
                XCTFail("A cancelled take finished")
            } catch is CancellationError {}
            XCTAssertFalse(runtime.hasInFlightSubmissions)
        }
        // A long prompt goes to the GPU in parts. After the first one it stops for a caller that has enough.
        let long = request(.clone(script(100), codes: (0 ..< 10).flatMap { _ in voice }), nil)
        for (cancelled, parts) in [(true, 1), (false, 2)] {
            let submissions = Metal4SubmissionProfile(originUptime: .nan, sampleFrames: false)
            do {
                _ = try runtime.observingBuffers(nil, timing: submissions) {
                    try speech.run(long, seed: 5, progress: ExactProgress(runtime, isCancelled: { cancelled })) { _ in }
                }
                XCTAssertFalse(cancelled, "A cancelled take finished")
            } catch is CancellationError {
                XCTAssertTrue(cancelled)
            }
            XCTAssertEqual(submissions.snapshot().submissions.count { $0.phase == .prefill }, parts)
            XCTAssertFalse(runtime.hasInFlightSubmissions)
        }
        var again: [[Float]] = []
        try _ = speech.run(clone, seed: 5) { again.append($0) }
        XCTAssertTrue(again == complete)
    }
}
