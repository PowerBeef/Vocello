import AVFoundation
import CryptoKit
import Foundation
import OSLog
import VocelloQwen3Core

/// Trace-only intervals of the long-form join (DW-03). They carry no
/// correlation fields and no `timingsMS` key, so the benchmark trace parsers
/// (`scripts/lib/trace_intervals.py`) ignore them.
private enum LongFormAssemblySignposts {
    static let signposter = OSSignposter(
        subsystem: "com.qwenvoice.engine",
        category: "long-form"
    )
}

public enum LongFormAssemblyError: Error, Equatable, Sendable {
    case noSegments
    case invalidConfiguration(String)
    case invalidAudioFormat(segmentID: String)
    case emptyOrSilentSegment(segmentID: String)
    case duplicateSegmentID(String)
    case unreadablePublishedOutput
}

public struct LongFormAssemblyConfiguration: Codable, Equatable, Sendable {
    // v2 (2026-09-26, CORE-12): a segment's boost is capped at the per-take
    // limiter ceiling over its peak. Segments that could not clip join as in v1.
    // v3 (2026-11-11, RF-44): every segment lands on the watermark's frame grid.
    // Each take is marked from its own first sample, and the reference detector
    // reads a joined file on one grid from its first sample; a segment trimmed
    // by an arbitrary count read 0.67 to 0.93 with a wrong payload. A segment
    // now keeps up to one frame more of its own leading non-speech, so its
    // samples sit a whole number of frames from where they were marked.
    // v4 includes the step into inserted silence in the continuity advisory.
    // Output samples, frame alignment and the warning threshold are unchanged.
    public static let currentAlgorithmVersion = 4

    public let algorithmVersion: Int
    public let sampleRate: Int
    public let blockFrames: Int
    public let silenceThreshold: Int16
    public let maximumTrimMillisecondsPerEdge: Int
    public let maximumFadeMillisecondsPerEdge: Int
    public let targetRMS: Double
    public let minimumGain: Double
    public let maximumGain: Double
    /// The watermark's frame, in samples: the grid every segment is kept on.
    /// 1 places no constraint (the arithmetic tests use it).
    public let markFrameSamples: Int

    public init(
        algorithmVersion: Int = Self.currentAlgorithmVersion,
        sampleRate: Int = 24_000,
        blockFrames: Int = 4_096,
        silenceThreshold: Int16 = 192,
        maximumTrimMillisecondsPerEdge: Int = 500,
        maximumFadeMillisecondsPerEdge: Int = 10,
        targetRMS: Double = 0.10,
        minimumGain: Double = 0.75,
        maximumGain: Double = 1.25,
        markFrameSamples: Int = VocelloQwen3AudioMarking.frameSampleCount
    ) {
        self.algorithmVersion = algorithmVersion
        self.sampleRate = sampleRate
        self.blockFrames = blockFrames
        self.silenceThreshold = silenceThreshold
        self.maximumTrimMillisecondsPerEdge = maximumTrimMillisecondsPerEdge
        self.maximumFadeMillisecondsPerEdge = maximumFadeMillisecondsPerEdge
        self.targetRMS = targetRMS
        self.minimumGain = minimumGain
        self.maximumGain = maximumGain
        self.markFrameSamples = markFrameSamples
    }

    fileprivate func validated() throws -> Self {
        guard algorithmVersion == Self.currentAlgorithmVersion else {
            throw LongFormAssemblyError.invalidConfiguration("algorithmVersion")
        }
        guard sampleRate > 0, blockFrames > 0 else {
            throw LongFormAssemblyError.invalidConfiguration("sampleRateOrBlockFrames")
        }
        guard silenceThreshold >= 0,
              maximumTrimMillisecondsPerEdge >= 0,
              maximumFadeMillisecondsPerEdge >= 0 else {
            throw LongFormAssemblyError.invalidConfiguration("silenceOrEdgeDuration")
        }
        guard targetRMS.isFinite, targetRMS > 0, targetRMS <= 1,
              minimumGain.isFinite, maximumGain.isFinite,
              minimumGain > 0, maximumGain >= minimumGain else {
            throw LongFormAssemblyError.invalidConfiguration("gain")
        }
        guard markFrameSamples >= 1 else {
            throw LongFormAssemblyError.invalidConfiguration("markFrameSamples")
        }
        return self
    }
}

