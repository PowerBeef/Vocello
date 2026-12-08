import AVFoundation
import CryptoKit
import Foundation
import NaturalLanguage
import QwenVoiceCore
import Speech
import Synchronization

/// Best-effort **on-device** transcription + language detection of a finished reference WAV, used
/// to pre-fill the editable transcript and propose separate reference-language metadata when
/// enrolling a recorded voice. It never selects the language of a future Clone output.
///
/// Enrollment remains best-effort, with one finalized pass per locale. Benchmark output verification uses
/// `verificationEvidence` instead: it pins one locale and requires three independent recognition
/// passes over the same immutable file, stopping early once consensus is impossible.
enum VoiceClipTranscriber {
    /// Why automatic transcription may currently be unavailable — drives the
    /// permission captions in the enrollment/clone UI instead of failing
    /// silently.
    enum TranscriptionAvailability: Equatable {
        case available
        case notDetermined
        case denied
        case siriDisabled
    }

    enum AuthorizationState: String, Codable, Sendable, Equatable {
        case authorized
        case notDetermined
        case denied
        case restricted
        case siriDisabled
        case timedOut
        case unknown
    }

    enum RecognitionFinalStatus: String, Codable, Sendable, Equatable {
        case finalResult
        case emptyTranscript
        case recognitionError
        case recognizerUnavailable
        case onDeviceRecognitionUnsupported
        case timedOut
    }

    enum VerificationConsensusStatus: String, Codable, Sendable, Equatable {
        case consistent
        case inconsistent
        case incomplete
        case unavailable
        case failed
    }

    struct RecognitionPass: Codable, Sendable, Equatable {
        var passIndex: Int
        var localeIdentifier: String
        var authorizationStatus: AuthorizationState
        var recognizerAvailable: Bool
        var supportsOnDeviceRecognition: Bool
        var finalResultStatus: RecognitionFinalStatus
        var recognitionDurationSeconds: Double
        var transcript: String?
        var segmentCount: Int
        var segmentStartSeconds: Double?
        var segmentEndSeconds: Double?
        var timingCoverageSeconds: Double?
        var averageConfidence: Double?
        var minimumConfidence: Double?
        var errorDomain: String?
        var errorCode: Int?
    }

    enum EnrollmentOutcome: String, Codable, Sendable, Equatable {
        case success
        case permissionDenied
        case authorizationTimedOut
        case noCandidateLocales
        case recognizerUnavailable
        case onDeviceRecognitionUnsupported
        case recognitionTimedOut
        case recognitionFailed
        case emptyResult
        case lowConfidence
    }

    /// Privacy-safe enrollment evidence. It deliberately retains no
    /// transcript text, local path, or raw framework error. The accompanying
    /// in-memory `EnrollmentResult` carries text only to the review UI.
    struct EnrollmentLocaleAttempt: Codable, Sendable, Equatable {
        var order: Int
        var localeIdentifier: String
        var language: String
        var recognizerAvailable: Bool
        var supportsOnDeviceRecognition: Bool
        var status: RecognitionFinalStatus
        var transcriptDigest: String?
        var transcriptCharacters: Int
        var languageScore: Double?
        var averageConfidence: Double?
    }

    struct EnrollmentEvidence: Codable, Sendable, Equatable {
        static let currentSchemaVersion = 1
        /// v3: enrollment passes ask the recognizer for punctuation (G-15, RF-52).
        static let currentAlgorithmVersion = "apple-speech-enrollment-v3"

        var schemaVersion: Int
        var algorithmVersion: String
        var authorizationStatus: AuthorizationState
        var outcome: EnrollmentOutcome
        var attempts: [EnrollmentLocaleAttempt]
        var bestLanguage: String?
        var bestLanguageScore: Double?
        var bestTranscriptConfidence: Double?
    }

    /// The review policy owns the type, so the policy compiles without Speech.
    typealias TranscriptCoverage = ReferenceTranscriptionReviewState.TranscriptCoverage

    /// Where a clip is audible, in seconds from its start.
    struct AudibleSpan: Sendable, Equatable {
        var startSeconds: Double
        var endSeconds: Double
    }

    struct EnrollmentResult: Sendable, Equatable {
        var text: String?
        var language: Qwen3SupportedLanguage
        var evidence: EnrollmentEvidence
        /// How much of the clip the transcript spans; `unknown` when there is no text.
        var coverage: TranscriptCoverage
    }

    struct VerificationEvidence: Codable, Sendable, Equatable {
        static let currentSchemaVersion = 2
        static let currentAlgorithmVersion = "apple-speech-file-consensus-v2"
        static let requiredPassCount = 3

        var schemaVersion: Int
        var algorithmVersion: String
        var expectedLanguage: String
        var selectedLocaleIdentifier: String?
        var authorizationStatus: AuthorizationState
        var recognizerAvailable: Bool
        var supportsOnDeviceRecognition: Bool
        var requiredPassCount: Int
        var recognitionDurationSeconds: Double
        var repetitions: [RecognitionPass]
        var evidenceConsistency: Bool
        var consensusStatus: VerificationConsensusStatus
        var transcript: String?
    }

    struct EditMetrics: Codable, Sendable, Equatable {
        var referenceCount: Int
        var hypothesisCount: Int
        var substitutions: Int
        var insertions: Int
        var deletions: Int
        var errorRate: Double
        /// The longest run of consecutive reference tokens the alignment deletes (a match,
        /// substitution or insertion ends a run), on the same tie-broken path as the counts.
        /// Warn-only evidence of a skipped phrase that stays under the edit-rate gate; the
        /// Python mirror is `scripts/lib/language_metrics.py`. Optional so earlier encodings
        /// decode.
        var longestDeletionRun: Int?

        var editDistance: Int { substitutions + insertions + deletions }
    }

    /// WER v2 (audit #43): the word edit distance that does not charge a recognizer's
    /// word-boundary choice ("vor Mittag" heard as "Vormittag"). The Python mirror is
    /// `segmentation_aware_metrics` in `scripts/lib/language_metrics.py`.
    struct SegmentationAwareMetrics: Codable, Sendable, Equatable {
        var referenceCount: Int
        var editDistance: Int
        /// Plain word edits the segmentation-aware alignment no longer charges.
        var wordBoundaryOnlyEdits: Int
        var errorRate: Double
    }

    /// The longest run of tokens on either side of one merge or split that WER v2 credits.
    /// Mirrors `WORD_BOUNDARY_SPAN_LIMIT` in `scripts/lib/language_metrics.py`.
    static let wordBoundarySpanLimit = 4

    struct LocaleCapability: Sendable, Equatable {
        var identifier: String
        var language: Qwen3SupportedLanguage
        var isAvailable: Bool
        var supportsOnDeviceRecognition: Bool
    }

    struct LiveRecognizerObservation: Sendable, Equatable {
        var requestedIdentifier: String
        var recognizerIdentifier: String?
        var language: Qwen3SupportedLanguage
        var isAvailable: Bool
        var supportsOnDeviceRecognition: Bool
    }

    private struct CandidateLocale: Sendable, Equatable {
        var locale: Locale
        var language: Qwen3SupportedLanguage
        var isAvailable: Bool
        var supportsOnDeviceRecognition: Bool
    }

    private struct EditCell {
        var substitutions: Int
        var insertions: Int
        var deletions: Int
        /// Consecutive deletions ending at this cell along its chosen path.
        var deletionRun = 0
        var longestDeletionRun = 0
        var distance: Int { substitutions + insertions + deletions }
    }

    /// Cheap, prompt-free availability check for UI captions. (The expensive
    /// on-device-locale enumeration is NOT included — a missing model already
    /// degrades gracefully to "no transcript".)
    static func availability() -> TranscriptionAvailability {
        switch authorizationState() {
        case .authorized:
            return .available
        case .notDetermined:
            return .notDetermined
        case .siriDisabled:
            return .siriDisabled
        case .denied, .restricted, .timedOut, .unknown:
            return .denied
        }
    }

    #if os(macOS)
    /// On macOS, SFSpeechRecognizer authorization is auto-DENIED while Siri is
    /// off — an OS gate, no prompt is ever shown. Readable directly because the
    /// app is not sandboxed; defaults to true when unreadable so we never show
    /// a false warning.
    private static var isSiriEnabled: Bool {
        guard let value = UserDefaults(suiteName: "com.apple.assistant.support")?
            .object(forKey: "Assistant Enabled") as? NSNumber else { return true }
        return value.boolValue
    }
    #endif

