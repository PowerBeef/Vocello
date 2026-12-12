import Foundation
import QwenVoiceCore
import XCTest

/// A8: what the batch sheet takes from a dropped file, and why it refuses one.
final class MacBatchDroppedTextFileTests: XCTestCase {
    private func file(named name: String, bytes: [UInt8]) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacBatchDroppedTextFile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    func testTheExtensionIsComparedWithoutRegardToCase() throws {
        for name in ["script.txt", "SCRIPT.TXT", "Script.Txt"] {
            let url = try file(named: name, bytes: Array("Line one\nLine two".utf8))
            XCTAssertEqual(MacBatchDroppedTextFile.read(url), .success("Line one\nLine two"), name)
        }
    }

    func testUnicodeTextIsDecodedByItsByteOrderMark() throws {
        let script = "Élan — 日本語"
        let utf8Marked = try file(named: "utf8.txt", bytes: [0xEF, 0xBB, 0xBF] + Array(script.utf8))
        XCTAssertEqual(MacBatchDroppedTextFile.read(utf8Marked), .success(script), "The mark is not part of the script")

        let littleEndian = script.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let utf16LE = try file(named: "utf16le.txt", bytes: [0xFF, 0xFE] + littleEndian)
        XCTAssertEqual(MacBatchDroppedTextFile.read(utf16LE), .success(script))

        let bigEndian = script.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        let utf16BE = try file(named: "utf16be.txt", bytes: [0xFE, 0xFF] + bigEndian)
        XCTAssertEqual(MacBatchDroppedTextFile.read(utf16BE), .success(script))
    }

    func testAFileThatIsNotTakenSaysWhy() throws {
        let markdown = try file(named: "script.md", bytes: Array("Line one".utf8))
        XCTAssertEqual(MacBatchDroppedTextFile.read(markdown), .failure(.notPlainText))

        let missing = markdown.deletingLastPathComponent().appendingPathComponent("missing.txt")
        XCTAssertEqual(MacBatchDroppedTextFile.read(missing), .failure(.unreadable))

        let blank = try file(named: "blank.txt", bytes: Array(" \n\t\n".utf8))
        XCTAssertEqual(MacBatchDroppedTextFile.read(blank), .failure(.empty))

        // "café" in Latin-1, with no byte order mark and no recorded encoding:
        // the bytes are not valid UTF-8 and nothing says what they are.
        let latin1 = try file(named: "latin1.txt", bytes: [0x63, 0x61, 0x66, 0xE9])
        XCTAssertEqual(MacBatchDroppedTextFile.read(latin1), .failure(.unknownEncoding))
    }

    /// UTF-16 and UTF-32 without a byte order mark are, for Latin text, valid
    /// UTF-8 with a NUL between the letters. That is refused, never handed to
    /// the sheet as a script with NUL characters in it.
    func testUnicodeTextWithoutAByteOrderMarkIsRefusedNotReadAsNULInterleavedText() throws {
        let script = "Line one\nLine two"
        let littleEndian = script.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let bigEndian = script.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
        let utf32LittleEndian = script.unicodeScalars.flatMap { scalar -> [UInt8] in
            [UInt8(scalar.value & 0xFF), UInt8((scalar.value >> 8) & 0xFF), 0, 0]
        }
        // The premise: without the mark these bytes do decode as UTF-8.
        XCTAssertNotNil(String(data: Data(littleEndian), encoding: .utf8))
        XCTAssertNotNil(String(data: Data(bigEndian), encoding: .utf8))

        let unmarked: [(name: String, bytes: [UInt8])] = [
            ("utf16le.txt", littleEndian), ("utf16be.txt", bigEndian), ("utf32le.txt", utf32LittleEndian),
        ]
        for (name, bytes) in unmarked {
            let url = try file(named: name, bytes: bytes)
            XCTAssertEqual(MacBatchDroppedTextFile.read(url), .failure(.unknownEncoding), name)
        }

        // A NUL inside otherwise ordinary UTF-8 is refused for the same reason.
        let embedded = try file(named: "embedded.txt", bytes: Array("Line".utf8) + [0x00] + Array("one".utf8))
        XCTAssertEqual(MacBatchDroppedTextFile.read(embedded), .failure(.unknownEncoding))

        // The same text with its mark is still read.
        let marked = try file(named: "marked.txt", bytes: [0xFF, 0xFE] + littleEndian)
        XCTAssertEqual(MacBatchDroppedTextFile.read(marked), .success(script))
    }
}

