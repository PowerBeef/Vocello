import CryptoKit
import Darwin
import Foundation
import Metal
import Synchronization
import XCTest
@testable import VocelloMetal4Core

final class VocelloMetal4CoreTests: XCTestCase {
    private static var localModelsRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QwenVoice/models")
    }

    private func requireMetal4Runtime() throws -> Metal4Runtime {
        guard let device = MTLCreateSystemDefaultDevice(),
              device.supportsFamily(.metal4) else {
            throw XCTSkip("Metal 4 GPU device unavailable in this environment.")
        }
        return try TestMetal4Runtime.make(device: device)
    }

    // MARK: - Synthetic Safetensors Helper

    private func writeSyntheticSafetensors(
        to url: URL,
        tensors: [(name: String, dtype: String, shape: [Int], data: Data)],
        padHeaderToMisaligned8: Bool = false
    ) throws {
        var header: [String: Any] = [:]
        var payload = Data()
        for item in tensors {
            let start = payload.count
            payload.append(item.data)
            let end = payload.count
            header[item.name] = [
                "dtype": item.dtype,
                "shape": item.shape,
                "data_offsets": [start, end],
            ]
        }
        var headerData = try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys])
        if padHeaderToMisaligned8 {
            while (8 + headerData.count) % 16 != 8 {
                headerData.append(0x20)
            }
        } else {
            while (8 + headerData.count) % 16 != 0 {
                headerData.append(0x20)
            }
        }
        var fileData = Data()
        var headerLen = UInt64(headerData.count).littleEndian
        withUnsafeBytes(of: &headerLen) { unsafe fileData.append(contentsOf: $0) }
        fileData.append(headerData)
        fileData.append(payload)
        try fileData.write(to: url)
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vocello-m4-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Core Runtime, Error Branches & Telemetry

    func testStartupDiagnosticsDecodeLegacyBoundEventsAndUseOnlyProcessCounters() throws {
        let profile = Metal4SubmissionProfile(originUptime: Metal4SubmissionProfile.now(), sampleFrames: false)
        let archived = try JSONEncoder().encode(profile.snapshot())
        XCTAssertNil(try JSONDecoder().decode(Metal4SubmissionProfile.Report.self, from: archived).startup)
        profile.mark(.loadBegin)
        for _ in 0..<80 { profile.mark(.tokenizeBegin) }
        let events = try XCTUnwrap(profile.snapshot().startup)
        XCTAssertEqual(events.count, 64)
        XCTAssertEqual(events[0].stage, .loadBegin)
        XCTAssertTrue(events.dropFirst().allSatisfy { $0.process == nil })
        XCTAssertEqual(events.map(\.offsetMS), events.map(\.offsetMS).sorted())
        let recorded = try JSONEncoder().encode(profile.snapshot())
        XCTAssertEqual(try JSONDecoder().decode(Metal4SubmissionProfile.Report.self, from: recorded).startup, events)
    }

    func testTimingCoverageBoundsMissingFeedbackAndOutOfOrderCompletion() throws {
        let profile = Metal4SubmissionProfile(originUptime: 10, sampleFrames: false, limit: 2)
        let first = try XCTUnwrap(profile.begin(phase: .decode, start: 10, commit: 11))
        let second = try XCTUnwrap(profile.begin(phase: .mimi, start: 11, commit: 11.5))
        XCTAssertNil(profile.begin(phase: .decode, start: 12, commit: 12.5))
        profile.complete(second, start: 13, end: 14)
        profile.complete(first, start: 0, end: 0)
        profile.waited(second, start: 13.25, end: 14.5)
        let report = profile.snapshot()
        XCTAssertEqual(report.attempted, 3)
        XCTAssertEqual(report.timed, 1)
        XCTAssertEqual(report.feedbackErrors, 1)
        XCTAssertEqual(report.submissions.count, 2)
        guard report.submissions.count == 2 else { return }
        XCTAssertNil(report.submissions[0].gpuStartMS)
        XCTAssertEqual(report.submissions[1].gpuStartMS, 3_000)
        XCTAssertEqual(report.submissions[1].waitStartMS, 3_250)
        XCTAssertEqual(report.submissions[1].gpuEndMS, 4_000)
        XCTAssertEqual(report.submissions[1].waitEndMS, 4_500)
        XCTAssertNil(report.submissions[1].frame)

        let failed = Metal4SubmissionProfile(originUptime: 10, sampleFrames: false)
        let index = try XCTUnwrap(failed.begin(phase: .decode, start: 10, commit: 11))
        failed.complete(index, start: 11.5, end: 12, failed: true)
        let rejected = failed.snapshot()
        XCTAssertEqual(rejected.timed, 0)
        XCTAssertEqual(rejected.feedbackErrors, 1)
        XCTAssertNil(try XCTUnwrap(rejected.submissions.first).gpuStartMS)
    }

    func testPreciseSamplingStopsWhenTheSubmissionLimitIsReached() throws {
        let runtime = try requireMetal4Runtime()
        let profile = Metal4SubmissionProfile(
            originUptime: ProcessInfo.processInfo.systemUptime, sampleFrames: true, limit: 1
        )
        try runtime.observingBuffers(nil, timing: profile) {
            XCTAssertTrue(runtime.sampleFrame(0))
            try runtime.submitAndWait { _, _ in }
            XCTAssertFalse(runtime.sampleFrame(1))
            XCTAssertFalse(runtime.sampleFrame(16))
        }
        XCTAssertFalse(runtime.sampleFrame(0))
        runtime.observingBuffers(nil, timing: profile) {
            XCTAssertFalse(runtime.sampleFrame(0), "Reusing a collector must not mix requests")
        }
    }

    func testBufferObserverSeesTransientAllocationAndStopsOnThrow() throws {
        let runtime = try requireMetal4Runtime()
        let events = Mutex<[(Metal4Runtime.BufferEvent, Int)]>([])
        let observe: Metal4Runtime.BufferObserver = { event, bytes in
            events.withLock { $0.append((event, bytes)) }
        }
        let size = 8 * 1_048_576
        try runtime.observingBuffers(observe) {
            try autoreleasepool {
                let transient = try runtime.makeSharedBuffer(byteCount: size)
                XCTAssertEqual(transient.length, size)
            }
        }
        let captured = events.withLock { $0 }
        XCTAssertEqual(captured.map(\.0), [.entry, .created, .completed])
        guard captured.count == 3 else { return }
        XCTAssertGreaterThanOrEqual(captured[1].1, captured[0].1 + size)
        XCTAssertLessThan(captured[2].1, captured[1].1)
        XCTAssertThrowsError(try runtime.observingBuffers(observe) {
            _ = try runtime.makeSharedBuffer(byteCount: -1)
        })
        _ = try runtime.makeSharedBuffer(byteCount: 128)
        XCTAssertEqual(events.withLock { $0.map(\.0) }, [.entry, .created, .completed, .entry])
    }

    func testMetalWeightBufferLimitIncludesAlignmentAndChecksOverflow() throws {
        let cloneMapping = 1_533_689_856
        for page in [4_096, 16_384] {
            for size in [cloneMapping - page + 1, cloneMapping - 1, cloneMapping] {
                XCTAssertEqual(try MappedSafetensors.bufferLength(
                    byteCount: size, alignment: page, deviceLimit: cloneMapping
                ), cloneMapping)
                XCTAssertThrowsError(try MappedSafetensors.bufferLength(
                    byteCount: size, alignment: page, deviceLimit: cloneMapping - 1
                )) { error in
                    guard case Metal4Error.resourceCreationFailed(let detail) = error else {
                        return XCTFail("Expected a device limit error")
                    }
                    XCTAssertTrue(detail.contains("maxBufferLength"))
                    XCTAssertFalse(detail.contains("/"))
                }
            }
        }
        for (bytes, alignment) in [(0, 1), (1, 0), (Int.max, 16_384), (-1, 16)] {
            XCTAssertThrowsError(try MappedSafetensors.bufferLength(
                byteCount: bytes, alignment: alignment, deviceLimit: .max
            ))
        }
    }

    func testPipelineLimitsMatchLiveDispatchSizes() throws {
        let cases = [
            ("vocello_mimi_rope_and_kv_write_f32", 16),
            ("vocello_mimi_sdpa_f32", 32),
            ("vocello_talker_batch_gqa_sdpa_f32", 32),
            ("vocello_mimi_conv1d_nax_f32_w16", 128),
            ("vocello_talker_q4_gemm_tiled_f32", 128),
            ("vocello_talker_q4_gemm_tiled_f32_last8", 128),
            ("vocello_talker_q4_gemm_tiled_f32_last16", 128),
            ("vocello_talker_q8_gemm_tiled_f32_last8", 128),
            ("vocello_talker_q8_gemm_tiled_f32_last16", 128),
            ("vocello_mimi_output_conv_96to1_f32", 256),
            ("vocello_talker_gqa_sdpa_decode_f32", 256),
        ]
        for (name, threads) in cases {
            try Metal4Capabilities.validatePipeline(
                name, width: 32, maximumThreads: threads, staticBytes: 29_568, memoryLimit: 29_568
            )
            for (width, maximum, budget) in [(16, threads, 29_568), (32, threads - 1, 29_568), (32, threads, 29_567)] {
                XCTAssertThrowsError(try Metal4Capabilities.validatePipeline(
                    name, width: width, maximumThreads: maximum, staticBytes: 29_568, memoryLimit: budget
                ))
            }
        }
    }

    func testEveryAvailableComputePipelineFitsTheActualDevice() throws {
        let runtime = try requireMetal4Runtime()
        let names = runtime.availableFunctionNames().filter {
            $0.hasPrefix("vocello_") && (runtime.capabilities.supportsApple10
                || (!$0.contains("_nax_") && !$0.hasPrefix("vocello_mpp_")))
        }
        XCTAssertFalse(names.isEmpty)
        for name in names {
            let state = try runtime.pipeline(named: name)
            XCTAssertEqual(state.threadExecutionWidth, 32, name)
            XCTAssertGreaterThanOrEqual(state.maxTotalThreadsPerThreadgroup, Metal4Capabilities.requiredThreads(name))
            XCTAssertLessThanOrEqual(state.staticThreadgroupMemoryLength, runtime.device.maxThreadgroupMemoryLength)
        }
        XCTAssertEqual(runtime.validatedPipelineCount, names.count)
        XCTAssertGreaterThan(runtime.peakStaticThreadgroupBytes, 0)
        XCTAssertEqual(runtime.capabilities.maxBufferLength, runtime.device.maxBufferLength)
    }

    func testMetal4RuntimeCompilesBundledShadersAndHandlesErrors() throws {
        let runtime = try requireMetal4Runtime()
        let names = runtime.availableFunctionNames()
        XCTAssertTrue(names.contains("vocello_page_checksum"))
        XCTAssertTrue(names.contains("vocello_philox4x32_10"))
        XCTAssertTrue(names.contains("vocello_mpp_matmul_f32"))
        XCTAssertTrue(names.contains("vocello_simdgroup_matmul_f32"))
        XCTAssertTrue(names.contains("vocello_q4_affine_gemv_g64"))
        XCTAssertTrue(names.contains("vocello_q8_affine_gemv_g64"))

        // Missing shader function throws typed error.
        XCTAssertThrowsError(try runtime.pipeline(named: "vocello_nonexistent_kernel")) { err in
            guard case Metal4Error.missingShaderFunction("vocello_nonexistent_kernel") = err else {
                return XCTFail("Unexpected error: \(err)")
            }
        }

        // Encode-closure throw cleanly ends command buffer without poisoning subsequent submissions.
        struct SyntheticEncodeError: Error {}
        let dummy = try runtime.makeSharedBuffer(byteCount: 64, label: "err.dummy")
        XCTAssertThrowsError(
            try runtime.submitAndWait(temporaryBuffers: [dummy]) { _, _ in
                throw SyntheticEncodeError()
            }
        ) { err in
            XCTAssertTrue(err is SyntheticEncodeError)
        }
        // Subsequent valid submission must succeed.
        let pipe = try runtime.pipeline(named: "vocello_philox4x32_10")
        let outBuf = try runtime.makeSharedBuffer(byteCount: 64 * 16, label: "recover.out")
        let seedBuf = try runtime.makeConstantBuffer(UInt64(0))
        let countBuf = try runtime.makeConstantBuffer(UInt32(1))
        try runtime.submitAndWait(temporaryBuffers: [outBuf, seedBuf, countBuf]) { encoder, args in
            args.setAddress(outBuf.gpuAddress, index: 0)
            args.setAddress(seedBuf.gpuAddress, index: 1)
            args.setAddress(countBuf.gpuAddress, index: 2)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }

        // Explicit missing metallib URL throws sanitized shaderLibraryUnavailable without full path.
        let missingURL = URL(fileURLWithPath: "/nonexistent/private_dir/missing.metallib")
        XCTAssertThrowsError(try Metal4Runtime(device: runtime.device, precompiledLibraryURL: missingURL)) { err in
            guard case Metal4Error.shaderLibraryUnavailable(let detail) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertFalse(detail.contains("private_dir"))
        }

        // Without an embedded VocelloMetal4Shaders.bundle or explicit shaderSourceDirectoryURL,
        // shipping Metal4Runtime initialization must fail closed rather than silently JIT-compiling.
        XCTAssertThrowsError(try Metal4Runtime(device: runtime.device)) { err in
            guard case Metal4Error.shaderLibraryUnavailable = err else {
                return XCTFail("Expected shaderLibraryUnavailable when precompiled bundle is absent, got \(err)")
            }
        }

        // Verify sibling lookup respects directory order (resolved install root before symlink dir)
        // and rejects directories masquerading as default.metallib.
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloMetallibLookup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dirWithFakeFolder = tempRoot.appendingPathComponent("dir-fake-folder", isDirectory: true)
        let fakeMetallibDir = dirWithFakeFolder
            .appendingPathComponent("VocelloMetal4Shaders.bundle/Contents/Resources/default.metallib", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeMetallibDir, withIntermediateDirectories: true)

        let dirSealed = tempRoot.appendingPathComponent("dir-sealed", isDirectory: true)
        let sealedMetallib = dirSealed
            .appendingPathComponent("VocelloMetal4Shaders.bundle/Contents/Resources/default.metallib", isDirectory: false)
        try FileManager.default.createDirectory(at: sealedMetallib.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("MTLB-sealed".utf8).write(to: sealedMetallib)

        let dirShadow = tempRoot.appendingPathComponent("dir-shadow", isDirectory: true)
        let shadowMetallib = dirShadow
            .appendingPathComponent("VocelloMetal4Shaders.bundle/Contents/Resources/default.metallib", isDirectory: false)
        try FileManager.default.createDirectory(at: shadowMetallib.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("MTLB-shadow".utf8).write(to: shadowMetallib)

        XCTAssertNil(
            Metal4Runtime.findPrecompiledMetallibURL(
                candidateBundles: [],
                siblingDirectories: [dirWithFakeFolder]
            ),
            "A directory named default.metallib must not satisfy metallib lookup."
        )
        let resolved = Metal4Runtime.findPrecompiledMetallibURL(
            candidateBundles: [],
            siblingDirectories: [dirWithFakeFolder, dirSealed, dirShadow]
        )
        XCTAssertEqual(resolved?.standardizedFileURL, sealedMetallib.standardizedFileURL)

        let snap = runtime.memorySnapshot()
        XCTAssertGreaterThan(snap.physFootprintBytes, 0)

        // Negative byteCount fails closed instead of silently clamping to 16 bytes.
        XCTAssertThrowsError(try runtime.makeSharedBuffer(byteCount: -1)) { err in
            guard case Metal4Error.invalidInput = err else {
                return XCTFail("Expected Metal4Error.invalidInput, got \(err)")
            }
        }

        // attachResidencySet / detachResidencySet idempotency and UInt64.max timeout safety.
        let testBuf = try runtime.makeSharedBuffer(byteCount: 64, label: "residency.idempotent")
        let resSet = try runtime.makeResidencySet(buffers: [testBuf], label: "residency.idempotent.set")
        runtime.attachResidencySet(resSet)
        runtime.attachResidencySet(resSet)
        XCTAssertTrue(runtime.isResidencySetAttached(resSet))
        try runtime.submitAndWait(
            temporaryBuffers: [outBuf, seedBuf, countBuf],
            retainedBuffers: [testBuf],
            timeoutMS: UInt64.max
        ) { encoder, args in
            args.setAddress(outBuf.gpuAddress, index: 0)
            args.setAddress(seedBuf.gpuAddress, index: 1)
            args.setAddress(countBuf.gpuAddress, index: 2)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }
        runtime.detachResidencySet(resSet)
        runtime.detachResidencySet(resSet)
        XCTAssertFalse(runtime.isResidencySetAttached(resSet))
    }

    func testCommitFeedbackTrackerFaultDeliveryAndTimeoutRecovery() {
        let tracker = Metal4Runtime.CommitFeedbackTracker()
        XCTAssertEqual(tracker.completedSequence, 0)

        // 1. Fast path: feedback already arrived before waitForCompletion.
        tracker.recordFeedback(error: nil)
        XCTAssertEqual(tracker.completedSequence, 1)
        XCTAssertEqual(
            tracker.waitForCompletion(target: 1, deadline: .now() + .milliseconds(50)),
            .completed(error: nil)
        )

        // 2. Delayed async fault on submission 2 must block until delivered and surface on target 2.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(25)) {
            tracker.recordFeedback(error: "MTLCommandBufferError.pageFault")
        }
        XCTAssertEqual(
            tracker.waitForCompletion(target: 2, deadline: .now() + .seconds(2)),
            .completed(error: "MTLCommandBufferError.pageFault")
        )
        XCTAssertEqual(tracker.completedSequence, 2)

        // 3. Diagnostics distinguish a late fault on 3 from a successful callback on 4.
        XCTAssertEqual(
            tracker.waitForCompletion(target: 3, deadline: .now() + .milliseconds(15)),
            .timedOut
        )
        tracker.recordFeedback(error: "MTLCommandBufferError.timeout")
        XCTAssertEqual(tracker.completedSequence, 3)

        // Explicit per-ticket diagnostics remain separate from aggregate queue health.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(15)) {
            tracker.recordFeedback(error: nil)
        }
        XCTAssertEqual(
            tracker.waitForCompletion(target: 4, deadline: .now() + .seconds(2)),
            .completed(error: nil)
        )
        // 4. Both recent faults remain available for individual diagnosis.
        tracker.recordFeedback(error: "MTLCommandBufferError.pageFault")
        tracker.recordFeedback(error: "MTLCommandBufferError.timeout")
        XCTAssertEqual(tracker.completedSequence, 6)
        XCTAssertEqual(
            tracker.waitForCompletion(target: 5, deadline: .now() + .milliseconds(50)),
            .completed(error: "MTLCommandBufferError.pageFault")
        )
        XCTAssertEqual(
            tracker.waitForCompletion(target: 6, deadline: .now() + .milliseconds(50)),
            .completed(error: "MTLCommandBufferError.timeout")
        )
    }

    func testSerialFeedbackWaitReuseUnderDeadlineStress() {
        let tracker = Metal4Runtime.CommitFeedbackTracker()
        let callbacks = DispatchQueue(label: "test.metal.feedback")
        for sequence in UInt64(1)...64 {
            callbacks.async { tracker.recordFeedback(sequence: sequence, error: nil) }
            // Either result is valid at the deadline. The next wait must
            // never consume a signal from this callback.
            let outcome = tracker.waitForCompletion(target: sequence, deadline: .now())
            XCTAssertTrue(outcome == .timedOut || outcome == .completed(error: nil))
            callbacks.sync {}
            XCTAssertEqual(tracker.completedSequence, sequence)
        }
        callbacks.asyncAfter(deadline: .now() + .milliseconds(10)) {
            tracker.recordFeedback(sequence: 65, error: "late fault")
        }
        XCTAssertEqual(
            tracker.waitForCompletion(target: 65, deadline: .now() + .seconds(2)),
            .completed(error: "late fault")
        )
    }

    func testMetal4RuntimeDrainFastPathAndPoisonedRefusal() throws {
        let runtime = try requireMetal4Runtime()
        XCTAssertFalse(runtime.isPoisoned)
        XCTAssertTrue(runtime.drainAllInFlightSubmissions(timeoutMS: 100))

        // Create a dedicated runtime instance so poisoning never affects the shared test runtime.
        let disposable = try TestMetal4Runtime.make()
        XCTAssertFalse(disposable.isPoisoned)
        XCTAssertTrue(disposable.drainAllInFlightSubmissions(timeoutMS: 100))
        try disposable.requireIdle()

        disposable.markPoisonedForTesting()
        XCTAssertTrue(disposable.isPoisoned)
        XCTAssertThrowsError(try disposable.requireIdle()) { error in
            guard case .gpuExecutionTimeout? = error as? Metal4Error else {
                return XCTFail("Expected gpuExecutionTimeout from poisoned runtime, got \(error)")
            }
        }
        XCTAssertThrowsError(try disposable.submitAndWait { _, _ in }) { error in
            guard case .gpuExecutionTimeout? = error as? Metal4Error else {
                return XCTFail("Expected gpuExecutionTimeout from poisoned submitAndWait, got \(error)")
            }
        }
    }

    func testCommitFeedbackTrackerRetainsFirstFailureAfterDiagnosticEviction() {
        let tracker = Metal4Runtime.CommitFeedbackTracker()
        for seq in 1 ... 70 {
            tracker.recordFeedback(error: "err-\(seq)")
        }
        XCTAssertEqual(tracker.completedSequence, 70)
        // The bounded per-ticket window can rotate without losing the first fault.
        XCTAssertEqual(tracker.status.firstFailure, "err-1")
        XCTAssertEqual(
            tracker.waitForCompletion(target: 1, deadline: .now() + .milliseconds(20)),
            .completed(error: "err-1")
        )
        XCTAssertEqual(
            tracker.waitForCompletion(target: 70, deadline: .now(), includingEarlierFailures: true),
            .completed(error: "err-1")
        )
        XCTAssertEqual(tracker.waitForCompletion(target: 6, deadline: .now()), .completed(error: nil))
        // Entries 7...70 remain intact and retrievable in order.
        XCTAssertEqual(
            tracker.waitForCompletion(target: 7, deadline: .now() + .milliseconds(20)),
            .completed(error: "err-7")
        )
        XCTAssertEqual(
            tracker.waitForCompletion(target: 70, deadline: .now() + .milliseconds(20)),
            .completed(error: "err-70")
        )
    }

    func testFeedbackDrainPreservesEarlierFaultsBeforeDuringAndAfterTimeout() {
        for timing in ["before", "during", "late"] {
            let tracker = Metal4Runtime.CommitFeedbackTracker()
            tracker.recordFeedback(sequence: 1, error: nil)
            tracker.recordFeedback(sequence: 3, error: "last")
            // Callback 3 cannot retire resources still awaiting callback 2.
            XCTAssertEqual(tracker.status.completed, 1)
            XCTAssertEqual(tracker.status.firstFailure, "last")
            switch timing {
            case "before":
                tracker.recordFeedback(sequence: 2, error: "first")
            case "during":
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(10)) {
                    tracker.recordFeedback(sequence: 2, error: "first")
                }
            default:
                XCTAssertEqual(tracker.waitForCompletion(target: 3, deadline: .now()), .timedOut)
                tracker.recordFeedback(sequence: 2, error: "first")
            }
            // The drain can inspect the last callback without consuming either
            // fault. Repeated waits must be stable, even in reverse order.
            XCTAssertEqual(tracker.waitForCompletion(target: 3, deadline: .now() + .seconds(2)), .completed(error: "last"))
            XCTAssertEqual(tracker.status.completed, 3)
            XCTAssertEqual(tracker.status.firstFailure, "first")
            for target: UInt64 in [3, 2, 3, 1] {
                XCTAssertEqual(
                    tracker.waitForCompletion(target: target, deadline: .now(), includingEarlierFailures: true),
                    .completed(error: target == 1 ? nil : "first"), "\(timing), ticket \(target)"
                )
            }
        }
    }

    func testGPUDrainAndTicketWaitKeepFailureSeparateFromIdleness() throws {
        let runtime = try TestMetal4Runtime.make()
        let first = try runtime.submitAsync { _, _ in }
        let last = try runtime.submitAsync { _, _ in }
        XCTAssertTrue(runtime.drainAllInFlightSubmissions(timeoutMS: 5_000))
        try runtime.requireIdle()
        // Inject a driver error without faking completion of any real GPU command.
        runtime.markPoisonedForTesting(failedTicket: first)
        runtime.drainCompletedSubmissions()
        XCTAssertTrue(runtime.drainAllInFlightSubmissions(timeoutMS: 0))
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        XCTAssertTrue(runtime.isPoisoned)
        func expectFailure(_ body: () throws -> Void, line: UInt = #line) {
            XCTAssertThrowsError(try body(), line: line) { error in
                guard case Metal4Error.gpuExecutionFailed("synthetic GPU fault") = error else {
                    return XCTFail("Lost the original driver error", line: line)
                }
            }
        }
        expectFailure { try runtime.waitForSubmission(last) }
        expectFailure { try runtime.waitForSubmission(first) }
        expectFailure { try runtime.requireIdle() }
        expectFailure { try runtime.requireNotPoisoned() }
        expectFailure { try runtime.requireEventCompleted(last.eventValue) }
        expectFailure { try runtime.submitAndWait { _, _ in XCTFail("Reused a retired allocator") } }
    }

    func testSubmissionTicketsCannotCrossRuntimeQueues() throws {
        let first = try TestMetal4Runtime.make()
        let second = try TestMetal4Runtime.make(device: first.device)
        let own = try first.submitAsync { _, _ in }
        try first.waitForSubmission(own)
        func rejectForeignWait() {
            XCTAssertThrowsError(try second.waitForSubmission(own, timeoutMS: 0)) { error in
                guard case Metal4Error.invalidInput = error else { return XCTFail("Expected foreign ticket rejection") }
            }
            XCTAssertFalse(second.isPoisoned)
        }
        rejectForeignWait()
        let other = try second.submitAsync { _, _ in }
        try second.waitForSubmission(other)
        XCTAssertEqual(own.eventValue, other.eventValue)
        XCTAssertNotEqual(own, other)
        rejectForeignWait()
        try first.requireIdle()
        try second.requireIdle()
    }

    func testFailureDuringEncodingDoesNotPublishANewTicket() throws {
        let runtime = try TestMetal4Runtime.make()
        let first = try runtime.submitAsync { _, _ in }
        try runtime.waitForSubmission(first)
        let temp = try runtime.makeSharedBuffer(byteCount: 32)
        XCTAssertThrowsError(try runtime.submitAsync(temporaryBuffers: [temp]) { _, _ in
            runtime.markPoisonedForTesting(failedTicket: first)
        }) { error in
            guard case Metal4Error.gpuExecutionFailed("synthetic GPU fault") = error else {
                return XCTFail("Unexpected failure while abandoning the encoder")
            }
        }
        XCTAssertTrue(runtime.isPoisoned)
        XCTAssertTrue(runtime.drainAllInFlightSubmissions(timeoutMS: 0))
        XCTAssertFalse(runtime.hasInFlightSubmissions)
    }

    func testMetal4RuntimeAsyncCommandRingOverlapAndOutOfOrderWait() throws {
        // 1. Sequence-aware CommitFeedbackTracker tolerates out-of-order callbacks and isolates per-seq faults.
        let tracker = Metal4Runtime.CommitFeedbackTracker()
        tracker.recordFeedback(sequence: 2, error: "err-2")
        XCTAssertEqual(tracker.completedSequence, 0)
        tracker.recordFeedback(sequence: 1, error: nil)
        XCTAssertEqual(tracker.completedSequence, 2)
        XCTAssertEqual(
            tracker.waitForCompletion(target: 2, deadline: .now() + .milliseconds(20)),
            .completed(error: "err-2")
        )
        XCTAssertEqual(
            tracker.waitForCompletion(target: 1, deadline: .now() + .milliseconds(20)),
            .completed(error: nil)
        )

        // 2. Bounded 3-slot command ring overlaps 2 async GPU submissions on disjoint buffers and supports
        // out-of-order waitForSubmission + clean retirement on a 3rd submission.
        let runtime = try requireMetal4Runtime()
        let pipe = try runtime.pipeline(named: "vocello_philox4x32_10")
        func submitPhilox(seed: UInt64, count: UInt32) throws -> (Metal4Runtime.SubmissionTicket, any MTLBuffer) {
            let outBuf = try runtime.makeSharedBuffer(byteCount: Int(count) * 16, label: "ring.out.\(seed)")
            let seedBuf = try runtime.makeConstantBuffer(seed, label: "ring.seed.\(seed)")
            let countBuf = try runtime.makeConstantBuffer(count, label: "ring.count.\(seed)")
            let ticket = try runtime.submitAsync(temporaryBuffers: [outBuf, seedBuf, countBuf]) { encoder, args in
                args.setAddress(outBuf.gpuAddress, index: 0)
                args.setAddress(seedBuf.gpuAddress, index: 1)
                args.setAddress(countBuf.gpuAddress, index: 2)
                encoder.setComputePipelineState(pipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: max(1, (Int(count) + 31) / 32), height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
                )
            }
            return (ticket, outBuf)
        }
        let (t1, buf1) = try submitPhilox(seed: 101, count: 64)
        let (t2, buf2) = try submitPhilox(seed: 202, count: 64)
        XCTAssertEqual(t2.eventValue, t1.eventValue + 1)
        // Submitting t3 and t4 without waiting exercises `maxInFlightSubmissions` auto-retirement
        // AND slot-0 wraparound across the 3-slot command allocator ring.
        let (t3, buf3) = try submitPhilox(seed: 303, count: 64)
        let (t4, buf4) = try submitPhilox(seed: 101, count: 64)
        XCTAssertEqual(t3.eventValue, t2.eventValue + 1)
        XCTAssertEqual(t4.eventValue, t3.eventValue + 1)

        // Encode-closure throw while t3/t4 are in flight must clean up temporary residency
        // without poisoning the runtime or disrupting active submissions.
        struct OverlapEncodeError: Error {}
        let errDummy = try runtime.makeSharedBuffer(byteCount: 64, label: "ring.errDummy")
        XCTAssertThrowsError(
            try runtime.submitAsync(temporaryBuffers: [errDummy]) { _, _ in
                throw OverlapEncodeError()
            }
        ) { err in
            XCTAssertTrue(err is OverlapEncodeError)
        }
        XCTAssertFalse(runtime.isPoisoned)

        // Wait out-of-order (t4, then t2, then t3, then t1) and verify all disjoint outputs match.
        try runtime.waitForSubmission(t4)
        try runtime.waitForSubmission(t2)
        try runtime.waitForSubmission(t3)
        try runtime.waitForSubmission(t1)
        XCTAssertFalse(runtime.hasInFlightSubmissions)
        let w1 = unsafe Array(UnsafeBufferPointer(start: buf1.contents().bindMemory(to: UInt32.self, capacity: 256), count: 256))
        let w2 = unsafe Array(UnsafeBufferPointer(start: buf2.contents().bindMemory(to: UInt32.self, capacity: 256), count: 256))
        let w3 = unsafe Array(UnsafeBufferPointer(start: buf3.contents().bindMemory(to: UInt32.self, capacity: 256), count: 256))
        let w4 = unsafe Array(UnsafeBufferPointer(start: buf4.contents().bindMemory(to: UInt32.self, capacity: 256), count: 256))
        XCTAssertEqual(w1, w4, "Wrapped slot output must match earlier submission bit-for-bit")
        XCTAssertNotEqual(w1, w2, "Distinct seeds must produce distinct Philox outputs")
        XCTAssertNotEqual(w2, w3, "Distinct seeds must produce distinct Philox outputs")
    }

    /// Only for exercising a constrained per-allocation limit on a large GPU.
    /// Repeated boundary pages are independently mapped read-only. Never split
    /// a tensor or carry an offset over from an earlier mapping.
    private func partitions(_ file: SafetensorsFile, limit: Int, page: Int) throws -> [Set<String>] {
        var parts: [Set<String>] = []
        var start = 0
        for t in file.tensors.values.sorted(by: { $0.byteOffset < $1.byteOffset }) {
            let end = t.byteOffset + t.byteLength
            if parts.isEmpty || end - start > limit {
                start = t.byteOffset - t.byteOffset % page
                parts.append([])
            }
            _ = try MappedSafetensors.bufferLength(byteCount: end - start, alignment: page, deviceLimit: limit)
            parts[parts.count - 1].insert(t.name)
        }
        return parts
    }

    private func runRebasedSum(
        _ runtime: Metal4Runtime, _ view: MappedSafetensors, codes: [Int32], names: [String]
    ) throws -> [UInt32] {
        let tables = try names.map { try view.tensor($0) }
        let base = try XCTUnwrap(tables.first)
        let cp = try XCTUnwrap(tables.dropFirst().first)
        guard tables.count == 16, codes.count == 128, tables.allSatisfy({
            ($0.dtype == .bf16 || $0.dtype == .f32) && $0.shape.count == 2 && $0.shape[0] >= 2_048
                && $0.shape[1] == 2_048 && $0.isAligned(to: $0.dtype == .bf16 ? 2 : 4)
        }), tables.dropFirst().allSatisfy({ $0.dtype == cp.dtype }) else {
            throw Metal4Error.invalidInput("This fused fixture requires the original 16 installed tables.")
        }
        let pipe = try runtime.pipeline(named: "vocello_talker_batch_sum_codec_embeds_f32")
        let flags: UInt32 = (base.dtype == .f32 ? 1 : 0) | (cp.dtype == .f32 ? 2 : 0)
        let offsets = try runtime.makeSharedBuffer(copying: tables.map { UInt64($0.byteOffset) })
        let params = try runtime.makeConstantBuffer(Metal4TalkerEngine.TalkerBatchSumCodecEmbedsParams(
            batchSize: 8, dim: 2_048, numGroups: 16, talkerVocab: 2_048, cpVocab: 2_048, flags: flags, activeMask: .max
        ))
        let inputs = try runtime.makeSharedBuffer(copying: codes)
        let out = try runtime.makeSharedBuffer(byteCount: 8 * 2_048 * 4)
        let buffers = [inputs, view.buffer, offsets, out, params]
        try runtime.submitAndWait(temporaryBuffers: buffers) { encoder, arguments in
            for (index, buffer) in buffers.enumerated() { arguments.setAddress(buffer.gpuAddress, index: index) }
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(arguments)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: 8, height: 8, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
        let words = unsafe out.contents().assumingMemoryBound(to: UInt32.self)
        return unsafe Array(UnsafeBufferPointer(start: words, count: 8 * 2_048))
    }

    func testRealInstalledSegmentOwnershipAndFusedOffsets() throws {
        let runtime = try requireMetal4Runtime()
        let page = Int(getpagesize())
        let limit = 512 * 1_048_576
        for mode in ["Base", "CustomVoice", "VoiceDesign"] {
            let folder = Self.localModelsRoot.appendingPathComponent("Qwen3-TTS-12Hz-1.7B-\(mode)-hybrid-attn")
            let url = folder.appendingPathComponent("model.safetensors")
            guard FileManager.default.isReadableFile(atPath: url.path) else { throw XCTSkip("Installed stack unavailable.") }
            let file = try SafetensorsFile(url: url)
            XCTAssertThrowsError(try partitions(file, limit: limit / 2, page: page))
            let groups = try partitions(file, limit: limit, page: page)
            XCTAssertEqual(groups.count, 3)
            XCTAssertEqual(groups.reduce(0) { $0 + $1.count }, file.tensors.count)
            XCTAssertEqual(groups.reduce(Set<String>()) { $0.union($1) }, Set(file.tensors.keys))
            let codes = (0..<128).map { Int32(($0 * 107 + 3) % 2_048) }
            let full = try autoreleasepool {
                let talker = try Metal4TalkerEngine(weightsURL: url, runtime: runtime)
                return try talker.sumCodecEmbeddings(codes: codes, frameCount: 8)
            }
            let names = ["talker.model.codec_embedding.weight"]
                + (0..<15).map { "talker.code_predictor.model.codec_embedding.\($0).weight" }
            let owners = groups.filter { $0.isSuperset(of: names) }
            XCTAssertEqual(owners.count, 1)
            for group in groups {
                try autoreleasepool {
                    let view = try MappedSafetensors(file: file, device: runtime.device, tensorNames: group)
                    XCTAssertLessThanOrEqual(view.buffer.length, limit)
                    XCTAssertEqual(view.fileOffset % page, 0)
                    XCTAssertEqual(view.tensors.count, group.count)
                    if let foreign = file.tensors.keys.first(where: { !group.contains($0) }) {
                        XCTAssertThrowsError(try view.gpuAddress(for: foreign))
                    }
                    for key in group {
                        let absolute = try file.tensor(key)
                        let local = try view.tensor(key)
                        XCTAssertEqual(local.byteOffset + view.fileOffset, absolute.byteOffset)
                        XCTAssertLessThanOrEqual(local.byteOffset + local.byteLength, view.fileByteLength)
                        XCTAssertEqual(try view.gpuAddress(for: key), view.buffer.gpuAddress + UInt64(local.byteOffset))
                        let n = min(16, absolute.byteLength)
                        for offset in [0, absolute.byteLength - n] {
                            XCTAssertEqual(try view.readBytes(at: local.byteOffset + offset, count: n),
                                           try file.readBytes(at: absolute.byteOffset + offset, count: n))
                        }
                    }
                    if group.isSuperset(of: names) {
                        // A zero base could hide passing file-absolute offsets.
                        XCTAssertGreaterThan(view.fileOffset, 0)
                        let projected = try runRebasedSum(runtime, view, codes: codes, names: names)
                        XCTAssertEqual(projected, full.map(\.bitPattern))
                    }
                }
            }
            TestMetal4Runtime.writeRecord(
                "[VIEWS] mode=\(mode) owners=\(groups.count) tensors=\(file.tensors.count) tables=\(names.count)"
            )
        }
    }

    /// Reopen only the immutable text table. Re-resolve every GPU address
    /// after each open, then release after fenced completion. No eviction policy.
    func testRealInstalledTextViewReleaseAndReopen() throws {
        let runtime = try requireMetal4Runtime()
        let prefix = "talker.model.text_embedding."
        let url = Self.localModelsRoot
            .appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/model.safetensors")
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw XCTSkip("Installed stack unavailable.") }
        let file = try SafetensorsFile(url: url)
        let w = try file.tensor(prefix + "weight")
        let s = try file.tensor(prefix + "scales")
        let b = try file.tensor(prefix + "biases")
        guard w.dtype == .u32, s.dtype == .bf16, b.dtype == .bf16,
              s.shape == b.shape, s.shape.count == 2, w.shape.count == 2, w.shape[0] == s.shape[0],
              w.shape[0] > 100, w.shape[0] < Int(Int32.max), s.shape[1] > 0,
              w.shape[1] * 4 == s.shape[1] * 64, w.shape[1] <= 4_096 else {
            throw Metal4Error.invalidInput("This fixture needs the installed Q8 text embedding shape.")
        }
        let dimension = w.shape[1] * 4
        var ids = (0..<61).map { Int32(($0 * 103) % w.shape[0]) }
        ids += [Int32(w.shape[0] / 2), Int32(w.shape[0] - 1), 0]
        let reference = try autoreleasepool {
            try Metal4TalkerEngine(weightsURL: url, runtime: runtime).embedTextRaw(tokenIDs: ids).map(\.bitPattern)
        }
        let pipe = try runtime.pipeline(named: "vocello_talker_embed_q8_f32")
        let tokens = try runtime.makeSharedBuffer(copying: ids)
        let out = try runtime.makeSharedBuffer(byteCount: reference.count * 4)
        let constants = try runtime.makeConstantBuffer(SIMD4<UInt32>(UInt32(ids.count), UInt32(dimension), UInt32(w.shape[0]), 64))
        func dispatch(_ table: MappedSafetensors) throws {
            let addresses = try ["weight", "scales", "biases"].map { try table.gpuAddress(for: prefix + $0) }
            _ = unsafe memset(out.contents(), 0xff, out.length)
            try runtime.submitAndWait(temporaryBuffers: [tokens, table.buffer, out, constants]) { encoder, arguments in
                arguments.setAddress(tokens.gpuAddress, index: 0)
                for (i, address) in addresses.enumerated() { arguments.setAddress(address, index: i + 1) }
                arguments.setAddress(out.gpuAddress, index: 4)
                arguments.setAddress(constants.gpuAddress, index: 5)
                encoder.setComputePipelineState(pipe)
                encoder.setArgumentTable(arguments)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (dimension + 15) / 16, height: (ids.count + 15) / 16, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1)
                )
            }
        }

        func verify() {
            let words = unsafe out.contents().assumingMemoryBound(to: UInt32.self)
            let actual = unsafe Array(UnsafeBufferPointer(start: words, count: reference.count))
            XCTAssertTrue(actual == reference)
        }

        // Both intervals follow a completed lookup on the same file. Hold
        // the view across the second dispatch or retire and re-open it.
        // Only one mapping is live at a time. No artificial cache purge.
        for round in 0 ..< 10 {
            for reopen in round.isMultiple(of: 2) ? [false, true] : [true, false] {
                let initial = runtime.memorySnapshot()
                weak var witness: (any MTLBuffer)?
                var kept: MappedSafetensors? = try autoreleasepool {
                    let table = try MappedSafetensors(file: file, device: runtime.device, tensorPrefix: prefix)
                    try dispatch(table)
                    witness = table.buffer
                    return reopen ? nil : table
                }
                runtime.drainCompletedSubmissions()
                verify()
                XCTAssertEqual(witness == nil, reopen)
                let idle = runtime.memorySnapshot()
                let before = try XCTUnwrap(Metal4SubmissionProfile.Faults.snapshot())
                let start = Metal4SubmissionProfile.now()
                let (end, active, after) = try autoreleasepool {
                    let table = try kept ?? MappedSafetensors(file: file, device: runtime.device, tensorPrefix: prefix)
                    witness = table.buffer
                    try dispatch(table)
                    return try withExtendedLifetime(table) {
                        let end = Metal4SubmissionProfile.now()
                        let after = try XCTUnwrap(Metal4SubmissionProfile.Faults.snapshot())
                        return (end, runtime.memorySnapshot(), after)
                    }
                }
                kept = nil
                runtime.drainCompletedSubmissions()
                let released = runtime.memorySnapshot()
                XCTAssertNil(witness)
                verify()
                TestMetal4Runtime.writeRecord(
                    "[REOPEN] round=\(round) new=\(reopen) ms=\((end - start) * 1_000) "
                    + "idleMetalMiB=\(idle.metalAllocatedMB - initial.metalAllocatedMB) "
                    + "idlePhysMiB=\(idle.physFootprintMB - initial.physFootprintMB) "
                    + "releasedMetalMiB=\(active.metalAllocatedMB - released.metalAllocatedMB) "
                    + "releasedPhysMiB=\(active.physFootprintMB - released.physFootprintMB) "
                    + "faults=\(Int(after.faults) - Int(before.faults)) pageins=\(Int(after.pageins) - Int(before.pageins))"
                )
            }
        }
    }

    func testMappedSafetensorsMultiPageCoalescingExcludesInteriorColdPages() throws {
        let runtime = try requireMetal4Runtime()
        let tempDir = try makeTempDir()
        let pageSize = max(4096, Int(getpagesize()))
        // Build a 6-page safetensors file: [hot_a (1 page), cold_mid (3 pages), hot_b (1 page)].
        let hotBytes = Data(repeating: 0x3F, count: pageSize)
        let coldBytes = Data(repeating: 0x11, count: pageSize * 3)
        let fileURL = tempDir.appendingPathComponent("multipage.safetensors")
        try writeSyntheticSafetensors(
            to: fileURL,
            tensors: [
                ("hot_a", "U8", [hotBytes.count], hotBytes),
                ("cold_mid", "U8", [coldBytes.count], coldBytes),
                ("hot_b", "U8", [hotBytes.count], hotBytes),
            ]
        )

        let mapped = try MappedSafetensors(url: fileURL, device: runtime.device)
        let hotA = try mapped.tensor("hot_a")
        let file = try SafetensorsFile(url: fileURL)
        XCTAssertThrowsError(try MappedSafetensors(file: file, device: runtime.device, tensorNames: ["hot_a", "missing"]))
        XCTAssertThrowsError(try MappedSafetensors(file: file, device: runtime.device, tensorNames: []))
        let narrow = try MappedSafetensors(file: file, device: runtime.device, tensorNames: ["hot_b"])
        XCTAssertGreaterThan(narrow.fileOffset, 0)
        let absolute = try file.tensor("hot_b")
        let local = try narrow.tensor("hot_b")
        XCTAssertNotEqual(absolute.byteOffset, local.byteOffset)
        XCTAssertThrowsError(try narrow.gpuAddress(for: absolute))
        XCTAssertThrowsError(try narrow.gpuAddress(for: hotA))
        XCTAssertEqual(try narrow.gpuAddress(for: local), try narrow.gpuAddress(for: "hot_b"))
        XCTAssertThrowsError(try narrow.gpuAddress(for: "hot_a"))
        XCTAssertEqual(try narrow.readBytes(at: narrow.tensor("hot_b").byteOffset, count: hotBytes.count), hotBytes)
        let coldMid = try mapped.tensor("cold_mid")
        let hotB = try mapped.tensor("hot_b")

        // Feed unsorted + out-of-bounds ranges for hot_a and hot_b only.
        let spans = mapped.coalescedPageAlignedRanges([
            hotB.byteOffset ..< (hotB.byteOffset + hotB.byteLength),
            hotA.byteOffset ..< (hotA.byteOffset + hotA.byteLength),
            -128 ..< 0,
            mapped.mappedByteLength ..< (mapped.mappedByteLength + 4096),
        ])
        XCTAssertEqual(spans.count, 2, "Disjoint hot spans separated by a 3-page cold tensor must stay separate")
        XCTAssertLessThan(spans[0].upperBound, spans[1].lowerBound)
        // The interior page of cold_mid must NOT be included in either wake prefetch span.
        let coldInteriorOffset = coldMid.byteOffset + pageSize
        XCTAssertFalse(spans.contains { $0.contains(coldInteriorOffset) })
        let totalSpanBytes = spans.reduce(0) { $0 + $1.count }
        XCTAssertLessThan(totalSpanBytes, mapped.mappedByteLength)
        XCTAssertEqual(mapped.adviseWillNeed(byteRanges: spans), 0)
    }

    // MARK: - Safetensors Zero-Copy, Aligned Staging & Failure Modes

    func testMappedAndAlignedStagedSafetensorsRoundTripAndModes() throws {
        let runtime = try requireMetal4Runtime()
        let tempDir = try makeTempDir()

        let f32Values: [Float] = [1.5, -2.25, 0.0, 42.125]
        let f16Values: [Float16] = [1.0, -0.5, 3.25, 0.125]
        let bf16Values: [UInt16] = [0x3F80, 0xC000, 0x3F00, 0x4040] // 1.0, -2.0, 0.5, 3.0

        let fileURL = tempDir.appendingPathComponent("misaligned.safetensors")
        try writeSyntheticSafetensors(
            to: fileURL,
            tensors: [
                ("a_f32", "F32", [2, 2], f32Values.withUnsafeBytes { unsafe Data($0) }),
                ("b_f16", "F16", [4], f16Values.withUnsafeBytes { unsafe Data($0) }),
                ("c_bf16", "BF16", [4], bf16Values.withUnsafeBytes { unsafe Data($0) }),
            ],
            padHeaderToMisaligned8: true
        )

        let mapped = try MappedSafetensors(url: fileURL, device: runtime.device)
        XCTAssertEqual(mapped.dataStart % 16, 8)
        XCTAssertEqual(try mapped.readFloatArray(named: "a_f32"), f32Values)
        XCTAssertEqual(try mapped.readFloatArray(named: "b_f16"), [1.0, -0.5, 3.25, 0.125])
        XCTAssertEqual(try mapped.readFloatArray(named: "c_bf16"), [1.0, -2.0, 0.5, 3.0])
        XCTAssertEqual(mapped.adviseDontNeed(), 0)
        XCTAssertEqual(mapped.adviseWillNeed(), 0)
        let aView = try mapped.tensor("a_f32")
        let cView = try mapped.tensor("c_bf16")
        let coalesced = mapped.coalescedPageAlignedRanges([
            aView.byteOffset ..< (aView.byteOffset + aView.byteLength),
            cView.byteOffset ..< (cView.byteOffset + cView.byteLength),
        ])
        XCTAssertEqual(coalesced.count, 1)
        XCTAssertEqual(coalesced[0].lowerBound, 0)
        XCTAssertEqual(mapped.adviseWillNeed(byteRanges: coalesced), 0)

        // Checksum must match CPU XOR and leave residency set detached after returning.
        let resSet = try mapped.makeResidencySet()
        XCTAssertFalse(runtime.isResidencySetAttached(resSet))
        let gpuXor = try runtime.verifyZeroCopyPageChecksum(for: mapped)
        XCTAssertFalse(runtime.isResidencySetAttached(resSet))
        let wordCount = (mapped.fileByteLength / 16) * 4
        let cpuPtr = unsafe mapped.buffer.contents().bindMemory(to: UInt32.self, capacity: max(1, wordCount))
        var cpuXor: UInt32 = 0
        for i in 0 ..< wordCount {
            cpuXor ^= unsafe cpuPtr[i]
        }
        XCTAssertEqual(gpuXor, cpuXor)

        // Staged with upcastHalfToFloat32 = true: verify ALL 3 tensors (F32, F16->F32, BF16->F32).
        let staged = try AlignedStagedSafetensors(url: fileURL, device: runtime.device, upcastHalfToFloat32: true)
        XCTAssertThrowsError(try staged.gpuAddress(for: mapped.tensor("b_f16")))
        for (_, view) in staged.tensors {
            XCTAssertEqual(try staged.gpuAddress(for: view), try staged.gpuAddress(for: view.name))
            XCTAssertTrue(view.isAligned(to: 256), "Expected 256B alignment for \(view.name)")
            XCTAssertEqual(view.dtype, .f32)
        }
        func readStagedFloats(_ name: String) throws -> [Float] {
            let v = try staged.tensor(name)
            let p = unsafe staged.buffer.contents().advanced(by: v.byteOffset)
                .bindMemory(to: Float.self, capacity: v.elementCount)
            return unsafe Array(UnsafeBufferPointer(start: p, count: v.elementCount))
        }
        XCTAssertEqual(try readStagedFloats("a_f32"), f32Values)
        XCTAssertEqual(try readStagedFloats("b_f16"), [1.0, -0.5, 3.25, 0.125])
        XCTAssertEqual(try readStagedFloats("c_bf16"), [1.0, -2.0, 0.5, 3.0])

        // Staged with upcastHalfToFloat32 = false preserves F16 / BF16 dtypes.
        let stagedRaw = try AlignedStagedSafetensors(url: fileURL, device: runtime.device, upcastHalfToFloat32: false)
        XCTAssertEqual(try stagedRaw.tensor("a_f32").dtype, .f32)
        XCTAssertEqual(try stagedRaw.tensor("b_f16").dtype, .f16)
        XCTAssertEqual(try stagedRaw.tensor("c_bf16").dtype, .bf16)
    }

    func testSafetensorsRejectsMalformedFilesOverflowsAndInvalidAlignment() throws {
        let runtime = try requireMetal4Runtime()
        let tempDir = try makeTempDir()

        // 1. Missing file throws ioFailed with basename only (no full path leak).
        let missing = tempDir.appendingPathComponent("does_not_exist.safetensors")
        XCTAssertThrowsError(try MappedSafetensors(url: missing, device: runtime.device)) { err in
            guard case Metal4Error.ioFailed(let fileName, _) = err else {
                return XCTFail("Unexpected error: \(err)")
            }
            XCTAssertEqual(fileName, "does_not_exist.safetensors")
        }

        // 2. Directory (non-regular file) is rejected.
        XCTAssertThrowsError(try MappedSafetensors(url: tempDir, device: runtime.device)) { err in
            guard case Metal4Error.invalidSafetensors = err else {
                return XCTFail("Unexpected error: \(err)")
            }
        }

        // 3. Truncated (< 8 bytes) file is rejected.
        let tiny = tempDir.appendingPathComponent("tiny.safetensors")
        try Data([1, 2, 3]).write(to: tiny)
        XCTAssertThrowsError(try MappedSafetensors(url: tiny, device: runtime.device))

        // 4. Header length with bit 63 set (would trap Int(UInt64) without overflow guard) is rejected.
        let badLen = tempDir.appendingPathComponent("badlen.safetensors")
        var badLenData = Data()
        var huge = UInt64(0xFFFF_FFFF_FFFF_FFFF).littleEndian
        withUnsafeBytes(of: &huge) { unsafe badLenData.append(contentsOf: $0) }
        badLenData.append(contentsOf: [0x7B, 0x7D])
        try badLenData.write(to: badLen)
        XCTAssertThrowsError(try MappedSafetensors(url: badLen, device: runtime.device))

        // 5. Negative dimensions [-2, -2] (whose product would be +4) are rejected.
        let negHeader = #"{"bad":{"dtype":"F32","shape":[-2,-2],"data_offsets":[0,16]}}"#.data(using: .utf8)!
        XCTAssertThrowsError(
            try MappedSafetensors.parseHeader(
                headerData: negHeader,
                dataStart: 8 + negHeader.count,
                fileLength: 8 + negHeader.count + 16,
                fileName: "neg.safetensors"
            )
        ) { err in
            guard case Metal4Error.shapeMismatch = err else {
                return XCTFail("Expected shapeMismatch, got \(err)")
            }
        }

        // 6. Shape element-count overflow is rejected without trapping.
        let ovfHeader = #"{"big":{"dtype":"F32","shape":[10000000000,10000000000],"data_offsets":[0,16]}}"#.data(using: .utf8)!
        XCTAssertThrowsError(
            try MappedSafetensors.parseHeader(
                headerData: ovfHeader,
                dataStart: 8 + ovfHeader.count,
                fileLength: 8 + ovfHeader.count + 16,
                fileName: "ovf.safetensors"
            )
        )

        // 7. Invalid non-power-of-two or <4 alignment is rejected by AlignedStagedSafetensors.
        let validURL = tempDir.appendingPathComponent("valid.safetensors")
        let vals: [Float] = [1, 2]
        try writeSyntheticSafetensors(
            to: validURL,
            tensors: [("w", "F32", [2], vals.withUnsafeBytes { unsafe Data($0) })]
        )
        XCTAssertThrowsError(
            try AlignedStagedSafetensors(url: validURL, device: runtime.device, alignment: 12)
        )
        XCTAssertThrowsError(
            try AlignedStagedSafetensors(url: validURL, device: runtime.device, upcastHalfToFloat32: true, alignment: 2)
        )
    }

    // MARK: - Philox4x32-10 Canonical Random123 KAT + GPU vs CPU Bit-Exact

    func testPhilox4x3210CanonicalKATAndGPUvsCPUBitExact() throws {
        let runtime = try requireMetal4Runtime()
        let pipe = try runtime.pipeline(named: "vocello_philox4x32_10")

        // Canonical Salmon et al. (SC11) Random123 Philox4x32-10 known-answer test vector:
        // counter = (0, 0, 0, 0), key = (0, 0) -> (0x6627e8d5, 0xe169c58d, 0xbc57ac4c, 0x9b00dbd8).
        let katExpected = SIMD4<UInt32>(0x6627_E8D5, 0xE169_C58D, 0xBC57_AC4C, 0x9B00_DBD8)
        XCTAssertEqual(
            Self.cpuPhilox4x32_10(counter: SIMD4<UInt32>(0, 0, 0, 0), key: SIMD2<UInt32>(0, 0)),
            katExpected,
            "CPU Philox4x32-10 failed Random123 KAT vector"
        )

        let katOut = try runtime.makeSharedBuffer(byteCount: 64, label: "philox.kat")
        let zeroSeed = try runtime.makeConstantBuffer(UInt64(0))
        let oneCount = try runtime.makeConstantBuffer(UInt32(1))
        try runtime.submitAndWait(temporaryBuffers: [katOut, zeroSeed, oneCount]) { encoder, args in
            args.setAddress(katOut.gpuAddress, index: 0)
            args.setAddress(zeroSeed.gpuAddress, index: 1)
            args.setAddress(oneCount.gpuAddress, index: 2)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }
        let katPtr = unsafe katOut.contents().bindMemory(to: SIMD4<UInt32>.self, capacity: 1)
        XCTAssertEqual(unsafe katPtr[0], katExpected, "GPU Philox4x32-10 failed Random123 KAT vector")

        // Full 1024-lane sweep with non-zero seed.
        let count: UInt32 = 1024
        let seed: UInt64 = 0x564F_4345_4C4C_4F34
        let outBuf = try runtime.makeSharedBuffer(
            byteCount: Int(count) * MemoryLayout<SIMD4<UInt32>>.stride,
            label: "philox.out"
        )
        let seedBuf = try runtime.makeConstantBuffer(seed, label: "philox.seed")
        let countBuf = try runtime.makeConstantBuffer(count, label: "philox.count")

        try runtime.submitAndWait(temporaryBuffers: [outBuf, seedBuf, countBuf]) { encoder, args in
            args.setAddress(outBuf.gpuAddress, index: 0)
            args.setAddress(seedBuf.gpuAddress, index: 1)
            args.setAddress(countBuf.gpuAddress, index: 2)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: Int(count) / 64, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1)
            )
        }

        let ptr = unsafe outBuf.contents().bindMemory(to: SIMD4<UInt32>.self, capacity: Int(count))
        let key = SIMD2<UInt32>(UInt32(truncatingIfNeeded: seed), UInt32(truncatingIfNeeded: seed >> 32))
        for idx in 0 ..< Int(count) {
            let expected = Self.cpuPhilox4x32_10(counter: SIMD4<UInt32>(UInt32(idx), 0, 0, 0), key: key)
            XCTAssertEqual(unsafe ptr[idx], expected, "Mismatch at counter \(idx)")
        }
    }

    func testProductionTalkerSamplerUsesPhiloxStepCodebookAndTopKThreshold() throws {
        let runtime = try requireMetal4Runtime()
        let url = try TalkerMetal4Tests.writeSyntheticTalker(withMTP: false, seed: 0x5A71)
        defer { try? FileManager.default.removeItem(at: url) }
        let engine = try Metal4TalkerEngine(
            weightsURL: url, runtime: runtime,
            mropeSection: [4, 2, 2], codecEosTokenId: 50, codecVocabSize: 48
        )

        func draw(
            _ logits: [Float], seed: UInt64, step: UInt32, book: UInt32, k: Int,
            temperature: Float = 1, uniform: Float? = nil
        ) throws -> Int32 {
            let params = engine.makeSampleParams(
                vocabSize: logits.count, codecVocabSize: logits.count, eosTokenId: .max,
                allowsEOS: false, suppressAboveCodec: false,
                sampling: .init(temperature: temperature, topP: 1, topK: k, minP: 0, seed: seed),
                outCodeOffset: 0, updateSeenMask: false, computeIntrospect: false,
                stepCounter: step, codebookIndex: book, uniform: uniform
            )
            let output = try runtime.makeConstantBuffer(Int32(-2))
            let buffers = [
                try runtime.makeSharedBuffer(copying: logits),
                try runtime.makeSharedBuffer(copying: [UInt8](repeating: 0, count: logits.count)),
                output, try runtime.makeSharedBuffer(byteCount: 8),
                try runtime.makeConstantBuffer(params),
            ]
            try runtime.submitAndWait(temporaryBuffers: buffers) { encoder, args in
                for (index, buffer) in buffers.enumerated() {
                    args.setAddress(buffer.gpuAddress, index: index)
                }
                encoder.setComputePipelineState(engine.samplePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: 1, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }
            return unsafe output.contents().load(as: Int32.self)
        }

        // Equal weights on 2^11 bins make the sampled ID exactly the high
        // 11 bits of the first Philox word, independently of floating-point exp.
        let equal = [Float](repeating: 0, count: 2_048)
        for seed: UInt64 in [0, 0xC0DE_CAFE, 0xBA5E_1000_0000_0000, 0xFEDC_BA98_7654_3210] {
            let key = SIMD2<UInt32>(UInt32(truncatingIfNeeded: seed), UInt32(seed >> 32))
            for (step, book): (UInt32, UInt32) in [(0, 0), (0, 1), (1, 0), (19, 7), (.max, 15)] {
                let random = Self.cpuPhilox4x32_10(counter: SIMD4(step, book, 0, 0), key: key)
                let sampled = try draw(equal, seed: seed, step: step, book: book, k: 0)
                XCTAssertEqual(sampled, Int32(random.x >> 21), "seed=\(seed), step=\(step), codebook=\(book)")
            }
        }

        // Zero counter and key produce 0x6627e8d5. At u ≈ 0.399 the
        // second of four tied maxima wins. Strictly lower logits are removed.
        let tied: [Float] = [-0.01, -0.01, 0, 0, 0, 0]
        XCTAssertEqual(try draw(tied, seed: 0, step: 0, book: 0, k: 1), 3)
        XCTAssertEqual(try draw(tied, seed: 0, step: 0, book: 0, k: 1, temperature: 0), 2)
        XCTAssertEqual(try draw([0, 0, 0, 0], seed: 0, step: 0, book: 0, k: 1), 1)

        // Independent MLX scalar uniform vectors across the predictor/frame boundary.
        var keys = MLX321DrawStream(seed: 0x1234_5678_ABCD_EF01)
        var stream = keys
        XCTAssertEqual(keys.nextKey(), SIMD2(0x4D4F_3D6E, 0x48AF_59B2))
        XCTAssertEqual(keys.nextKey(), SIMD2(0xE704_4DC7, 0x7C3D_457E))
        var zero = MLX321DrawStream(seed: 0)
        let first = stream.nextFrame().uniforms
        XCTAssertEqual(zero.nextFrame().uniforms[0].bitPattern, 0x3DD7_CBB9)
        let second = stream.nextFrame().uniforms
        XCTAssertEqual([first[0], first[1], first[14], first[15]].map(\.bitPattern),
                       [0x3F6F_DA89, 0x3F0D_E038, 0x3EF6_BD8F, 0x3F1F_3639])
        XCTAssertEqual([second[0], second[1], second[15], stream.nextFrame().uniforms[0]].map(\.bitPattern),
                       [0x3F6B_E38D, 0x3E47_73B6, 0x3D90_9307, 0x3F47_A42A])
        var high = MLX321DrawStream(seed: .max)
        XCTAssertEqual(high.nextFrame().uniforms[0].bitPattern, 0x3F2B_0F92)
        let boundaries: [Float] = [0, 0.5, Float(1).nextDown, first[0], second[15]]
        for u in boundaries {
            XCTAssertEqual(try draw(equal, seed: 0, step: 0, book: 0, k: 0, uniform: u), Int32(u * 2_048))
        }
    }

    private static func cpuPhilox4x32_10(counter: SIMD4<UInt32>, key: SIMD2<UInt32>) -> SIMD4<UInt32> {
        let m0: UInt32 = 0xD251_1F53
        let m1: UInt32 = 0xCD9E_8D57
        let w0: UInt32 = 0x9E37_79B9
        let w1: UInt32 = 0xBB67_AE85
        var c = counter
        var k = key
        for _ in 0 ..< 10 {
            let p0 = m0.multipliedFullWidth(by: c.x)
            let p1 = m1.multipliedFullWidth(by: c.z)
            c = SIMD4<UInt32>(p1.high ^ c.y ^ k.x, p1.low, p0.high ^ c.w ^ k.y, p0.low)
            k.x &+= w0
            k.y &+= w1
        }
        return c
    }

    // MARK: - Deterministic Model-Free Synthetic Q4 & Q8 Affine GEMV Tests

    func testSyntheticQ4AndQ8AffineGEMVParity() throws {
        let runtime = try requireMetal4Runtime()
        let tempDir = try makeTempDir()

        let inDim = 256
        let outDim = 32
        let numGroups = inDim / 64
        let q4PackedCols = inDim / 8
        let q8PackedCols = inDim / 4

        var q4Weights = [UInt32](repeating: 0, count: outDim * q4PackedCols)
        var q8Weights = [UInt32](repeating: 0, count: outDim * q8PackedCols)
        var scales = [UInt16](repeating: 0, count: outDim * numGroups)
        var biases = [UInt16](repeating: 0, count: outDim * numGroups)

        func toBF16(_ v: Float) -> UInt16 {
            let bits = v.bitPattern
            return UInt16((bits &+ (0x7FFF &+ ((bits >> 16) & 1))) >> 16)
        }

        for r in 0 ..< outDim {
            for g in 0 ..< numGroups {
                scales[r * numGroups + g] = toBF16(Float((r + g) % 5 + 1) * 0.03125)
                biases[r * numGroups + g] = toBF16(Float(((r * 3 + g) % 7) - 3) * 0.0625)
            }
            for c in 0 ..< q4PackedCols {
                var w: UInt32 = 0
                for nib in 0 ..< 8 {
                    let q = UInt32((r * 13 + c * 7 + nib * 3) & 0xF)
                    w |= (q << UInt32(nib * 4))
                }
                q4Weights[r * q4PackedCols + c] = w
            }
            for c in 0 ..< q8PackedCols {
                var w: UInt32 = 0
                for b in 0 ..< 4 {
                    let q = UInt32((r * 17 + c * 11 + b * 5) & 0xFF)
                    w |= (q << UInt32(b * 8))
                }
                q8Weights[r * q8PackedCols + c] = w
            }
        }

        let fileURL = tempDir.appendingPathComponent("synth_quant.safetensors")
        try writeSyntheticSafetensors(
            to: fileURL,
            tensors: [
                ("q4.weight", "U32", [outDim, q4PackedCols], q4Weights.withUnsafeBytes { unsafe Data($0) }),
                ("q4.scales", "BF16", [outDim, numGroups], scales.withUnsafeBytes { unsafe Data($0) }),
                ("q4.biases", "BF16", [outDim, numGroups], biases.withUnsafeBytes { unsafe Data($0) }),
                ("q8.weight", "U32", [outDim, q8PackedCols], q8Weights.withUnsafeBytes { unsafe Data($0) }),
                ("q8.scales", "BF16", [outDim, numGroups], scales.withUnsafeBytes { unsafe Data($0) }),
                ("q8.biases", "BF16", [outDim, numGroups], biases.withUnsafeBytes { unsafe Data($0) }),
            ]
        )

        let mapped = try MappedSafetensors(url: fileURL, device: runtime.device)
        let resSet = try mapped.makeResidencySet()
        runtime.attachResidencySet(resSet)
        defer { runtime.detachResidencySet(resSet) }
        try assertQuantizedGEMV(runtime: runtime, mapped: mapped, prefix: "q4", bits: 4)
        try assertQuantizedGEMV(runtime: runtime, mapped: mapped, prefix: "q8", bits: 8)
    }

    // MARK: - Hostile-Dynamic-Range FP32 NAX Anti-TF32 Precision Gate (F-17)

    func testStrictFP32MatMulNoTF32Drift() throws {
        let runtime = try requireMetal4Runtime()
        let m: Int32 = 128
        let n: Int32 = 128
        let k: Int32 = 128

        var a = [Float](repeating: 0, count: Int(m * k))
        var b = [Float](repeating: 0, count: Int(k * n))
        for i in 0 ..< Int(m) {
            for col in 0 ..< Int(k) {
                if col == 0 {
                    a[i * Int(k) + col] = 1024.0
                } else if col == 1 {
                    a[i * Int(k) + col] = -1024.0
                } else {
                    let v: Float = 1.0 + Float((i * 7 + col * 13) % 19) * (1.0 / 32768.0)
                    a[i * Int(k) + col] = (col % 2 == 0) ? v : -v
                }
            }
        }
        for row in 0 ..< Int(k) {
            for j in 0 ..< Int(n) {
                b[row * Int(n) + j] = row < 2 ? 1.0 : (1.0 + Float((row * 11 + j * 5) % 23) * (1.0 / 65536.0))
            }
        }

        var ref = [Double](repeating: 0, count: Int(m * n))
        for i in 0 ..< Int(m) {
            for j in 0 ..< Int(n) {
                var acc = 0.0
                for col in 0 ..< Int(k) {
                    acc += Double(a[i * Int(k) + col]) * Double(b[col * Int(n) + j])
                }
                ref[i * Int(n) + j] = acc
            }
        }

        let aBuf = try runtime.makeSharedBuffer(copying: a, label: "fp32.A")
        let bBuf = try runtime.makeSharedBuffer(copying: b, label: "fp32.B")
        let cMppBuf = try runtime.makeSharedBuffer(byteCount: Int(m * n) * 4, label: "fp32.C.mpp")
        let cSimdBuf = try runtime.makeSharedBuffer(byteCount: Int(m * n) * 4, label: "fp32.C.simd")
        let mBuf = try runtime.makeConstantBuffer(m)
        let nBuf = try runtime.makeConstantBuffer(n)
        let kBuf = try runtime.makeConstantBuffer(k)

        let mppPipe = try runtime.pipeline(named: "vocello_mpp_matmul_f32")
        let simdPipe = try runtime.pipeline(named: "vocello_simdgroup_matmul_f32")

        try runtime.submitAndWait(
            temporaryBuffers: [aBuf, bBuf, cMppBuf, cSimdBuf, mBuf, nBuf, kBuf]
        ) { encoder, args in
            args.setAddress(aBuf.gpuAddress, index: 0)
            args.setAddress(bBuf.gpuAddress, index: 1)
            args.setAddress(cMppBuf.gpuAddress, index: 2)
            args.setAddress(mBuf.gpuAddress, index: 3)
            args.setAddress(nBuf.gpuAddress, index: 4)
            args.setAddress(kBuf.gpuAddress, index: 5)
            encoder.setComputePipelineState(mppPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: Int(n / 32), height: Int(m / 64), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )

            args.setAddress(cSimdBuf.gpuAddress, index: 2)
            args.setAddress(kBuf.gpuAddress, index: 3)
            args.setAddress(nBuf.gpuAddress, index: 4)
            encoder.setComputePipelineState(simdPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: Int(n / 8), height: Int(m / 8), depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }

        let elemCount = Int(m * n)
        let mppPtr = unsafe cMppBuf.contents().bindMemory(to: Float.self, capacity: elemCount)
        let simdPtr = unsafe cSimdBuf.contents().bindMemory(to: Float.self, capacity: elemCount)
        var maxMppErr = 0.0
        var maxSimdErr = 0.0
        for idx in 0 ..< elemCount {
            maxMppErr = max(maxMppErr, abs(Double(unsafe mppPtr[idx]) - ref[idx]))
            maxSimdErr = max(maxSimdErr, abs(Double(unsafe simdPtr[idx]) - ref[idx]))
        }
        XCTAssertLessThan(maxMppErr, 5e-6, "MPP matmul2d FP32 drifted (TF32 trap): \(maxMppErr)")
        XCTAssertLessThan(maxSimdErr, 5e-6, "simdgroup matmul FP32 drifted: \(maxSimdErr)")
    }

    // MARK: - Local Installed Shipped Weights Tests (Skipped in Model-Free CI)

    func testRealInstalledCustomVoiceZeroCopyFootprintAndQ4Q8Parity() throws {
        let modelURL = Self.localModelsRoot
            .appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/model.safetensors")
        guard FileManager.default.isReadableFile(atPath: modelURL.path) else {
            throw XCTSkip("Installed CustomVoice safetensors not present in this environment.")
        }

        let runtime = try requireMetal4Runtime()
        let before = runtime.memorySnapshot()
        let mapped = try MappedSafetensors(url: modelURL, device: runtime.device)
        let gpuXor = try runtime.verifyZeroCopyPageChecksum(for: mapped)

        let wordCount = (mapped.fileByteLength / 16) * 4
        let u32Ptr = unsafe mapped.buffer.contents().bindMemory(to: UInt32.self, capacity: wordCount)
        var cpuXor: UInt32 = 0
        for i in 0 ..< wordCount {
            cpuXor ^= unsafe u32Ptr[i]
        }
        XCTAssertEqual(gpuXor, cpuXor, "Zero-copy GPU/CPU checksum mismatch")

        let afterBoth = runtime.memorySnapshot()
        let footprintDeltaMB = afterBoth.physFootprintMB - before.physFootprintMB
        XCTAssertLessThan(
            footprintDeltaMB,
            128.0,
            "MAP_SHARED zero-copy phys_footprint grew unexpectedly by \(footprintDeltaMB) MB."
        )

        let resSet = try mapped.makeResidencySet()
        runtime.attachResidencySet(resSet)
        defer { runtime.detachResidencySet(resSet) }

        try assertQuantizedGEMV(
            runtime: runtime,
            mapped: mapped,
            prefix: "talker.model.layers.0.mlp.gate_proj",
            bits: 4
        )
        try assertQuantizedGEMV(
            runtime: runtime,
            mapped: mapped,
            prefix: "talker.model.layers.0.self_attn.q_proj",
            bits: 8
        )
        XCTAssertEqual(mapped.adviseDontNeed(), 0)
    }

    private func assertQuantizedGEMV(
        runtime: Metal4Runtime,
        mapped: MappedSafetensors,
        prefix: String,
        bits: Int
    ) throws {
        let wView = try mapped.tensor("\(prefix).weight")
        let sView = try mapped.tensor("\(prefix).scales")
        let bView = try mapped.tensor("\(prefix).biases")
        XCTAssertTrue(wView.isAligned(to: 4), "\(prefix).weight must be 4-byte aligned")
        XCTAssertTrue(sView.isAligned(to: 2), "\(prefix).scales must be 2-byte aligned")
        XCTAssertTrue(bView.isAligned(to: 2), "\(prefix).biases must be 2-byte aligned")

        let outDim = UInt32(wView.shape[0])
        let packedCols = UInt32(wView.shape[1])
        let perWord: UInt32 = bits == 4 ? 8 : 4
        let inDim = packedCols * perWord

        var x = [Float](repeating: 0, count: Int(inDim))
        for i in 0 ..< Int(inDim) {
            x[i] = sin(Float(i) * 0.03125) * 0.5
        }
        let xBuf = try runtime.makeSharedBuffer(copying: x, label: "\(prefix).x")
        let yBuf = try runtime.makeSharedBuffer(byteCount: Int(outDim) * 4, label: "\(prefix).y")
        let inBuf = try runtime.makeConstantBuffer(inDim)
        let outBuf = try runtime.makeConstantBuffer(outDim)

        let kernelName = bits == 4 ? "vocello_q4_affine_gemv_g64" : "vocello_q8_affine_gemv_g64"
        let pipe = try runtime.pipeline(named: kernelName)

        let weightAddress = try mapped.gpuAddress(for: wView)
        let scaleAddress = try mapped.gpuAddress(for: sView)
        let biasAddress = try mapped.gpuAddress(for: bView)
        try runtime.submitAndWait(temporaryBuffers: [xBuf, yBuf, inBuf, outBuf]) { encoder, args in
            args.setAddress(xBuf.gpuAddress, index: 0)
            args.setAddress(weightAddress, index: 1)
            args.setAddress(scaleAddress, index: 2)
            args.setAddress(biasAddress, index: 3)
            args.setAddress(yBuf.gpuAddress, index: 4)
            args.setAddress(inBuf.gpuAddress, index: 5)
            args.setAddress(outBuf.gpuAddress, index: 6)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: Int((outDim + 7) / 8), height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        let wRaw = unsafe mapped.buffer.contents().advanced(by: wView.byteOffset)
            .bindMemory(to: UInt32.self, capacity: wView.elementCount)
        let sRaw = unsafe mapped.buffer.contents().advanced(by: sView.byteOffset)
            .bindMemory(to: UInt16.self, capacity: sView.elementCount)
        let bRaw = unsafe mapped.buffer.contents().advanced(by: bView.byteOffset)
            .bindMemory(to: UInt16.self, capacity: bView.elementCount)
        let yPtr = unsafe yBuf.contents().bindMemory(to: Float.self, capacity: Int(outDim))
        let numGroups = Int(inDim / 64)
        let wordsPerGroup = Int(64 / perWord)
        let mask: UInt32 = bits == 4 ? 0xF : 0xFF

        var maxAbsErr = 0.0
        for row in stride(from: 0, to: Int(outDim), by: max(1, Int(outDim) / 256)) {
            var acc = 0.0
            for g in 0 ..< numGroups {
                let sc = Double(Float(bitPattern: UInt32(unsafe sRaw[row * numGroups + g]) << 16))
                let bi = Double(Float(bitPattern: UInt32(unsafe bRaw[row * numGroups + g]) << 16))
                for w in 0 ..< wordsPerGroup {
                    let word = unsafe wRaw[row * Int(packedCols) + g * wordsPerGroup + w]
                    let baseCol = (g * wordsPerGroup + w) * Int(perWord)
                    for elem in 0 ..< Int(perWord) {
                        let q = Double((word >> UInt32(elem * bits)) & mask)
                        acc += Double(x[baseCol + elem]) * (q * sc + bi)
                    }
                }
            }
            maxAbsErr = max(maxAbsErr, abs(Double(unsafe yPtr[row]) - acc))
        }
        XCTAssertLessThan(maxAbsErr, 1e-4, "\(prefix) Q\(bits) GEMV parity failed: maxAbsErr=\(maxAbsErr)")
    }

    func testRealInstalledAudioSealAlignedStaging() throws {
        let audioSealURL = Self.localModelsRoot
            .appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn/marking/audioseal_wm16_generator_fp16.safetensors")
        guard FileManager.default.isReadableFile(atPath: audioSealURL.path) else {
            throw XCTSkip("Installed AudioSeal safetensors not present in this environment.")
        }
        let runtime = try requireMetal4Runtime()
        let staged = try AlignedStagedSafetensors(url: audioSealURL, device: runtime.device, upcastHalfToFloat32: true)
        XCTAssertEqual(staged.tensors.count, 73)
        for (_, view) in staged.tensors {
            XCTAssertTrue(view.isAligned(to: 256))
            XCTAssertEqual(view.dtype, .f32)
        }
    }

    /// A read-only weak witness. An array of strong Metal references, or logging the
    /// allocations themselves, would keep the exact resources under test alive.
    private struct HistoryWitness {
        private final class WeakBuffer {
            weak var buffer: (any MTLBuffer)?
            init(_ buffer: any MTLBuffer) { self.buffer = buffer }
        }

        private let refs: [WeakBuffer]
        private weak var residency: (any MTLResidencySet)?
        let capacity: Int
        let bytes: Int
        let label: String

        init(_ label: String, capacity: Int, buffers: [any MTLBuffer], set: (any MTLResidencySet)?) {
            self.label = label
            self.capacity = capacity
            self.bytes = buffers.reduce(0) { $0 + $1.length }
            self.refs = buffers.map(WeakBuffer.init)
            self.residency = set
            XCTAssertNotNil(set)
            XCTAssertGreaterThan(capacity, 0)
            XCTAssertGreaterThan(bytes, 0)
        }

        func inspect(_ phase: String, runtime: Metal4Runtime, current: [any MTLBuffer], active: Bool = false) {
            let snapshot = runtime.ownershipForTesting
            let ids = Set(refs.compactMap { $0.buffer.map { ObjectIdentifier($0) } })
            let ownerCount = current.filter { ids.contains(ObjectIdentifier($0)) }.count
            let setID = residency.map { ObjectIdentifier($0) }
            let attached = setID.map(snapshot.attached.contains) ?? false
            let retiring = setID.map(snapshot.retiring.contains) ?? false
            let retained = ids.intersection(snapshot.retained).count
            XCTAssertEqual(ownerCount, active ? refs.count : 0)
            XCTAssertEqual(attached, active)
            XCTAssertFalse(retiring)
            XCTAssertEqual(retained, 0)
            XCTAssertGreaterThanOrEqual(snapshot.signaled, snapshot.committed)
            XCTAssertGreaterThanOrEqual(snapshot.feedback, snapshot.committed)
            if phase == "outer-drain" {
                XCTAssertTrue(ids.isEmpty, "\(label) kept \(ids.count) retired buffers after slot reuse and drain")
                XCTAssertNil(setID, "\(label) kept its detached residency set")
            }
            TestMetal4Runtime.writeRecord("[KV_OWNER] \(label) \(phase) capacity=\(capacity) bytes=\(bytes) " +
                  "live=\(ids.count)/\(refs.count) state=\(ownerCount) submitHeld=\(retained) " +
                  "setLive=\(setID != nil) attached=\(attached) retiring=\(retiring) " +
                  "committed=\(snapshot.committed) event=\(snapshot.signaled) feedback=\(snapshot.feedback) " +
                  "slots=\(snapshot.slots) metal=\(runtime.device.currentAllocatedSize)")
        }
    }

    /// Observe allocation and residency without commands, then recycle the
    /// queue slots separately to distinguish deferred driver work from ARC.
    func testIdleBufferOwnershipAcrossAllocationAndResidencyBoundaries() throws {
        final class Witness {
            weak var buffer: (any MTLBuffer)?
            weak var residency: (any MTLResidencySet)?
        }
        let runtime = try requireMetal4Runtime()
        let initial = runtime.ownershipForTesting
        enum Use { case allocationOnly, inSet, onQueue }
        func exercise(_ witness: Witness, allocateLocally: Bool, use: Use, registerLocally: Bool) throws {
            func allocate() throws -> any MTLBuffer {
                try runtime.makeSharedBuffer(byteCount: 65_536, label: "history ownership")
            }
            let buffer = try allocateLocally ? autoreleasepool(invoking: allocate) : allocate()
            witness.buffer = buffer
            guard use != .allocationOnly else { return }
            func attachAndDetach() throws {
                let set = try runtime.makeResidencySet(buffers: [buffer])
                witness.residency = set
                guard use == .onQueue else { return }
                runtime.attachResidencySet(set)
                XCTAssertTrue(runtime.isResidencySetAttached(set))
                runtime.detachResidencySet(set)
                XCTAssertFalse(runtime.isResidencySetAttached(set))
            }
            if registerLocally {
                try autoreleasepool(invoking: attachAndDetach)
            } else {
                try attachAndDetach()
            }
        }
        for use in [Use.allocationOnly, .inSet, .onQueue] {
            for allocateLocally in [false, true] {
                for registerLocally in use == .allocationOnly ? [false] : [false, true] {
                    let witness = Witness()
                    let start = runtime.ownershipForTesting.committed
                    let live = try autoreleasepool {
                        try exercise(witness, allocateLocally: allocateLocally,
                                     use: use, registerLocally: registerLocally)
                        return witness.buffer != nil
                    }
                    XCTAssertEqual(runtime.ownershipForTesting.committed, start)
                    let after = autoreleasepool { witness.buffer != nil }
                    try autoreleasepool {
                        for _ in 0 ..< Metal4Runtime.commandSlotCount {
                            try runtime.submitAndWait { _, _ in }
                        }
                    }
                    TestMetal4Runtime.writeRecord("[IDLE_OWNER] allocatedInPool=\(allocateLocally) use=\(use) " +
                          "registeredInPool=\(registerLocally) liveBeforeOuterDrain=\(live) afterDrain=\(after)")
                    XCTAssertNil(witness.buffer)
                    XCTAssertNil(witness.residency)
                    XCTAssertEqual(runtime.ownershipForTesting.attached, initial.attached)
                    XCTAssertTrue(runtime.ownershipForTesting.slots.allSatisfy { $0 > start })
                }
            }
        }
    }

    func testRealInstalledHistoryOwnersAfterGrowthAndReset() throws {
        let model = Self.localModelsRoot.appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn")
        let weights = model.appendingPathComponent("model.safetensors")
        guard FileManager.default.isReadableFile(atPath: weights.path) else {
            throw XCTSkip("Installed CustomVoice stack unavailable.")
        }
        let runtime = try requireMetal4Runtime()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let talker = try Metal4TalkerEngine(weightsURL: weights, runtime: runtime, kvCachePrecision: .fp16)
        let mimi = try Metal4MimiDecoder(
            weightsURL: model.appendingPathComponent("speech_tokenizer/model.safetensors"),
            runtime: runtime, weightPrecision: .derivedFP16Cache(directoryURL: dir)
        )
        let weightsOnly = runtime.ownershipForTesting.attached
        XCTAssertEqual(weightsOnly.count, 2)
        var control: (SHA256Digest, SHA256Digest)?
        for immediate in [false, true] {
            var retired = [HistoryWitness]()
            let digests = try autoreleasepool {
                let result = try probeHistory(
                    runtime: runtime, talker: talker, mimi: mimi, immediate: immediate, retired: &retired
                )
                let last = runtime.ownershipForTesting.committed
                for _ in 0 ..< Metal4Runtime.commandSlotCount {
                    try runtime.submitAndWait { _, _ in }
                }
                XCTAssertTrue(runtime.ownershipForTesting.slots.allSatisfy { $0 > last })
                return result
            }
            for witness in retired { witness.inspect("outer-drain", runtime: runtime, current: []) }
            // Reset releases history. The prefill and streaming scratch pools
            // remain available for reuse until the respective engine hibernates.
            let afterReset = runtime.ownershipForTesting.attached
            XCTAssertTrue(weightsOnly.isSubset(of: afterReset))
            XCTAssertEqual(afterReset.subtracting(weightsOnly).count, 2)
            XCTAssertFalse(runtime.hasInFlightSubmissions)
            talker.hibernate()
            XCTAssertEqual(runtime.attachedResidencySetCount, 2)
            mimi.hibernate()
            XCTAssertTrue(runtime.ownershipForTesting.attached.isEmpty)
            XCTAssertTrue(runtime.ownershipForTesting.retiring.isEmpty)
            talker.wake()
            mimi.wake()
            XCTAssertEqual(runtime.ownershipForTesting.attached, weightsOnly)
            if let control {
                XCTAssertEqual(digests.0, control.0, "Codec groups changed across pool schedules")
                XCTAssertEqual(digests.1, control.1, "Decoded samples changed across pool schedules")
            } else {
                control = digests
            }
        }
    }

    private func probeHistory(
        runtime: Metal4Runtime, talker: Metal4TalkerEngine, mimi: Metal4MimiDecoder,
        immediate: Bool, retired: inout [HistoryWitness]
    ) throws -> (SHA256Digest, SHA256Digest) {
        let mode = immediate ? "local" : "outer"
        let prompt = (0 ..< 64 * talker.configuration.hiddenSize).map { Float($0 % 43 - 21) / 512 }
        let tail = Array(prompt.prefix(talker.configuration.hiddenSize))
        let t = "talker-\(mode)"
        let m = "mimi-\(mode)"
        var codeHash = SHA256()
        var pcmHash = SHA256()
        var pending: [Int32] = []
        var previousTalker: HistoryWitness?
        var previousMimi: HistoryWitness?
        var lastGrowth = 0
        var totalSamples = 0

        func render(_ step: Int) throws {
            let frame = try talker.generateFrame(
                inputEmbeddings: step == 0 ? prompt : nil, seqLen: step == 0 ? 64 : 1,
                nextTextEmbed: step == 0 ? nil : tail, stepIndex: step, allowsEOS: false
            )
            XCTAssertEqual(frame.codes.count, 16)
            frame.codes.withUnsafeBytes { unsafe codeHash.update(bufferPointer: $0) }
            pending += frame.codes
            if step == 6 || pending.count >= 14 * 16 || step == 979 {
                let audio = try mimi.streamingStep(codes: pending, frameCount: pending.count / 16)
                pending.removeAll(keepingCapacity: true)
                totalSamples += audio.count
                audio.withUnsafeBytes { unsafe pcmHash.update(bufferPointer: $0) }
            }
            if talker.allocatedKVCapacity != previousTalker?.capacity {
                let fresh = HistoryWitness(t, capacity: talker.allocatedKVCapacity, buffers: talker.kvBuffersForTesting,
                                           set: talker.kvResidencyForTesting)
                fresh.inspect("created", runtime: runtime, current: talker.kvBuffersForTesting, active: true)
                if let old = previousTalker {
                    old.inspect("replaced", runtime: runtime, current: talker.kvBuffersForTesting)
                    retired.append(old)
                    lastGrowth = step
                }
                previousTalker = fresh
            }
            if mimi.allocatedStreamingKVCapacity > 0 && mimi.allocatedStreamingKVCapacity != previousMimi?.capacity {
                let fresh = HistoryWitness(m, capacity: mimi.allocatedStreamingKVCapacity, buffers: mimi.kvBuffersForTesting,
                                           set: mimi.kvResidencyForTesting)
                fresh.inspect("created", runtime: runtime, current: mimi.kvBuffersForTesting, active: true)
                if let old = previousMimi {
                    old.inspect("replaced", runtime: runtime, current: mimi.kvBuffersForTesting)
                    retired.append(old)
                    lastGrowth = step
                }
                previousMimi = fresh
            }
        }

        defer { talker.resetState(); mimi.resetStreamingState() }
        for step in 0 ..< 980 {
            if immediate {
                try autoreleasepool { try render(step) }
            } else {
                try render(step)
            }
            if step == lastGrowth || step == lastGrowth + 4 {
                for witness in retired {
                    witness.inspect(step == lastGrowth ? "after" : "ring-reused", runtime: runtime,
                                    current: talker.kvBuffersForTesting + mimi.kvBuffersForTesting)
                }
            }
        }
        XCTAssertEqual(totalSamples, 980 * mimi.configuration.totalUpsample)
        XCTAssertGreaterThanOrEqual(retired.filter { $0.label == t }.count, 2)
        XCTAssertGreaterThanOrEqual(retired.filter { $0.label == m }.count, 1)
        retired += [try XCTUnwrap(previousTalker), try XCTUnwrap(previousMimi)]
        try runtime.requireIdle()
        talker.resetState()
        mimi.resetStreamingState()
        for witness in retired {
            witness.inspect("reset", runtime: runtime, current: talker.kvBuffersForTesting + mimi.kvBuffersForTesting)
        }
        return (codeHash.finalize(), pcmHash.finalize())
    }

    func testPhase0MicrobenchAndBaselineCanaries() throws {
        let modelRoot = Self.localModelsRoot.appendingPathComponent("Qwen3-TTS-12Hz-1.7B-CustomVoice-hybrid-attn")
        let talkerURL = modelRoot.appendingPathComponent("model.safetensors")
        let mimiURL = modelRoot.appendingPathComponent("speech_tokenizer/model.safetensors")
        let sealURL = modelRoot.appendingPathComponent("marking/audioseal_wm16_generator_fp16.safetensors")
        guard FileManager.default.isReadableFile(atPath: talkerURL.path),
              FileManager.default.isReadableFile(atPath: mimiURL.path),
              FileManager.default.isReadableFile(atPath: sealURL.path) else {
            throw XCTSkip("Installed CustomVoice 1.7B model stack not present on this host.")
        }

        let runtime = try requireMetal4Runtime()
        let clock = ContinuousClock()
        func ms(_ d: Duration) -> Double {
            Double(d.components.seconds) * 1_000.0 + Double(d.components.attoseconds) / 1e15
        }
        func hexDigest(_ digest: SHA256Digest) -> String {
            digest.map { byte in
                let hex = String(byte, radix: 16)
                return byte < 16 ? "0\(hex)" : hex
            }.joined()
        }
        func fmt2(_ value: Double) -> String {
            let rounded = (value * 100.0).rounded() / 100.0
            return "\(rounded)"
        }
        func sha256Int32(_ values: [Int32]) -> String {
            let data = values.withUnsafeBufferPointer { unsafe Data(buffer: $0) }
            return hexDigest(SHA256.hash(data: data))
        }
        func sha256Floats(_ values: [Float]) -> String {
            let data = values.withUnsafeBufferPointer { unsafe Data(buffer: $0) }
            return hexDigest(SHA256.hash(data: data))
        }

        // 1. Talker + CodePredictor B=1 (prefill 64 + prefill 244 + 16 warm decode frames) & B=4 (16 steps = 64 frames).
        do {
            let talker = try Metal4TalkerEngine(weightsURL: talkerURL, runtime: runtime, kvCachePrecision: .fp16)
            let hidden = talker.configuration.hiddenSize
            func syntheticEmbeds(seqLen: Int, seed: UInt64) -> [Float] {
                var st = seed
                var out = [Float](repeating: 0, count: seqLen * hidden)
                for i in 0 ..< out.count {
                    st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    let u = Float(UInt32(truncatingIfNeeded: st >> 40)) / Float(1 << 24)
                    out[i] = (u * 2.0 - 1.0) * 0.05
                }
                return out
            }
            let prompt64 = syntheticEmbeds(seqLen: 64, seed: 0x4000_0001)
            let prompt244 = syntheticEmbeds(seqLen: 244, seed: 0x4000_0002)
            let trail = syntheticEmbeds(seqLen: 1, seed: 0x4000_0003)

            // Warm up 1 prefill + 2 decode frames
            talker.resetState()
            _ = try talker.generateFrame(
                inputEmbeddings: prompt64, seqLen: 64, positionIDs3D: nil,
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false
            )
            _ = try talker.generateFrame(
                nextTextEmbed: trail,
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 1, allowsEOS: false
            )

            // Measure prefill 64 + 16 B=1 decode steps
            talker.resetState()
            var b1Codes: [Int32] = []
            let pre64Start = clock.now
            let f0 = try talker.generateFrame(
                inputEmbeddings: prompt64, seqLen: 64, positionIDs3D: nil,
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false
            )
            let pre64Ms = ms(pre64Start.duration(to: clock.now))
            b1Codes.append(contentsOf: f0.codes)

            let decStart = clock.now
            for step in 1 ... 16 {
                let res = try talker.generateFrame(
                    nextTextEmbed: trail,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: step, allowsEOS: false
                )
                b1Codes.append(contentsOf: res.codes)
            }
            let dec16Ms = ms(decStart.duration(to: clock.now))

            // Measure prefill 244 (ICL length)
            talker.resetState()
            let pre244Start = clock.now
            _ = try talker.generateFrame(
                inputEmbeddings: prompt244, seqLen: 244, positionIDs3D: nil,
                talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false
            )
            let pre244Ms = ms(pre244Start.duration(to: clock.now))

            // Measure B=4 16 decode steps (64 frames total)
            let session = try talker.makeBatchSession(batchSize: 4, cacheMode: .linear)
            var batchCodes: [[Int32]] = []
            for slot in 0 ..< 4 {
                let prefill = try session.prefillSlot(
                    slot, inputEmbeddings: prompt64, seqLen: 64,
                    talkerSampling: .greedy(), subtalkerSampling: .greedy(), stepIndex: 0, allowsEOS: false
                )
                batchCodes.append(prefill.codes)
            }
            let b4Start = clock.now
            for step in 1 ... 16 {
                let inputs = (0 ..< 4).map { _ in
                    Metal4TalkerBatchSession.RowDecodeInput(
                        nextTextEmbed: trail, talkerSampling: .greedy(), subtalkerSampling: .greedy(),
                        stepIndex: step, allowsEOS: false
                    )
                }
                let outs = try session.decodeBatchStep(inputs: inputs)
                guard outs.count == batchCodes.count else { return XCTFail("Incomplete B=4 response") }
                for slot in batchCodes.indices {
                    batchCodes[slot].append(contentsOf: try XCTUnwrap(outs[slot]).codes)
                }
            }
            let b4Ms = ms(b4Start.duration(to: clock.now))
            for (slot, codes) in batchCodes.enumerated() {
                XCTAssertEqual(codes, b1Codes, "B=4 slot \(slot) prefill and decode must stay bit-identical to B=1")
            }
            let b1Digest = sha256Int32(b1Codes)
            XCTAssertEqual(
                b1Digest,
                "3f08918d94ba5a67bd1a756aa0a0bc01e6f560ce8f5b8582d90aacc7e648bd12",
                "Talker + CodePredictor 17-frame canary must remain 0-ULP bit-identical to Build 37"
            )
            TestMetal4Runtime.writeRecord(
                "[PHASE0_TALKER] prefill64=\(fmt2(pre64Ms))ms prefill244=\(fmt2(pre244Ms))ms " +
                "b1_16f=\(fmt2(dec16Ms))ms (\(fmt2(dec16Ms / 16.0))ms/f) " +
                "b4_16step=\(fmt2(b4Ms))ms (\(fmt2(b4Ms / 16.0))ms/step, \(fmt2(b4Ms / 64.0))ms/f) sha256=\(b1Digest)"
            )
            talker.hibernate()
        }

        // 2. Mimi 74 frames (5.92s audio) across streaming schedules + whole decode.
        do {
            let dec = try Metal4MimiDecoder(weightsURL: mimiURL, runtime: runtime)
            var st: UInt64 = 0x4D49_4D49_2026_4003
            let totalFrames = 74
            var codes74 = [Int32](repeating: 0, count: totalFrames * 16)
            for t in 0 ..< totalFrames {
                for q in 0 ..< 16 {
                    st = st &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                    codes74[t * 16 + q] = Int32((st >> 40) % 2_048)
                }
            }
            // Warm up
            _ = try dec.streamingStep(codes: Array(codes74[0 ..< (7 * 16)]), frameCount: 7)
            dec.resetStreamingState()

            let wholeStart = clock.now
            let whole74 = try dec.decodeWhole(codes: codes74, frameCount: totalFrames)
            let wholeMs = ms(wholeStart.duration(to: clock.now))
            XCTAssertEqual(whole74.count, totalFrames * 1_920)
            XCTAssertTrue(whole74.allSatisfy(\.isFinite))
            XCTAssertTrue(whole74.contains { $0 != 0 }, "Mimi reference waveform must have non-zero energy")

            func benchSchedule(first: Int, later: Int) throws -> (ms: Double, chunks: Int, maxErr: Float) {
                dec.resetStreamingState()
                var out: [Float] = []
                out.reserveCapacity(totalFrames * 1_920)
                var pos = 0
                var chunks = 0
                let t0 = clock.now
                while pos < totalFrames {
                    let count = min(chunks == 0 ? first : later, totalFrames - pos)
                    let slice = Array(codes74[(pos * 16) ..< ((pos + count) * 16)])
                    out.append(contentsOf: try dec.streamingStep(codes: slice, frameCount: count))
                    pos += count
                    chunks += 1
                }
                let elapsed = ms(t0.duration(to: clock.now))
                let maxErr = try MimiParity.maximumError(whole74, out, expected: totalFrames * 1_920)
                return (elapsed, chunks, maxErr)
            }

            let s4_4 = try benchSchedule(first: 4, later: 4)
            let s4_8 = try benchSchedule(first: 4, later: 8)
            let s5_5 = try benchSchedule(first: 5, later: 5)
            let s5_10 = try benchSchedule(first: 5, later: 10)
            let s7_7 = try benchSchedule(first: 7, later: 7)
            let s7_14 = try benchSchedule(first: 7, later: 14)
            var worstError: Float = 0
            for (label, result) in [
                ("(4,4)", s4_4), ("(4,8)", s4_8), ("(5,5)", s5_5),
                ("(5,10)", s5_10), ("(7,7)", s7_7), ("(7,14)", s7_14),
            ] {
                worstError = max(worstError, result.maxErr)
                XCTAssertLessThan(result.maxErr, 1e-4, "Mimi streaming schedule \(label) maxErr=\(result.maxErr)")
            }
            let mimiDigest = sha256Floats(whole74)
            // Strict FP32 NAX on Apple10 and simdgroup_float8x8 on Apple7-9 both match Build 37 bit-for-bit
            // on the 74-frame canary (0.0 streaming-vs-whole maxErr; <= 1e-4 FP32 reduction-order tolerance across GPU gens).
            if runtime.capabilities.supportsApple10 {
                XCTAssertEqual(
                    mimiDigest,
                    "10139fd5a342059a2f4a0aa92da29ba745a52bb3328efbf2a46809b390ce7002",
                    "Mimi 74-frame Apple10 strict-FP32 NAX canary must stay bit-exact with Build 37"
                )
            }
            TestMetal4Runtime.writeRecord(
                "[PHASE0_MIMI_74F] whole=\(fmt2(wholeMs))ms " +
                "(4,4)=\(fmt2(s4_4.ms))ms/\(s4_4.chunks)c (4,8)=\(fmt2(s4_8.ms))ms/\(s4_8.chunks)c " +
                "(5,5)=\(fmt2(s5_5.ms))ms/\(s5_5.chunks)c (5,10)=\(fmt2(s5_10.ms))ms/\(s5_10.chunks)c " +
                "(7,7)=\(fmt2(s7_7.ms))ms/\(s7_7.chunks)c (7,14)=\(fmt2(s7_14.ms))ms/\(s7_14.chunks)c " +
                "maxErr=\(worstError) sha256=\(mimiDigest)"
            )
            dec.hibernate()
        }

        // 3. AudioSeal 10.0s (240,000 samples = 750 frames at 75 Hz).
        do {
            let gen = try Metal4AudioSealGenerator(weightsURL: sealURL, runtime: runtime)
            let pcm: [Float] = (0 ..< 240_000).map { i in
                let t = Float(i) / 24_000.0
                return 0.35 * sin(2 * .pi * 220 * t) + 0.15 * sin(2 * .pi * 660 * t + 0.4)
            }
            // Warm up
            _ = try gen.watermarkWithBreakdown(pcm: Array(pcm[0 ..< 24_000]), coreFrames: 64, marginFrames: 8)
            let (marked, timing) = try gen.watermarkWithBreakdown(pcm: pcm, coreFrames: 64, marginFrames: 8)
            let total = timing.encoderMs + timing.frameStagesMs + timing.decoderMs
            XCTAssertEqual(marked.count, pcm.count)
            XCTAssertTrue(marked.allSatisfy(\.isFinite))
            let sealDigest = sha256Floats(marked)
            XCTAssertEqual(
                sealDigest,
                "795dab0d12599a33327c664ce6eff932742215f3dea2a5321de0d181da283db0",
                "AudioSeal 10s canary must remain 0-ULP bit-identical to Build 37"
            )
            TestMetal4Runtime.writeRecord(
                "[PHASE0_AUDIOSEAL_10S] enc=\(fmt2(timing.encoderMs))ms frameStages=\(fmt2(timing.frameStagesMs))ms " +
                "dec=\(fmt2(timing.decoderMs))ms total=\(fmt2(total))ms sha256=\(sealDigest)"
            )
            gen.hibernate()
        }
    }
}
