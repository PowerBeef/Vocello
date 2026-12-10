import Accelerate
import Foundation

/// Pure-Accelerate Qwen3-TTS speaker-encoder waveform mel frontend (`qwen-speaker-mel-v1`).
///
/// Produces magnitude mels with natural-log scaling matching `Qwen3TTSSpeakerMelFrontend`
/// and the librosa/NumPy Slaney reference to within floating-point FFT rounding (`< 1e-4`),
/// with zero MLX dependency and sub-millisecond CPU execution.
@safe public final class Metal4SpeakerMelFrontend {
    public static let featureVersion = "qwen-speaker-mel-v1"

    public static let sampleRate = 24_000
    public static let fftSize = 1_024
    public static let hopLength = 256
    public static let reflectPadding = 384
    public static let melBinCount = 128
    public static let minimumFrequency: Float = 0
    public static let maximumFrequency: Float = 12_000

    private static let log2FFTSize: vDSP_Length = 10 // 2^10 = 1024
    private static let halfFFT = fftSize / 2         // 512
    private static let freqBins = fftSize / 2 + 1    // 513
    private static let magnitudeEpsilon: Float = 1e-9
    private static let logFloor: Float = 1e-5

    private let window: [Float]
    /// Row-major `[freqBins (513), melBinCount (128)]` Slaney-normalized filterbank.
    private let filterbank: [Float]
    private let fftSetup: FFTSetup

    public init() throws {
        self.window = Self.periodicHannWindow()
        self.filterbank = Self.makeSlaneyMelFilterbank()
        guard let setup = unsafe vDSP_create_fftsetup(Self.log2FFTSize, FFTRadix(kFFTRadix2)) else {
            throw Metal4Error.resourceCreationFailed("vDSP_create_fftsetup failed for log2n=\(Self.log2FFTSize)")
        }
        unsafe self.fftSetup = setup
    }

    deinit {
        unsafe vDSP_destroy_fftsetup(fftSetup)
    }

    /// Periodic Hann window matching `Qwen3TTSSpeakerMelFrontend.periodicHannWindow()`.
    public static func periodicHannWindow() -> [Float] {
        let denom = Float(fftSize)
        return (0 ..< fftSize).map { i in
            Float(0.5) - Float(0.5) * cos(2 * Float.pi * Float(i) / denom)
        }
    }

    /// Slaney-normalized mel filterbank `[513, 128]` matching `MLXAudioCore.melFilters(..., norm: "slaney", melScale: .slaney)`.
    public static func makeSlaneyMelFilterbank() -> [Float] {
        let nFreqs = freqBins
        let nMels = melBinCount
        let fMin = minimumFrequency
        let fMax = maximumFrequency

        var allFreqs = [Float](repeating: 0, count: nFreqs)
        for i in 0 ..< nFreqs {
            allFreqs[i] = Float(i) * Float(sampleRate) / Float(fftSize)
        }

        let fSp: Float = 200.0 / 3.0
        let minLogHz: Float = 1_000.0
        let minLogMel = (minLogHz - fMin) / fSp
        let logStep = log(Float(6.4)) / 27.0

        func hzToMel(_ freq: Float) -> Float {
            if freq < minLogHz {
                return (freq - fMin) / fSp
            }
            return minLogMel + log(freq / minLogHz) / logStep
        }

        func melToHz(_ mel: Float) -> Float {
            if mel < minLogMel {
                return fMin + fSp * mel
            }
            return minLogHz * exp(logStep * (mel - minLogMel))
        }

        let mMin = hzToMel(fMin)
        let mMax = hzToMel(fMax)

        var fPts = [Float](repeating: 0, count: nMels + 2)
        for i in 0 ..< (nMels + 2) {
            let m = mMin + Float(i) * (mMax - mMin) / Float(nMels + 1)
            fPts[i] = melToHz(m)
        }

        var flat = [Float](repeating: 0, count: nFreqs * nMels)
        for j in 0 ..< nMels {
            let low = fPts[j]
            let center = fPts[j + 1]
            let high = fPts[j + 2]
            let enorm = 2.0 / (high - low)
            for i in 0 ..< nFreqs {
                let f = allFreqs[i]
                let weight: Float
                if f >= low && f < center {
                    weight = (f - low) / (center - low)
                } else if f >= center && f <= high {
                    weight = (high - f) / (high - center)
                } else {
                    weight = 0
                }
                if weight != 0 {
                    flat[i * nMels + j] = weight * enorm
                }
            }
        }
        return flat
    }

    /// Extracts row-major `[frameCount, 128]` natural-log magnitude mel features from mono 24 kHz PCM.
    public func extract(monoPCM audio: [Float]) throws -> (features: [Float], frameCount: Int) {
        let sampleCount = audio.count
        guard sampleCount > Self.reflectPadding else {
            throw Metal4Error.invalidInput(
                "Qwen speaker audio must contain more than \(Self.reflectPadding) samples for reflect padding."
            )
        }
        guard audio.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("Qwen speaker audio contains non-finite samples.")
        }