/// The pure half of the macOS line batch (`MacLineBatchRequest`, items and
/// outcome): line splitting, validation, History naming, the per-line engine
/// request, the retry derivations and the terminal Studio transition, all
/// without an engine.
@MainActor
final class MacLineBatchRunnerTests: XCTestCase {
    private let suiteName = "vocello.tests.MacLineBatchRunner"

    override func setUp() async throws {
        try await super.setUp()
        let suiteName = suiteName
        await MainActor.run {
            let defaults = UserDefaults(suiteName: suiteName)!
            defaults.removePersistentDomain(forName: suiteName)
            MacInterfaceLanguage.bootstrap(IOSAppLanguage(
                defaults: defaults,
                bundle: Bundle(for: MacLineBatchRunnerTests.self),
                preferredLanguages: { ["en-CA"] }
            ))
        }
    }

    override func tearDown() async throws {
        let suiteName = suiteName
        await MainActor.run {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            MacInterfaceLanguage.bootstrap(IOSAppLanguage())
        }
        try await super.tearDown()
    }

    private func makeRequest(
        mode: GenerationMode,
        lines: [String] = ["Line one", "Line two"],
        supportsInstructionControl: Bool = true,
        voice: String? = "ryan",
        emotion: String? = "Cheerful and bright",
        deliveryInstructionCellID: String? = "happy.strong",
        voiceDescription: String? = "A warm narrator",
        refAudio: String? = "/tmp/reference.wav",
        refText: String? = "Reference transcript",
        preparedVoiceID: String? = "prepared-voice",
        batchSeed: UInt64 = 42,
        lineSeeds: [UInt64]? = nil
    ) -> MacLineBatchRequest {
        MacLineBatchRequest(
            mode: mode,
            modelID: "model-\(mode.rawValue)",
            modelTier: "speed",
            outputSubfolder: "batch",
            supportsInstructionControl: supportsInstructionControl,
            lines: lines,
            voice: voice,
            emotion: emotion,
            deliveryInstructionCellID: deliveryInstructionCellID,
            language: .french,
            voiceDescription: voiceDescription,
            refAudio: refAudio,
            refText: refText,
            preparedVoiceID: preparedVoiceID,
            displayVoiceName: "Ryan",
            batchSeed: batchSeed,
            lineSeeds: lineSeeds
        )
    }

    // MARK: - Lines

    func testLinesSplitOnNewlinesTrimSpacesAndDropBlankRows() {
        let lines = MacLineBatchRequest.lines(from: "  First line \n\n\tSecond line\r\n   \nThird")
        XCTAssertEqual(lines, ["First line", "Second line", "Third"])
        XCTAssertEqual(MacLineBatchRequest.lines(from: "\n \n"), [])
    }

    /// U29: a separator line has nothing to speak; it is skipped instead of
    /// becoming a take the model ends without audio, which stops the batch.
    func testSeparatorLinesWithNothingToSpeakAreSkipped() {
        let lines = MacLineBatchRequest.lines(from: "Chapter one.\n***\n---\n…\nChapter two.\n第二章")
        XCTAssertEqual(lines, ["Chapter one.", "Chapter two.", "第二章"])
    }

    // MARK: - Validation

    func testValidationReportsRecoveryDetailWhenTheModelIsMissing() {
        let request = makeRequest(mode: .custom)
        XCTAssertEqual(
            request.validationError(isModelAvailable: false, recoveryDetail: "Install the package"),
            "Install the package"
        )
        XCTAssertNil(request.validationError(isModelAvailable: true, recoveryDetail: "Install the package"))
    }

