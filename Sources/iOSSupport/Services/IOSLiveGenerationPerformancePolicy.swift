import Foundation

/// Decides when continuous live-generation animations (pulse dot, 24 fps waveform shimmer,
/// 15 fps live display-link polling) should step down to leave CPU and GPU compositing
/// headroom for Metal 4 inference. Applies on 8 GB hardware-floor devices (iPhone 15 Pro /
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
