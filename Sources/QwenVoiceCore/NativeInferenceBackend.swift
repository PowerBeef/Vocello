import Foundation
import Metal

/// Active native Qwen3-TTS inference engine substrate during the Vocello 4.0
/// transition (`R400-05` / `R400-06`).
///
/// Metal 4 is the default substrate on all Metal 4 hardware. Distribution iOS
/// builds omit diagnostic environment reads entirely (Guideline 2.5.19). Local
/// internal-diagnostics builds on macOS and diagnostics-enabled iOS builds may
/// still opt back into `.mlx` via the registered `QWENVOICE_INFERENCE_BACKEND`
/// knob under `QWENVOICE_DEBUG=1` until `R400-06` retires MLX, or callers may
/// inject an explicit backend through `NativeRuntimeFactory.make(...)`.
public enum NativeInferenceBackend: String, Codable, Hashable, Sendable {
    case mlx
    case metal4

    /// One-time `swift_once`-synchronized capability probe for the system
    /// default GPU so repeated `NativeRuntimeFactory.make(...)` calls do not
    /// re-invoke `MTLCreateSystemDefaultDevice()` unsynchronized.
    private static let cachedSystemSupportsMetal4: Bool =
        MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false

    public static func supportsMetal4Hardware() -> Bool {
        cachedSystemSupportsMetal4
    }

    public static func supportsMetal4Hardware(device: (any MTLDevice)?) -> Bool {
        device?.supportsFamily(.metal4) ?? false
    }

    /// Resolves the active backend for the current device and environment.
    /// Defaults to `.metal4` whenever Metal 4 hardware is available, falling
    /// back safely to `.mlx` on non-Metal-4 hosts (such as virtualized CI
    /// runners without a Metal 4 GPU) or when an internal-diagnostics build
    /// explicitly sets `QWENVOICE_INFERENCE_BACKEND=mlx` under
    /// `QWENVOICE_DEBUG=1`.
    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metal4Available: Bool? = nil
    ) -> NativeInferenceBackend {
        #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS
        _ = environment
        let supported = metal4Available ?? supportsMetal4Hardware()
        return supported ? .metal4 : .mlx
        #else
        if let raw = RuntimeDebugGate.value(
            for: "QWENVOICE_INFERENCE_BACKEND",
            environment: environment
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        {
            switch raw {
            case "mlx":
                return .mlx
            case "metal4", "m4":
                let supported = metal4Available ?? supportsMetal4Hardware()
                return supported ? .metal4 : .mlx
            default:
                break
            }
        }
        let supported = metal4Available ?? supportsMetal4Hardware()
        return supported ? .metal4 : .mlx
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
