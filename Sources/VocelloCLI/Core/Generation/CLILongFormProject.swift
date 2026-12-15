import Darwin
import Foundation
import QwenVoiceCore
import System
import VocelloDesktopCore

/// One long-form project, run by the apps' own runner (`IOSLongFormProjectRunner`
/// through `DesktopEngineHost.runLongForm`): the shipping planner splits the
/// script (base seed given or drawn at random, each segment sampling with its
/// derived subseed), Auto resolves one language for the whole script, each
/// segment is one streaming take at the app cadence that must pass the engine's
/// Fast QC and the apps' audio QC, the bounded assembler joins them, the joined
/// output must pass the apps' QC too, and the manifest v4 is written beside the
/// segments. Shared by `batch --long-form` (a project per line) and `generate`
/// (a script past one take). No History rows until RF-30's History lock.
public enum CLILongFormProject {
    /// One kept segment take. No text: the project's is the item's.
    public struct Segment: Encodable, Sendable {
        let index: Int
        let segmentID: String
        let boundary: String
        let intendedPauseMilliseconds: Int
        /// A decimal string, as every 64-bit value in the machine contract.
        let effectiveSeed: String
        let generationID: String
        let audioPath: String
        let outputWAVDigest: String?
        let durationSeconds: Double
        let finishReason: String?
        /// The apps' audio QC warnings on the take (it passed).
        let qcWarnings: [String]
    }

    /// Why a project stopped before its joined output.
    public enum Stop: Sendable {
        /// A segment, the join or a QC check failed with `error` (its row code
        /// `code`), possibly while a signal arrived.
        case failed(any Error, code: VocelloErrorCode, cancellationRequested: Bool)
        /// A signal stopped it.
        case cancelled
        /// The engine stopped a segment on its own (memory pressure).
        case engine(CLIEngineCancellation)
    }

    public struct Outcome: Sendable {
        public let baseSeed: UInt64
        public let planDigest: String
        /// The completed segment takes, kept even when the project stopped.
        public internal(set) var segments: [Segment] = []
        /// The language every segment carried (the selection, or Auto resolved over the script).
        public internal(set) var language: String?
        public internal(set) var assembly: LongFormAssemblyEvidence?
        /// The joined output, in the project's folder until the caller moves it.
        public internal(set) var audioPath: String?
        public internal(set) var manifestPath: String?
        public internal(set) var durationSeconds: Double?
        public internal(set) var finishReason: String?
        /// The failed or interrupted segment, or the final take on success.
        public internal(set) var generationID: UUID?
        public internal(set) var stop: Stop?

        public var completed: Bool { stop == nil && audioPath != nil }
    }

    /// Plans `text` as one project; refuses one the apps would refuse.
    public static func plan(_ text: String, seed: UInt64?) throws -> LongFormPlan {
        let plan: LongFormPlan
        do {
            let spokenPlan = try SpokenTextPlanner.plan(originalText: text)
            plan = try LongFormPlanner.plan(
                spokenTextPlan: spokenPlan,
                configuration: LongFormPlanningConfiguration(
                    runtimeTokenLimit: LongFormPlanningConfiguration.shippingRuntimeTokenLimit,
                    baseSeed: seed ?? UInt64.random(in: UInt64.min ... UInt64.max)
                )
            )
        } catch {
            // The planner's errors carry no text.
            throw CLIError(.invalidInput, "the long-form planner refused the project (\(error))")
        }
        try admit(segmentCount: plan.segments.count)
        return plan
    }

    /// RF-60 / RF-69: Korean long-form projects stop at a failed segment far
    /// more often than any other language. The apps warn before one starts;
    /// vocello adds one `long_form_korean` warning for projects sent as Korean
    /// (either explicitly via `--language korean` or when Auto resolves a script
    /// as Korean), naming the 1-based lines of a batch (`namesLines`).
    public static func warnIfKorean(
        _ scripts: [String],
        namesLines: Bool,
        language: Qwen3SupportedLanguage? = nil
    ) {
        let lines: [Int]
        if let language, language != .auto {
            lines = language == .korean ? Array(scripts.indices) : []
        } else {
            lines = scripts.indices.filter { GenerationSemantics.resolvesToKorean(scripts[$0]) }
        }
        guard !lines.isEmpty else { return }
        CLIPresenter.warn(
            "long_form_korean",
            "Long Korean scripts may fail a quality check or skip words. Try shorter scripts and check each segment against the text.",
            detail: namesLines ? ["lines": .array(lines.map { .integer($0 + 1) })] : nil
        )
    }