    func testValidationRequiresADesignBriefAndACloneReference() {
        XCTAssertEqual(
            makeRequest(mode: .design, voiceDescription: "").validationError(isModelAvailable: true, recoveryDetail: ""),
            MacInterfaceText.batchNeedsVoiceDescription
        )
        XCTAssertNil(makeRequest(mode: .design).validationError(isModelAvailable: true, recoveryDetail: ""))
        XCTAssertEqual(
            makeRequest(mode: .clone, refAudio: nil).validationError(isModelAvailable: true, recoveryDetail: ""),
            MacInterfaceText.batchNeedsReference
        )
        XCTAssertNil(makeRequest(mode: .clone).validationError(isModelAvailable: true, recoveryDetail: ""))
    }

    /// P01-04: each line is one take, so a line past the single-take limit is
    /// refused, naming it, before the first take runs.
    func testValidationRefusesALinePastTheSingleTakeLimit() {
        let atLimit = String(repeating: "a", count: 900)
        XCTAssertNil(
            makeRequest(mode: .custom, lines: ["Short line", atLimit, String(repeating: "火", count: 300)])
                .validationError(isModelAvailable: true, recoveryDetail: "")
        )
        for mode in [GenerationMode.custom, .design, .clone] {
            XCTAssertEqual(
                makeRequest(mode: mode, lines: ["Short line", String(repeating: "word ", count: 500), atLimit + "a"])
                    .validationError(isModelAvailable: true, recoveryDetail: ""),
                MacInterfaceText.batchLineTooLongForOneTake(lineNumber: 2),
                mode.rawValue
            )
        }
        // A CJK line weighs three per character, as in the composer.
        XCTAssertEqual(
            makeRequest(mode: .custom, lines: [String(repeating: "火", count: 301)])
                .validationError(isModelAvailable: true, recoveryDetail: ""),
            MacInterfaceText.batchLineTooLongForOneTake(lineNumber: 1)
        )
        // The model and the mode's own inputs are reported first.
        XCTAssertEqual(
            makeRequest(mode: .design, lines: [atLimit + "a"], voiceDescription: "")
                .validationError(isModelAvailable: true, recoveryDetail: ""),
            MacInterfaceText.batchNeedsVoiceDescription
        )
    }

    // MARK: - History naming

    func testHistoryVoiceAndEmotionFollowTheModeRules() {
        XCTAssertEqual(makeRequest(mode: .custom).historyVoice, "ryan")
        XCTAssertEqual(makeRequest(mode: .custom).historyEmotion, "Cheerful and bright")
        XCTAssertNil(makeRequest(mode: .custom, supportsInstructionControl: false).historyEmotion)

        XCTAssertEqual(makeRequest(mode: .design).historyVoice, "A warm narrator")
        XCTAssertEqual(makeRequest(mode: .design).historyEmotion, "Cheerful and bright")

        XCTAssertEqual(makeRequest(mode: .clone, voice: "Saved Voice").historyVoice, "Saved Voice")
        XCTAssertEqual(makeRequest(mode: .clone, voice: nil, refAudio: "/tmp/clips/my_reference.wav").historyVoice, "my_reference")
        XCTAssertNil(makeRequest(mode: .clone, voice: nil, refAudio: nil).historyVoice)
        XCTAssertNil(makeRequest(mode: .clone).historyEmotion)
    }

    // MARK: - Engine requests

