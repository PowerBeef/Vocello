import Foundation
internal import VocelloMetal4Core

/// First-party cache selection for the owned runtime.
public enum VocelloQwen3CachePolicy: Hashable, Sendable {
    case systemDefault
    case directory(URL)
}

/// Stable first-party entry point for prepared-directory validation and
/// lifecycle cache clearing.
public enum VocelloQwen3Runtime {
    public static func prepareModelBundle(_ bundle: VocelloQwen3PreparedModelBundle) throws {
        try prepareModelDirectory(
            at: bundle.preparedDirectory,
            repositoryID: bundle.identity.repositoryID,
            modelType: bundle.modelType
        )
    }

    public static func prepareModelDirectory(
        at directory: URL,
        repositoryID _: String,
        modelType _: String?
    ) throws {
        try VocelloQwen3PreparedDirectoryPreparation.prepareDirectory(directory)
    }

    static func loadPreparedModel(
        _ bundle: VocelloQwen3PreparedModelBundle,
        loadBehavior _: VocelloQwen3LoadBehavior? = nil,
        cachePolicy _: VocelloQwen3CachePolicy = .systemDefault,
        diagnosticSink _: VocelloQwen3DiagnosticSink? = nil,
        verboseDiagnosticSink _: VocelloQwen3VerboseLoadDiagnosticSink? = nil,
        isolation _: isolated (any Actor)? = #isolation
    ) async throws -> VocelloQwen3LoadedModel {
        _ = bundle
        throw VocelloQwen3ContractError.incompatibleLoadedModel
    }

    /// Clears package-owned runtime caches after the host has proven that
    /// active generation terminated. Under Metal 4, weight residency and
    /// transient caches are owned directly by `Metal4SpeechEngineActor`.
    public static func clearRuntimeCaches(
        isolation _: isolated (any Actor)? = #isolation
    ) async {}

    static func typedDiagnosticEvent(
        forCompatibilityAction action: String
    ) -> VocelloQwen3DiagnosticEvent {
        let lowercased = action.lowercased()
        let phase: VocelloQwen3DiagnosticPhase
        if lowercased.contains("load") {
            phase = .modelLoad
        } else if lowercased.contains("prepare") || lowercased.contains("tokenizer") {
            phase = .modelPreparation
        } else if lowercased.contains("prewarm") {
            phase = .prewarm
        } else if lowercased.contains("decode") || lowercased.contains("codec") {
            phase = .decode
        } else if lowercased.contains("final") || lowercased.contains("complete") {
            phase = .finalization
        } else {
            phase = .synthesis
        }

        let disposition: VocelloQwen3DiagnosticDisposition
        if lowercased.contains("before") || lowercased.contains("begin") || lowercased.contains("start") {
            disposition = .began
        } else if lowercased.contains("cancel") {
            disposition = .cancelled
        } else if lowercased.contains("fail") || lowercased.contains("error") {
            disposition = .failed
        } else if lowercased.contains("after") || lowercased.contains("complete") || lowercased.contains("finish") {
            disposition = .completed
        } else {
            disposition = .observed
        }

        return VocelloQwen3DiagnosticEvent(
            phase: phase,
            disposition: disposition,
            failureCode: disposition == .failed ? .runtime : nil
        )
    }
}

/// Typed runtime failure surfaced across the owned-runtime boundary.
public enum VocelloQwen3RuntimeFailure: Error, Equatable, Sendable {
    /// Metal could not allocate memory: a buffer larger than the device
    /// allows, an exhausted resource limit, or a failed buffer allocation.
    case allocation
    /// Any other runtime failure raised inside the inference engine.
    case mlx

    /// The facade terminal failure code for a generation that ended with this
    /// failure.
    public var failureCode: VocelloQwen3FailureCode {
        switch self {
        case .allocation:
            return .memoryPressure
        case .mlx:
            return .runtime
        }
    }

    init(metal4Error error: Metal4Error) {
        switch error {
        case .resourceCreationFailed:
            self = .allocation
        default:
            self = .mlx
        }
    }

    static func classifying(runtimeMessage message: String) -> VocelloQwen3RuntimeFailure {
        let lowercased = message.lowercased()
        let allocationMarkers = [
            "malloc",
            "allocate",
            "allocation",
            "out of memory",
            "outofmemory",
            "insufficient memory",
            "resource limit",
        ]
        return allocationMarkers.contains { lowercased.contains($0) } ? .allocation : .mlx
    }
}

/// G-07 (RF-52): a transcript-backed clone reference's samples as conditioning
/// reads them (trimmed at its silent edges and faded in production, as given
/// under the gated `QWENVOICE_REFERENCE_EDGES=as-given`), for evidence that
/// must encode the reference as a take's conditioning did.
public enum VocelloQwen3CloneReference {
    public static func conditionedSamples(_ samples: [Float], internalDiagnosticsAvailable: Bool) -> [Float] {
        VocelloQwen3ReferenceAudioConditioning.conditionedSamples(
            samples,
            internalDiagnosticsAvailable: internalDiagnosticsAvailable
        )
    }
}