    private static let confidentLanguageScore = 0.5
    static let outputVerificationLanguagePassScore = 0.5
    static let outputVerificationDefaultMaxWordErrorRate = 0.15
    /// A file-level recognition pass is not whole-file evidence when Speech returns only a late
    /// utterance (or stops materially before the WAV ends). Keep the allowance large enough for a
    /// natural opening/closing pause, while rejecting the retained 8-second omission in a 16-second
    /// clip. The absolute cap prevents long-form clips from gaining an unbounded blind edge.
    private static let outputVerificationMinimumEdgeAllowanceSeconds = 1.0
    private static let outputVerificationMaximumEdgeAllowanceSeconds = 2.5
    private static let outputVerificationEdgeAllowanceFraction = 0.15
    private static let earlyExitScore = 0.85
    private static let minimumUsableScore = 0.2
    /// Provisional enrollment-selection bounds, not measured ASR accuracy.
    /// Language gates plausible output; acoustic confidence ranks locales.
    private static let earlyExitConfidence = 0.8
    private static let minimumUsableConfidence = 0.3
    private static let authorizationTimeout: Duration = .seconds(30)
    private static let recognitionPassTimeout: Duration = .seconds(45)

    private static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8))
            .map { unsafe String(format: "%02x", $0) }
            .joined()
    }

    /// Produces the privacy-safe enrollment metadata persisted beside a prepared voice.
    /// The evidence digest uses sorted JSON keys so identical typed evidence has one stable
    /// identity on macOS and iOS. The evidence itself remains transient and never stores the
    /// transcript, source path, or raw framework error. `generatedSourceMode` records the
    /// Studio mode of a generated clip saved as a voice (the iOS export provenance).
    static func preparedVoiceEnrollmentMetadata(
        referenceLanguage: Qwen3SupportedLanguage,
        reviewState: ReferenceTranscriptionReviewState,
        evidence: EnrollmentEvidence?,
        generatedSourceMode: String? = nil
    ) throws -> PreparedVoiceEnrollmentMetadata {
        let evidenceDigest: String?
        if let evidence {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(evidence)
            evidenceDigest = SHA256.hash(data: data)
                .map { unsafe String(format: "%02x", $0) }
                .joined()
        } else {
            evidenceDigest = nil
        }

        return PreparedVoiceEnrollmentMetadata(
            referenceLanguage: referenceLanguage,
            transcriptSource: reviewState.preparedVoiceTranscriptSource,
            automaticTranscriptionOutcome: evidence?.outcome.rawValue,
            transcriptionEvidenceDigest: evidenceDigest,
            generatedSourceMode: generatedSourceMode
        )
    }

    /// File paths are not identities: a recording can be replaced in place while
    /// recognition awaits permission or another locale. Hash off the UI actor and
    /// reject a result unless it describes the same bytes at completion.
    @concurrent
    static func audioContentIdentity(url: URL) async throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation()
            digest.update(data: data)
        }
        return digest.finalize().map { unsafe String(format: "%02x", $0) }.joined()
    }

    @concurrent
    static func stableEnrollmentResult(
        url: URL,
        recognize: @Sendable @concurrent (URL) async -> EnrollmentResult = { @concurrent in await VoiceClipTranscriber.enrollmentResult(url: $0) }
    ) async -> EnrollmentResult? {
        guard let before = try? await audioContentIdentity(url: url), !Task.isCancelled else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VocelloReference-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let snapshot = directory.appendingPathComponent("reference").appendingPathExtension(url.pathExtension)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: snapshot)
        } catch { return nil }
        // Recognition sees an immutable private copy. Even A -> B -> A at the
        // original path cannot make B's words arrive attached to A's identity.
        guard let copied = try? await audioContentIdentity(url: snapshot), copied == before,
              !Task.isCancelled else { return nil }
        let result = await recognize(snapshot)
        guard !Task.isCancelled, let after = try? await audioContentIdentity(url: url),
              before == after else { return nil }
        return result
    }

    @concurrent static func transcribe(url: URL) async -> (text: String, language: Qwen3SupportedLanguage)? {
        let result = await enrollmentResult(url: url)
        guard let text = result.text else { return nil }
        return (text, result.language)
    }

    @concurrent static func enrollmentResult(url: URL) async -> EnrollmentResult {
        let authorization = await requestAuthorizationState()
        guard authorization == .authorized else {
            return EnrollmentResult(
                text: nil,
                language: .auto,
                evidence: EnrollmentEvidence(
                    schemaVersion: EnrollmentEvidence.currentSchemaVersion,
                    algorithmVersion: EnrollmentEvidence.currentAlgorithmVersion,
                    authorizationStatus: authorization,
                    outcome: authorization == .timedOut ? .authorizationTimedOut : .permissionDenied,
                    attempts: [],
                    bestLanguage: nil,
                    bestLanguageScore: nil,
                    bestTranscriptConfidence: nil
                ),
                coverage: .unknown
            )
        }

        let candidates = candidateLocales()
        guard !candidates.isEmpty else {
            return EnrollmentResult(
                text: nil,
                language: .auto,
                evidence: EnrollmentEvidence(
                    schemaVersion: EnrollmentEvidence.currentSchemaVersion,
                    algorithmVersion: EnrollmentEvidence.currentAlgorithmVersion,
                    authorizationStatus: authorization,
                    outcome: .noCandidateLocales,
                    attempts: [],
                    bestLanguage: nil,
                    bestLanguageScore: nil,
                    bestTranscriptConfidence: nil
                ),
                coverage: .unknown
            )
        }

        let localeCandidates = candidates.map {
            EnrollmentLocaleCandidate(localeIdentifier: $0.locale.identifier, language: $0.language)
        }
        let audible = audibleSpan(url: url)
        return await enrollmentResult(
            candidates: localeCandidates,
            authorization: authorization,
            coverage: { pass in
                transcriptCoverage(
                    segmentStartSeconds: pass.segmentStartSeconds,
                    segmentEndSeconds: pass.segmentEndSeconds,
                    audibleSpan: audible
                )
            },
            recognize: { @concurrent index in
                await recognizeDetailed(
                    url: url,
                    candidate: candidates[index],
                    authorizationStatus: authorization,
                    passIndex: index + 1,
                    purpose: .enrollment
                )
            }
        )
    }

    struct EnrollmentLocaleCandidate: Sendable, Equatable {
        var localeIdentifier: String
        var language: Qwen3SupportedLanguage
    }

    /// How one finished pass weighs in the enrollment locale choice.
    struct EnrollmentPassScore: Sendable, Equatable {
        /// Probability that the pass's own text is in its recognizer's language.
        var languageScore: Double
        /// The recognizer's mean segment confidence; nil when it reported none.
        var confidence: Double?
    }

    /// Enrollment locale selection v2 (U27). A recognizer for locale L writes
    /// L, so the language of its own output mostly confirms L, not the audio:
    /// an en-US pass over French audio can read as fluent English. The
    /// language score is therefore only a gate (text that does not even look
    /// like its recognizer's language is noise); passes are compared by the
    /// recognizer's reported confidence; a reported-confidence pass stops the
    /// search only when both scores clear their provisional bounds.
    /// Without a reported confidence a pass ranks by its language score and
    /// may stop the search on it, as before.
    static func enrollmentPassRanksAbove(_ lhs: EnrollmentPassScore, _ rhs: EnrollmentPassScore) -> Bool {
        let lhsConfidence = lhs.confidence ?? 0
        let rhsConfidence = rhs.confidence ?? 0
        if lhsConfidence != rhsConfidence { return lhsConfidence > rhsConfidence }
        return lhs.languageScore > rhs.languageScore
    }

    static func enrollmentPassEndsSearch(_ pass: EnrollmentPassScore) -> Bool {
        guard pass.languageScore >= earlyExitScore else { return false }
        guard let confidence = pass.confidence else { return true }
        return confidence >= earlyExitConfidence
    }

    /// The winner is used only when its text passes the language gate and its
    /// reported confidence clears the floor.
    static func enrollmentPassIsUsable(_ pass: EnrollmentPassScore) -> Bool {
        guard pass.languageScore >= minimumUsableScore else { return false }
        guard let confidence = pass.confidence else { return true }
        return confidence >= minimumUsableConfidence
    }

    /// Absence keeps the historical best-effort fallback; reported zero is
    /// genuine zero confidence and must fail the floor rather than bypass it.
    /// Malformed reported values also fail closed instead of becoming absent.
    static func reportedConfidence(_ averageConfidence: Double?) -> Double? {
        guard let averageConfidence else { return nil }
        guard averageConfidence.isFinite, (0 ... 1).contains(averageConfidence) else { return 0 }
        return averageConfidence
    }

    /// The selection over injected recognition passes (`recognize` returns the
    /// pass for candidate `index`), so it is tested without Speech.
    @concurrent static func enrollmentResult(
        candidates: [EnrollmentLocaleCandidate],
        authorization: AuthorizationState,
        scoreLanguage: @Sendable (String, Qwen3SupportedLanguage) -> Double = {
            languageMatchScore(text: $0, expected: $1)
        },
        coverage: @Sendable (RecognitionPass) -> TranscriptCoverage,
        recognize: @Sendable @concurrent (Int) async -> RecognitionPass
    ) async -> EnrollmentResult {
        var attempts: [EnrollmentLocaleAttempt] = []
        var best: (text: String, language: Qwen3SupportedLanguage, score: EnrollmentPassScore)?
        // The coverage of whichever pass is `best`, judged when it becomes best.
        var bestCoverage = TranscriptCoverage.unknown
        for (offset, candidate) in candidates.enumerated() {
            if Task.isCancelled { break }
            let pass = await recognize(offset)
            if Task.isCancelled { break }
            let trimmed = pass.transcript?.trimmingCharacters(in: .whitespacesAndNewlines)
            let text = trimmed?.isEmpty == false ? trimmed : nil
            let languageScore = text.map { scoreLanguage($0, candidate.language) }
            let confidence = reportedConfidence(pass.averageConfidence)
            attempts.append(EnrollmentLocaleAttempt(
                order: offset + 1,
                localeIdentifier: candidate.localeIdentifier,
                language: candidate.language.rawValue,
                recognizerAvailable: pass.recognizerAvailable,
                supportsOnDeviceRecognition: pass.supportsOnDeviceRecognition,
                status: pass.finalResultStatus,
                transcriptDigest: text.map(Self.sha256),
                transcriptCharacters: text?.count ?? 0,
                languageScore: languageScore,
                averageConfidence: confidence
            ))
            guard pass.finalResultStatus == .finalResult, let text, let languageScore else { continue }
            let score = EnrollmentPassScore(
                languageScore: languageScore,
                confidence: confidence
            )
            // A pass that fails the language gate never displaces one that
            // passes it; among gated passes the recognizer's confidence wins.
            let gated = score.languageScore >= minimumUsableScore
            let becomesBest: Bool
            if let current = best {
                let currentGated = current.score.languageScore >= minimumUsableScore
                if gated != currentGated {
                    becomesBest = gated
                } else {
                    becomesBest = enrollmentPassRanksAbove(score, current.score)
                }
            } else {
                becomesBest = true
            }
            if becomesBest {
                best = (text, candidate.language, score)
                bestCoverage = coverage(pass)
            }
            if gated, enrollmentPassEndsSearch(score) { break }
        }

        let outcome: EnrollmentOutcome
        if Task.isCancelled {
            outcome = .recognitionFailed
        } else if let best, !enrollmentPassIsUsable(best.score) {
            outcome = .lowConfidence
        } else if best != nil {
            outcome = .success
        } else {
            outcome = enrollmentFailureOutcome(attempts)
        }
        let accepted = outcome == .success ? best : nil
        let language = accepted.map {
            $0.score.languageScore >= confidentLanguageScore ? $0.language : .auto
        } ?? .auto
        return EnrollmentResult(
            text: accepted?.text,
            language: language,
            evidence: EnrollmentEvidence(
                schemaVersion: EnrollmentEvidence.currentSchemaVersion,
                algorithmVersion: EnrollmentEvidence.currentAlgorithmVersion,
                authorizationStatus: authorization,
                outcome: outcome,
                attempts: attempts,
                bestLanguage: best?.language.rawValue,
                bestLanguageScore: best?.score.languageScore,
                bestTranscriptConfidence: best?.score.confidence
            ),
            coverage: accepted == nil ? .unknown : bestCoverage
        )
    }

    /// G-01. The recognized words must reach both ends of the audible clip,
    /// within the allowance the output verifier uses for a take's edges (15%
    /// of the audible length, between 1 and 2.5 seconds). The clip's audible
    /// span is the measure, not the file's length, so leading or trailing
    /// silence is never mistaken for speech the recognizer missed. Interior
    /// speech is not checked.
    static func transcriptCoverage(
        segmentStartSeconds: Double?,
        segmentEndSeconds: Double?,
        audibleSpan: AudibleSpan?
    ) -> TranscriptCoverage {
        guard let audibleSpan, let start = segmentStartSeconds, let end = segmentEndSeconds,
              start.isFinite, end.isFinite,
              audibleSpan.startSeconds.isFinite, audibleSpan.endSeconds.isFinite,
              audibleSpan.endSeconds > audibleSpan.startSeconds else {
            return .unknown
        }
        let audibleSeconds = audibleSpan.endSeconds - audibleSpan.startSeconds
        let allowance = min(
            outputVerificationMaximumEdgeAllowanceSeconds,
            max(outputVerificationMinimumEdgeAllowanceSeconds, audibleSeconds * outputVerificationEdgeAllowanceFraction)
        )
        let reachesStart = start <= audibleSpan.startSeconds + allowance
        let reachesEnd = end >= audibleSpan.endSeconds - allowance
        return reachesStart && reachesEnd ? .whole : .partial
    }

    /// The span from the first to the last 20 ms window within 30 dB of the
    /// clip's loudest window. Room noise under that floor does not extend it.
    static func audibleSpan(url: URL) -> AudibleSpan? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let sampleRate = format.sampleRate
        let channels = Int(format.channelCount)
        guard sampleRate > 0, channels > 0, file.length > 0 else { return nil }
        let window = max(1, Int(sampleRate * 0.02))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(window * 256)) else {
            return nil
        }
        var energies: [Double] = []
        energies.reserveCapacity(Int(file.length) / window + 1)
        var windowSum = 0.0
        var windowFrames = 0
        while file.framePosition < file.length {
            do { try file.read(into: buffer) } catch { return nil }
            let frames = Int(buffer.frameLength)
            guard frames > 0 else { break }
            guard let channelData = unsafe buffer.floatChannelData else { return nil }
            for frame in 0..<frames {
                var sum = 0.0
                for channel in 0..<channels {
                    let value = Double(unsafe channelData[channel][frame])
                    sum += value * value
                }
                windowSum += sum / Double(channels)
                windowFrames += 1
                if windowFrames == window {
                    energies.append(windowSum / Double(window))
                    windowSum = 0
                    windowFrames = 0
                }
            }
        }
        if windowFrames > 0 { energies.append(windowSum / Double(windowFrames)) }
        return audibleSpan(windowEnergies: energies, windowSeconds: Double(window) / sampleRate,
                           clipSeconds: Double(file.length) / sampleRate)
    }

    /// The span over per-window mean-square energies; separate so it is tested without a file.
    static func audibleSpan(windowEnergies: [Double], windowSeconds: Double, clipSeconds: Double) -> AudibleSpan? {
        guard let peak = windowEnergies.max(), peak > 0, windowSeconds > 0 else { return nil }
        let floor = peak / 1_000  // 30 dB under the loudest window
        guard let first = windowEnergies.firstIndex(where: { $0 >= floor }),
              let last = windowEnergies.lastIndex(where: { $0 >= floor }) else { return nil }
        return AudibleSpan(
            startSeconds: Double(first) * windowSeconds,
            endSeconds: min(Double(last + 1) * windowSeconds, clipSeconds)
        )
    }

    static func enrollmentFailureOutcome(
        _ attempts: [EnrollmentLocaleAttempt]
    ) -> EnrollmentOutcome {
        let statuses = Set(attempts.map(\.status))
        if statuses.contains(.timedOut) { return .recognitionTimedOut }
        if statuses.contains(.recognitionError) { return .recognitionFailed }
        if statuses.contains(.emptyTranscript) { return .emptyResult }
        if statuses.contains(.onDeviceRecognitionUnsupported) {
            return .onDeviceRecognitionUnsupported
        }
        return .recognizerUnavailable
    }

    /// Captures deterministic, bounded ASR evidence for output verification. One locale is selected
    /// once, then the exact same URL and locale are used for up to three sequential passes. Success
    /// requires all three; a terminal failure or disagreement stops immediately.
    @concurrent static func verificationEvidence(
        url: URL,
        expectedLanguage: Qwen3SupportedLanguage
    ) async -> VerificationEvidence {
        let candidates = candidateLocales().filter { $0.language == expectedLanguage }
        let selected = candidates.first
        let authorization = await requestAuthorizationState()
        let recognizerAvailable = selected?.isAvailable ?? false
        let supportsOnDeviceRecognition = selected?.supportsOnDeviceRecognition ?? false

        guard expectedLanguage != .auto,
              let selected,
              authorization == .authorized,
              recognizerAvailable,
              supportsOnDeviceRecognition else {
            let status: VerificationConsensusStatus = authorization == .authorized
                ? .unavailable
                : .failed
            return VerificationEvidence(
                schemaVersion: VerificationEvidence.currentSchemaVersion,
                algorithmVersion: VerificationEvidence.currentAlgorithmVersion,
                expectedLanguage: expectedLanguage.rawValue,
                selectedLocaleIdentifier: selected?.locale.identifier,
                authorizationStatus: authorization,
                recognizerAvailable: recognizerAvailable,
                supportsOnDeviceRecognition: supportsOnDeviceRecognition,
                requiredPassCount: VerificationEvidence.requiredPassCount,
                recognitionDurationSeconds: 0,
                repetitions: [],
                evidenceConsistency: false,
                consensusStatus: status,
                transcript: nil
            )
        }

        var repetitions: [RecognitionPass] = []
        repetitions.reserveCapacity(VerificationEvidence.requiredPassCount)
        for passIndex in 1 ... VerificationEvidence.requiredPassCount {
            if Task.isCancelled { break }
            let pass = await recognizeDetailed(
                url: url,
                candidate: selected,
                authorizationStatus: authorization,
                passIndex: passIndex,
                purpose: .verification
            )
            if Task.isCancelled { break }
            repetitions.append(pass)
            guard shouldContinueVerification(after: repetitions) else { break }
        }

        let consensus = consensus(for: repetitions, requiredPassCount: VerificationEvidence.requiredPassCount)
        return VerificationEvidence(
            schemaVersion: VerificationEvidence.currentSchemaVersion,
            algorithmVersion: VerificationEvidence.currentAlgorithmVersion,
            expectedLanguage: expectedLanguage.rawValue,
            selectedLocaleIdentifier: selected.locale.identifier,
            authorizationStatus: authorization,
            recognizerAvailable: recognizerAvailable,
            supportsOnDeviceRecognition: supportsOnDeviceRecognition,
            requiredPassCount: VerificationEvidence.requiredPassCount,
            recognitionDurationSeconds: repetitions.reduce(0) { $0 + $1.recognitionDurationSeconds },
            repetitions: repetitions,
            evidenceConsistency: consensus.status == .consistent,
            consensusStatus: consensus.status,
            transcript: consensus.transcript
        )
    }

    static func consensus(
        for passes: [RecognitionPass],
        requiredPassCount: Int = VerificationEvidence.requiredPassCount
    ) -> (status: VerificationConsensusStatus, transcript: String?) {
        guard passes.allSatisfy({ $0.finalResultStatus == .finalResult }) else {
            return (.failed, nil)
        }
        let transcripts = passes.compactMap(\.transcript)
        guard transcripts.count == passes.count, let first = transcripts.first else {
            return (.failed, nil)
        }
        guard transcripts.dropFirst().allSatisfy({ $0 == first }) else {
            return (.inconsistent, nil)
        }
        guard passes.count == requiredPassCount else { return (.incomplete, nil) }
        return (.consistent, first)
    }

    /// Stops deterministic repetition as soon as exact consensus has become impossible. A failed
    /// terminal pass or a transcript disagreement can never be repaired by a later pass.
    static func shouldContinueVerification(
        after passes: [RecognitionPass],
        requiredPassCount: Int = VerificationEvidence.requiredPassCount
    ) -> Bool {
        guard !passes.isEmpty else { return requiredPassCount > 0 }
        guard passes.count < requiredPassCount else { return false }
        guard passes.allSatisfy({ $0.finalResultStatus == .finalResult }) else { return false }
        let transcripts = passes.compactMap(\.transcript)
        guard transcripts.count == passes.count, let first = transcripts.first else { return false }
        return transcripts.dropFirst().allSatisfy { $0 == first }
    }

    /// Fail-closed structural validation for a claimed successful consensus. This does not consult
    /// live Speech state, so retained evidence can be revalidated deterministically offline.
    static func isValidConsistentEvidence(
        _ evidence: VerificationEvidence,
        expectedLanguage: Qwen3SupportedLanguage
    ) -> Bool {
        guard expectedLanguage != .auto,
              evidence.schemaVersion == VerificationEvidence.currentSchemaVersion,
              evidence.algorithmVersion == VerificationEvidence.currentAlgorithmVersion,
              evidence.expectedLanguage == expectedLanguage.rawValue,
              evidence.authorizationStatus == .authorized,
              evidence.recognizerAvailable,
              evidence.supportsOnDeviceRecognition,
              evidence.requiredPassCount == VerificationEvidence.requiredPassCount,
              evidence.repetitions.count == VerificationEvidence.requiredPassCount,
              evidence.repetitions.map(\.passIndex) == Array(1 ... VerificationEvidence.requiredPassCount),
              evidence.evidenceConsistency,
              evidence.consensusStatus == .consistent,
              let selectedLocale = evidence.selectedLocaleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selectedLocale.isEmpty,
              selectedLocale.lowercased() != "auto",
              evidence.selectedLocaleIdentifier == selectedLocale,
              localeMatchesExpectedLanguage(
                  identifier: selectedLocale,
                  expected: expectedLanguage
              ),
              let transcript = evidence.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
              !transcript.isEmpty,
              evidence.transcript == transcript,
              isPositiveFinite(evidence.recognitionDurationSeconds) else {
            return false
        }

        let passDuration = evidence.repetitions.reduce(0) { $0 + $1.recognitionDurationSeconds }
        guard approximatelyEqual(passDuration, evidence.recognitionDurationSeconds) else {
            return false
        }

        for pass in evidence.repetitions {
            guard pass.localeIdentifier == selectedLocale,
                  pass.authorizationStatus == .authorized,
                  pass.recognizerAvailable,
                  pass.supportsOnDeviceRecognition,
                  pass.finalResultStatus == .finalResult,
                  pass.transcript == transcript,
                  isPositiveFinite(pass.recognitionDurationSeconds),
                  pass.segmentCount > 0,
                  let segmentStart = pass.segmentStartSeconds,
                  segmentStart.isFinite,
                  segmentStart >= 0,
                  let segmentEnd = pass.segmentEndSeconds,
                  segmentEnd.isFinite,
                  segmentEnd > segmentStart,
                  let coverage = pass.timingCoverageSeconds,
                  isPositiveFinite(coverage),
                  approximatelyEqual(coverage, segmentEnd - segmentStart),
                  let averageConfidence = pass.averageConfidence,
                  averageConfidence.isFinite,
                  (0 ... 1).contains(averageConfidence),
                  let minimumConfidence = pass.minimumConfidence,
                  minimumConfidence.isFinite,
                  (0 ... 1).contains(minimumConfidence),
                  minimumConfidence <= averageConfidence,
                  pass.errorDomain == nil,
                  pass.errorCode == nil else {
                return false
            }
        }

        let recomputed = consensus(
            for: evidence.repetitions,
            requiredPassCount: evidence.requiredPassCount
        )
        return recomputed.status == .consistent && recomputed.transcript == transcript
    }

    /// Checks first/last recognized timestamps against the WAV edges. This does
    /// NOT establish coverage of interior speech or prove language/intelligibility;
    /// consensus, WER/CER, and PCM/cadence checks remain independent requirements.
    static func hasAudioEdgeCoverage(
        _ evidence: VerificationEvidence,
        sourceAudioDurationSeconds: Double
    ) -> Bool {
        guard sourceAudioDurationSeconds.isFinite,
              sourceAudioDurationSeconds > 0,
              evidence.repetitions.count == evidence.requiredPassCount else {
            return false
        }

        let proportionalAllowance = sourceAudioDurationSeconds
            * outputVerificationEdgeAllowanceFraction
        let edgeAllowance = min(
            outputVerificationMaximumEdgeAllowanceSeconds,
            max(outputVerificationMinimumEdgeAllowanceSeconds, proportionalAllowance)
        )
        let latestRequiredEnd = max(0, sourceAudioDurationSeconds - edgeAllowance)
        let latestPermittedEnd = sourceAudioDurationSeconds + 0.25

        return evidence.repetitions.allSatisfy { pass in
            guard let start = pass.segmentStartSeconds,
                  let end = pass.segmentEndSeconds,
                  start.isFinite,
                  end.isFinite else {
                return false
            }
            return start <= edgeAllowance
                && end >= latestRequiredEnd
                && end <= latestPermittedEnd
        }
    }

    /// NaturalLanguage probability mass that the text is in `expected` (handles script/region
    /// variants like zh-Hans/zh-Hant, pt-BR/pt-PT by collapsing to the base language code).
    static func languageMatchScore(text: String, expected: Qwen3SupportedLanguage) -> Double {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        let hypotheses = recognizer.languageHypotheses(withMaximum: 5).map {
            (languageIdentifier: $0.key.rawValue, probability: $0.value)
        }
        return boundedLanguageMatchScore(hypotheses: hypotheses, expected: expected)
    }

    /// Aggregates region/script variants into one base-language probability while preserving the
    /// schema's [0, 1] range. `NLLanguageRecognizer` can report one variant at 1.0 plus a tiny
    /// positive probability for another variant, so the raw floating-point sum is not bounded.
    static func boundedLanguageMatchScore(
        hypotheses: [(languageIdentifier: String, probability: Double)],
        expected: Qwen3SupportedLanguage
    ) -> Double {
        guard expected != .auto else { return 0 }
        var score = 0.0
        for (languageIdentifier, probability) in hypotheses
        where probability.isFinite && probability > 0 {
            let code = Locale(identifier: languageIdentifier).language.languageCode?.identifier
                ?? languageIdentifier
            if Qwen3SupportedLanguage.normalized(code) == expected {
                score += probability
            }
        }
        return min(1, max(0, score))
    }

    static func localeMatchesExpectedLanguage(
        identifier: String,
        expected: Qwen3SupportedLanguage
    ) -> Bool {
        guard expected != .auto,
              let code = Locale(identifier: identifier).language.languageCode?.identifier else {
            return false
        }
        return Qwen3SupportedLanguage.normalized(code) == expected
    }

    /// Word edit metrics under text normalization v3 for `expectedLanguage` (Auto folds like a
    /// Latin language).
    static func wordErrorMetrics(
        reference: String,
        hypothesis: String,
        expectedLanguage: Qwen3SupportedLanguage = .auto
    ) -> EditMetrics {
        editMetrics(
            lhs: scalarWords(reference, language: expectedLanguage),
            rhs: scalarWords(hypothesis, language: expectedLanguage)
        )
    }

    /// Space-free character edit metrics under text normalization v3: Unicode scalars of the
    /// normalized words, so Korean counts Hangul syllables, Japanese keeps its dakuten and
    /// Chinese compares Simplified characters.
    static func characterErrorMetrics(
        reference: String,
        hypothesis: String,
        expectedLanguage: Qwen3SupportedLanguage = .auto
    ) -> EditMetrics {
        editMetrics(
            lhs: normalizedCharacterUnits(reference, language: expectedLanguage),
            rhs: normalizedCharacterUnits(hypothesis, language: expectedLanguage)
        )
    }

    static func wordErrorRate(
        reference: String,
        hypothesis: String,
        expectedLanguage: Qwen3SupportedLanguage = .auto
    ) -> Double {
        wordErrorMetrics(reference: reference, hypothesis: hypothesis, expectedLanguage: expectedLanguage)
            .errorRate
    }

    /// WER v2: the plain word alignment plus one free operation, a block of one to
    /// `wordBoundarySpanLimit` reference words aligned with a block of one to
    /// `wordBoundarySpanLimit` hypothesis words that spell the same characters, one side
    /// holding two or more words (a merge, a split or a moved boundary).
    static func segmentationAwareWordMetrics(
        reference: String,
        hypothesis: String,
        expectedLanguage: Qwen3SupportedLanguage = .auto
    ) -> SegmentationAwareMetrics {
        let lhs = scalarWords(reference, language: expectedLanguage)
        let rhs = scalarWords(hypothesis, language: expectedLanguage)
        let plainDistance = editMetrics(lhs: lhs, rhs: rhs).editDistance
        let distance = segmentationAwareDistance(lhs: lhs, rhs: rhs)
        let rate: Double
        if lhs.isEmpty {
            rate = rhs.isEmpty ? 0 : 1
        } else {
            rate = Double(distance) / Double(lhs.count)
        }
        return SegmentationAwareMetrics(
            referenceCount: lhs.count,
            editDistance: distance,
            wordBoundaryOnlyEdits: plainDistance - distance,
            errorRate: rate
        )
    }

    /// Pure deterministic selection seam used by tests. Availability is preferred before the user's
    /// language-region rank; identifier is the final stable tie-breaker.
    static func selectedCapabilities(
        from capabilities: [LocaleCapability],
        preferredLanguages: [String]
    ) -> [LocaleCapability] {
        func regionRank(_ identifier: String) -> Int {
            let locale = Locale(identifier: identifier)
            for (index, preferred) in preferredLanguages.enumerated()
            where preferred.caseInsensitiveCompare(identifier) == .orderedSame {
                return index
            }
            for (index, preferred) in preferredLanguages.enumerated()
            where Locale(identifier: preferred).language.languageCode?.identifier
                == locale.language.languageCode?.identifier {
                return 100 + index
            }
            return 1000
        }

        let eligible = capabilities
            .filter { $0.language != .auto && $0.supportsOnDeviceRecognition }
            .sorted { lhs, rhs in
                if lhs.language != rhs.language { return lhs.language.rawValue < rhs.language.rawValue }
                if lhs.isAvailable != rhs.isAvailable { return lhs.isAvailable && !rhs.isAvailable }
                let lhsRank = regionRank(lhs.identifier)
                let rhsRank = regionRank(rhs.identifier)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                return lhs.identifier < rhs.identifier
            }

        var seen: Set<Qwen3SupportedLanguage> = []
        return eligible.filter { seen.insert($0.language).inserted }
            .sorted { lhs, rhs in
                let lhsRank = regionRank(lhs.identifier)
                let rhsRank = regionRank(rhs.identifier)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                if lhs.language != rhs.language { return lhs.language.rawValue < rhs.language.rawValue }
                return lhs.identifier < rhs.identifier
            }
    }

    /// Reads the legacy Speech recognizer state for one exact locale. The iOS speech-asset
    /// bootstrap uses this after installing the modern `DictationTranscriber` assets so its
    /// report reflects the same `SFSpeechRecognizer.supportsOnDeviceRecognition` signal that
    /// Vocello's output verifier consumes.
    static func liveRecognizerObservation(for locale: Locale) -> LiveRecognizerObservation {
        let recognizer = SFSpeechRecognizer(locale: locale)
        return LiveRecognizerObservation(
            requestedIdentifier: locale.identifier,
            recognizerIdentifier: recognizer?.locale.identifier,
            language: Qwen3SupportedLanguage.normalized(
                locale.language.languageCode?.identifier
            ),
            isAvailable: recognizer?.isAvailable ?? false,
            supportsOnDeviceRecognition: recognizer?.supportsOnDeviceRecognition ?? false
        )
    }

    static func liveCapability(for locale: Locale) -> LocaleCapability {
        let observation = liveRecognizerObservation(for: locale)
        return LocaleCapability(
            // Preserve the identifier supplied by `supportedLocales()`. Region ranking and the
            // selected locale used for recognition must not change merely because a recognizer
            // reports a canonicalized identifier.
            identifier: locale.identifier,
            language: observation.language,
            isAvailable: observation.isAvailable,
            supportsOnDeviceRecognition: observation.supportsOnDeviceRecognition
        )
    }

    /// Re-evaluates the complete legacy locale inventory and applies Vocello's deterministic
    /// selection policy. This is intentionally a fresh read rather than cached capability data.
    static func liveSelectedCapabilities(
        preferredLanguages: [String] = Locale.preferredLanguages
    ) -> [LocaleCapability] {
        let capabilities = SFSpeechRecognizer.supportedLocales().map(liveCapability(for:))
        return selectedCapabilities(
            from: capabilities,
            preferredLanguages: preferredLanguages
        )
    }

    // MARK: Text normalization v3

    /// Text normalization v3 (AQ-02 P2a and P2b; audit AQ-F21, AQ-F22, AQ-F24, AQ-F25), the
    /// normalization accuracy metric `normalization-v3-edit-rate-v4` scores under. It mirrors
    /// `normalized_tokens` in `scripts/lib/language_metrics.py` step for step, from Unicode
    /// properties both runtimes expose and the committed fold table;
    /// `scripts/tests/fixtures/language_normalization.json` pins the two to identical tokens
    /// and edit counts.
    ///
    /// 1. NFKC, or NFC for Korean (NFKC would compose compatibility jamo into syllables).
    /// 2. Recognizer tags (`<|…|>`) become spaces.
    /// 3. Case folding: each scalar's full lowercase mapping, then `caseFoldExtras`. Then, for
    ///    Chinese only, each Traditional character folds to Simplified (`HantHansFoldTable`,
    ///    new in v3): Japanese kanji and Korean hanja stay as written.
    /// 4. Latin and Cyrillic (and Auto): NFKD, nonspacing marks dropped, then
    ///    `additionalDiacritics`. Chinese and Japanese keep their marks, Korean its syllables.
    /// 5. Words are runs of letters, marks and numbers; anything else is a boundary, so bracket
    ///    contents and fillers stay words. English, French and Italian join a word across an
    ///    apostrophe between two word scalars (l'homme, don't) without scoring the apostrophe.
    static let textNormalizationVersion = "text-normalization-v3"

    private enum NormalizationProfile {
        case folded
        case compatibility
        case hangul
    }

    private static let apostrophes: Set<Unicode.Scalar> = ["\u{27}", "\u{2019}", "\u{2BC}"]
    private static let caseFoldExtras: [Unicode.Scalar: String] = ["\u{DF}": "ss", "\u{3C2}": "\u{3C3}"]
    private static let additionalDiacritics: [Unicode.Scalar: String] = [
        "\u{DF}": "ss", "\u{E6}": "ae", "\u{153}": "oe", "\u{F8}": "o", "\u{142}": "l"
    ]
    private static let recognizerTagPattern = #"<\|[^|<>]*\|>"#

    /// The Traditional-to-Simplified fold, parsed once from the generated copy of the committed
    /// table. `WordErrorRateTests` holds it to the table file entry for entry.
    static let traditionalToSimplified: [Unicode.Scalar: Unicode.Scalar] = {
        var fold: [Unicode.Scalar: Unicode.Scalar] = [:]
        fold.reserveCapacity(HantHansFoldTable.entryCount)
        for line in HantHansFoldTable.table.split(separator: "\n") {
            let fields = line.split(separator: " ")
            guard fields.count == 2,
                  let sourceValue = UInt32(fields[0], radix: 16),
                  let targetValue = UInt32(fields[1], radix: 16),
                  let source = Unicode.Scalar(sourceValue),
                  let target = Unicode.Scalar(targetValue) else { continue }
            fold[source] = target
        }
        return fold
    }()

    private static func normalizationProfile(for language: Qwen3SupportedLanguage) -> NormalizationProfile {
        switch language {
        case .chinese, .japanese:
            return .compatibility
        case .korean:
            return .hangul
        case .auto, .english, .german, .french, .russian, .portuguese, .spanish, .italian:
            return .folded
        }
    }

    private static func joinsWordsAcrossApostrophes(_ language: Qwen3SupportedLanguage) -> Bool {
        language == .english || language == .french || language == .italian
    }

    /// Normalization v3 word tokens of `text` for `language`.
    static func normalizedWordTokens(_ text: String, language: Qwen3SupportedLanguage) -> [String] {
        let scalars = normalizedScalars(text, language: language)
        let joinsApostrophes = joinsWordsAcrossApostrophes(language)
        var tokens: [String] = []
        var current = String.UnicodeScalarView()
        for index in scalars.indices {
            let scalar = scalars[index]
            if isWordScalar(scalar) {
                current.append(scalar)
            } else if joinsApostrophes, apostrophes.contains(scalar), !current.isEmpty,
                      index + 1 < scalars.count, isWordScalar(scalars[index + 1]) {
                continue
            } else if !current.isEmpty {
                tokens.append(String(current))
                current = String.UnicodeScalarView()
            }
        }
        if !current.isEmpty {
            tokens.append(String(current))
        }
        return tokens
    }

    /// The space-free character units of `text`: the Unicode scalars of its normalized words.
    static func normalizedCharacterUnits(_ text: String, language: Qwen3SupportedLanguage) -> [Unicode.Scalar] {
        normalizedWordTokens(text, language: language).flatMap { Array($0.unicodeScalars) }
    }

    /// Normalized words as scalar arrays, the unit every word metric compares: `String`
    /// equality is canonical equivalence, while the Python mirror compares code points.
    private static func scalarWords(_ text: String, language: Qwen3SupportedLanguage) -> [[Unicode.Scalar]] {
        normalizedWordTokens(text, language: language).map { Array($0.unicodeScalars) }
    }

    private static func normalizedScalars(_ text: String, language: Qwen3SupportedLanguage) -> [Unicode.Scalar] {
        let profile = normalizationProfile(for: language)
        let composed = profile == .hangul
            ? text.precomposedStringWithCanonicalMapping
            : text.precomposedStringWithCompatibilityMapping
        let untagged = composed.replacingOccurrences(
            of: recognizerTagPattern,
            with: " ",
            options: .regularExpression
        )
        var folded = String.UnicodeScalarView()
        for scalar in untagged.unicodeScalars {
            for lowered in scalar.properties.lowercaseMapping.unicodeScalars {
                if let extra = caseFoldExtras[lowered] {
                    folded.append(contentsOf: extra.unicodeScalars)
                } else {
                    folded.append(lowered)
                }
            }
        }
        folded = foldedScriptVariants(folded, language: language)
        guard profile == .folded else { return Array(folded) }
        var stripped: [Unicode.Scalar] = []
        for scalar in String(folded).decomposedStringWithCompatibilityMapping.unicodeScalars
        where scalar.properties.generalCategory != .nonspacingMark {
            if let replacement = additionalDiacritics[scalar] {
                stripped.append(contentsOf: replacement.unicodeScalars)
            } else {
                stripped.append(scalar)
            }
        }
        return stripped
    }

    /// Step 3's extension (normalization v3, slot `script-variant`): Chinese folds each
    /// Traditional character to its Simplified form, on the script and the transcript alike.
    /// Only Chinese: the table would merge Japanese kanji that are different words (葉 and 叶).
    private static func foldedScriptVariants(
        _ scalars: String.UnicodeScalarView,
        language: Qwen3SupportedLanguage
    ) -> String.UnicodeScalarView {
        guard language == .chinese else { return scalars }
        var folded = String.UnicodeScalarView()
        for scalar in scalars {
            folded.append(traditionalToSimplified[scalar] ?? scalar)
        }
        return folded
    }

    /// General categories L, M and N; an apostrophe is never a word scalar (U+02BC is a letter).
    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        guard !apostrophes.contains(scalar) else { return false }
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .nonspacingMark, .spacingMark, .enclosingMark,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    private static func isPositiveFinite(_ value: Double) -> Bool {
        value.isFinite && value > 0
    }

    private static func approximatelyEqual(_ lhs: Double, _ rhs: Double) -> Bool {
        guard lhs.isFinite, rhs.isFinite else { return false }
        let scale = max(1, max(abs(lhs), abs(rhs)))
        return abs(lhs - rhs) <= scale * 1e-9
    }

    private static func editMetrics<T: Equatable>(lhs: [T], rhs: [T]) -> EditMetrics {
        var previous = (0 ... rhs.count).map {
            EditCell(substitutions: 0, insertions: $0, deletions: 0)
        }
        for (leftIndex, left) in lhs.enumerated() {
            var current = [EditCell(
                substitutions: 0,
                insertions: 0,
                deletions: leftIndex + 1,
                deletionRun: leftIndex + 1,
                longestDeletionRun: leftIndex + 1
            )]
            current.reserveCapacity(rhs.count + 1)
            for (rightIndex, right) in rhs.enumerated() {
                var diagonal = previous[rightIndex]
                if left != right { diagonal.substitutions += 1 }
                diagonal.deletionRun = 0
                var deletion = previous[rightIndex + 1]
                deletion.deletions += 1
                deletion.deletionRun += 1
                deletion.longestDeletionRun = max(deletion.longestDeletionRun, deletion.deletionRun)
                var insertion = current[rightIndex]
                insertion.insertions += 1
                insertion.deletionRun = 0

                // Stable tie policy: diagonal/substitution, then deletion, then insertion.
                var best = diagonal
                if deletion.distance < best.distance { best = deletion }
                if insertion.distance < best.distance { best = insertion }
                current.append(best)
            }
            previous = current
        }

        let final = previous[rhs.count]
        let rate: Double
        if lhs.isEmpty {
            rate = rhs.isEmpty ? 0 : 1
        } else {
            rate = Double(final.distance) / Double(lhs.count)
        }
        return EditMetrics(
            referenceCount: lhs.count,
            hypothesisCount: rhs.count,
            substitutions: final.substitutions,
            insertions: final.insertions,
            deletions: final.deletions,
            errorRate: rate,
            longestDeletionRun: final.longestDeletionRun
        )
    }

    /// The minimum edit distance under the WER v2 operation set. The minimum is unique, so
    /// the Python mirror agrees exactly although it walks the table the same way only by
    /// convention. Words and spellings are scalar arrays: `String` equality is canonical
    /// equivalence, so a spelling such as か + U+3099 would equal が here but not in Python.
    private static func segmentationAwareDistance(lhs: [[Unicode.Scalar]], rhs: [[Unicode.Scalar]]) -> Int {
        if lhs.isEmpty { return rhs.count }
        if rhs.isEmpty { return lhs.count }
        let limit = wordBoundarySpanLimit
        // Every hypothesis block by spelling: the block ending at `end` holding `length` words.
        var hypothesisBlocks: [[Unicode.Scalar]: [(end: Int, length: Int)]] = [:]
        for end in 1 ... rhs.count {
            var spelling: [Unicode.Scalar] = []
            for length in 1 ... min(limit, end) {
                spelling = rhs[end - length] + spelling
                hypothesisBlocks[spelling, default: []].append((end: end, length: length))
            }
        }
        var table: [[Int]] = [Array(0 ... rhs.count)]
        table.reserveCapacity(lhs.count + 1)
        for row in 1 ... lhs.count {
            var credited = [Int](repeating: Int.max, count: rhs.count + 1)
            var spelling: [Unicode.Scalar] = []
            for length in 1 ... min(limit, row) {
                spelling = lhs[row - length] + spelling
                guard let blocks = hypothesisBlocks[spelling] else { continue }
                for block in blocks where !(length == 1 && block.length == 1) {
                    credited[block.end] = min(
                        credited[block.end],
                        table[row - length][block.end - block.length]
                    )
                }
            }
            let previous = table[row - 1]
            var current = [row]
            current.reserveCapacity(rhs.count + 1)
            for column in 1 ... rhs.count {
                let diagonal = previous[column - 1] + (lhs[row - 1] == rhs[column - 1] ? 0 : 1)
                current.append(min(diagonal, previous[column] + 1, current[column - 1] + 1, credited[column]))
            }
            table.append(current)
        }
        return table[lhs.count][rhs.count]
    }

    /// One deterministic, available, on-device-capable locale per Qwen language.
    private static func candidateLocales() -> [CandidateLocale] {
        liveSelectedCapabilities()
            .map {
                CandidateLocale(
                    locale: Locale(identifier: $0.identifier),
                    language: $0.language,
                    isAvailable: $0.isAvailable,
                    supportsOnDeviceRecognition: $0.supportsOnDeviceRecognition
                )
            }
    }

    /// What a recognition pass is for. Enrollment asks the recognizer for punctuation, so a
    /// newly recognized reference transcript is written as people write it: the
    /// clone-english screen's rule transcript-punctuation decided ADOPT (G-15, RF-52; no
    /// guard moved, similarity -0.003 and error rate +0.003 within their margins). Saved
    /// voices keep their stored transcripts. Verification compares its passes and scores
    /// edit rates under text normalization v3, so it stays unpunctuated.
    enum RecognitionPurpose: Sendable {
        case enrollment
        case verification

        var addsPunctuation: Bool { self == .enrollment }
    }

    /// The on-device, final-result-only request every pass sends.
    static func recognitionRequest(url: URL, purpose: RecognitionPurpose) -> SFSpeechURLRecognitionRequest {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = purpose.addsPunctuation
        return request
    }

    @concurrent private static func recognizeDetailed(
        url: URL,
        candidate: CandidateLocale,
        authorizationStatus: AuthorizationState,
        passIndex: Int,
        purpose: RecognitionPurpose
    ) async -> RecognitionPass {
        let start = ProcessInfo.processInfo.systemUptime
        guard let recognizer = SFSpeechRecognizer(locale: candidate.locale) else {
            return unavailablePass(
                passIndex: passIndex,
                candidate: candidate,
                authorizationStatus: authorizationStatus,
                status: .recognizerUnavailable,
                startedAt: start
            )
        }
        let isAvailable = recognizer.isAvailable
        let supportsOnDevice = recognizer.supportsOnDeviceRecognition
        guard isAvailable else {
            return unavailablePass(
                passIndex: passIndex,
                candidate: candidate,
                authorizationStatus: authorizationStatus,
                status: .recognizerUnavailable,
                startedAt: start
            )
        }
        guard supportsOnDevice else {
            return unavailablePass(
                passIndex: passIndex,
                candidate: candidate,
                authorizationStatus: authorizationStatus,
                status: .onDeviceRecognitionUnsupported,
                startedAt: start
            )
        }

        if Task.isCancelled {
            return unavailablePass(
                passIndex: passIndex,
                candidate: candidate,
                authorizationStatus: authorizationStatus,
                status: .recognitionError,
                startedAt: start
            )
        }

        let request = recognitionRequest(url: url, purpose: purpose)
        let controller = SpeechRecognitionTaskController()
        let makeCancelledPass: @Sendable () -> RecognitionPass = {
            unavailablePass(
                passIndex: passIndex,
                candidate: candidate,
                authorizationStatus: authorizationStatus,
                status: .recognitionError,
                startedAt: start
            )
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<RecognitionPass, Never>) in
                let timeoutTask = Task { @concurrent in
                    do {
                        try await Task.sleep(for: recognitionPassTimeout)
                    } catch {
                        return
                    }
                    controller.completeByTimeout(returning: RecognitionPass(
                        passIndex: passIndex,
                        localeIdentifier: candidate.locale.identifier,
                        authorizationStatus: authorizationStatus,
                        recognizerAvailable: isAvailable,
                        supportsOnDeviceRecognition: supportsOnDevice,
                        finalResultStatus: .timedOut,
                        recognitionDurationSeconds: max(0, ProcessInfo.processInfo.systemUptime - start),
                        transcript: nil,
                        segmentCount: 0,
                        segmentStartSeconds: nil,
                        segmentEndSeconds: nil,
                        timingCoverageSeconds: nil,
                        averageConfidence: nil,
                        minimumConfidence: nil,
                        errorDomain: nil,
                        errorCode: nil
                    ))
                }

                guard controller.install(
                    continuation: continuation,
                    timeoutTask: timeoutTask,
                    cancelledPass: makeCancelledPass
                ) else {
                    return
                }

                let recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                    if let error {
                        let duration = max(0, ProcessInfo.processInfo.systemUptime - start)
                        let nsError = error as NSError
                        controller.complete(returning: RecognitionPass(
                            passIndex: passIndex,
                            localeIdentifier: candidate.locale.identifier,
                            authorizationStatus: authorizationStatus,
                            recognizerAvailable: isAvailable,
                            supportsOnDeviceRecognition: supportsOnDevice,
                            finalResultStatus: .recognitionError,
                            recognitionDurationSeconds: duration,
                            transcript: nil,
                            segmentCount: 0,
                            segmentStartSeconds: nil,
                            segmentEndSeconds: nil,
                            timingCoverageSeconds: nil,
                            averageConfidence: nil,
                            minimumConfidence: nil,
                            errorDomain: boundedErrorDomain(nsError.domain),
                            errorCode: nsError.code
                        ))
                        return
                    }
                    guard let result, result.isFinal else {
                        // Partial callbacks are deliberately ignored. With partial results disabled,
                        // Speech eventually supplies either a final result or an error.
                        return
                    }
                    let duration = max(0, ProcessInfo.processInfo.systemUptime - start)
                    let transcription = result.bestTranscription
                    let text = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    let segments = transcription.segments
                    let startTime = segments.map(\.timestamp).min()
                    let endTime = segments.map { $0.timestamp + $0.duration }.max()
                    let confidences = segments.map { Double($0.confidence) }
                    let averageConfidence = confidences.isEmpty
                        ? nil
                        : confidences.reduce(0, +) / Double(confidences.count)
                    let timingCoverage: Double? = if let startTime, let endTime {
                        max(0, endTime - startTime)
                    } else {
                        nil
                    }
                    controller.complete(returning: RecognitionPass(
                        passIndex: passIndex,
                        localeIdentifier: candidate.locale.identifier,
                        authorizationStatus: authorizationStatus,
                        recognizerAvailable: isAvailable,
                        supportsOnDeviceRecognition: supportsOnDevice,
                        finalResultStatus: text.isEmpty ? .emptyTranscript : .finalResult,
                        recognitionDurationSeconds: duration,
                        transcript: text.isEmpty ? nil : text,
                        segmentCount: segments.count,
                        segmentStartSeconds: startTime,
                        segmentEndSeconds: endTime,
                        timingCoverageSeconds: timingCoverage,
                        averageConfidence: averageConfidence,
                        minimumConfidence: confidences.min(),
                        errorDomain: nil,
                        errorCode: nil
                    ))
                }
                controller.install(recognitionTask)
            }
        } onCancel: {
            controller.cancelForTaskCancellation()
        }
    }

    private static func unavailablePass(
        passIndex: Int,
        candidate: CandidateLocale,
        authorizationStatus: AuthorizationState,
        status: RecognitionFinalStatus,
        startedAt: TimeInterval
    ) -> RecognitionPass {
        RecognitionPass(
            passIndex: passIndex,
            localeIdentifier: candidate.locale.identifier,
            authorizationStatus: authorizationStatus,
            recognizerAvailable: candidate.isAvailable,
            supportsOnDeviceRecognition: candidate.supportsOnDeviceRecognition,
            finalResultStatus: status,
            recognitionDurationSeconds: max(0, ProcessInfo.processInfo.systemUptime - startedAt),
            transcript: nil,
            segmentCount: 0,
            segmentStartSeconds: nil,
            segmentEndSeconds: nil,
            timingCoverageSeconds: nil,
            averageConfidence: nil,
            minimumConfidence: nil,
            errorDomain: nil,
            errorCode: nil
        )
    }

    private static func boundedErrorDomain(_ domain: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return String(domain.unicodeScalars.filter { allowed.contains($0) }.prefix(80))
    }

    private static func authorizationState(_ status: SFSpeechRecognizerAuthorizationStatus? = nil) -> AuthorizationState {
        let status = status ?? SFSpeechRecognizer.authorizationStatus()
        switch status {
        case .authorized:
            return .authorized
        case .notDetermined:
            #if os(macOS)
            if !isSiriEnabled { return .siriDisabled }
            #endif
            return .notDetermined
        case .denied:
            #if os(macOS)
            if !isSiriEnabled { return .siriDisabled }
            #endif
            return .denied
        case .restricted:
            return .restricted
        @unknown default:
            return .unknown
        }
    }

    @concurrent private static func requestAuthorizationState() async -> AuthorizationState {
        if Task.isCancelled { return .unknown }
        let current = authorizationState()
        guard current == .notDetermined else { return current }
        let controller = SpeechAuthorizationController()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timeoutTask = Task { @concurrent in
                    do {
                        try await Task.sleep(for: authorizationTimeout)
                    } catch {
                        return
                    }
                    controller.complete(returning: .timedOut)
                }
                guard controller.install(continuation: continuation, timeoutTask: timeoutTask) else {
                    return
                }
                SFSpeechRecognizer.requestAuthorization { status in
                    controller.complete(returning: authorizationState(status))
                }
            }
        } onCancel: {
            controller.complete(returning: .unknown)
        }
    }
}