    /// The apps refuse a plan of more segments than `CLILimits.longFormMaximumSegments`.
    static func admit(segmentCount: Int) throws {
        guard segmentCount <= CLILimits.longFormMaximumSegments else {
            throw CLIError(
                .textTooLong,
                "the project plans \(segmentCount) segments, more than the \(CLILimits.longFormMaximumSegments) the apps accept"
            )
        }
    }

    /// The project's own folder beside `output`: `<stem>_segments`, or, when that
    /// already exists (an earlier run's, or anyone's), `<stem>_segments-<attempt>`.
    /// Created here and never reused, so a stop removes only what this attempt
    /// made and two runs never mix their segments. Being a new subfolder of the
    /// output's folder, it lies on the output's volume, so the joined output
    /// moves onto `output` by an atomic rename.
    public static func makeProjectFolder(beside output: URL, attempt: UUID) throws -> URL {
        let parent = output.deletingLastPathComponent()
        let stem = output.deletingPathExtension().lastPathComponent
        let attemptTag = String(attempt.uuidString.lowercased().prefix(8))
        for name in ["\(stem)_segments", "\(stem)_segments-\(attemptTag)"] {
            let folder = parent.appendingPathComponent(name, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            } catch CocoaError.fileWriteFileExists {
                continue
            } catch {
                throw CLIError(.outputUnavailable, "could not create \(folder.path): \(error.localizedDescription)")
            }
        }
        throw CLIError(
            .outputUnavailable, "the segment folders for \(output.path) already exist",
            hint: "choose another --out, or move the existing segment folders away"
        )
    }

    /// A clone project never replaces its reference audio: the engine refuses that
    /// for each take, but the joined output reaches `--out` by the CLI's own
    /// rename. Lexical, symlink and hard-link aliases all count, as in the engine.
    static func refuseReferenceAlias(output: String, payload: GenerationRequest.Payload) throws {
        guard case .clone(let reference) = payload else { return }
        let outputURL = URL(fileURLWithPath: output).resolvingSymlinksInPath().standardizedFileURL
        let referenceURL = URL(fileURLWithPath: reference.audioPath).resolvingSymlinksInPath().standardizedFileURL
        let outputAttributes = try? FileManager.default.attributesOfItem(atPath: outputURL.path)
        let referenceAttributes = try? FileManager.default.attributesOfItem(atPath: referenceURL.path)
        let outputFile = outputAttributes?[.systemFileNumber] as? NSNumber
        let sameFile = outputFile != nil
            && outputFile == referenceAttributes?[.systemFileNumber] as? NSNumber
            && outputAttributes?[.systemNumber] as? NSNumber == referenceAttributes?[.systemNumber] as? NSNumber
        guard outputURL != referenceURL, !sameFile else {
            throw CLIError(
                .invalidInput, "the output must not replace the clone reference audio",
                hint: "choose a different --out"
            )
        }
    }

    /// Moves a completed project's joined output onto `destination` by a rename
    /// (the project folder sits beside it, on its volume, so an existing file is
    /// replaced whole or not at all), unless `signalled`: a signal that arrived
    /// after the runner finished still wins, nothing is published, and the
    /// joined output and the manifest, which names it by its digest, are
    /// removed. A failed rename keeps both in the project's folder and says
    /// where: the project passed, so its audio is not thrown away for want of a
    /// destination. The segments stay with the caller either way.
    public static func publishJoined(_ outcome: Outcome, to destination: URL, signalled: Bool) throws {
        guard let joined = outcome.audioPath else {
            throw CLIError(.internalError, "a completed long-form project has no joined output")
        }
        if signalled {
            try? FileManager.default.removeItem(atPath: joined)
            if let manifest = outcome.manifestPath { try? FileManager.default.removeItem(atPath: manifest) }
            throw CancellationError()
        }
        guard unsafe rename(joined, destination.path) == 0 else {
            let failure = Errno(rawValue: errno)
            throw CLIError(
                .outputUnavailable,
                "could not write \(destination.path): \(failure); the project's joined output is kept at \(joined)",
                hint: "move it into place, or run again with another output path",
                detail: ["joinedPath": .string(joined)]
            )
        }
    }

