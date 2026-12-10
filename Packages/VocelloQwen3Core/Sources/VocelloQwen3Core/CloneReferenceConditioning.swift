import Darwin
import Foundation

/// Pure-Swift reference-audio conditioning (G-07 / RF-52): trims silent edges
/// and applies a 10 ms raised-cosine fade in production, or returns samples as
/// given when the macOS-only gated `QWENVOICE_REFERENCE_EDGES=as-given` knob
/// is active.
enum VocelloQwen3ReferenceAudioConditioning {
    static let sampleRate = 24_000
    static let speakerMelFeatureVersion = "qwen-speaker-mel-v1"
    static let codecEncodeConditioningVersion = "icl-ref-edges-trimmed-v4"
    static let backendNumericsVersion = "metal4-v1"

    static func conditionedSamples(
        _ samples: [Float],
        internalDiagnosticsAvailable: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [Float] {
        #if !os(iOS)
        if let raw = VocelloQwen3ImplementationDebugGate.value(
            for: "QWENVOICE_REFERENCE_EDGES",
            internalDiagnosticsAvailable: internalDiagnosticsAvailable,
            environment: environment
        )?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
            raw == "as-given" {
            return samples
        }
        #else
        _ = (internalDiagnosticsAvailable, environment)
        #endif
        return edgesTrimmedAndFaded(samples)
    }

    static func edgesTrimmedAndFaded(_ samples: [Float]) -> [Float] {
        let window = sampleRate / 100
        let margin = sampleRate / 10
        let fade = sampleRate / 100
        guard samples.count >= 2 * window else {
            return samples
        }
        var levels: [Float] = []
        levels.reserveCapacity(samples.count / window + 1)
        var start = 0
        while start < samples.count {
            let end = min(samples.count, start + window)
            var energy: Float = 0
            for index in start ..< end {
                energy += samples[index] * samples[index]
            }
            levels.append((energy / Float(end - start)).squareRoot())
            start = end
        }
        guard let loudest = levels.max(), loudest > 0 else {
            return samples
        }
        let threshold = max(
            loudest * Float(pow(10.0, -50.0 / 20.0)),
            Float(pow(10.0, -70.0 / 20.0))
        )
        guard let first = levels.firstIndex(where: { $0 >= threshold }),
              let last = levels.lastIndex(where: { $0 >= threshold })
        else {
            return samples
        }
        let lower = max(0, first * window - margin)
        let upper = min(samples.count, (last + 1) * window + margin)
        var kept = Array(samples[lower ..< upper])
        let ramp = min(fade, kept.count / 2)
        for index in 0 ..< ramp {
            let gain = 0.5 - 0.5 * cos(Float.pi * Float(index) / Float(ramp))
            kept[index] *= gain
            kept[kept.count - 1 - index] *= gain
        }
        return kept
    }
}
