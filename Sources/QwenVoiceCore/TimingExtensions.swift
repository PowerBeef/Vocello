import Foundation
import Darwin

extension ContinuousClock.Instant {
    var elapsedMilliseconds: Int {
        duration(to: .now).roundedMilliseconds
    }

    /// Seconds elapsed on the monotonic clock. Wall time for throughput figures
    /// (RTF) must come from here, never from `Date()`, which can jump.
    public var elapsedSeconds: Double {
        duration(to: .now).seconds
    }
}

extension Duration {
    /// Fractional seconds (attoseconds are 1e-18 s; the millisecond helper below divides by 1e15).
    public var seconds: Double {
        let components = components
        return Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }

    var roundedMilliseconds: Int {
        let components = components
        let secondsMS = Double(components.seconds) * 1_000
        let attosecondsMS = Double(components.attoseconds) / 1_000_000_000_000_000
        return Int((secondsMS + attosecondsMS).rounded())
    }

    /// Whole nanoseconds, zero for a negative duration.
    var wholeNanoseconds: UInt64 {
        let components = components
        guard components.seconds >= 0, components.attoseconds >= 0 else { return 0 }
        return UInt64(components.seconds) &* 1_000_000_000
            &+ UInt64(components.attoseconds / 1_000_000_000)
    }
}

/// High-resolution clock that pairs the portable `ProcessInfo.systemUptime`
/// millisecond timeline with `mach_absolute_time` nanoseconds. Both values share
/// the same start instant so stage marks and memory samples can join by `tMS`
/// while nanosecond-span keys capture sub-millisecond latency.
public struct NativeTelemetryClock: Sendable {
    public let startUptimeSeconds: TimeInterval
    public let startMachAbs: UInt64
    private let nanosecondsPerMachUnit: Double

    public init(
        startUptimeSeconds: TimeInterval = ProcessInfo.processInfo.systemUptime,
        startMachAbs: UInt64 = mach_absolute_time()
    ) {
        self.startUptimeSeconds = startUptimeSeconds
        self.startMachAbs = startMachAbs
        var info = mach_timebase_info_data_t()
        unsafe mach_timebase_info(&info)
        self.nanosecondsPerMachUnit = Double(info.numer) / Double(info.denom)
    }

    /// Pair a sampler's absolute Dispatch uptime with the generation origin.
    /// A periodic and a boundary capture can preempt one another between
    /// separate reads, leaving elapsed and absolute time in opposite orders.
    func elapsed(atUptimeNS uptimeNS: UInt64) -> (ms: Int, ns: UInt64) {
        let origin = UInt64(Double(startMachAbs) * nanosecondsPerMachUnit)
        let elapsed = uptimeNS >= origin ? uptimeNS - origin : 0
        return (Int(elapsed / 1_000_000), elapsed)
    }

    public func now() -> (ms: Int, ns: UInt64) {
        let ms = Int(
            (ProcessInfo.processInfo.systemUptime - startUptimeSeconds) * 1_000
        )
        let ns = UInt64(
            Double(mach_absolute_time() - startMachAbs) * nanosecondsPerMachUnit
        )
        return (ms, ns)
    }
}
