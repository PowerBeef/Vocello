import Darwin
import Foundation

/// Typed failures raised by the native Metal 4 engine and its zero-copy weight loader.
///
/// Privacy rule: error payloads never store full filesystem paths (only basenames) or raw
/// unredacted Foundation errors that may embed user container paths.
public enum Metal4Error: Error, LocalizedError, Sendable {
    case noMetalDevice
    case metal4Unsupported
    case resourceCreationFailed(String)
    case shaderLibraryUnavailable(String)
    case shaderCompilationFailed(String)
    case missingShaderFunction(String)
    case pipelineCreationFailed(name: String, detail: String)
    case gpuExecutionTimeout(eventValue: UInt64)
    case gpuStillBusy(eventValue: UInt64)
    case gpuExecutionFailed(String)
    case ioFailed(fileName: String, posixErrno: Int32)
    case invalidSafetensors(String)
    case missingTensor(String)
    case shapeMismatch(String)
    case invalidInput(String)
    /// The sample of a voice, or its transcript, is at fault. The reason is a sentence for people.
    case unusableVoiceSample(String)

    public var errorDescription: String? {
        switch self {
        case .noMetalDevice:
            return "No compatible Metal GPU device is available."
        case .metal4Unsupported:
            return "The active GPU does not support Metal 4."
        case .resourceCreationFailed(let detail):
            return "Metal 4 resource allocation failed: \(detail)"
        case .shaderLibraryUnavailable(let detail):
            return "Metal 4 shader library could not be loaded: \(detail)"
        case .shaderCompilationFailed(let detail):
            return "Metal 4 shader compilation failed: \(detail)"
        case .missingShaderFunction(let name):
            return "Metal 4 shader function '\(name)' was not found."
        case .pipelineCreationFailed(let name, let detail):
            return "Metal 4 pipeline '\(name)' failed to compile: \(detail)"
        case .gpuExecutionTimeout(let eventValue):
            return "Metal 4 GPU command buffer timed out waiting for event \(eventValue)."
        case .gpuStillBusy(let eventValue):
            return "Metal 4 GPU command allocator cannot reset while event \(eventValue) is still in flight."
        case .gpuExecutionFailed(let detail):
            return "Metal 4 GPU execution failed: \(detail)"
        case .ioFailed(let fileName, let posixErrno):
            let msg = Self.formatErrno(posixErrno)
            return "I/O error on \(fileName): \(msg) (errno \(posixErrno))"
        case .invalidSafetensors(let detail):
            return "Invalid safetensors file: \(detail)"
        case .missingTensor(let name):
            return "Required tensor '\(name)' is missing from the weights archive."
        case .shapeMismatch(let detail):
            return "Tensor shape mismatch: \(detail)"
        case .invalidInput(let detail):
            return "Invalid Metal 4 runtime input: \(detail)"
        case .unusableVoiceSample(let reason):
            return reason
        }
    }

    /// Reentrant POSIX errno formatting using `strerror_r`.
    private static func formatErrno(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        let rc = buffer.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return -1 }
            return unsafe strerror_r(code, base, buf.count)
        }
        if rc == 0 {
            let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
            if let decoded = String(bytes: bytes, encoding: .utf8), !decoded.isEmpty {
                return decoded
            }
        }
        return "POSIX error \(code)"
    }
}