/// Coordinates a single speech-authorization prompt across callback, timeout, and task
/// cancellation. Every continuation resume and timeout cancel executes outside the lock.
private final class SpeechAuthorizationController: Sendable {
    private struct State {
        var didFinish = false
        var continuation: CheckedContinuation<VoiceClipTranscriber.AuthorizationState, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private let state = Mutex(State())

    func install(
        continuation: CheckedContinuation<VoiceClipTranscriber.AuthorizationState, Never>,
        timeoutTask: Task<Void, Never>
    ) -> Bool {
        let alreadyFinished = state.withLock { state -> Bool in
            if state.didFinish { return true }
            state.continuation = continuation
            state.timeoutTask = timeoutTask
            return false
        }
        if alreadyFinished {
            timeoutTask.cancel()
            continuation.resume(returning: .unknown)
            return false
        }
        return true
    }

    func complete(returning value: VoiceClipTranscriber.AuthorizationState) {
        let pending = state.withLock { state -> (CheckedContinuation<VoiceClipTranscriber.AuthorizationState, Never>?, Task<Void, Never>?)? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            defer {
                state.continuation = nil
                state.timeoutTask = nil
            }
            return (state.continuation, state.timeoutTask)
        }
        guard let pending else { return }
        pending.1?.cancel()
        pending.0?.resume(returning: value)
    }
}

final class CompletionClaim: Sendable {
    private let completed = Mutex(false)