/// Private, in-process input to the bounded assembler. Paths are deliberately
/// absent from `LongFormAssemblyEvidence` so local project locations cannot
/// leak into tracked telemetry or benchmark history.
public struct LongFormAssemblySegmentSource: Sendable {
    public let segmentID: String
    public let lineage: LongFormRevisionLineage
    public let audioURL: URL
    public let boundary: LongFormBoundaryKind
    public let intendedPauseMilliseconds: Int

    public var revision: Int { lineage.revision }

    public init(
        segmentID: String,
        lineage: LongFormRevisionLineage = LongFormRevisionLineage(),
        audioURL: URL,
        boundary: LongFormBoundaryKind,
        intendedPauseMilliseconds: Int? = nil
    ) {
        self.segmentID = segmentID
        self.lineage = lineage
        self.audioURL = audioURL
        self.boundary = boundary
        self.intendedPauseMilliseconds = intendedPauseMilliseconds
            ?? boundary.intendedPauseMilliseconds
    }
}

public struct LongFormOutputFrameRange: Codable, Equatable, Hashable, Sendable {
    public let lowerBound: Int64
    public let upperBound: Int64

    public init(lowerBound: Int64, upperBound: Int64) {
        self.lowerBound = lowerBound
        self.upperBound = upperBound
    }

    public var count: Int64 { upperBound - lowerBound }
}

public struct LongFormSegmentOutputFrameMap: Codable, Equatable, Sendable {
    public let segmentID: String
    public let lineage: LongFormRevisionLineage
    public let boundary: LongFormBoundaryKind
    public let sourceFrameCount: Int64
    public let trimmedLeadingFrames: Int64
    public let trimmedTrailingFrames: Int64
    public let contentOutputRange: LongFormOutputFrameRange
    public let insertedPauseOutputRange: LongFormOutputFrameRange
    public let sourceRMS: Double
    public let appliedGain: Double
    public let verifiedNonSpeechFadeInFrames: Int
    public let verifiedNonSpeechFadeOutFrames: Int
}

public struct LongFormAssemblyEvidence: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    /// Advisory ceiling for `maximumSegmentBoundaryJump`, in PCM16 amplitude
    /// units (~12.5% of full scale). Edge-trimmed, fade-managed joins should
    /// stay well below it. A larger step can indicate a click. A breach
    /// records `advisoryWarnings` in the manifest. It never fails a run.
    public static let advisoryMaximumSegmentBoundaryJump = 4_096

    public let schemaVersion: Int
    public let algorithmVersion: Int
    public let sampleRate: Int
    public let blockFrames: Int
    public let segmentCount: Int
    public let outputFrameCount: Int64
    /// Deterministic upper bound for the simultaneous source, transformed,
    /// and reusable writer PCM blocks. This is a structural bound, not a
    /// claim that process memory was sampled by the assembler.
    public let workingSetFrameUpperBound: Int
    public let outputDigest: String
    public let outputReadable: Bool
    /// Largest adjacent PCM16 step at a join. Since v4, a pause contributes
    /// both the step into silence and the step back into the next segment.
    public let maximumSegmentBoundaryJump: Int
    /// Warn-first advisory verdicts recorded by the assembler (absent in
    /// pre-advisory manifests and for clean joins). Currently the only token
    /// is `boundary_jump:<value>` when the maximum boundary jump exceeds the
    /// advisory ceiling.
    public let advisoryWarnings: [String]?
    public let segments: [LongFormSegmentOutputFrameMap]

    public var exceedsAdvisoryBoundaryJump: Bool {
        maximumSegmentBoundaryJump > Self.advisoryMaximumSegmentBoundaryJump
    }

    static func advisoryWarnings(maximumSegmentBoundaryJump: Int) -> [String]? {
        maximumSegmentBoundaryJump > advisoryMaximumSegmentBoundaryJump
            ? ["boundary_jump:\(maximumSegmentBoundaryJump)"]
            : nil
    }

    /// Typed `longFormContinuity` gate for the quality registry (Stage 3),
    /// derived deterministically from this assembly's recorded evidence.
    /// Warn-first, matching the advisory contract above: a boundary-jump
    /// breach is a `.warning`, never a `.fail`, until a measured distribution
    /// across real projects justifies a hard threshold. The joined output's
    /// digest is the gate evidence.
    public func longFormContinuityGateResult() -> GenerationQualityGateResult {
        GenerationQualityGateResult(
            gate: .longFormContinuity,
            outcome: exceedsAdvisoryBoundaryJump ? .warning : .pass,
            algorithmVersion: algorithmVersion,
            evidenceDigest: outputDigest,
            measurements: [
                GenerationQualityMeasurement(
                    key: .boundaryDiscontinuity,
                    value: Double(maximumSegmentBoundaryJump)
                ),
            ]
        )
    }
}

