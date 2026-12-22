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

    /// Use the same single-request path on every tier so each long-form
    /// section keeps its own streaming decoder schedule. Retain the public
    /// policy signature for callers that specify the device class.
    public static func resolvedParallelBatchSize(
        deviceClass: NativeDeviceMemoryClass = NativeMemoryPolicyResolver.deviceClass(),
        backend: NativeInferenceBackend = .metal4
    ) -> Int {
        _ = (deviceClass, backend)
        return 1
    }
}
