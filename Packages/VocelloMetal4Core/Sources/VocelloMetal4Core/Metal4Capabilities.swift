import Foundation
import Metal

/// Hardware matrix execution path selected from the active Apple GPU family.
public enum Metal4MatrixBackend: String, Sendable, Equatable {
    /// Apple10 / Apple11+ Neural Accelerator (NAX) via MetalPerformancePrimitives `matmul2d`.
    case mppNAX
    /// Apple7 through Apple9 SIMD-group 8x8 matrix multiply fallback.
    case simdgroupFP32
}

/// Immutable capability snapshot for the active Metal 4 GPU device.
public struct Metal4Capabilities: Sendable, Equatable {
    public let supportsMetal4: Bool
    public let supportsApple9: Bool
    public let supportsApple10: Bool
    public let supportsApple11: Bool
    public let hasUnifiedMemory: Bool
    public let recommendedMaxWorkingSetBytes: UInt64
    public let maxBufferLength: Int
    public let matrixBackend: Metal4MatrixBackend

    public init(device: any MTLDevice) {
        self.supportsMetal4 = device.supportsFamily(.metal4)
        self.supportsApple9 = device.supportsFamily(.apple9)
        self.supportsApple10 = device.supportsFamily(.apple10)
        self.supportsApple11 = device.supportsFamily(.apple11)
        self.hasUnifiedMemory = device.hasUnifiedMemory
        self.recommendedMaxWorkingSetBytes = device.recommendedMaxWorkingSetSize
        self.maxBufferLength = device.maxBufferLength
        self.matrixBackend = self.supportsApple10 ? .mppNAX : .simdgroupFP32
    }
}