/// Manifest-v4 assembly, consumed by both shipping long-form runners. It
/// performs two bounded passes per source segment: one for edge/RMS analysis
/// and one for incremental output.
public enum BoundedLongFormAssembler {
    @concurrent public static func assemble(
        segments: [LongFormAssemblySegmentSource],
        outputURL: URL,
        configuration: LongFormAssemblyConfiguration = LongFormAssemblyConfiguration(),
        provenanceModelID: String? = nil,
        provenanceMode: String? = nil
    ) async throws -> LongFormAssemblyEvidence {
        let assemblySignpost = LongFormAssemblySignposts.signposter.beginInterval(
            "Long-Form Assembly",
            "segments=\(segments.count, privacy: .public)"
        )
        defer {
            LongFormAssemblySignposts.signposter.endInterval("Long-Form Assembly", assemblySignpost)
        }
        try Task.checkCancellation()
        let configuration = try configuration.validated()
        guard !segments.isEmpty else { throw LongFormAssemblyError.noSegments }
        guard Set(segments.map(\.segmentID)).count == segments.count else {
            let duplicate = Dictionary(grouping: segments, by: \.segmentID)
                .first(where: { $0.value.count > 1 })?.key ?? "duplicate"
            throw LongFormAssemblyError.duplicateSegmentID(duplicate)
        }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let writer = try IncrementalPCM16WAVFileWriter(
            sampleRate: configuration.sampleRate,
            outputURL: outputURL
        )
        var maps: [LongFormSegmentOutputFrameMap] = []
        maps.reserveCapacity(segments.count)
        var outputFramePosition: Int64 = 0
        var previousLastFrame: Int16?
        var maximumSegmentBoundaryJump = 0
        // The next segment is analyzed before the pause in front of it is
        // written, because where it lands decides how much of its leading
        // non-speech it keeps.
        var pendingAnalysis: SegmentAnalysis?

        do {
            for (index, segment) in segments.enumerated() {
                let segmentSignpost = LongFormAssemblySignposts.signposter.beginInterval(
                    "Long-Form Segment Join",
                    "index=\(index, privacy: .public)"
                )
                defer {
                    LongFormAssemblySignposts.signposter.endInterval(
                        "Long-Form Segment Join",
                        segmentSignpost
                    )
                }
                try Task.checkCancellation()
                let analysis = try pendingAnalysis ?? analyze(
                    segment: segment,
                    configuration: configuration,
                    outputFramePosition: outputFramePosition
                )
                pendingAnalysis = nil
                let contentStart = outputFramePosition
                let written = try write(
                    segment: segment,
                    analysis: analysis,
                    configuration: configuration,
                    writer: writer,
                    previousLastFrame: &previousLastFrame,
                    maximumSegmentBoundaryJump: &maximumSegmentBoundaryJump
                )
                outputFramePosition += written

                var pauseFrames = 0
                if index != segments.indices.last {
                    pauseFrames = max(
                        0,
                        Int(
                            (Double(configuration.sampleRate)
                                * Double(segment.intendedPauseMilliseconds)
                                / 1_000.0).rounded()
                        )
                    )
                    let next = try analyze(
                        segment: segments[index + 1],
                        configuration: configuration,
                        outputFramePosition: outputFramePosition + Int64(pauseFrames)
                    )
                    // Usually zero: the next segment reaches the grid by
                    // keeping more of its own leading non-speech.
                    pauseFrames += next.alignmentPaddingFrames
                    pendingAnalysis = next
                }
                let pauseStart = outputFramePosition
                try writeSilence(
                    frameCount: pauseFrames,
                    blockFrames: configuration.blockFrames,
                    writer: writer
                )
                outputFramePosition += Int64(pauseFrames)
                if pauseFrames > 0, let last = previousLastFrame {
                    // The next write measures the step out of silence. Include
                    // the last written sample's step to zero before resetting.
                    maximumSegmentBoundaryJump = max(maximumSegmentBoundaryJump, abs(Int(last)))
                    previousLastFrame = 0
                }

                maps.append(
                    LongFormSegmentOutputFrameMap(
                        segmentID: segment.segmentID,
                        lineage: segment.lineage,
                        boundary: segment.boundary,
                        sourceFrameCount: analysis.sourceFrameCount,
                        trimmedLeadingFrames: analysis.contentStart,
                        trimmedTrailingFrames: analysis.sourceFrameCount - analysis.contentEnd,
                        contentOutputRange: LongFormOutputFrameRange(
                            lowerBound: contentStart,
                            upperBound: pauseStart
                        ),
                        insertedPauseOutputRange: LongFormOutputFrameRange(
                            lowerBound: pauseStart,
                            upperBound: outputFramePosition
                        ),
                        sourceRMS: analysis.rms,
                        appliedGain: analysis.gain,
                        verifiedNonSpeechFadeInFrames: analysis.fadeInFrames,
                        verifiedNonSpeechFadeOutFrames: analysis.fadeOutFrames
                    )
                )
            }

            try Task.checkCancellation()
            let stagingURL = try writer.finishStaging()
            // Article 50 provenance on the joined output (CP-2): the PCM is
            // already watermarked — every segment was marked at its own
            // publication — so the join needs only the machine-readable
            // provenance chunk before atomic publication. Re-embedding here
            // would stack watermark deltas for no detection gain.
            if let provenanceModelID, let provenanceMode,
               AudioMarkingPolicy.resolvedEnabled() {
                let markingSignpost = LongFormAssemblySignposts.signposter.beginInterval(
                    "Long-Form Provenance Marking"
                )
                defer {
                    LongFormAssemblySignposts.signposter.endInterval(
                        "Long-Form Provenance Marking",
                        markingSignpost
                    )
                }
                try WAVProvenanceChunk.append(
                    toWAVAt: stagingURL,
                    software: WAVProvenanceChunk.generatorSoftware(),
                    comment: WAVProvenanceChunk.comment(
                        modelID: provenanceModelID,
                        mode: provenanceMode,
                        createdAt: Date(),
                        watermarkPayload: VocelloQwen3AudioMarking.payload
                    )
                )
            }
            try writer.publish()
        } catch {
            writer.discard()
            throw error
        }

        do {
            try Task.checkCancellation()
        } catch {
            // Publication is the terminal commit point. Cancellation observed
            // after it cannot turn a readable atomic result into an error.
        }
        guard let published = try? AVAudioFile(forReading: outputURL),
              Int(published.fileFormat.sampleRate.rounded()) == configuration.sampleRate,
              published.length == outputFramePosition else {
            throw LongFormAssemblyError.unreadablePublishedOutput
        }

        return LongFormAssemblyEvidence(
            schemaVersion: LongFormAssemblyEvidence.currentSchemaVersion,
            algorithmVersion: configuration.algorithmVersion,
            sampleRate: configuration.sampleRate,
            blockFrames: configuration.blockFrames,
            segmentCount: maps.count,
            outputFrameCount: outputFramePosition,
            workingSetFrameUpperBound: configuration.blockFrames * 3,
            outputDigest: try digestFile(at: outputURL, blockBytes: configuration.blockFrames * 2),
            outputReadable: true,
            maximumSegmentBoundaryJump: maximumSegmentBoundaryJump,
            advisoryWarnings: LongFormAssemblyEvidence.advisoryWarnings(
                maximumSegmentBoundaryJump: maximumSegmentBoundaryJump
            ),
            segments: maps
        )
    }
}

