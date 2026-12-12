import Foundation
import QwenVoiceCore
import VocelloSharedPolicies

/// A text file dropped on the batch sheet (A8). The extension is compared
/// without regard to case, the text is decoded in the encoding the file
/// shows, and a file that is not taken is refused with a reason the sheet
/// shows instead of being ignored. Text that decodes with a NUL character in
/// it, as UTF-16 without a byte order mark does when read as UTF-8, is
/// refused as an encoding that cannot be told.
enum MacBatchDroppedTextFile {
    enum Refusal: Error, Equatable, Sendable {
        /// Not a `.txt` file.
        case notPlainText
        /// The file could not be read.
        case unreadable
        /// The file's text encoding could not be told, so decoding it would
        /// be a guess.
        case unknownEncoding
        /// The file holds no text.
        case empty
    }

    static func read(_ url: URL) -> Result<String, Refusal> {
        guard url.pathExtension.caseInsensitiveCompare("txt") == .orderedSame else {
            return .failure(.notPlainText)
        }
        guard let data = try? Data(contentsOf: url) else {
            return .failure(.unreadable)
        }
        guard let text = unicodeText(data) ?? systemDetectedText(at: url) else {
            return .failure(.unknownEncoding)
        }
        // UTF-16 or UTF-32 without a byte order mark is, for Latin text, also
        // valid UTF-8: every other byte decodes as U+0000. A script holds no
        // NUL, so the encoding was not what the bytes were decoded in.
        guard !text.unicodeScalars.contains("\u{0}") else {
            return .failure(.unknownEncoding)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.empty)
        }
        return .success(text)
    }

    /// UTF-16 or UTF-32 by the byte order mark the file starts with, or
    /// UTF-8 with or without one. Nil when the bytes are not valid in it.
    static func unicodeText(_ data: Data) -> String? {
        let encoding: String.Encoding
        if data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) || data.starts(with: [0x00, 0x00, 0xFE, 0xFF]) {
            encoding = .utf32
        } else if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            encoding = .utf16
        } else {
            encoding = .utf8
        }
        guard let text = String(data: data, encoding: encoding) else { return nil }
        // A byte order mark that survived decoding is not part of the script.
        guard text.unicodeScalars.first == "\u{FEFF}" else { return text }
        return String(text.unicodeScalars.dropFirst())
    }

    /// The encoding the system can tell from the file itself, such as the one
    /// macOS recorded on it when it was saved. Nil when it cannot tell.
    private static func systemDetectedText(at url: URL) -> String? {
        var encoding = String.Encoding.utf8
        return try? String(contentsOf: url, usedEncoding: &encoding)
    }
}

/// Value types of the macOS line batch (`MacLineBatchRunner`): the request the
/// sheet assembles from a `MacBatchSheetConfiguration`, the per-line item, the
/// progress the sheet renders and the terminal outcome with the Studio attempt
/// transition it makes. Everything here runs without an engine, so the seed,
/// identity, validation, retry and terminal derivations are testable (the
/// runner file adds the `TTSModel` convenience).
struct MacLineBatchItem: Identifiable, Equatable {
    enum Status: Equatable {
        case pending
        case running
        case saved(audioPath: String)
        case failed(message: String)
        case cancelled
    }

    let id = UUID()
    let index: Int
    let line: String
    var status: Status
    var generationID: UUID?

    var audioPath: String? {
        if case .saved(let audioPath) = status { return audioPath }
        return nil
    }

    var isSaved: Bool {
        if case .saved = status { return true }
        return false
    }
}

/// A retry keeps the entire source array. Its selected offsets can be disjoint
/// and identical text can occur at multiple offsets.
struct MacLineBatchRetry {
    let previous: MacLineBatchRequest
    let items: [MacLineBatchItem]
    let indices: Set<Int>
    let seeds: [UInt64]

    init?(previous: MacLineBatchRequest, outcome: MacLineBatchOutcome, failedLines: Bool) {
        var rows = outcome.items
        guard rows.map(\.line) == previous.lines,
              rows.indices.allSatisfy({ rows[$0].index == $0 }) else { return nil }
        let selected = failedLines ? outcome.retryFailedItems : outcome.retryRemainingItems
        guard !selected.isEmpty else { return nil }
        let offsets = selected.map(\.index)
        var seeds = rows.indices.map { previous.seed(forLineAt: $0) }
        for (index, seed) in zip(offsets, previous.retrySeeds(forLinesAt: offsets, failedLines: failedLines)) {
            rows[index].status = .pending
            rows[index].generationID = nil
            seeds[index] = seed
        }
        self.previous = previous
        self.items = rows
        self.indices = Set(offsets)
        self.seeds = seeds
    }