    func claim() -> Bool {
        completed.withLock { completed in
            guard !completed else { return false }
            completed = true
            return true
        }
    }
}

/// Owns the non-Sendable Speech task, timeout task, and continuation behind a typed mutex.
/// Callback, timeout, task cancellation, and synchronous task installation can race, but only
/// one terminal path can claim completion. Both `SFSpeechRecognitionTask.cancel()` and
/// continuation resumption occur strictly outside the lock so no framework callback can
/// re-enter the critical section or trigger lock inversion (R321-04 / H-4).
private final class SpeechRecognitionTaskController: Sendable {
    private struct State {
        var didFinish = false
        var task: SpeechRecognitionTaskHandle?
        var timeoutTask: Task<Void, Never>?
        var continuation: CheckedContinuation<VoiceClipTranscriber.RecognitionPass, Never>?
        var cancelledPass: (@Sendable () -> VoiceClipTranscriber.RecognitionPass)?
    }

    private let state = Mutex(State())

    func install(
        continuation: CheckedContinuation<VoiceClipTranscriber.RecognitionPass, Never>,
        timeoutTask: Task<Void, Never>,
        cancelledPass: @escaping @Sendable () -> VoiceClipTranscriber.RecognitionPass
    ) -> Bool {
        let alreadyFinished = state.withLock { state -> Bool in
            if state.didFinish { return true }
            state.continuation = continuation
            state.timeoutTask = timeoutTask
            state.cancelledPass = cancelledPass
            return false
        }
        if alreadyFinished {
            timeoutTask.cancel()
            continuation.resume(returning: cancelledPass())
            return false
        }
        return true
    }

