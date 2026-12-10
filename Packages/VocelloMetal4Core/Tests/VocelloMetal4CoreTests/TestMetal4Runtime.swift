import Foundation
import Metal
import VocelloMetal4Core
import XCTest

enum TestMetal4Runtime {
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