    /// Runs `plan` with its segments, joined output and manifest in `directory`,
    /// a folder the caller created for this attempt (`makeProjectFolder`).
    /// `projectIndex` tags events when one batch runs several projects. The caller
    /// moves the joined output into place and publishes it (`output_published`).
    @MainActor
    public static func run(
        _ plan: LongFormPlan, mode: GenerationMode, modelID: String, runtime: CLIRuntime,
        payload: GenerationRequest.Payload, deliveryInstructionCellID: String?,
        languageHint: String?, directory: URL, projectIndex: Int = 0, projectCount: Int = 1
    ) async -> Outcome {
        var outcome = Outcome(baseSeed: plan.configuration.baseSeed, planDigest: plan.evidence.planDigest)
        guard let host = runtime.host else {
            outcome.stop = .failed(
                CLIError(.internalError, "a long-form project needs the hosted engine"), code: .internalError,
                cancellationRequested: false
            )
            return outcome
        }
        let submissions = Submissions()
        let result = await host.runLongForm(
            DesktopLongFormRequest(
                mode: mode, modelID: modelID, plan: plan, payload: payload,
                deliveryInstructionCellID: deliveryInstructionCellID, languageHint: languageHint,
                directory: directory
            ),
            defaultSpeakerID: runtime.defaultSpeakerID
        ) { event in
            switch event {
            case .segmentStarted(let index, let total, let generationID):
                noteVerbose("project \(projectIndex + 1)/\(projectCount), segment \(index + 1)/\(total)")
                CLIPresenter.event(.generationStarted, generationID: generationID, data: [
                    "index": .integer(projectIndex), "segment": .integer(index), "segments": .integer(total),
                    "mode": .string(mode.rawValue), "modelID": .string(modelID),
                ])
            case .segmentSaved(let index, let generationID, let durationSeconds):
                submissions.saved += 1
                CLIPresenter.event(.generationCompleted, generationID: generationID, data: [
                    "index": .integer(projectIndex), "segment": .integer(index),
                    "durationSeconds": durationSeconds.map { .number($0) } ?? .null,
                ])
                CLIPresenter.event(.progress, data: [
                    "index": .integer(projectIndex), "projects": .integer(projectCount),
                    "segments": .integer(plan.segments.count), "finished": .integer(submissions.saved),
                ])
            case .segmentFailed(let index, let generationID, let qcRejected):
                CLIPresenter.event(.generationFailed, generationID: generationID, data: [
                    "index": .integer(projectIndex), "segment": .integer(index),
                    "code": qcRejected ? .string(VocelloErrorCode.qcRejected.rawValue) : .null,
                ])
            case .segmentDeferred(let index, let generationID):
                CLIPresenter.event(.generationCancelled, generationID: generationID, data: [
                    "index": .integer(projectIndex), "segment": .integer(index), "reason": "pending",
                ])
            case .segmentCancelled(let index, let generationID):
                // Only a signal cancels this task; otherwise the engine stopped the
                // take on its own (memory pressure), a failure as for a single take.
                if Task.isCancelled {
                    CLIPresenter.event(.generationCancelled, generationID: generationID, data: [
                        "index": .integer(projectIndex), "segment": .integer(index),
                    ])
                } else {
                    CLIPresenter.event(.generationFailed, generationID: generationID, data: [
                        "index": .integer(projectIndex), "segment": .integer(index),
                        "code": .string(VocelloErrorCode.memoryPressure.rawValue),
                    ])
                }
            }
        }
        return report(result, into: outcome, signalled: Task.isCancelled)
    }

    /// The number of takes retained by the runner.
    @MainActor
    private final class Submissions {
        var saved = 0
    }

