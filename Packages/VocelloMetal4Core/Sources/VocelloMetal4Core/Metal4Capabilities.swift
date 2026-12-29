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
    public let supportsApple7: Bool
    public let supportsApple8: Bool
    public let supportsApple9: Bool
    public let supportsApple10: Bool
    public let supportsApple11: Bool
    public let hasUnifiedMemory: Bool
    public let recommendedMaxWorkingSetBytes: UInt64
    public let maxBufferLength: Int
    public let maxThreadgroupMemoryLength: Int
    public let matrixBackend: Metal4MatrixBackend

    /// Highest family checked by this build, independent of the Metal API version.
    public var appleFamily: Int? {
        if supportsApple11 { return 11 }
        if supportsApple10 { return 10 }
        if supportsApple9 { return 9 }
        if supportsApple8 { return 8 }
        if supportsApple7 { return 7 }
        return nil
    }

    public init(device: any MTLDevice) {
        self.supportsMetal4 = device.supportsFamily(.metal4)
        self.supportsApple7 = device.supportsFamily(.apple7)
        self.supportsApple8 = device.supportsFamily(.apple8)
        self.supportsApple9 = device.supportsFamily(.apple9)
        self.supportsApple10 = device.supportsFamily(.apple10)
        // The SDK that comes with Swift 6.3 does not name this family. Only the CodeQL scan builds with it.
#if compiler(>=6.4)
        self.supportsApple11 = device.supportsFamily(.apple11)
#else
        self.supportsApple11 = false
#endif
        self.hasUnifiedMemory = device.hasUnifiedMemory
        self.recommendedMaxWorkingSetBytes = device.recommendedMaxWorkingSetSize
        self.maxBufferLength = device.maxBufferLength
        self.maxThreadgroupMemoryLength = device.maxThreadgroupMemoryLength
        self.matrixBackend = self.supportsApple10 ? .mppNAX : .simdgroupFP32
    }

    /// Maximum group size actually dispatched by each kernel. The remaining
    /// kernels use 256, including 16x16 tiles and up to eight fused GQA heads.
    static func requiredThreads(_ name: String) -> Int {
        switch name {
        case "vocello_mimi_rope_and_kv_write_f32":
            return 16
        case "vocello_mimi_sdpa_f32", "vocello_talker_gqa_sdpa_f32",
             "vocello_talker_batch_gqa_sdpa_f32", "vocello_talker_qk_norm_rope_kv_f32",
             "vocello_talker_batch_qk_norm_rope_kv_f32":
            return 32
        case "vocello_talker_dense_gemm_tiled_f32", "vocello_talker_q4_gemm_tiled_f32",
             "vocello_talker_q8_gemm_tiled_f32", "vocello_talker_q4_gemm_tiled_f32_last8",
             "vocello_talker_q4_gemm_tiled_f32_last16", "vocello_talker_q8_gemm_tiled_f32_last8",
             "vocello_talker_q8_gemm_tiled_f32_last16", "vocello_ecapa_conv1d_tiled_f32_bf16",
             "vocello_ecapa_linear_gemv_f32_bf16", "vocello_audioseal_conv1d_tiled_f32_w16",
             "vocello_audioseal_conv_transpose1d_tiled_f32_w16", "vocello_audioseal_lstm_project_ih_f32_w16",
             "vocello_mimi_linear_nax_f32", "vocello_mimi_linear_nax_f32_w16",
             "vocello_mimi_linear_tiled_f32", "vocello_mimi_linear_tiled_f32_w16",
             "vocello_mimi_conv1d_tiled_f32", "vocello_mimi_conv1d_tiled_f32_w16",
             "vocello_mimi_conv1d_nax_f32", "vocello_mimi_conv1d_nax_f32_w16",
             "vocello_mimi_conv_transpose1d_nax_f32", "vocello_mimi_conv_transpose1d_nax_f32_w16",
             "vocello_mimi_conv_transpose1d_tiled_f32", "vocello_mimi_conv_transpose1d_tiled_f32_w16":
            return 128
        default:
            return 256
        }
    }

    static func validatePipeline(
        _ name: String, width: Int, maximumThreads: Int, staticBytes: Int, memoryLimit: Int,
        threads required: Int? = nil
    ) throws {
        let threads = required ?? requiredThreads(name)
        guard width == 32, maximumThreads >= threads, staticBytes >= 0, staticBytes <= memoryLimit else {
            throw Metal4Error.pipelineCreationFailed(
                name: name,
                detail: "SIMD width \(width), threads \(threads)/\(maximumThreads), static bytes \(staticBytes)/\(memoryLimit)"
            )
        }
    }
}