    func testCustomLineRequestCarriesTheBatchSeedLanguageAndDelivery() throws {
        let generationID = UUID()
        let request = try XCTUnwrap(
            makeRequest(mode: .custom).generationRequest(line: "Line one", outputPath: "/tmp/line1.wav", generationID: generationID)
        )
        XCTAssertEqual(request.mode, .custom)
        XCTAssertEqual(request.modelID, "model-custom")
        XCTAssertEqual(request.text, "Line one")
        XCTAssertEqual(request.outputPath, "/tmp/line1.wav")
        XCTAssertEqual(request.generationID, generationID)
        XCTAssertEqual(request.seed, 42)
        XCTAssertEqual(request.languageHint, Qwen3SupportedLanguage.french.rawValue)
        XCTAssertTrue(request.shouldStream)
        XCTAssertEqual(request.deliveryInstructionCellID, "happy.strong")
        guard case .custom(let speakerID, let deliveryStyle) = request.payload else {
            return XCTFail("Expected a custom payload")
        }
        XCTAssertEqual(speakerID, "ryan")
        XCTAssertEqual(deliveryStyle, "Cheerful and bright")
    }

    func testCustomLineRequestDropsDeliveryWhenThePackageHasNoInstructionControl() throws {
        let request = try XCTUnwrap(
            makeRequest(mode: .custom, supportsInstructionControl: false)
                .generationRequest(line: "Line one", outputPath: "/tmp/line1.wav")
        )
        XCTAssertNil(request.deliveryInstructionCellID)
        guard case .custom(_, let deliveryStyle) = request.payload else {
            return XCTFail("Expected a custom payload")
        }
        XCTAssertNil(deliveryStyle)
    }

    func testEveryLineOfABatchSharesOneSeedAndGetsItsOwnIdentity() throws {
        let request = makeRequest(mode: .design, batchSeed: 7)
        let first = try XCTUnwrap(request.generationRequest(line: "Line one", outputPath: "/tmp/1.wav"))
        let second = try XCTUnwrap(request.generationRequest(line: "Line two", outputPath: "/tmp/2.wav"))
        XCTAssertEqual(first.seed, 7)
        XCTAssertEqual(second.seed, 7)
        XCTAssertNotEqual(first.generationID, second.generationID)
        guard case .design(let brief, let deliveryStyle) = first.payload else {
            return XCTFail("Expected a design payload")
        }
        XCTAssertEqual(brief, "A warm narrator")
        XCTAssertEqual(deliveryStyle, "Cheerful and bright")
    }

    /// U03: under Auto the batch resolves one language over all its lines, so
    /// a line too short to detect on its own ("Ja.") is never sent as English.
    func testAutoResolvesOneLanguageForTheWholeBatch() throws {
        let lines = [
            "Ja.",
            "Nein, danke.",
            "Wir sehen uns morgen früh am Bahnhof, und danach fahren wir zusammen nach Hause.",
        ]
        let request = MacLineBatchRequest(
            mode: .custom,
            modelID: "model-custom",
            modelTier: "speed",
            outputSubfolder: "batch",
            supportsInstructionControl: true,
            lines: lines,
            voice: "ryan",
            emotion: nil,
            deliveryInstructionCellID: nil,
            language: .auto,
            voiceDescription: nil,
            refAudio: nil,
            refText: nil,
            preparedVoiceID: nil,
            displayVoiceName: "Ryan",
            batchSeed: 42
        )
        XCTAssertEqual(request.language, .german)
        for (index, line) in lines.enumerated() {
            let lineRequest = try XCTUnwrap(
                request.generationRequest(line: line, outputPath: "/tmp/\(index).wav", lineIndex: index)
            )
            XCTAssertEqual(lineRequest.languageHint, Qwen3SupportedLanguage.german.rawValue, line)
        }
        XCTAssertEqual(makeRequest(mode: .custom).language, .french, "An explicit selection is kept")
    }

    /// P11-10: the batch keeps one seed (GitHub #30), but a repeated line
    /// derives its own from it, so repeats are distinct takes that still
    /// reproduce from the batch seed.
    func testARepeatedLineDerivesItsOwnSeedFromTheBatchSeed() throws {
        let request = makeRequest(
            mode: .custom,
            lines: ["Welcome back.", "Welcome back.", "Another line.", "Welcome back."],
            batchSeed: 42
        )
        let first = StudioRetakeSeed.after(42)
        XCTAssertEqual((0..<4).map(request.seed(forLineAt:)), [42, first, 42, StudioRetakeSeed.after(first)])
        XCTAssertNotEqual(first, 42)
        let repeated = try XCTUnwrap(
            request.generationRequest(line: "Welcome back.", outputPath: "/tmp/2.wav", lineIndex: 1)
        )
        XCTAssertEqual(repeated.seed, first)
        XCTAssertEqual(
            request.generationRequest(line: "Welcome back.", outputPath: "/tmp/1.wav")?.seed,
            42,
            "Without a position a line takes the batch seed"
        )
    }

