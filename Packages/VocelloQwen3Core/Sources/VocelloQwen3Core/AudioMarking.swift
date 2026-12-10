import Foundation
internal import VocelloMetal4Core

/// First-party audio-marking surface (EU AI Act Article 50, CP-2).
///
/// Product code reaches AudioSeal only through this facade API (or through
/// `Metal4SpeechEngineActor.markPCM` when reusing an active runtime): it loads
/// the fused wm16 generator on Metal 4, embeds the fixed Vocello payload
/// (`0x56C0`) with the bounded-memory windowed embedder, and drops the
/// generator before returning.
public enum VocelloQwen3AudioMarking {
    /// The fixed 16-bit payload every published Vocello WAV carries
    /// (deterministic embedding and detector-side attribution).
    public static var payload: UInt16 { Metal4AudioSealGenerator.messagePayload }

    /// The mark's frame, in samples. A detector reads the mark on this grid,
    /// counted from the first sample of the file it is given. Audio that is
    /// cropped or joined after marking must keep every marked sample at a
    /// position that is a whole number of frames from where it was marked:
    /// off the grid the reference detector reads a weaker mark and a wrong
    /// payload (measured 2026-11-11, RF-44).
    public static var frameSampleCount: Int { Metal4AudioSealGenerator.totalStride }

    /// Embeds the watermark into 24 kHz mono PCM using Metal 4 and returns the
    /// marked samples. The generator and runtime are released before returning.
    public static func markedPCM(
        _ pcm: [Float],
        weightsURL: URL
    ) throws -> [Float] {
        do {
            return try autoreleasepool {
                let runtime = try Metal4Runtime()
                let generator = try Metal4AudioSealGenerator(weightsURL: weightsURL, runtime: runtime)
                defer { generator.hibernate() }
                return try generator.watermark(pcm: pcm)
            }
        } catch let error as Metal4Error {
            throw VocelloQwen3RuntimeFailure(metal4Error: error)
        }
    }
}