    func install(_ task: SFSpeechRecognitionTask) {
        let handle = SpeechRecognitionTaskHandle(task)
        let shouldCancel = state.withLock { state in
            if state.didFinish { return true }
            state.task = handle
            return false
        }
        if shouldCancel { handle.cancel() }
    }

    func complete(returning pass: VoiceClipTranscriber.RecognitionPass) {
        let pending = state.withLock { state -> (CheckedContinuation<VoiceClipTranscriber.RecognitionPass, Never>?, Task<Void, Never>?, SpeechRecognitionTaskHandle?)? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            defer {
                state.task = nil
                state.timeoutTask = nil
                state.continuation = nil
                state.cancelledPass = nil
            }
            return (state.continuation, state.timeoutTask, state.task)
        }
        guard let pending else { return }
        pending.1?.cancel()
        _ = pending.2 // Release the ObjC task reference strictly outside the mutex.
        pending.0?.resume(returning: pass)
    }

    func completeByTimeout(returning pass: VoiceClipTranscriber.RecognitionPass) {
        let pending = state.withLock { state -> (CheckedContinuation<VoiceClipTranscriber.RecognitionPass, Never>?, SpeechRecognitionTaskHandle?)? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            defer {
                state.task = nil
                state.timeoutTask = nil
                state.continuation = nil
                state.cancelledPass = nil
            }
            return (state.continuation, state.task)
        }
        guard let pending else { return }
        pending.1?.cancel()
        pending.0?.resume(returning: pass)
    }