    /// U10: a retry keeps each remaining line's own seed; a failed line failed
    /// on its seed, so its retry derives a fresh one. A retry numbers its lines
    /// afresh, so a repeat that never ran keeps its repeat seed rather than
    /// taking the seed of the copy already saved.
    func testARetryKeepsEachLineSeedAndDerivesAFreshOneForAFailedLine() throws {
        let request = makeRequest(mode: .design, lines: ["Welcome back.", "Welcome back.", "Goodbye."], batchSeed: 7)
        let repeatSeed = StudioRetakeSeed.after(7)

        let remaining = request.retrySeeds(forLinesAt: [1, 2], failedLines: false)
        XCTAssertEqual(remaining, [repeatSeed, 7])
        let remainingRetry = makeRequest(
            mode: .design,
            lines: ["Welcome back.", "Goodbye."],
            batchSeed: 7,
            lineSeeds: remaining
        )
        XCTAssertEqual(
            try XCTUnwrap(remainingRetry.generationRequest(line: "Welcome back.", outputPath: "/tmp/1.wav", lineIndex: 0)).seed,
            repeatSeed,
            "The retried repeat is not the saved first copy again"
        )

        let failed = request.retrySeeds(forLinesAt: [0], failedLines: true)
        XCTAssertEqual(failed.count, 1)
        XCTAssertNotEqual(failed[0], 7)
        XCTAssertNotEqual(failed[0], repeatSeed, "Nor is it a repeated line's seed")
        XCTAssertEqual(failed, request.retrySeeds(forLinesAt: [0], failedLines: true), "A retry's seeds reproduce")
        let failedRetry = makeRequest(mode: .design, lines: ["Welcome back."], batchSeed: 7, lineSeeds: failed)
        XCTAssertNotEqual(
            failedRetry.retrySeeds(forLinesAt: [0], failedLines: true),
            failed,
            "Retrying again draws again"
        )
        XCTAssertNil(
            makeRequest(mode: .design, lines: ["One", "Two"], lineSeeds: [1]).lineSeeds,
            "Seeds that do not match the lines are ignored"
        )
    }

    func testFourSimultaneousSubmissionsBindEachFinalPathToItsRequestIdentity() throws {
        let date = Date(timeIntervalSince1970: 1_788_888_888)
        let lines = Array(repeating: "Same line.", count: 4)
        let directory = FileManager.default.temporaryDirectory
        let batch = makeRequest(mode: .custom, lines: lines)
        let requests = try lines.indices.map { index in
            try XCTUnwrap(batch.generationRequest(lineIndex: index, directory: directory, date: date))
        }
        XCTAssertEqual(Set(requests.map(\.outputPath)).count, 4)
        XCTAssertNoThrow(try GenerationRequest.validateBatchDestinations(requests))
        for request in requests {
            let id = try XCTUnwrap(request.generationID)
            XCTAssertTrue(request.outputPath.hasSuffix(GenerationOutputFileName.batchName(generationID: id, date: date)))
            XCTAssertFalse(request.outputPath.contains(lines[0]))
        }
    }

