import Foundation
import MLX
import os
import VocelloQwen3Core

/// Raw byte counters exposed by the active inference memory backend (MLX during
/// 4.0 transition, Metal 4 once MLX is retired).
public struct NativeAllocatorRawSnapshot: Sendable, Equatable {
    public let activeBytes: Int
    public let cacheBytes: Int
    public let peakBytes: Int
    public let cacheLimitBytes: Int

    public init(activeBytes: Int, cacheBytes: Int, peakBytes: Int, cacheLimitBytes: Int) {
        self.activeBytes = activeBytes
        self.cacheBytes = cacheBytes
        self.peakBytes = peakBytes
        self.cacheLimitBytes = cacheLimitBytes
    }
}

/// Backend-neutral allocator control surface owned by `NativeMemoryPolicyResolver`
/// so host and runtime callers never import MLX directly (R400-01).
public protocol NativeMemoryAllocatorBackend: Sendable {
    func apply(cacheLimitBytes: Int, memoryLimitBytes: Int?)
    func clearCache()
    func rawSnapshot() -> NativeAllocatorRawSnapshot
    func resetPeakMemory() -> Int
}

private struct MLXMemoryAllocatorBackend: NativeMemoryAllocatorBackend {
    func apply(cacheLimitBytes: Int, memoryLimitBytes: Int?) {
        Memory.cacheLimit = cacheLimitBytes
        if let memoryLimitBytes {
            Memory.memoryLimit = memoryLimitBytes
        }
    }

    func clearCache() {
        Memory.clearCache()
    }

    func rawSnapshot() -> NativeAllocatorRawSnapshot {
        let snapshot = Memory.snapshot()
        return NativeAllocatorRawSnapshot(
            activeBytes: snapshot.activeMemory,
            cacheBytes: snapshot.cacheMemory,
            peakBytes: snapshot.peakMemory,
            cacheLimitBytes: Memory.cacheLimit
        )
    }

    func resetPeakMemory() -> Int {
        Memory.peakMemory = 0
        return Memory.activeMemory
    }
}

public enum NativeMemoryPolicyResolver {
    private static let oneGB = 1_024 * 1_024 * 1_024
    private static let allocatorBackend = OSAllocatedUnfairLock<any NativeMemoryAllocatorBackend>(
        initialState: MLXMemoryAllocatorBackend()
    )

    /// Replaces the active process allocator backend and returns the previous backend
    /// (used during the Vocello 4.0 Metal 4 backend cutover and in isolated unit tests).
    @discardableResult
    public static func swapAllocatorBackend(
        _ backend: any NativeMemoryAllocatorBackend
    ) -> any NativeMemoryAllocatorBackend {
        allocatorBackend.withLock { current in
            let previous = current
            current = backend
            return previous
        }
    }

    private static var currentAllocatorBackend: any NativeMemoryAllocatorBackend {
        allocatorBackend.withLock { $0 }
    }

    /// The tier for a machine with `physicalMemoryBytes` of RAM. The default is
    /// the machine policy reads: the real RAM, or the smaller Mac that
    /// `QWENVOICE_SIMULATED_PHYSICAL_MEMORY_GB` emulates (audit #11).
    public static func deviceClass(
        physicalMemoryBytes: UInt64 = NativeHostMemoryEmulation.effectivePhysicalMemoryBytes(),
        isIPhone: Bool = {
            #if os(iOS)
            return true
            #else
            return false
            #endif
        }()
    ) -> NativeDeviceMemoryClass {
        // Diagnostic override (opt-in env, read in-process through
        // `RuntimeDebugGate`): force a tier so the constrained-tier code paths
        // run and memory pressure is measurable on any hardware. nil ⇒ real tier.
        if let forced = NativeDeviceClassGate.resolvedForcedClass {
            return forced
        }
        if isIPhone {
            return .iPhonePro
        }
        if physicalMemoryBytes <= UInt64(10 * oneGB) {
            return .floor8GBMac
        }
        if physicalMemoryBytes <= UInt64(24 * oneGB) {
            return .mid16GBMac
        }
        return .highMemoryMac
    }

    /// The diagnostic key that turns the per-chunk MLX cache clear on or off
    /// on any tier (RF-45).
    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
    static let streamChunkCacheClearKey = "QWENVOICE_STREAM_CHUNK_CACHE_CLEAR"
    #endif

