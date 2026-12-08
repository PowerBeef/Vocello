import Darwin
import Foundation

/// Configures MLX's Metal command-buffer batching on pre-NAX `VocelloiOS` hosts
/// (iPhone 15 Pro, iPhone 16, iPhone 16 Pro: `applegpu_g16p` / `applegpu_g17p`) before
/// MLX lazily initializes its `MTLDevice`.
///
/// MLX defaults phone-class GPUs (`arch == 'p'`) to `20 ops / 40 MB` per command buffer
/// (and `arch == 'g'` M-series iPads to `40 ops / 40 MB`). On pre-NAX phone GPUs
/// (`arch == 'p' && archGen < 18`), raising both limits together (`160 ops / 400 MB`) cuts
/// Metal command-buffer commits by ~8x without altering model math, kernels, or output
/// samples (RF-65: 40-take physical iPhone 16 / 16 Pro soak improved median engine RTF by
/// -19.8% and cut CPU time by 38-40% while keeping iPhone 16 Pro thermally nominal for all
/// 40 takes). On Apple GPU gen 18+ NAX phone GPUs (`applegpu_g18p` / A19 / A19 Pro) and
/// M-series iPads (`arch == 'g'`), MLX's native defaults stay untouched because `160/400`
/// regressed A19 Pro latency (+5.9% to +8.0% RTF) and raised peak memory by 254-626 MB.
/// Passing `overwrite: 0` to `setenv` preserves any explicit pre-launch override.
public enum IOSMLXMetalSubmissionBudget {
    public struct EnvironmentEntry: Equatable, Sendable {
        public let key: String
        public let value: String

        public init(key: String, value: String) {
            self.key = key
            self.value = value
        }
    }

    public static let maxOpsEnvironmentKey = "MLX_MAX_OPS_PER_BUFFER"
    public static let maxMegabytesEnvironmentKey = "MLX_MAX_MB_PER_BUFFER"
    public static let maxOpsPerBuffer = 160
    public static let maxMegabytesPerBuffer = 400
    /// Apple GPU generation 18 (`applegpu_g18p`, A19 / A19 Pro) introduces Neural
    /// Accelerators (NAX) where MLX's native Metal batching outperforms `160/400`.
    public static let firstNAXPhoneGeneration = 18

    public static let defaultEnvironmentEntries: [EnvironmentEntry] = [
        EnvironmentEntry(key: maxOpsEnvironmentKey, value: String(maxOpsPerBuffer)),
        EnvironmentEntry(key: maxMegabytesEnvironmentKey, value: String(maxMegabytesPerBuffer)),
    ]

    /// Parses Metal's public `MTLDevice.architecture.name` (`"applegpu_g<gen><class>"`,
    /// for example `"applegpu_g17p"` or `"applegpu_g15g"`) and returns `true` only for
    /// pre-NAX phone-class GPUs (`class == 'p' && gen < 18`). Fails closed (`false`)
    /// when the name is nil, malformed, M-series (`'g'`/`'s'`/`'d'`), or gen 18+ NAX.
    public static func shouldApplyRaisedBudget(gpuArchitectureName: String?) -> Bool {
        guard let rawName = gpuArchitectureName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              rawName.hasPrefix("applegpu_g") else {
            return false
        }
        let suffix = rawName.dropFirst("applegpu_g".count)
        guard suffix.count >= 2, let architectureClass = suffix.last, architectureClass == "p" else {
            return false
        }
        let generationDigits = suffix.dropLast()
        guard generationDigits.allSatisfy(\.isASCII),
              generationDigits.allSatisfy(\.isNumber),
              let generation = Int(generationDigits),
              generation > 0 else {
            return false
        }
        return generation < firstNAXPhoneGeneration
    }

    public static func applyDefaultsIfUnset(gpuArchitectureName: String?) {
        applyDefaultsIfUnset(gpuArchitectureName: gpuArchitectureName) { key, value, overwrite in
            unsafe setenv(key, value, overwrite)
        }
    }

    public static func applyDefaultsIfUnset(
        gpuArchitectureName: String?,
        setEnvironment: (_ key: String, _ value: String, _ overwrite: Int32) -> Int32
    ) {
        guard shouldApplyRaisedBudget(gpuArchitectureName: gpuArchitectureName) else {
            return
        }
        for entry in defaultEnvironmentEntries {
            _ = setEnvironment(entry.key, entry.value, 0)
        }
    }
}

/// Decides when continuous live-generation animations (pulse dot, 24 fps waveform shimmer,
/// 15 fps live display-link polling) should step down to leave CPU and GPU compositing
/// headroom for MLX inference. Applies on 8 GB hardware-floor devices (iPhone 15 Pro /
/// 16 / 16 Pro / 17 and 8 GB iPads) and whenever iOS reports Low Power Mode or any
/// elevated thermal state (`fair` and above).
public enum IOSLiveGenerationAnimationBudget {
    public struct DisplayLinkFrameRate: Equatable, Sendable {
        public let minimum: Float
        public let maximum: Float
        public let preferred: Float

        public init(minimum: Float, maximum: Float, preferred: Float) {
            self.minimum = minimum
            self.maximum = maximum
            self.preferred = preferred
        }
    }

    public static let floorMemoryCeilingBytes: UInt64 = 10 * 1_073_741_824

    public static let conservedLiveDisplayLinkFrameRate = DisplayLinkFrameRate(
        minimum: 2,
        maximum: 6,
        preferred: 4
    )

    public static let standardDisplayLinkFrameRate = DisplayLinkFrameRate(
        minimum: 8,
        maximum: 30,
        preferred: 15
    )

    public static func shouldConserve(
        thermalState: ProcessInfo.ThermalState,
        isLowPowerModeEnabled: Bool,
        physicalMemoryBytes: UInt64
    ) -> Bool {
        thermalState != .nominal
            || isLowPowerModeEnabled
            || physicalMemoryBytes < floorMemoryCeilingBytes
    }

    public static func shouldConserve(processInfo: ProcessInfo = .processInfo) -> Bool {
        shouldConserve(
            thermalState: processInfo.thermalState,
            isLowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            physicalMemoryBytes: processInfo.physicalMemory
        )
    }

    public static func displayLinkFrameRate(
        isLiveMirroring: Bool,
        conserving: Bool
    ) -> DisplayLinkFrameRate {
        if isLiveMirroring && conserving {
            conservedLiveDisplayLinkFrameRate
        } else {
            standardDisplayLinkFrameRate
        }
    }
}