    @MainActor
    static func admitPublication(
        at index: Int,
        selected: Set<Int>,
        coordinator: StudioGenerationCoordinator,
        attempt: StudioGenerationAttemptToken
    ) -> Bool {
        guard selected.contains(index) else { return false }
        if index == selected.max() { return coordinator.beginFinalization(attempt: attempt) }
        return !coordinator.isCancellationRequested(for: attempt)
    }

    /// Skip holes between selected rows. Parallel submission uses a continuous
    /// range so a saved sibling can never be submitted a second time.
    static func endOfWave(from index: Int, limit: Int, width: Int, selected: Set<Int>) -> Int {
        var end = index
        while end < limit, end - index < width, selected.contains(end) { end += 1 }
        return end
    }
}

struct MacLineBatchProgress: Equatable {
    var completedCount = 0
    var totalCount = 0
    var activeIndex: Int?
    var statusMessage = ""

    var fraction: Double {
        guard totalCount > 0 else { return 0 }
        return min(max(Double(completedCount) / Double(totalCount), 0), 1)
    }
}

enum MacLineBatchOutcome: Equatable {
    case completed(items: [MacLineBatchItem])
    case remaining(items: [MacLineBatchItem])
    case cancelled(items: [MacLineBatchItem], restartFailedMessage: String?)
    case failed(items: [MacLineBatchItem], message: String)

    static func afterSuccessfulSelection(_ items: [MacLineBatchItem]) -> Self {
        for row in items {
            if case .failed(let message) = row.status { return .failed(items: items, message: message) }
        }
        return items.allSatisfy(\.isSaved) ? .completed(items: items) : .remaining(items: items)
    }

    var items: [MacLineBatchItem] {
        switch self {
        case .completed(let items), .remaining(let items), .cancelled(let items, _), .failed(let items, _):
            return items
        }
    }

    /// Lines that never produced a saved clip: pending, running or cancelled
    /// (a failed line is offered separately by `retryFailedItems`).
    var retryRemainingItems: [MacLineBatchItem] {
        items.filter { item in
            switch item.status {
            case .pending, .running, .cancelled:
                return true
            case .failed, .saved:
                return false
            }
        }
    }

    var retryFailedItems: [MacLineBatchItem] {
        items.filter { item in
            if case .failed = item.status { return true }
            return false
        }
    }

    var retryRemainingLines: [String] { retryRemainingItems.map(\.line) }

    var retryFailedLines: [String] { retryFailedItems.map(\.line) }

    var savedAudioPaths: [String] {
        items.compactMap(\.audioPath)
    }

    /// Makes the batch's Studio attempt terminal for this outcome: the dock
    /// card mirrors the last saved line, exactly like a single take; a failure
    /// surfaces its message. A cancelled batch closes its attempt too (A14-01):
    /// when the user cancelled, `finish` is a no-op and the engine barrier
    /// closes the attempt; when the engine cancelled the take itself (memory
    /// pressure), nothing else would, and the mode would stay generating.
    @MainActor
    func closeAttempt(
        _ attempt: StudioGenerationAttemptToken,
        on coordinator: StudioGenerationCoordinator,
        lastSaved: IOSStudioInlinePlayerItem?
    ) {
        switch self {
        case .completed, .remaining:
            if let lastSaved {
                coordinator.complete(lastSaved, attempt: attempt)
            } else {
                coordinator.finish(attempt: attempt)
            }
        case .failed(_, let message):
            coordinator.fail(message, attempt: attempt)
        case .cancelled:
            coordinator.finish(attempt: attempt)
        }
    }
}

struct MacLineBatchRequest {
    static let maxLines = 100