extension BoundedLongFormAssembler {
    /// Where a segment's content starts so that it lands on the mark's grid.
    ///
    /// `candidate` is the most the leading edge may be trimmed and `position`
    /// the output frame the content would start at. The content must start at
    /// a source frame congruent to its output frame modulo the mark's frame.
    /// The segment first trims less, by under one frame, which keeps only its
    /// own non-speech. When it has less leading non-speech than that, it trims
    /// as before and the pause in front of it takes the difference as silence.
    static func gridAlignedStart(
        candidate: Int64,
        position: Int64,
        frame: Int64
    ) -> (contentStart: Int64, paddingFrames: Int) {
        let residue = position % frame
        if candidate >= residue {
            return (candidate - (candidate - residue) % frame, 0)
        }
        return (candidate, Int(candidate - residue + frame))
    }
}

private extension BoundedLongFormAssembler {
    /// The per-take limiter's output ceiling in PCM16 units; joined segments
    /// are never boosted past it.
    static let peakCeilingAmplitude = Double(PCM16StreamLimiter.ceiling) * Double(Int16.max)

    struct SegmentAnalysis {
        let sourceFrameCount: Int64
        let contentStart: Int64
        let contentEnd: Int64
        let rms: Double
        let gain: Double
        let fadeInFrames: Int
        let fadeOutFrames: Int
        /// Silence the pause in front of this segment grows by, when the
        /// segment has too little leading non-speech to reach the grid alone.
        let alignmentPaddingFrames: Int
    }

