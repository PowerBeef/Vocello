import Foundation
import Metal
import Synchronization
import VocelloMetal4Core
import XCTest

enum TestMetal4Runtime {
    /// Emit a complete line in one write. Buffered print can split a digest
    /// or timing array around XCTest output in a redirected SwiftPM log.
    static func writeRecord(_ message: String, file: StaticString = #filePath, line: UInt = #line) {
        do {
            try FileHandle.standardOutput.write(contentsOf: Data((message + "\n").utf8))
        } catch {
            XCTFail("Could not write Metal test evidence", file: file, line: line)
        }
    }

    /// Relative Metal allocation for this call. Retired driver resources can
    /// outlive a submission. Report the entry as well as the observed peak.
    static func workspace<Result>(
        _ runtime: Metal4Runtime, _ label: String, report: Bool = true,
        created: (Int) -> Void = { _ in }, operation: () throws -> Result
    ) rethrows -> Result {
        try autoreleasepool {
            let stats = Mutex((peak: 0, created: 0))
            let before = runtime.device.currentAllocatedSize
            let start = ContinuousClock.now
            let result = try runtime.observingBuffers({ event, bytes in
                stats.withLock {
                    $0.peak = max($0.peak, bytes)
                    if case .created = event { $0.created += 1 }
                }
            }, during: operation)
            let ms = start.duration(to: .now) / .milliseconds(1)
            let resultStats = stats.withLock { $0 }
            created(resultStats.created)
            if report {
                writeRecord("[WORKSPACE] \(label) entry=\(before) peak=\(resultStats.peak) wallMS=\(ms)")
            }
            return result
        }
    }

    static let shaderSourceDirectoryURL: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // VocelloMetal4CoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // Packages/VocelloMetal4Core
        .appendingPathComponent("Sources/VocelloMetal4Core/Shaders", isDirectory: true)

    /// Standalone SwiftPM only. Keep alternative entry points out of the
    /// application metallib until a specific variant has passed comparison.
    static func addingKernels(
        to name: String, _ additions: (String) throws -> String
    ) throws -> Metal4Runtime {
        try editingKernels(in: name) { try $0 + "\n" + additions($0) }
    }

    static func editingKernels(
        in name: String, _ edit: (String) throws -> String
    ) throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              Metal4Capabilities(device: device).supportsMetal4 else { throw XCTSkip("Metal 4 required") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try String(contentsOf: shaderSourceDirectoryURL.appendingPathComponent(name), encoding: .utf8)
        let extended = try edit(source)
        try extended.write(to: root.appendingPathComponent(name), atomically: true, encoding: .utf8)
        let runtime = try Metal4Runtime(device: device, shaderSourceDirectoryURL: root)
        guard runtime.shaderLibrarySource == .runtimeCompiledSources else {
            throw Metal4Error.invalidInput("Edited kernel comparison requires its temporary source library.")
        }
        return runtime
    }