    /// `on` or `off` for `QWENVOICE_STREAM_CHUNK_CACHE_CLEAR`; nil, leaving
    /// the tier's own setting, when unset or unrecognized.
    static func parseStreamChunkCacheClear(_ raw: String?) -> Bool? {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "on", "true", "1", "yes": true
        case "off", "false", "0", "no": false
        default: nil
        }
    }

    /// The tier's memory policy. `streamChunkCacheClearOverride` is the
    /// resolved `QWENVOICE_STREAM_CHUNK_CACHE_CLEAR` diagnostic (internal
    /// diagnostics build plus `QWENVOICE_DEBUG`): it isolates the per-chunk
    /// clear from the rest of a tier, so its cost can be measured on a device
    /// without forcing another tier's cache limit and cadence with it. On the
    /// M6 the clear changes no sample and costs about 1.7% where the host
    /// bounds a frame; on the iPhone 17 Pro it changes no sample and no
    /// measurable time (cooled takes, 2026-11-11), so the tier keeps it.
    public static func policy(
        deviceClass: NativeDeviceMemoryClass = deviceClass(),
        mode: GenerationMode,
        isBatch: Bool
    ) -> NativeMemoryPolicy {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        let streamChunkCacheClearOverride: Bool? = nil
        #else
        let streamChunkCacheClearOverride = parseStreamChunkCacheClear(
            RuntimeDebugGate.value(for: streamChunkCacheClearKey)
        )
        #endif
        return policy(
            deviceClass: deviceClass,
            mode: mode,
            isBatch: isBatch,
            streamChunkCacheClearOverride: streamChunkCacheClearOverride
        )
    }

    /// The tier's policy with the switch's value given, for the resolver
    /// above and for tests.
    static func policy(
        deviceClass: NativeDeviceMemoryClass,
        mode: GenerationMode,
        isBatch: Bool,
        streamChunkCacheClearOverride: Bool?
    ) -> NativeMemoryPolicy {
        let tier = tierPolicy(deviceClass: deviceClass, mode: mode, isBatch: isBatch)
        guard let streamChunkCacheClearOverride,
              streamChunkCacheClearOverride != tier.clearMLXCacheOnStreamChunkEmit
        else { return tier }
        return NativeMemoryPolicy(
            name: tier.name,
            deviceClass: tier.deviceClass,
            cacheLimitBytes: tier.cacheLimitBytes,
            memoryLimitBytes: tier.memoryLimitBytes,
            clearCacheAfterGeneration: tier.clearCacheAfterGeneration,
            clearMLXCacheOnStreamChunkEmit: streamChunkCacheClearOverride,
            mlxTokenMemoryClearCadence: tier.mlxTokenMemoryClearCadence,
            unloadAfterIdleSeconds: tier.unloadAfterIdleSeconds
        )
    }

    private static func tierPolicy(
        deviceClass: NativeDeviceMemoryClass,
        mode: GenerationMode,
        isBatch: Bool
    ) -> NativeMemoryPolicy {
        switch deviceClass {
        case .floor8GBMac:
            return NativeMemoryPolicy(
                name: "floor_8gb_mac_\(mode.rawValue)_\(isBatch ? "batch" : "single")",
                deviceClass: deviceClass,
                cacheLimitBytes: 256 * 1_024 * 1_024,
                clearCacheAfterGeneration: !isBatch,
                clearMLXCacheOnStreamChunkEmit: true,
                mlxTokenMemoryClearCadence: 50,
                unloadAfterIdleSeconds: 120
            )
        case .mid16GBMac:
            return NativeMemoryPolicy(
                name: "mid_16gb_mac_\(mode.rawValue)_\(isBatch ? "batch" : "single")",
                deviceClass: deviceClass,
                cacheLimitBytes: 512 * 1_024 * 1_024,
                clearCacheAfterGeneration: false,
                clearMLXCacheOnStreamChunkEmit: true,
                mlxTokenMemoryClearCadence: 50,
                unloadAfterIdleSeconds: 600
            )
        case .highMemoryMac:
            // Unload after idle on this tier too (AUD-10, maintainer decision
            // 2026-09-24): warming follows intent (entering Studio or
            // generating), so a finite window keeps browsing from pinning the
            // weights. The window is the longest of the Mac tiers (floor 2 min,
            // mid 10 min) because the trade favours latency here: 2-3 GB of
            // idle weights is a small share of 32 GB or more, while an unload
            // makes the next take pay a cold start (model load plus prewarm).
            // Kernel pressure trims this tier as it does the others.
            return NativeMemoryPolicy(
                name: "high_memory_mac_\(mode.rawValue)_\(isBatch ? "batch" : "single")",
                deviceClass: deviceClass,
                cacheLimitBytes: 1_024 * 1_024 * 1_024,
                clearCacheAfterGeneration: false,
                clearMLXCacheOnStreamChunkEmit: false,
                mlxTokenMemoryClearCadence: 200,
                unloadAfterIdleSeconds: 1_800
            )
        case .iPhonePro:
            let defaultCacheLimitBytes = 128 * 1_024 * 1_024
            #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
            let cacheLimitBytes = defaultCacheLimitBytes
            let memoryLimitBytes: Int? = nil
            #else
            let cacheLimitBytes = debugMegabytesOverride(
                "QVOICE_IOS_MLX_CACHE_LIMIT_MB"
            ) ?? defaultCacheLimitBytes
            let memoryLimitBytes = debugMegabytesOverride(
                "QVOICE_IOS_MLX_MEMORY_LIMIT_MB"
            )
            #endif
            return NativeMemoryPolicy(
                name: "iphone_pro_\(mode.rawValue)_\(isBatch ? "batch" : "single")",
                deviceClass: deviceClass,
                cacheLimitBytes: cacheLimitBytes,
                memoryLimitBytes: memoryLimitBytes,
                clearCacheAfterGeneration: true,
                clearMLXCacheOnStreamChunkEmit: true,
                mlxTokenMemoryClearCadence: 50,
                // Two minutes in the foreground, as on the 8 GB Mac (RF-47;
                // it was 30 seconds). A reload costs about a second and
                // leaks its quantized-load graph (mlx-guide 3.5), and after
                // RF-47 the resident model is 315 MB smaller. Leaving the
                // foreground still unloads at once. The window is 30 or 10
                // seconds instead when it is armed under kernel memory
                // pressure, and a soft trim restarts a running window at 30
                // seconds (`MLXTTSEngine.adaptiveIdleUnloadDelay`).
                unloadAfterIdleSeconds: 120
            )
        }
    }

    public static func apply(_ policy: NativeMemoryPolicy) {
        // Resolve process-wide allocator limits once at the host boundary before
        // model preparation; request-varying cache behavior travels separately
        // via `memoryConfiguration(for:)`.
        currentAllocatorBackend.apply(
            cacheLimitBytes: policy.cacheLimitBytes,
            memoryLimitBytes: policy.memoryLimitBytes
        )
    }

    /// Clears the active backend's transient allocator cache.
    public static func clearAllocatorCache() {
        currentAllocatorBackend.clearCache()
    }

    /// Returns raw byte-level allocator counters for diagnostic telemetry.
    public static func rawAllocatorSnapshot() -> NativeAllocatorRawSnapshot {
        currentAllocatorBackend.rawSnapshot()
    }

    public static func memoryConfiguration(
        for policy: NativeMemoryPolicy,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> VocelloQwen3MemoryConfiguration {
        VocelloQwen3MemoryConfiguration(
            clearCacheOnStreamChunk: policy.clearMLXCacheOnStreamChunkEmit,
            tokenMemoryClearCadence: policy.mlxTokenMemoryClearCadence,
            talkerKVGeneratedWindow: resolvedTalkerKVGeneratedWindow(environment: environment)
        )
    }

    /// Free-form notes describing the active MLX/Metal memory policy so each
    /// telemetry row self-identifies the substrate it ran under.
    public static func currentPolicyNotes(for policy: NativeMemoryPolicy) -> [String: String] {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        let talkerKVWindow = "default"
        #else
        let talkerKVWindow = RuntimeDebugGate.value(
            for: "QVOICE_TALKER_KV_WINDOW",
            environment: ProcessInfo.processInfo.environment
        ) ?? "default"
        #endif
        var notes: [String: String] = [
            "mlxCacheLimitMB": String(policy.cacheLimitBytes / (1_024 * 1_024)),
            "mlxTokenMemoryClearCadence": String(policy.mlxTokenMemoryClearCadence),
            "mlxClearCacheAfterGeneration": String(policy.clearCacheAfterGeneration),
            "mlxClearCacheOnStreamChunkEmit": String(policy.clearMLXCacheOnStreamChunkEmit),
            "talkerKVWindow": talkerKVWindow
        ]
        if let memoryLimitBytes = policy.memoryLimitBytes {
            notes["mlxMemoryLimitMB"] = String(memoryLimitBytes / (1_024 * 1_024))
        }
        return notes
    }

    /// Generated-audio-token window for the sliding-window talker KV cache, from
    /// `QVOICE_TALKER_KV_WINDOW` (a positive integer enables it; absent/invalid =
    /// disabled → unbounded KVCacheSimple). Used for Mac-CLI testing + the window
    /// sweep before the per-tier defaults land.
    public static func resolvedTalkerKVGeneratedWindow(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        _ = environment
        return nil
        #else
        guard let raw = RuntimeDebugGate.value(
            for: "QVOICE_TALKER_KV_WINDOW",
            environment: environment
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let window = Int(raw), window > 0
        else {
            return nil
        }
        return window
        #endif
    }

    public static func minimumStreamingInterval(
        for policy: NativeMemoryPolicy,
        request: GenerationRequest
    ) -> Double {
        if request.batchTotal != nil {
            return 0.8
        }

        switch policy.deviceClass {
        case .floor8GBMac, .iPhonePro:
            return 0.6
        case .mid16GBMac, .highMemoryMac:
            return 0.4
        }
    }

    public static func effectiveStreamingInterval(
        requested: Double?,
        request: GenerationRequest,
        policy: NativeMemoryPolicy
    ) -> Double {
        let adaptiveInterval = minimumStreamingInterval(for: policy, request: request)
        guard let requested else {
            return adaptiveInterval
        }
        guard policy.deviceClass == .floor8GBMac || policy.deviceClass == .iPhonePro || request.batchTotal != nil else {
            return requested
        }
        return max(requested, adaptiveInterval)
    }

    public static func cloneCacheCapacity(deviceClass: NativeDeviceMemoryClass = deviceClass()) -> Int {
        switch deviceClass {
        case .floor8GBMac, .iPhonePro:
            // Down from 2 to 1 on the lowest-RAM tier. Holding two
            // primed clone references in memory simultaneously costs
            // ~200-400 MB of peak RSS during the second reference's
            // prime, which on an 8 GB Mac can be the difference
            // between a smooth generation and an OOM-bound stall.
            // The on-disk clone-normalization cache (introduced in
            // a sibling commit) covers the case where a user toggles
            // between two references repeatedly — they pay the prime
            // again on switch but the audio normalization step
            // (the bulkier one) reuses cached parquet.
            return 1
        case .mid16GBMac:
            return 8
        case .highMemoryMac:
            return 16
        }
    }

    public static func snapshot() -> NativeMLXMemorySnapshot {
        let snapshot = currentAllocatorBackend.rawSnapshot()
        return NativeMLXMemorySnapshot(
            activeMB: bytesToMB(snapshot.activeBytes),
            cacheMB: bytesToMB(snapshot.cacheBytes),
            peakMB: bytesToMB(snapshot.peakBytes)
        )
    }

    /// Exact per-stage MLX peaks (audit #3 part 2), opt-in with
    /// `QWENVOICE_MLX_STAGE_PEAKS=1`, a production-affecting diagnostic: it
    /// needs the internal-diagnostics build and `QWENVOICE_DEBUG`, and the
    /// row's runtime-debug provenance names it, because it changes what MLX's
    /// raw peak counter reads mid-request (`AudioGenerationInfo.peakMemoryUsage`
    /// becomes the peak since the last stage). MLX keeps one process-wide peak counter,
    /// reset at each request's start, so a stage snapshot's `peakMB` is the
    /// request's peak so far and a stage that set no new high has no peak of
    /// its own. With the knob, each stage snapshot (`stageSnapshot()`) reads
    /// the peak since the previous stage and resets the counter: the stage's
    /// exact peak (`stagePeakMB`) is the largest of that peak, the active
    /// memory at the previous reset and the active memory now, and `peakMB`
    /// stays the request's running maximum. Off by default: a reset in the
    /// middle of a request races the generation task's allocations for a few
    /// microseconds, and the gate compares the per-request peak exactly (seeded
    /// runs repeat it to the megabyte), so default evidence keeps MLX's own
    /// uninterrupted counter.
    public static let stagePeaksEnabled: Bool = {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        return false
        #else
        RuntimeDebugGate.value(for: "QWENVOICE_MLX_STAGE_PEAKS") == "1"
        #endif
    }()

    private struct StagePeakState: Sendable {
        var cumulativePeakBytes = 0
        var activeAtResetBytes = 0
    }

    private static let stagePeakState = OSAllocatedUnfairLock(initialState: StagePeakState())

    public static func resetPeakMemory() {
        let backend = currentAllocatorBackend
        stagePeakState.withLock { state in
            let activeBytes = backend.resetPeakMemory()
            state = StagePeakState(cumulativePeakBytes: 0, activeAtResetBytes: activeBytes)
        }
    }

    /// The snapshot a generation stage records in `mlxMemoryByStage`: the
    /// plain `snapshot()` unless `stagePeaksEnabled`.
    public static func stageSnapshot() -> NativeMLXMemorySnapshot {
        guard stagePeaksEnabled else { return snapshot() }
        let backend = currentAllocatorBackend
        return stagePeakState.withLock { state in
            let current = backend.rawSnapshot()
            let stagePeak = Self.stagePeak(
                peakSinceReset: current.peakBytes,
                activeAtReset: state.activeAtResetBytes,
                activeNow: current.activeBytes
            )
            state.cumulativePeakBytes = max(state.cumulativePeakBytes, stagePeak)
            state.activeAtResetBytes = backend.resetPeakMemory()
            return NativeMLXMemorySnapshot(
                activeMB: bytesToMB(current.activeBytes),
                cacheMB: bytesToMB(current.cacheBytes),
                peakMB: bytesToMB(state.cumulativePeakBytes),
                stagePeakMB: bytesToMB(stagePeak)
            )
        }
    }

    /// A stage's exact MLX peak: the counter's peak since the last reset can
    /// read below memory that was already active at that reset (the setter
    /// resets it to 0), so the active memory at the reset and now bound it.
    static func stagePeak(peakSinceReset: Int, activeAtReset: Int, activeNow: Int) -> Int {
        max(peakSinceReset, activeAtReset, activeNow)
    }

    private static func bytesToMB(_ bytes: Int) -> Double {
        Double(bytes) / Double(1_024 * 1_024)
    }

    #if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS)
    // Runtime experimentation override (off unless the env var is set). Available on
    // internal-diagnostics builds under QWENVOICE_DEBUG so MLX cache / memory-limit
    // tuning can be exercised on hardware while shipping iOS binaries omit the keys.
    private static func debugMegabytesOverride(
        _ key: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Int? {
        guard let rawValue = RuntimeDebugGate.value(for: key, environment: environment)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let megabytes = Int(rawValue),
              megabytes > 0 else {
            return nil
        }
        return megabytes * 1_024 * 1_024
    }
    #endif

}

/// The process-wide MLX allocator side effects of the engine's memory lifecycle:
/// applying a tier's cache policy before a load and clearing the buffer cache on
/// a trim. Production always uses `.live`; lifecycle tests pass `.inert` so the
/// core test bundle, which the ThreadSanitizer lane runs, never touches MLX.
struct NativeMLXAllocatorControl: Sendable {
    /// What the runtime does when it drops the Qwen3 runtime caches (the resident speech
    /// tokenizer, the text tokenizers, conditioning prefixes, decoder buckets and primed
    /// decoder state).
    enum RuntimeCacheClear: Sendable {
        /// `VocelloQwen3Runtime.clearRuntimeCaches()`, on the runtime actor.
        case live
        /// Calls the closure instead, so a lifecycle test sees the clear without touching MLX.
        case recording(@Sendable () -> Void)
    }

    let applyPolicy: @Sendable (NativeMemoryPolicy) -> Void
    let clearCache: @Sendable () -> Void
    /// A control built from the two closures above never reaches the live caches.
    var runtimeCacheClear: RuntimeCacheClear = .recording({})

    static let live = NativeMLXAllocatorControl(
        applyPolicy: { NativeMemoryPolicyResolver.apply($0) },
        clearCache: { NativeMemoryPolicyResolver.clearAllocatorCache() },
        runtimeCacheClear: .live
    )

    static let inert = NativeMLXAllocatorControl(applyPolicy: { _ in }, clearCache: {})
}