    func testMixedRetriesKeepAllOriginalRowsAndOnlyAdvanceTheFailedSeeds() throws {
        let lines = ["Repeat.", "Saved.", "Repeat.", "Unattempted."]
        let original = makeRequest(mode: .custom, lines: lines, batchSeed: 7)
        let rows = lines.enumerated().map { index, line in
            MacLineBatchItem(index: index, line: line, status: .pending)
        }
        var first = rows
        first[0].status = .failed(message: "first")
        first[1].status = .saved(audioPath: "saved.wav")
        first[2].status = .failed(message: "second")
        let retry = try XCTUnwrap(MacLineBatchRetry(
            previous: original, outcome: .failed(items: first, message: "failure"), failedLines: true
        ))
        XCTAssertEqual(retry.indices, [0, 2])
        XCTAssertEqual(retry.items.map(\.id), rows.map(\.id))
        XCTAssertEqual(retry.items[1], first[1])
        XCTAssertEqual(retry.items[3], first[3])
        XCTAssertEqual(MacLineBatchRetry.endOfWave(from: 0, limit: 4, width: 4, selected: retry.indices), 1)
        XCTAssertEqual(MacLineBatchRetry.endOfWave(from: 2, limit: 4, width: 4, selected: retry.indices), 3)
        XCTAssertNotEqual(retry.seeds[0], retry.seeds[2])
        XCTAssertEqual(retry.seeds[3], original.seed(forLineAt: 3))
        var second = retry.items
        second[0].status = .saved(audioPath: "new.wav")
        second[2].status = .failed(message: "still failed")
        let retried = makeRequest(mode: .custom, lines: lines, batchSeed: 7, lineSeeds: retry.seeds)
        let keepGoing = try XCTUnwrap(MacLineBatchRetry(
            previous: retried, outcome: .failed(items: second, message: "failure"), failedLines: false
        ))
        XCTAssertEqual(keepGoing.indices, [3])
        XCTAssertEqual(keepGoing.seeds, retry.seeds)
        XCTAssertEqual(keepGoing.items, second)
        let again = try XCTUnwrap(MacLineBatchRetry(
            previous: retried, outcome: .failed(items: second, message: "failure"), failedLines: true
        ))
        XCTAssertEqual(again.indices, [2])
        XCTAssertNotEqual(again.seeds[2], retry.seeds[2])
        XCTAssertEqual(again.items.map(\.id), rows.map(\.id))
        second[2].status = .saved(audioPath: "retry.wav")
        let partial = MacLineBatchOutcome.afterSuccessfulSelection(second)
        guard case .remaining = partial else { return XCTFail("A successful subset is not a cancellation") }
        XCTAssertEqual(partial.retryRemainingItems.map(\.index), [3])
        second[3].status = .saved(audioPath: "remaining.wav")
        guard case .completed = MacLineBatchOutcome.afterSuccessfulSelection(second) else { return XCTFail() }
        var reversed = first
        reversed[3].status = .saved(audioPath: "remaining.wav")
        let remainingFirst = MacLineBatchOutcome.afterSuccessfulSelection(reversed)
        XCTAssertEqual(remainingFirst.retryFailedItems.map(\.index), [0, 2])
        XCTAssertTrue(remainingFirst.retryRemainingItems.isEmpty)
    }

    func testOutcomeRetryItemsKeepTheirBatchPositions() {
        let items = [
            MacLineBatchItem(index: 0, line: "Saved", status: .saved(audioPath: "/tmp/saved.wav")),
            MacLineBatchItem(index: 1, line: "Failed", status: .failed(message: "boom")),
            MacLineBatchItem(index: 2, line: "Cancelled", status: .cancelled),
        ]
        let outcome = MacLineBatchOutcome.cancelled(items: items, restartFailedMessage: nil)
        XCTAssertEqual(outcome.retryRemainingItems.map(\.index), [2])
        XCTAssertEqual(outcome.retryFailedItems.map(\.index), [1])
    }