    let mode: GenerationMode
    let modelID: String
    let modelTier: String
    let outputSubfolder: String
    let supportsInstructionControl: Bool
    let lines: [String]
    let voice: String?
    let emotion: String?
    let deliveryInstructionCellID: String?
    /// The language every line carries: the Studio selection, or under Auto
    /// the whole batch's language, resolved once over all its lines (U03), so
    /// a short line ("Ja.") is never detected on its own and misread.
    let language: Qwen3SupportedLanguage
    let voiceDescription: String?
    let refAudio: String?
    let refText: String?
    let preparedVoiceID: String?
    /// The clone draft's audio-only intent (G-02): with no `refText`, a saved
    /// voice's stored transcript is not read.
    let ignoresStoredTranscript: Bool
    /// The Studio dock and inline card name for the voice (speaker display
    /// name, brief-derived name or saved voice / reference file name).
    let displayVoiceName: String
    /// One sampling seed shared by every line of the batch (GitHub #30): the
    /// lines of one batch keep a steadier character and pacing than fully
    /// independent draws. The pinned Studio seed when there is one (U11);
    /// otherwise minted per run, so separate batches still differ.
    let batchSeed: UInt64
    /// A retry's own seed for each of its lines (aligned with `lines`), kept
    /// from the batch it retries (`retrySeeds(forLinesAt:failedLines:)`); nil
    /// derives every line's seed from `batchSeed`.
    let lineSeeds: [UInt64]?

    init(
        mode: GenerationMode,
        modelID: String,
        modelTier: String,
        outputSubfolder: String,
        supportsInstructionControl: Bool,
        lines: [String],
        voice: String?,
        emotion: String?,
        deliveryInstructionCellID: String?,
        language: Qwen3SupportedLanguage,
        voiceDescription: String?,
        refAudio: String?,
        refText: String?,
        preparedVoiceID: String?,
        ignoresStoredTranscript: Bool = false,
        displayVoiceName: String,
        batchSeed: UInt64 = UInt64.random(in: UInt64.min ... UInt64.max),
        lineSeeds: [UInt64]? = nil
    ) {
        self.mode = mode
        self.modelID = modelID
        self.modelTier = modelTier
        self.outputSubfolder = outputSubfolder
        self.supportsInstructionControl = supportsInstructionControl
        self.lines = lines
        self.voice = voice
        self.emotion = emotion
        self.deliveryInstructionCellID = deliveryInstructionCellID
        self.language = Qwen3SupportedLanguage.normalized(
            StudioScriptLanguage.resolved(selection: language.rawValue, script: lines.joined(separator: "\n"))
        )
        self.voiceDescription = voiceDescription
        self.refAudio = refAudio
        self.refText = refText
        self.preparedVoiceID = preparedVoiceID
        self.ignoresStoredTranscript = ignoresStoredTranscript
        self.displayVoiceName = displayVoiceName
        self.batchSeed = batchSeed
        self.lineSeeds = lineSeeds?.count == lines.count ? lineSeeds : nil
    }

