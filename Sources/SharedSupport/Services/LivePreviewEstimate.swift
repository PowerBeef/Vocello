import Foundation

/// Prompt-derived forecast of a take's audio length. The shared player sizes
/// its live-preview buffer from it and the Studio live cards show it. It lives
/// apart from `AudioPlayerViewModel` so code compiled without the player (the
/// long-form runner under `VocelloCoreTests`) can use it too (PA-19).
struct LivePreviewEstimate: Equatable, Sendable {
    let estimatedAudioDuration: TimeInterval

    init?(text: String) {
        let estimate = Self.estimatedAudioDuration(for: text)
        guard estimate > 0 else { return nil }
        estimatedAudioDuration = estimate
    }

    /// The audio the preview queues before it starts while nothing is known about how fast the
    /// take arrives: `max(minimum, min(maximum, estimate * fraction))`, capped by the estimate.
    /// Once the pace is known, `LivePreviewSupply.startBuffer` replaces it.
    func requiredBufferDuration(
        minimumBufferedDuration: TimeInterval,
        maximumBufferedDuration: TimeInterval = 8,
        fraction: Double = 0.35
    ) -> TimeInterval {
        guard estimatedAudioDuration > 0 else { return 0 }
        let smoothBuffer = max(
            minimumBufferedDuration,
            min(maximumBufferedDuration, estimatedAudioDuration * fraction)
        )
        return min(estimatedAudioDuration, smoothBuffer)
    }

    private static func estimatedAudioDuration(for text: String) -> TimeInterval {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }

        // P08-07: an unspaced Chinese or Japanese run is one "word" and reads
        // far slower than 16 characters per second, so CJK characters are
        // timed apart, per character (per syllable block in Korean), and the
        // rest of the text keeps the word and character rates below.
        let script = CJKScriptCount(text: trimmed)
        let rest = script.textWithoutCJK
        let words = rest
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .count
        let nonWhitespaceCharacters = rest.reduce(into: 0) { count, character in
            if !character.isWhitespace {
                count += 1
            }
        }
        let punctuationPauses = trimmed.reduce(into: 0) { count, character in
            if ".!?;:,\n。！？；：，、".contains(character) {
                count += 1
            }
        }

        let wordsPerSecond = 2.45
        let charactersPerSecond = 16.0
        let wordEstimate = Double(words) / wordsPerSecond
        let characterEstimate = Double(nonWhitespaceCharacters) / charactersPerSecond
        let pauseEstimate = Double(punctuationPauses) * 0.08
        return max(0.8, script.estimatedSeconds + max(wordEstimate, characterEstimate) + pauseEstimate)
    }
}

/// Han, kana and Hangul in a script, with the speaking rates of the committed
/// benchmark takes that `AudioSpeakingRateQC` cites: a median 0.26 s per
/// character in Chinese and 0.22 s in Japanese (Han read among kana counts as
/// Japanese). Korean has no committed take yet and borrows the Japanese rate,
/// as the speaking-rate QC does. The Unicode blocks match that QC's.
private struct CJKScriptCount {
    let han: Int
    let kana: Int
    let hangul: Int
    /// The text with every counted character replaced by a space.
    let textWithoutCJK: String

    init(text: String) {
        let space: Unicode.Scalar = " "
        var han = 0
        var kana = 0
        var hangul = 0
        var rest = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F:
                kana += 1
                rest.append(space)
            case 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF:
                han += 1
                rest.append(space)
            case 0x1100...0x11FF, 0x3130...0x318F, 0xAC00...0xD7AF:
                hangul += 1
                rest.append(space)
            default:
                rest.append(scalar)
            }
        }
        self.han = han
        self.kana = kana
        self.hangul = hangul
        textWithoutCJK = String(rest)
    }

    var estimatedSeconds: TimeInterval {
        let chineseSecondsPerCharacter = 0.26
        let japaneseSecondsPerCharacter = 0.22
        let hanSeconds = kana > 0 ? japaneseSecondsPerCharacter : chineseSecondsPerCharacter
        return Double(han) * hanSeconds + Double(kana + hangul) * japaneseSecondsPerCharacter
    }
}

