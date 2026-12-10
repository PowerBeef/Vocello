import Foundation
import Metal

/// Active native Qwen3-TTS inference engine substrate (`R400-07`: Metal 4 only).
public enum NativeInferenceBackend: String, Codable, Hashable, Sendable {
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

    /// Resolves the active shipping inference substrate (always `.metal4`).
    public static func resolved(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        metal4Available: Bool? = nil
    ) -> NativeInferenceBackend {
        _ = (environment, metal4Available)
        return .metal4
    }

    /// Maximum parallel batch size for multi-segment synthesis (`B = 4` on
    /// 16 GB+ Macs backed by Metal 4; `B = 1` on 8 GB Macs and iOS).
    public static func resolvedParallelBatchSize(
        deviceClass: NativeDeviceMemoryClass = NativeMemoryPolicyResolver.deviceClass(),
        backend: NativeInferenceBackend = .metal4
    ) -> Int {
        _ = backend
        switch deviceClass {
        case .mid16GBMac, .highMemoryMac:
            return 4
        case .floor8GBMac, .iPhonePro:
            return 1
        }
    }
}