    func testCloneLineRequestCarriesTheReferenceAndPreparedVoice() throws {
        let request = try XCTUnwrap(
            makeRequest(mode: .clone).generationRequest(line: "Line one", outputPath: "/tmp/1.wav")
        )
        guard case .clone(let reference) = request.payload else {
            return XCTFail("Expected a clone payload")
        }
        XCTAssertEqual(reference.audioPath, "/tmp/reference.wav")
        XCTAssertEqual(reference.transcript, "Reference transcript")
        XCTAssertEqual(reference.preparedVoiceID, "prepared-voice")
        XCTAssertFalse(reference.ignoresStoredTranscript, "A batch that never stated audio-only keeps the stored transcript")
        // G-02: the Studio batch states the draft's intent, and every line carries it.
        let audioOnly = MacLineBatchRequest(
            mode: .clone, modelID: "model-clone", modelTier: "speed", outputSubfolder: "batch",
            supportsInstructionControl: true, lines: ["Line one"], voice: nil, emotion: nil,
            deliveryInstructionCellID: nil, language: .french, voiceDescription: nil,
            refAudio: "/voices/Voice.wav", refText: nil, preparedVoiceID: "Voice", ignoresStoredTranscript: true,
            displayVoiceName: "Voice", batchSeed: 7)
        guard case .clone(let audioOnlyReference)? = audioOnly.generationRequest(line: "Line one", outputPath: "/tmp/1.wav")?.payload else {
            return XCTFail("Expected a clone payload")
        }
        XCTAssertTrue(audioOnlyReference.bypassesStoredTranscript)
        XCTAssertNil(makeRequest(mode: .clone, refAudio: nil).generationRequest(line: "Line one", outputPath: "/tmp/1.wav"))
        XCTAssertNil(makeRequest(mode: .custom, voice: nil).generationRequest(line: "Line one", outputPath: "/tmp/1.wav"))
    }

    // MARK: - Outcomes

    func testOutcomeRetryDerivationsAndSavedPaths() {
        let items = [
            MacLineBatchItem(index: 0, line: "Saved", status: .saved(audioPath: "/tmp/saved.wav")),
            MacLineBatchItem(index: 1, line: "Failed", status: .failed(message: "boom")),
            MacLineBatchItem(index: 2, line: "Cancelled", status: .cancelled),
            MacLineBatchItem(index: 3, line: "Pending", status: .pending),
            MacLineBatchItem(index: 4, line: "Running", status: .running),
        ]
        let outcome = MacLineBatchOutcome.cancelled(items: items, restartFailedMessage: nil)
        XCTAssertEqual(outcome.items.count, 5)
        XCTAssertEqual(outcome.retryRemainingLines, ["Cancelled", "Pending", "Running"])
        XCTAssertEqual(outcome.retryFailedLines, ["Failed"])
        XCTAssertEqual(outcome.savedAudioPaths, ["/tmp/saved.wav"])
        XCTAssertTrue(items[0].isSaved)
        XCTAssertEqual(items[0].audioPath, "/tmp/saved.wav")
        XCTAssertFalse(items[1].isSaved)
        XCTAssertNil(items[1].audioPath)

        XCTAssertEqual(MacLineBatchOutcome.completed(items: items).retryFailedLines, ["Failed"])
        XCTAssertEqual(MacLineBatchOutcome.failed(items: items, message: "boom").savedAudioPaths, ["/tmp/saved.wav"])
    }

    // MARK: - Terminal transition (A14-01)

    func testSparseRetryProtectsTheLastSelectedSaveAndFinishesItsAttemptOnce() async throws {
        let coordinator = StudioGenerationCoordinator(mode: .custom)
        let attempt = try XCTUnwrap(coordinator.start(live: nil))
        let rows = [
            MacLineBatchItem(index: 0, line: "first", status: .pending),
            MacLineBatchItem(index: 1, line: "second", status: .saved(audioPath: "existing.wav"))
        ]
        XCTAssertFalse(MacLineBatchRetry.admitPublication(at: 1, selected: [0], coordinator: coordinator, attempt: attempt))
        XCTAssertTrue(MacLineBatchRetry.admitPublication(at: 0, selected: [0], coordinator: coordinator, attempt: attempt))
        await Task.yield()
        XCTAssertNil(coordinator.requestCancellation(), "an in-flight save is already final")
        var saved = rows
        saved[0].status = .saved(audioPath: "retry.wav")
        let outcome = MacLineBatchOutcome.afterSuccessfulSelection(saved)
        XCTAssertEqual(outcome.savedAudioPaths, ["retry.wav", "existing.wav"])
        outcome.closeAttempt(attempt, on: coordinator, lastSaved: nil)
        XCTAssertNil(coordinator.activeAttempt)
        let next = try XCTUnwrap(coordinator.start(live: nil))
        outcome.closeAttempt(attempt, on: coordinator, lastSaved: nil)
        XCTAssertEqual(coordinator.activeAttempt, next)
    }