/// How fast a take's audio is arriving at the player, measured from the take's
/// own chunks (RF-48): audio seconds received per second of wall time since
/// its first chunk. The first chunk's own audio is left out, because the time
/// before it (prompt and prefill) is not part of the steady rate.
struct LivePreviewPace: Equatable, Sendable {
    /// Chunks after the first before the pace is trusted.
    static let minimumChunks = 2
    /// Wall time after the first chunk before the pace is trusted.
    static let minimumSpan: TimeInterval = 0.25
    /// The share of the measured pace a start counts on: generation slows as a
    /// device warms, and an early measurement is the least certain. The share
    /// grows from the first value to the second over `settlingSpan`.
    static let earlyTrust = 0.8
    static let settledTrust = 0.92
    static let settlingSpan: TimeInterval = 8
    /// The share of an earlier take's pace a start counts on.
    static let recalledTrust = 0.85

    /// The pace of the last take of the same mode. It stands in until this
    /// take's own pace is known, so a fast device starts from its second chunk.
    var recalledPace: Double?
    /// All audio received so far, the first chunk included.
    private(set) var receivedSeconds: TimeInterval = 0
    private var longestChunkSeconds: TimeInterval = 0
    private var firstChunkAt: TimeInterval?
    private var latestChunkAt: TimeInterval = 0
    private var audioAfterFirstChunk: TimeInterval = 0
    private var chunksAfterFirst = 0
    private var unmeasurable = false

    /// Records one chunk received from the engine at `now` (monotonic
    /// seconds). A time that runs backwards makes the take unmeasurable.
    mutating func record(chunkAudioSeconds: TimeInterval, at now: TimeInterval) {
        if chunkAudioSeconds.isFinite, chunkAudioSeconds > 0 {
            receivedSeconds += chunkAudioSeconds
            longestChunkSeconds = max(longestChunkSeconds, chunkAudioSeconds)
        }
        guard !unmeasurable else { return }
        guard let firstChunkAt else {
            self.firstChunkAt = now
            latestChunkAt = now
            return
        }
        guard now >= latestChunkAt, now >= firstChunkAt, chunkAudioSeconds >= 0 else {
            unmeasurable = true
            return
        }
        latestChunkAt = now
        audioAfterFirstChunk += chunkAudioSeconds
        chunksAfterFirst += 1
    }

    /// Audio seconds received per wall second since the first chunk; nil
    /// until enough chunks and time have passed to trust it.
    var audioSecondsPerSecond: Double? {
        guard !unmeasurable, firstChunkAt != nil, chunksAfterFirst >= Self.minimumChunks,
              measuredSpan >= Self.minimumSpan else { return nil }
        return audioAfterFirstChunk / measuredSpan
    }

    private var measuredSpan: TimeInterval { latestChunkAt - (firstChunkAt ?? latestChunkAt) }

    /// What the take will still deliver, nil while no pace is known.
    func supply(for estimate: LivePreviewEstimate) -> LivePreviewSupply? {
        let pace: Double
        let trust: Double
        if let measured = audioSecondsPerSecond {
            pace = measured
            let settled = min(1, measuredSpan / Self.settlingSpan)
            trust = Self.earlyTrust + (Self.settledTrust - Self.earlyTrust) * settled
        } else if let recalledPace {
            pace = recalledPace
            trust = Self.recalledTrust
        } else {
            return nil
        }
        return LivePreviewSupply(
            pace: pace,
            trust: trust,
            chunkSeconds: longestChunkSeconds,
            receivedSeconds: receivedSeconds,
            estimatedSeconds: estimate.estimatedAudioDuration
        )
    }
}