    static func kernel(_ name: String, in source: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: "kernel void \(name)(")).lowerBound
        let end = try XCTUnwrap(source[start...].range(of: "\n}")).upperBound
        return String(source[start ..< end])
    }

    struct Pass {
        let state: any MTLComputePipelineState
        let buffers: [any MTLBuffer]
        let width: Int
        let rows: Int
        let depth: Int
        let threads: Int
        let barrierBefore: Bool

        init(
            _ runtime: Metal4Runtime, _ name: String, _ buffers: [any MTLBuffer],
            width: Int, rows: Int = 1, depth: Int = 1, threads: Int = 256, barrierBefore: Bool = true
        ) throws {
            state = try runtime.pipeline(named: name)
            self.buffers = buffers
            self.width = width
            self.rows = rows
            self.depth = depth
            self.threads = threads
            self.barrierBefore = barrierBefore
        }
    }

    struct Arm {
        let name: String
        let passes: [Pass]
        let outputs: [any MTLBuffer]
    }

    /// GPU feedback duration, including a device barrier between dependent
    /// dispatches. Small fixed synthetic shapes exercise the same cache-hot
    /// weights repeatedly. Only an end-to-end panel can qualify a speed gain.
    static func compare(
        _ runtime: Metal4Runtime, label: String, arms: [Arm], repeats: Int = 32, pairs: Int = 5,
        characterizeExistingRoutes: Bool = false
    ) throws {
        // Zero timed pairs still checks both dispatch orders. These runs
        // need no GPU timing or performance evidence in the synthetic lane.
        precondition(!arms.isEmpty && repeats > 0 && pairs >= 0)
        var reference: [Data]?
        var perRoute = [[Data]?](repeating: nil, count: arms.count)
        var incompatible = Set<Int>()
        var durations = [[Double]](repeating: [], count: arms.count)
        for round in 0 ..< (2 * pairs + 2) {
            let order = round.isMultiple(of: 2) ? Array(arms.indices) : Array(arms.indices.reversed())
            for index in order {
                let arm = arms[index]
                guard !arm.outputs.isEmpty, arm.passes.first?.barrierBefore == true else {
                    return XCTFail("Missing outputs or repeat fence in \(label) \(arm.name)")
                }
                // Poison every output before every run. A missing write must
                // never compare equal just because both arms reuse a buffer.
                // 0xffffffff is a NaN, also detecting missed writes on a single route.
                for output in arm.outputs { _ = unsafe memset(output.contents(), 0xFF, output.length) }
                var ids = Set<ObjectIdentifier>()
                let buffers = arm.passes.flatMap(\.buffers).filter { ids.insert(ObjectIdentifier($0)).inserted }
                let profile = pairs == 0 ? nil : Metal4SubmissionProfile(
                    originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: false
                )
                try runtime.observingBuffers(nil, timing: profile) {
                    try runtime.submitAndWait(temporaryBuffers: buffers) { command, table in
                        var first = true
                        for _ in 0 ..< repeats {
                            for pass in arm.passes {
                                if !first && pass.barrierBefore {
                                    command.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                                }
                                first = false
                                for (slot, buffer) in pass.buffers.enumerated() {
                                    table.setAddress(buffer.gpuAddress, index: slot)
                                }
                                command.setComputePipelineState(pass.state)
                                command.setArgumentTable(table)
                                command.dispatchThreadgroups(
                                    threadgroupsPerGrid: MTLSize(width: pass.width, height: pass.rows, depth: pass.depth),
                                    threadsPerThreadgroup: MTLSize(width: pass.threads, height: 1, depth: 1)
                                )
                            }
                        }
                    }
                }
                if let profile {
                    let samples = profile.snapshot().submissions
                    guard samples.count == 1 else { return XCTFail("Expected one submission for \(label) \(arm.name)") }
                    let sample = try XCTUnwrap(samples.first)
                    let elapsed = try XCTUnwrap(sample.gpuEndMS) - XCTUnwrap(sample.gpuStartMS)
                    guard elapsed.isFinite, elapsed > 0 else { return XCTFail("Invalid GPU duration for \(label) \(arm.name)") }
                    if round > 1 { durations[index].append(elapsed * 1_000 / Double(repeats)) }
                }
                let result = arm.outputs.map { buffer in
                    unsafe Data(bytes: buffer.contents(), count: buffer.length)
                }
                if let prior = perRoute[index] {
                    guard result == prior else {
                        return XCTFail("Unstable output \(label) \(arm.name) round \(round)")
                    }
                } else {
                    perRoute[index] = result
                    for output in arm.outputs {
                        let count = output.length / MemoryLayout<Float>.stride
                        let pointer = unsafe output.contents().bindMemory(to: Float.self, capacity: count)
                        let values = unsafe Array(UnsafeBufferPointer(start: pointer, count: count))
                        guard values.allSatisfy(\.isFinite), values.contains(where: { $0 != 0 }) else {
                            return XCTFail("Invalid output for \(label) \(arm.name)")
                        }
                    }
                }
                if let reference {
                    guard reference == result else {
                        // Existing NAX and SIMD routes can use different reductions.
                        // Such a shape is ineligible for retuning regardless of speed.
                        if characterizeExistingRoutes {
                            if incompatible.insert(index).inserted {
                                writeRecord("[GPU_REJECT] \(label) \(arm.name) differs from \(arms[0].name)")
                            }
                            continue
                        }
                        return XCTFail("Changed output \(label) \(arm.name) round \(round)")
                    }
                } else {
                    reference = result
                }
            }
        }
        guard pairs > 0 else { return }
        for (i, arm) in arms.enumerated() {
            let bytes = arm.passes.map { $0.state.staticThreadgroupMemoryLength }
            writeRecord("[GPU_TRIAL] \(label) \(arm.name) equal=\(!incompatible.contains(i)) static=\(bytes) microseconds=\(durations[i])")
        }
    }

    static func make(
        device: (any MTLDevice)? = nil,
        maxArgumentBuffers: Int = 16
    ) throws -> Metal4Runtime {
        guard let resolved = device ?? MTLCreateSystemDefaultDevice(),
              Metal4Capabilities(device: resolved).supportsMetal4 else {
            throw XCTSkip("Metal 4 hardware required.")
        }
        return try Metal4Runtime(
            device: resolved,
            shaderSourceDirectoryURL: shaderSourceDirectoryURL,
            maxArgumentBuffers: maxArgumentBuffers
        )
    }
}
