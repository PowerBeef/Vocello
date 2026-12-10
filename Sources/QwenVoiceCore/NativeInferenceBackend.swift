import Foundation
import Metal

/// Active native Qwen3-TTS inference engine substrate during the Vocello 4.0
/// transition (`R400-05` / `R400-06`).
///
/// Distribution iOS builds omit diagnostic environment reads entirely
/// (Guideline 2.5.19). Local internal-diagnostics builds on macOS and
/// diagnostics-enabled iOS builds may opt into `.metal4` via the registered
/// `QWENVOICE_INFERENCE_BACKEND` knob under `QWENVOICE_DEBUG=1`, or callers may
/// inject an explicit backend through `NativeRuntimeFactory.make(...)`.
public enum NativeInferenceBackend: String, Codable, Hashable, Sendable {
    case mlx
    case metal4

    public static func supportsMetal4Hardware(
        device: (any MTLDevice)? = MTLCreateSystemDefaultDevice()
    ) -> Bool {
        device?.supportsFamily(.metal4) ?? false
    }

    /// Resolves the active backend lazily so `MTLCreateSystemDefaultDevice()`
    /// is never called on shipping Release iOS builds, default `.mlx` runs,
    /// or CPU-only TSan unit tests unless the debug knob explicitly requests
    /// `.metal4`.
    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metal4Available: Bool? = nil
    ) -> NativeInferenceBackend {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        _ = (environment, metal4Available)
        return .mlx
        #else
        guard let raw = RuntimeDebugGate.value(
            for: "QWENVOICE_INFERENCE_BACKEND",
            environment: environment
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() else {
            return .mlx
        }
        switch raw {
        case "metal4", "m4":
            let supported = metal4Available ?? supportsMetal4Hardware()
            return supported ? .metal4 : .mlx
        case "mlx":
            return .mlx
        default:
            return .mlx
        }
        #endif
    }

    /// Maximum parallel batch size for multi-segment synthesis (`B = 4` on
    /// 16 GB+ Macs backed by Metal 4; `B = 1` on 8 GB Macs, iOS, and MLX).
    public static func resolvedParallelBatchSize(
        deviceClass: NativeDeviceMemoryClass = NativeMemoryPolicyResolver.deviceClass(),
        backend: NativeInferenceBackend
    ) -> Int {
        guard backend == .metal4 else { return 1 }
        switch deviceClass {
        case .mid16GBMac, .highMemoryMac:
            return 4
        case .floor8GBMac, .iPhonePro:
            return 1
        }
    }
}