    /// A batch the engine cancelled itself (memory pressure) never went
    /// through the runner's cancel, so no barrier will close its attempt: the
    /// outcome must, or the mode stays generating and refuses every start.
    func testABatchTheEngineCancelledClosesItsStudioAttempt() throws {
        let coordinator = StudioGenerationCoordinator(mode: .custom)
        let attempt = try XCTUnwrap(coordinator.start(live: nil))

        MacLineBatchOutcome.cancelled(items: [], restartFailedMessage: nil)
            .closeAttempt(attempt, on: coordinator, lastSaved: nil)

        XCTAssertFalse(coordinator.isGenerating)
        XCTAssertNil(coordinator.activeAttempt)
        XCTAssertNil(coordinator.errorMessage)
        XCTAssertNil(coordinator.lastCompletedOutput)
        XCTAssertNotNil(coordinator.start(live: nil), "The next take is no longer refused as busy")
    }

    /// A user cancellation stays nonterminal until the engine barrier reports.
    func testAUserCancelledBatchLeavesItsAttemptToTheEngineBarrier() throws {
        let coordinator = StudioGenerationCoordinator(mode: .design)
        let attempt = try XCTUnwrap(coordinator.start(live: nil))
        XCTAssertEqual(coordinator.requestCancellation(), attempt)

        MacLineBatchOutcome.cancelled(items: [], restartFailedMessage: nil)
            .closeAttempt(attempt, on: coordinator, lastSaved: nil)

        XCTAssertTrue(coordinator.isGenerating, "Only the barrier ends a user cancellation")
        XCTAssertTrue(coordinator.completeCancellation(attempt: attempt))
        XCTAssertFalse(coordinator.isGenerating)
    }

    func testACompletedBatchShowsItsLastLineAndAFailedOneItsMessage() throws {
        let completed = StudioGenerationCoordinator(mode: .clone)
        let completedAttempt = try XCTUnwrap(completed.start(live: nil))
        let lastSaved = IOSStudioInlinePlayerItem(
            generationID: UUID(),
            audioURL: URL(fileURLWithPath: "/nonexistent/batch-line-two.wav"),
            voiceName: "Ryan",
            modeLabel: "Voice Cloning",
            mode: .clone,
            transcript: "Line two",
            waveformSeed: 3,
            autoplay: false
        )
        MacLineBatchOutcome.completed(items: []).closeAttempt(completedAttempt, on: completed, lastSaved: lastSaved)
        XCTAssertFalse(completed.isGenerating)
        XCTAssertEqual(completed.lastCompletedOutput, lastSaved)

        let failed = StudioGenerationCoordinator(mode: .clone)
        let failedAttempt = try XCTUnwrap(failed.start(live: nil))
        MacLineBatchOutcome.failed(items: [], message: "Line two failed.")
            .closeAttempt(failedAttempt, on: failed, lastSaved: lastSaved)
        XCTAssertFalse(failed.isGenerating)
        XCTAssertEqual(failed.errorMessage, "Line two failed.")
        XCTAssertNil(failed.lastCompletedOutput)
    }

    func testProgressFractionIsBoundedByTheTotal() {
        XCTAssertEqual(MacLineBatchProgress().fraction, 0)
        XCTAssertEqual(MacLineBatchProgress(completedCount: 1, totalCount: 4).fraction, 0.25)
        XCTAssertEqual(MacLineBatchProgress(completedCount: 9, totalCount: 4).fraction, 1)
    }
}
