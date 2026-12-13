import Metal
import os

/// Metal 4 implementation of `NativeMemoryAllocatorBackend` (`R400-05`).
///
/// Metal 4 maps quantized weights zero-copy via `MAP_SHARED` + `MTLResidencySet`
/// rather than maintaining an MLX buffer pool, so `clearCache()` is a safe no-op
/// mid-generation (hibernation is invoked explicitly on `.hardTrim`, idle grace,
/// or background entry). Live GPU allocated bytes come directly from `MTLDevice`
/// with a monotonic maximum of queries reset per request. This is not a
/// continuous high water. The bridge separately observes live allocations
/// during synthesis and marking, including short-lived runtime buffers.
public final class Metal4MemoryAllocatorBackend: NativeMemoryAllocatorBackend {
    private struct State: Sendable {
        var cacheLimitBytes: Int = 0
        var memoryLimitBytes: Int?
        var peakAllocatedBytes: Int = 0
    }

    private let allocatedBytesProvider: @Sendable () -> Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    private static let lazyDefaultDevice: (any MTLDevice)? = MTLCreateSystemDefaultDevice()

    public init() {
        self.allocatedBytesProvider = {
            Self.lazyDefaultDevice.map { Int($0.currentAllocatedSize) } ?? 0
        }
    }

    public init(device: (any MTLDevice)?) {
        self.allocatedBytesProvider = {
            device.map { Int($0.currentAllocatedSize) } ?? 0
        }
    }

    /// CPU-only initializer for deterministic unit tests (avoids GPU driver
    /// thread creation under `macos-tsan`).
    init(allocatedBytesProvider: @escaping @Sendable () -> Int) {
        self.allocatedBytesProvider = allocatedBytesProvider
    }

    /// Intentional compatibility facade for `NativeMemoryAllocatorBackend`:
    /// records the policy's configured cache/memory limits for telemetry
    /// (`NativeAllocatorRawSnapshot.cacheLimitBytes`) without enforcing an
    /// MLX allocator cap, because Metal 4 maps weights via `MAP_SHARED` and
    /// holds no allocator cache pool (`cacheBytes == 0`).
    public func apply(cacheLimitBytes: Int, memoryLimitBytes: Int?) {
        state.withLock { state in
            state.cacheLimitBytes = max(0, cacheLimitBytes)
            state.memoryLimitBytes = memoryLimitBytes
        }
    }

    public func clearCache() {
        // Metal 4 allocates bounded scratch buffers per runtime without an MLX
        // allocator pool; weight residency release is driven explicitly via
        // `Metal4SpeechEngineActor.hibernate()`.
    }

    public func rawSnapshot() -> NativeAllocatorRawSnapshot {
        let activeBytes = max(0, allocatedBytesProvider())
        return state.withLock { state in
            if activeBytes > state.peakAllocatedBytes {
                state.peakAllocatedBytes = activeBytes
            }
            return NativeAllocatorRawSnapshot(
                activeBytes: activeBytes,
                cacheBytes: 0,
                peakBytes: state.peakAllocatedBytes,
                cacheLimitBytes: state.cacheLimitBytes
            )
        }
    }

    public func resetPeakMemory() -> Int {
        let activeBytes = max(0, allocatedBytesProvider())
        state.withLock { state in
            state.peakAllocatedBytes = activeBytes
        }
        return activeBytes
    }
}
