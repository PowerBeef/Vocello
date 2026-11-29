import Darwin
import Foundation

/// Configures MLX's Metal command-buffer batching on `VocelloiOS` hosts (iPhones and
/// admitted 8 GB+ iPads in portrait compatibility mode) before MLX lazily initializes
/// its `MTLDevice`.
///
/// MLX defaults phone-class GPUs (`arch == 'p'`) to `20 ops / 40 MB` per command buffer
/// (and `arch == 'g'` to `40 ops / 40 MB`). Because `CommandEncoder::set_input_array` adds
/// read-only model weights into `buffer_sizes_`, Qwen3-TTS 1.7B triggers ~120–140
/// command-buffer commits per audio frame at the phone default. Raising both limits together
/// (`160 ops / 400 MB`) cuts Metal command-buffer commits by ~8x without altering model
/// math, kernels, or output samples (RF-65: 40-take physical iPhone 16 / 16 Pro soak
/// improved median engine RTF by -19.8% and cut CPU time by 38–40% while keeping
/// iPhone 16 Pro thermally nominal for all 40 takes). Passing `overwrite: 0` to `setenv`
/// preserves any explicit pre-launch override.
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

    public static let defaultEnvironmentEntries: [EnvironmentEntry] = [
        EnvironmentEntry(key: maxOpsEnvironmentKey, value: String(maxOpsPerBuffer)),
        EnvironmentEntry(key: maxMegabytesEnvironmentKey, value: String(maxMegabytesPerBuffer)),
    ]

    public static func applyDefaultsIfUnset() {
        applyDefaultsIfUnset { key, value, overwrite in
            unsafe setenv(key, value, overwrite)
        }
    }

    public static func applyDefaultsIfUnset(
        setEnvironment: (_ key: String, _ value: String, _ overwrite: Int32) -> Int32
    ) {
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
