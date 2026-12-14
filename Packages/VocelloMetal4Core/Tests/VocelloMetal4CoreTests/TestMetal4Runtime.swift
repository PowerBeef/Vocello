import Foundation
import Metal
import Synchronization
import VocelloMetal4Core
import XCTest

enum TestMetal4Runtime {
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
                print("[WORKSPACE] \(label) entry=\(before) peak=\(resultStats.peak) wallMS=\(ms)")
            }
            return result
        }
    }

    static let shaderSourceDirectoryURL: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // VocelloMetal4CoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // Packages/VocelloMetal4Core
        .appendingPathComponent("Sources/VocelloMetal4Core/Shaders", isDirectory: true)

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
