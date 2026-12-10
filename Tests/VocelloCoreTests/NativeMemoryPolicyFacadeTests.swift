import Foundation
import os
import QwenVoiceCore
import VocelloMetal4Core
import XCTest

final class NativeMemoryPolicyFacadeTests: XCTestCase {
    private struct FakeMemoryBackend: NativeMemoryAllocatorBackend {
        struct State: Sendable {
            var appliedCacheLimits: [Int] = []
            var appliedMemoryLimits: [Int?] = []
            var clearCount = 0
            var resetPeakCount = 0
            var snapshot = NativeAllocatorRawSnapshot(
                activeBytes: 64 * 1_048_576,
                cacheBytes: 16 * 1_048_576,
                peakBytes: 128 * 1_048_576,
                cacheLimitBytes: 256 * 1_048_576
            )
        }

        let state = OSAllocatedUnfairLock(initialState: State())

        func apply(cacheLimitBytes: Int, memoryLimitBytes: Int?) {
            state.withLock {
                $0.appliedCacheLimits.append(cacheLimitBytes)
                $0.appliedMemoryLimits.append(memoryLimitBytes)
            }
        }

        func clearCache() {
            state.withLock { $0.clearCount += 1 }
        }

        func rawSnapshot() -> NativeAllocatorRawSnapshot {
            state.withLock { $0.snapshot }
        }

        func resetPeakMemory() -> Int {
            state.withLock {
                $0.resetPeakCount += 1
                return $0.snapshot.activeBytes
            }
        }
    }

    func testAllocatorBackendFacadeRoutesAllMemoryOperationsIncludingMemoryLimit() {
        let fake = FakeMemoryBackend()
        let original = NativeMemoryPolicyResolver.swapAllocatorBackend(fake)
        defer { _ = NativeMemoryPolicyResolver.swapAllocatorBackend(original) }

        let iPhonePolicy = NativeMemoryPolicyResolver.policy(
            deviceClass: .iPhonePro,
            mode: .custom,
            isBatch: false
        )
        let boundedPolicy = NativeMemoryPolicy(
            name: iPhonePolicy.name,
            deviceClass: iPhonePolicy.deviceClass,
            cacheLimitBytes: 128 * 1_048_576,
            memoryLimitBytes: 2_048 * 1_048_576,
            clearCacheAfterGeneration: iPhonePolicy.clearCacheAfterGeneration,
            clearMLXCacheOnStreamChunkEmit: iPhonePolicy.clearMLXCacheOnStreamChunkEmit,
            mlxTokenMemoryClearCadence: iPhonePolicy.mlxTokenMemoryClearCadence,
            unloadAfterIdleSeconds: iPhonePolicy.unloadAfterIdleSeconds
        )

        NativeMemoryPolicyResolver.apply(iPhonePolicy)
        NativeMemoryPolicyResolver.apply(boundedPolicy)
        NativeMemoryPolicyResolver.clearAllocatorCache()
        NativeMemoryPolicyResolver.resetPeakMemory()

        let raw = NativeMemoryPolicyResolver.rawAllocatorSnapshot()
        XCTAssertEqual(raw.activeBytes, 64 * 1_048_576)
        XCTAssertEqual(raw.cacheBytes, 16 * 1_048_576)
        XCTAssertEqual(raw.peakBytes, 128 * 1_048_576)
        XCTAssertEqual(raw.cacheLimitBytes, 256 * 1_048_576)

        let snap = NativeMemoryPolicyResolver.snapshot()
        XCTAssertEqual(snap.activeMB ?? -1, 64.0, accuracy: 0.01)
        XCTAssertEqual(snap.cacheMB ?? -1, 16.0, accuracy: 0.01)
        XCTAssertEqual(snap.peakMB ?? -1, 128.0, accuracy: 0.01)

        let stageSnap = NativeMemoryPolicyResolver.stageSnapshot()
        XCTAssertEqual(stageSnap.activeMB ?? -1, 64.0, accuracy: 0.01)
        XCTAssertEqual(stageSnap.peakMB ?? -1, 128.0, accuracy: 0.01)

        fake.state.withLock { st in
            XCTAssertEqual(st.appliedCacheLimits, [iPhonePolicy.cacheLimitBytes, boundedPolicy.cacheLimitBytes])
            XCTAssertEqual(st.appliedMemoryLimits, [iPhonePolicy.memoryLimitBytes, 2_048 * 1_048_576])
            XCTAssertEqual(st.clearCount, 1)
            XCTAssertEqual(st.resetPeakCount, 1)
        }
    }

    /// CPU-only VocelloMetal4Core linkage smoke test (TSan-safe; never initializes Metal GPU).
    func testVocelloMetal4CoreCPUPrimitivesLinkCleanly() {
        XCTAssertEqual(SafetensorsDType.bf16.byteWidth, 2)
        XCTAssertEqual(SafetensorsDType.f32.byteWidth, 4)
        XCTAssertEqual(SafetensorsDType.u32.byteWidth, 4)
        let cpuSnap = Metal4MemorySnapshot.capture(device: nil)
        XCTAssertGreaterThan(cpuSnap.physFootprintBytes, 0)
        XCTAssertEqual(cpuSnap.metalAllocatedBytes, 0)
        let err = Metal4Error.ioFailed(fileName: "model.safetensors", posixErrno: ENOENT)
        XCTAssertTrue(err.localizedDescription.contains("model.safetensors"))
    }
}