        // Exact reflect padding matching Qwen3TTSSpeakerMelFrontend:
        // left = audio[1 ..< 385].reversed(), right = audio[(n - 385) ..< (n - 1)].reversed()
        let pad = Self.reflectPadding
        let paddedLen = sampleCount + 2 * pad
        guard paddedLen >= Self.fftSize else {
            throw Metal4Error.invalidInput("Qwen speaker audio is too short to form an FFT frame.")
        }
        var padded = [Float](repeating: 0, count: paddedLen)
        for i in 0 ..< pad {
            padded[i] = audio[pad - i]
        }
        padded.replaceSubrange(pad ..< (pad + sampleCount), with: audio)
        for i in 0 ..< pad {
            padded[pad + sampleCount + i] = audio[sampleCount - 2 - i]
        }

        let frameCount = 1 + (paddedLen - Self.fftSize) / Self.hopLength
        guard frameCount > 0 else {
            throw Metal4Error.invalidInput("Qwen speaker audio is too short to form an FFT frame.")
        }

        // Compute per-frame rfft magnitudes [frameCount, 513] using vDSP_fft_zrip.
        let nFreqs = Self.freqBins
        let halfN = Self.halfFFT
        var magnitudes = [Float](repeating: 0, count: frameCount * nFreqs)
        var windowedFrame = [Float](repeating: 0, count: Self.fftSize)
        var realPart = [Float](repeating: 0, count: halfN)
        var imagPart = [Float](repeating: 0, count: halfN)
        let eps = Self.magnitudeEpsilon

        padded.withUnsafeBufferPointer { padBuf in
            window.withUnsafeBufferPointer { winBuf in
                windowedFrame.withUnsafeMutableBufferPointer { frameBuf in
                    realPart.withUnsafeMutableBufferPointer { rBuf in
                        imagPart.withUnsafeMutableBufferPointer { iBuf in
                            guard let padBase = padBuf.baseAddress,
                                  let winBase = winBuf.baseAddress,
                                  let frameBase = frameBuf.baseAddress,
                                  let rBase = rBuf.baseAddress,
                                  let iBase = iBuf.baseAddress else {
                                return
                            }
                            var split = unsafe DSPSplitComplex(realp: rBase, imagp: iBase)
                            for f in 0 ..< frameCount {
                                let start = f * Self.hopLength
                                unsafe vDSP_vmul(padBase.advanced(by: start), 1, winBase, 1, frameBase, 1, vDSP_Length(Self.fftSize))
                                // Pack real samples into even/odd split complex for vDSP_fft_zrip.
                                for k in 0 ..< halfN {
                                    unsafe rBase[k] = frameBase[2 * k]
                                    unsafe iBase[k] = frameBase[2 * k + 1]
                                }
                                unsafe vDSP_fft_zrip(fftSetup, &split, 1, Self.log2FFTSize, FFTDirection(kFFTDirection_Forward))

                                // vDSP_fft_zrip scales forward output by 2x, and packs DC in realp[0], Nyquist in imagp[0].
                                let outBase = f * nFreqs
                                let dc = unsafe rBase[0] * 0.5
                                let nyq = unsafe iBase[0] * 0.5
                                magnitudes[outBase] = sqrt(dc * dc + eps)
                                for k in 1 ..< halfN {
                                    let re = unsafe rBase[k] * 0.5
                                    let im = unsafe iBase[k] * 0.5
                                    magnitudes[outBase + k] = sqrt(re * re + im * im + eps)
                                }
                                magnitudes[outBase + halfN] = sqrt(nyq * nyq + eps)
                            }
                        }
                    }
                }
            }
        }

        // Matrix multiply [frameCount, 513] x [513, 128] -> [frameCount, 128] via vDSP_mmul.
        let nMels = Self.melBinCount
        let totalOut = frameCount * nMels
        var mels = [Float](repeating: 0, count: totalOut)
        magnitudes.withUnsafeBufferPointer { magBuf in
            filterbank.withUnsafeBufferPointer { fbBuf in
                mels.withUnsafeMutableBufferPointer { melBuf in
                    guard let magBase = magBuf.baseAddress,
                          let fbBase = fbBuf.baseAddress,
                          let melBase = melBuf.baseAddress else {
                        return
                    }
                    unsafe vDSP_mmul(
                        magBase, 1,
                        fbBase, 1,
                        melBase, 1,
                        vDSP_Length(frameCount),
                        vDSP_Length(nMels),
                        vDSP_Length(nFreqs)
                    )
                }
            }
        }

        // Natural log with exact 1e-5 floor, failing closed on non-finite spectral overflow.
        let floorVal = Self.logFloor
        for i in 0 ..< totalOut {
            let v = mels[i]
            guard v.isFinite else {
                throw Metal4Error.invalidInput("Qwen speaker mel frontend encountered non-finite spectral magnitude.")
            }
            mels[i] = log(max(v, floorVal))
        }
        return (mels, frameCount)
    }
}