/// Whether the audio a preview holds, together with what still arrives, lasts to the end of the
/// take. One rule covers every device: a fast one starts almost at once, and a slow one waits
/// until playback and generation end together, or as long as `longestStartBuffer` allows.
struct LivePreviewSupply: Equatable, Sendable {
    /// No start waits for more audio than this. A long take on a slow device then pauses on the
    /// way, in a pause of the speech where it can, instead of staying silent for most of the take.
    static let longestStartBuffer: TimeInterval = 12
    /// The least audio a start waits for.
    static let shortestStartBuffer: TimeInterval = 0.6
    /// The most audio kept back from the player node while waiting for a pause of the speech.
    static let longestHold: TimeInterval = 4
    /// With less than this left in the middle of a phrase, a late chunk is not waited for any
    /// longer. The playhead that looks at it ticks three times a second.
    static let latestRelease: TimeInterval = 1
    /// A take of a slow device is taken to run on by this share of what has arrived, because one
    /// that outlasts its forecast would otherwise look finished with every chunk.
    static let forecastSlack = 0.12

    let pace: Double
    private let trustedPace: Double
    private let chunkSeconds: TimeInterval
    /// Audio still to come.
    private let remainingSeconds: TimeInterval

    init?(
        pace: Double,
        trust: Double,
        chunkSeconds: TimeInterval,
        receivedSeconds: TimeInterval,
        estimatedSeconds: TimeInterval
    ) {
        let trustedPace = pace * trust
        guard trustedPace.isFinite, trustedPace > 0 else { return nil }
        self.pace = pace
        self.trustedPace = trustedPace
        self.chunkSeconds = chunkSeconds
        remainingSeconds = max(
            estimatedSeconds - receivedSeconds,
            trustedPace < 1 ? receivedSeconds * Self.forecastSlack : 0
        )
    }

    /// The audio to queue before the preview starts, or resumes after `underruns` pauses: what
    /// playback will gain on generation, and a cushion for chunks that come late. The cushion
    /// grows with each pause the take has had.
    func startBuffer(underruns: Int = 0) -> TimeInterval {
        let cushion = max(Self.shortestStartBuffer, 0.1 + 1.5 * chunkSeconds / trustedPace)
        let growth = min(1 + 0.5 * Double(max(underruns, 0)), 3)
        return min(Self.longestStartBuffer, shortfall(at: trustedPace) + cushion * growth)
    }

    /// Whether `queuedSeconds` of audio last to the end of the take at the measured pace.
    func lasts(queuedSeconds: TimeInterval) -> Bool {
        queuedSeconds >= shortfall(at: pace) + chunkSeconds / pace
    }

    /// With less than this left to play, the node could run dry before a later chunk is looked at.
    var leadSeconds: TimeInterval { 1.5 * chunkSeconds / pace + chunkSeconds + 0.2 }

    private func shortfall(at pace: Double) -> TimeInterval {
        max(0, remainingSeconds * (1 / pace - 1))
    }
}

/// Finds the pauses of the speech in streamed audio, where a preview that has to wait can stop
/// without cutting a word. A pause may begin in one chunk and end in a later one.
struct LivePreviewPauseFinder: Equatable, Sendable {
    static let windowSeconds = 0.02
    /// 120 ms of quiet make a pause.
    static let windowsPerPause = 6
    /// -42 dBFS, as the mean square of 16-bit samples.
    private static let quietMeanSquare = 67_749.0

    private var quietWindows = 0

    /// The frame of this chunk that lies in its latest pause, nil without one. Every chunk of a
    /// take has to pass through here in order.
    mutating func lastPause<Samples: RandomAccessCollection>(
        in samples: Samples, sampleRate: Int
    ) -> Int? where Samples.Element == Int16, Samples.Index == Int {
        let window = Int(Double(sampleRate) * Self.windowSeconds)
        guard window >= 4 else { return nil }
        var pause: Int?
        var start = 0
        while start + window <= samples.count {
            var sum = 0.0
            var measured = 0.0
            for offset in stride(from: start, to: start + window, by: 4) {
                let sample = Double(samples[samples.startIndex + offset])
                sum += sample * sample
                measured += 1
            }
            quietWindows = sum < Self.quietMeanSquare * measured ? quietWindows + 1 : 0
            if quietWindows >= Self.windowsPerPause {
                // The middle of the shortest pause, so that both sides keep some quiet.
                pause = max(0, start + window - window * Self.windowsPerPause / 2)
            }
            start += window
        }
        return pause
    }
}