    static func openReader(
        for segment: LongFormAssemblySegmentSource,
        configuration: LongFormAssemblyConfiguration
    ) throws -> AVAudioFile {
        let file = try AVAudioFile(
            forReading: segment.audioURL,
            commonFormat: .pcmFormatInt16,
            interleaved: false
        )
        guard file.processingFormat.channelCount == 1,
              Int(file.processingFormat.sampleRate.rounded()) == configuration.sampleRate,
              file.length > 0 else {
            throw LongFormAssemblyError.invalidAudioFormat(segmentID: segment.segmentID)
        }
        return file
    }

    static func analyze(
        segment: LongFormAssemblySegmentSource,
        configuration: LongFormAssemblyConfiguration,
        outputFramePosition: Int64
    ) throws -> SegmentAnalysis {
        let file = try openReader(for: segment, configuration: configuration)
        let capacity = AVAudioFrameCount(configuration.blockFrames)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: capacity
        ) else {
            throw LongFormAssemblyError.invalidAudioFormat(segmentID: segment.segmentID)
        }
        var absoluteFrame: Int64 = 0
        var firstAudible: Int64?
        var lastAudibleExclusive: Int64?
        var audibleSquareSum = 0.0
        var audibleCount = 0
        var peakMagnitude = 0
        let threshold = Int(configuration.silenceThreshold)