    func cancelForTaskCancellation() {
        let pending = state.withLock { state -> (CheckedContinuation<VoiceClipTranscriber.RecognitionPass, Never>?, Task<Void, Never>?, SpeechRecognitionTaskHandle?, (@Sendable () -> VoiceClipTranscriber.RecognitionPass)?)? in
            guard !state.didFinish else { return nil }
            state.didFinish = true
            defer {
                state.task = nil
                state.timeoutTask = nil
                state.continuation = nil
                state.cancelledPass = nil
            }
            return (state.continuation, state.timeoutTask, state.task, state.cancelledPass)
        }
        guard let pending else { return }
        pending.1?.cancel()
        pending.2?.cancel()
        if let continuation = pending.0, let cancelledPass = pending.3 {
            continuation.resume(returning: cancelledPass())
        }
    }
}

/// `SFSpeechRecognitionTask` predates Swift concurrency annotations. Access is serialized by the
/// controller's mutex; this narrow wrapper is the only unchecked boundary around that framework
/// reference and exposes cancellation only.
private final class SpeechRecognitionTaskHandle: @unchecked Sendable {
    private let task: SFSpeechRecognitionTask

    init(_ task: SFSpeechRecognitionTask) {
        self.task = task
    }

    func cancel() {
        task.cancel()
    }
}