    /// One line per non-blank row of the editor, trimmed of surrounding spaces.
    /// One take per line. A blank line, or one with nothing to speak (a
    /// separator such as *** or ---), is skipped rather than becoming a take
    /// the model ends without audio, which would stop the batch there (U29).
    static func lines(from text: String) -> [String] {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && SingleTakeScriptBudget.hasSpeakableContent($0) }
    }

    func validationError(isModelAvailable: Bool, recoveryDetail: String) -> String? {
        guard isModelAvailable else { return recoveryDetail }
        if mode == .design && (voiceDescription ?? "").isEmpty {
            return MacInterfaceText.batchNeedsVoiceDescription
        }
        if mode == .clone && refAudio == nil {
            return MacInterfaceText.batchNeedsReference
        }
        // Each line is one take, so a line past the single-take limit (the
        // composer would route it to long-form) is refused before anything
        // runs instead of exhausting its token budget and stopping the batch
        // partway (P01-04).
        if let overLongIndex = lines.firstIndex(where: GenerationTextLimitPolicy.exceedsSingleTake) {
            return MacInterfaceText.batchLineTooLongForOneTake(lineNumber: overLongIndex + 1)
        }
        return nil
    }

    /// History voice naming: custom → speaker, design → brief, clone → saved
    /// voice name or the reference file stem.
    var historyVoice: String? {
        switch mode {
        case .custom:
            return voice
        case .design:
            return voiceDescription
        case .clone:
            if let voice { return voice }
            if let refAudio {
                return URL(fileURLWithPath: refAudio).deletingPathExtension().lastPathComponent
            }
            return nil
        }
    }

    /// History delivery: custom only when the package supports instructions,
    /// design always, clone never.
    var historyEmotion: String? {
        switch mode {
        case .custom:
            return supportsInstructionControl ? emotion : nil
        case .design:
            return emotion
        case .clone:
            return nil
        }
    }

    var modeLabel: String { MacInterfaceText.modeName(mode) }

    /// The seed of the line at `index`: the batch seed, so the batch keeps one
    /// character (GitHub #30). Sampling is seed-deterministic, so a line the
    /// batch repeats would come out byte-identical on it; each repeat derives
    /// its own seed from the batch seed instead (P11-10), and the batch still
    /// reproduces from its seed.
    func seed(forLineAt index: Int) -> UInt64 {
        guard lines.indices.contains(index) else { return batchSeed }
        if let lineSeeds { return lineSeeds[index] }
        let repeats = lines[..<index].count(where: { $0 == lines[index] })
        return (0..<repeats).reduce(batchSeed) { seed, _ in StudioRetakeSeed.after(seed) }
    }

    /// The seeds of a retry of this batch's lines at `indices`, each line's
    /// own: a retry numbers its lines afresh, so a repeat that never ran
    /// would otherwise take the seed of the copy already saved. Remaining
    /// lines never produced a take, so they keep their seeds. A failed line
    /// failed on its seed and would fail the same way on it again, so its
    /// retry derives a fresh one (U10); retrying again derives again. The
    /// salt keeps a retry's seed off the chain a repeated line draws from.
    func retrySeeds(forLinesAt indices: [Int], failedLines: Bool) -> [UInt64] {
        indices.map { index in
            let lineSeed = self.seed(forLineAt: index)
            return failedLines ? StudioRetakeSeed.after(lineSeed ^ Self.retrySeedSalt) : lineSeed
        }
    }

    private static let retrySeedSalt: UInt64 = 0x5245_5452_5953_4544 // "RETRYSED"

    /// Both serial and parallel submissions allocate the take and its output together.
    func generationRequest(lineIndex: Int, directory: URL, date: Date = Date()) -> GenerationRequest? {
        guard lines.indices.contains(lineIndex) else { return nil }
        let id = UUID()
        let name = GenerationOutputFileName.batchName(generationID: id, date: date)
        return generationRequest(
            line: lines[lineIndex], outputPath: directory.appendingPathComponent(name).path,
            generationID: id, lineIndex: lineIndex
        )
    }

    /// The engine request for one line through `MacStudioGenerationRequestFactory`
    /// (streaming, the line's seed, a fresh generation
    /// identity). `lineIndex` is the line's position in the batch, which picks
    /// its seed (`seed(forLineAt:)`); without one the line takes the batch
    /// seed. Nil only for a clone line without a reference or a custom line
    /// without a speaker, which the configuration never produces.
    func generationRequest(
        line: String,
        outputPath: String,
        generationID: UUID = UUID(),
        lineIndex: Int? = nil
    ) -> GenerationRequest? {
        let lineSeed = lineIndex.map(seed(forLineAt:)) ?? batchSeed
        switch mode {
        case .custom:
            guard let voice else { return nil }
            return MacStudioGenerationRequestFactory.customVoice(
                modelID: modelID,
                text: line,
                outputPath: outputPath,
                language: language,
                speakerID: voice,
                deliveryStyle: supportsInstructionControl ? (emotion ?? EmotionPreset.neutralPresetInstruction) : nil,
                deliveryInstructionCellID: deliveryInstructionCellID,
                seed: lineSeed,
                generationID: generationID
            )
        case .design:
            return MacStudioGenerationRequestFactory.voiceDesign(
                modelID: modelID,
                text: line,
                outputPath: outputPath,
                language: language,
                voiceDescription: voiceDescription ?? "",
                deliveryStyle: emotion ?? EmotionPreset.neutralPresetInstruction,
                seed: lineSeed,
                generationID: generationID
            )
        case .clone:
            return MacStudioGenerationRequestFactory.voiceClone(
                modelID: modelID,
                text: line,
                outputPath: outputPath,
                language: language,
                referenceAudioPath: refAudio,
                referenceTranscript: refText,
                preparedVoiceID: preparedVoiceID,
                ignoresStoredTranscript: ignoresStoredTranscript,
                seed: lineSeed,
                generationID: generationID
            )
        }
    }
}