        while absoluteFrame < file.length {
            try Task.checkCancellation()
            let request = AVAudioFrameCount(
                min(Int64(configuration.blockFrames), file.length - absoluteFrame)
            )
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: request)
            guard let samples = unsafe buffer.int16ChannelData?[0], buffer.frameLength > 0 else {
                throw LongFormAssemblyError.invalidAudioFormat(segmentID: segment.segmentID)
            }
            for offset in 0..<Int(buffer.frameLength) {
                let value = unsafe Int(samples[offset])
                peakMagnitude = max(peakMagnitude, abs(value))
                if abs(value) > threshold {
                    let position = absoluteFrame + Int64(offset)
                    if firstAudible == nil { firstAudible = position }
                    lastAudibleExclusive = position + 1
                    let normalized = Double(value) / Double(Int16.max)
                    audibleSquareSum += normalized * normalized
                    audibleCount += 1
                }
            }
            absoluteFrame += Int64(buffer.frameLength)
        }

        guard let firstAudible, let lastAudibleExclusive, audibleCount > 0 else {
            throw LongFormAssemblyError.emptyOrSilentSegment(segmentID: segment.segmentID)
        }
        let maximumTrimFrames = Int64(
            (Double(configuration.sampleRate)
                * Double(configuration.maximumTrimMillisecondsPerEdge)
                / 1_000.0).rounded()
        )
        let aligned = gridAlignedStart(
            candidate: min(firstAudible, maximumTrimFrames),
            position: outputFramePosition,
            frame: Int64(configuration.markFrameSamples)
        )
        let contentStart = aligned.contentStart
        let trailingSilence = file.length - lastAudibleExclusive
        let contentEnd = file.length - min(trailingSilence, maximumTrimFrames)
        let rms = sqrt(audibleSquareSum / Double(audibleCount))
        let unclampedGain = configuration.targetRMS / max(rms, Double.leastNonzeroMagnitude)
        let loudnessGain = min(configuration.maximumGain, max(configuration.minimumGain, unclampedGain))
        // CORE-12: the RMS gain alone can lift a near-ceiling peak past full
        // scale, where the 16-bit clamp below clips it. A boost never takes the
        // segment's peak above the per-take limiter's ceiling; a gain at or
        // below 1 cannot clip, so it is never raised or lowered here.
        let headroomGain = max(1.0, peakCeilingAmplitude / Double(max(peakMagnitude, 1)))
        let gain = min(loudnessGain, headroomGain)

        let remainingLeadingSilence = max(0, firstAudible - contentStart)
        let remainingTrailingSilence = max(0, contentEnd - lastAudibleExclusive)
        let maximumFadeFrames = Int(
            (Double(configuration.sampleRate)
                * Double(configuration.maximumFadeMillisecondsPerEdge)
                / 1_000.0).rounded()
        )
        return SegmentAnalysis(
            sourceFrameCount: file.length,
            contentStart: contentStart,
            contentEnd: contentEnd,
            rms: rms,
            gain: gain,
            fadeInFrames: min(maximumFadeFrames, Int(remainingLeadingSilence)),
            fadeOutFrames: min(maximumFadeFrames, Int(remainingTrailingSilence)),
            alignmentPaddingFrames: aligned.paddingFrames
        )
    }

    static func write(
        segment: LongFormAssemblySegmentSource,
        analysis: SegmentAnalysis,
        configuration: LongFormAssemblyConfiguration,
        writer: IncrementalPCM16WAVFileWriter,
        previousLastFrame: inout Int16?,
        maximumSegmentBoundaryJump: inout Int
    ) throws -> Int64 {
        let file = try openReader(for: segment, configuration: configuration)
        file.framePosition = analysis.contentStart
        let contentFrames = analysis.contentEnd - analysis.contentStart
        let capacity = AVAudioFrameCount(configuration.blockFrames)
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: file.processingFormat,
            frameCapacity: capacity
        ) else {
            throw LongFormAssemblyError.invalidAudioFormat(segmentID: segment.segmentID)
        }
        var sourceOffset: Int64 = 0
        var isFirstOutputBlock = true

        while sourceOffset < contentFrames {
            try Task.checkCancellation()
            let request = AVAudioFrameCount(
                min(Int64(configuration.blockFrames), contentFrames - sourceOffset)
            )
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: request)
            guard let source = unsafe buffer.int16ChannelData?[0], buffer.frameLength > 0 else {
                throw LongFormAssemblyError.invalidAudioFormat(segmentID: segment.segmentID)
            }

            var output = [Int16]()
            output.reserveCapacity(Int(buffer.frameLength))
            for index in 0..<Int(buffer.frameLength) {
                let absoluteContentOffset = sourceOffset + Int64(index)
                var scale = analysis.gain
                if analysis.fadeInFrames > 0,
                   absoluteContentOffset < Int64(analysis.fadeInFrames) {
                    // Analysis proved this interval is non-speech. No audible
                    // sample is ever attenuated merely to hide a discontinuity.
                    scale *= Double(absoluteContentOffset + 1)
                        / Double(analysis.fadeInFrames)
                }
                let trailingOffset = contentFrames - absoluteContentOffset - 1
                if analysis.fadeOutFrames > 0,
                   trailingOffset < Int64(analysis.fadeOutFrames) {
                    scale *= Double(trailingOffset + 1)
                        / Double(analysis.fadeOutFrames)
                }
                let scaled = unsafe (Double(source[index]) * scale).rounded()
                output.append(
                    Int16(
                        min(
                            Double(Int16.max),
                            max(Double(Int16.min), scaled)
                        )
                    )
                )
            }

            if isFirstOutputBlock,
               let first = output.first,
               let previousLastFrame {
                maximumSegmentBoundaryJump = max(
                    maximumSegmentBoundaryJump,
                    abs(Int(first) - Int(previousLastFrame))
                )
            }
            try writer.append(pcmSamples: output)
            previousLastFrame = output.last
            sourceOffset += Int64(buffer.frameLength)
            isFirstOutputBlock = false
        }
        return contentFrames
    }

    static func writeSilence(
        frameCount: Int,
        blockFrames: Int,
        writer: IncrementalPCM16WAVFileWriter
    ) throws {
        var remaining = frameCount
        while remaining > 0 {
            try Task.checkCancellation()
            let count = min(blockFrames, remaining)
            try writer.append(pcmSamples: [Int16](repeating: 0, count: count))
            remaining -= count
        }
    }

    static func digestFile(at url: URL, blockBytes: Int) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let data = try handle.read(upToCount: max(1, blockBytes)) ?? Data()
            if data.isEmpty { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { unsafe String(format: "%02x", $0) }.joined()
    }
}