    /// The runner's outcome as the CLI reports it. `signalled`: whether a signal
    /// cancelled the command, the one thing that tells an interrupt from the
    /// engine's own stop (the runner ends both as cancelled).
    static func report(
        _ result: DesktopLongFormOutcome, into outcome: Outcome, signalled: Bool
    ) -> Outcome {
        var outcome = outcome
        outcome.language = result.languageHint
        outcome.segments = result.segments.compactMap { segment in
            guard segment.status == .saved, let audioPath = segment.audioPath, let generationID = segment.generationID
            else { return nil }
            return Segment(
                index: segment.index, segmentID: segment.segmentID, boundary: segment.boundary,
                intendedPauseMilliseconds: segment.intendedPauseMilliseconds, effectiveSeed: String(segment.seed),
                generationID: generationID.uuidString.lowercased(), audioPath: audioPath,
                outputWAVDigest: segment.outputWAVDigest, durationSeconds: segment.durationSeconds ?? 0,
                finishReason: segment.finishReason,
                qcWarnings: segment.qcWarnings
            )
        }
        let failing: DesktopLongFormSegment?
        if case .segmentQCRejected(let index)? = result.failure {
            failing = result.segments.first { $0.index == index && $0.status == .failed }
        } else {
            failing = result.segments.first { $0.status == .failed }
        }
        // An interrupted segment owns its own attempt. The final submission
        // in a parallel group can be a successful, unrelated sibling.
        outcome.generationID = switch result.status {
        case .failed: failing?.generationID
        case .cancelled: result.segments.first { $0.status == .cancelled }?.generationID
        case .completed: result.segments.last?.generationID
        }
        switch result.status {
        case .completed:
            // A truncated middle segment is the project's finish reason, never hidden behind the last one's eos.
            let truncated = outcome.segments.contains { $0.finishReason == GenerationFinishReason.maxTokens.rawValue }
            outcome.finishReason = truncated ? GenerationFinishReason.maxTokens.rawValue : outcome.segments.last?.finishReason
            outcome.audioPath = result.joinedPath
            outcome.durationSeconds = result.durationSeconds
            outcome.manifestPath = result.manifestPath
            outcome.assembly = result.assembly
        case .cancelled:
            outcome.stop = signalled ? .cancelled : .engine(CLIEngineCancellation(reason: .memoryPressure))
        case .failed:
            let (code, detail) = classify(result.failure, failing: failing)
            // The join, not a take, failed: no take is named.
            if result.failure == .joinedQCRejected || result.failure == .assembly { outcome.generationID = nil }
            // The apps' copy names Studio actions (Resume, Regenerate); the hint is the CLI's.
            let hint = code == .qcRejected ? "retry with another --seed; completed segments are kept" : nil
            outcome.stop = .failed(
                CLIError(code, result.message ?? "the long-form project failed", hint: hint, detail: detail),
                code: code, cancellationRequested: signalled
            )
        }
        return outcome
    }

    /// The folder can outlive a failed attempt or contain a changed take.
    /// POSIX rmdir atomically refuses nonempty directories.
    static func discardEmptyFolder(_ folder: URL) {
        _ = unsafe folder.withUnsafeFileSystemRepresentation { path in
            unsafe path.map { unsafe Darwin.rmdir($0) }
        }
    }

    /// A recovery index contains only kept takes. Never include script text.
    /// A unique project directory belongs to this attempt.
    static func writeRecoveryIndex(_ outcome: Outcome, in directory: URL) throws -> URL {
        struct Recovery: Encodable {
            let schemaVersion = 1
            let planDigest: String
            let segments: [Segment]
        }
        let index = Recovery(planDigest: outcome.planDigest, segments: outcome.segments.sorted { $0.index < $1.index })
        let url = directory.appendingPathComponent("retained-segments.json")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(index).write(to: url, options: .withoutOverwriting)
        return url
    }

    /// The contract code and detail of a failed project.
    static func classify(
        _ failure: DesktopLongFormOutcome.Failure?, failing: DesktopLongFormSegment?
    ) -> (VocelloErrorCode, [String: CLIJSONValue]?) {
        let segmentDetail: [String: CLIJSONValue]? = failing.map { segment in
            [
                "segment": .integer(segment.index),
                "qcRequiredFailures": .array(segment.qcRequiredFailures.map { .string($0) }),
            ]
        }
        switch failure {
        case .segmentQCRejected?:
            return (.qcRejected, segmentDetail)
        case .joinedQCRejected?:
            return (.qcRejected, ["stage": .string("joined")])
        case .generation(let reason)?:
            return (reason.map(CLIFailure.code(for:)) ?? .generationFailed, segmentDetail)
        case .assembly?:
            return (.assemblyFailed, nil)
        case .other?, nil:
            return (.generationFailed, segmentDetail)
        }
    }
}
