import Foundation
import QwenVoiceCore
import XCTest
@testable import VocelloCLICore

/// RF-27: agents send generation requests as JSON objects that go through the
/// command line's own parser, and a client request id makes a request
/// idempotent across processes.
final class CLIRequestTests: XCTestCase {
    private static func published(_ url: URL) throws -> CLIJSONValue {
        let hash = try SamplingTakeEvidence.sha256FileDigest(at: url)
        return .object(["audioPath": .string(url.path), "outputWAVDigest": .string(hash)])
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CLIRequest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func json(_ text: String) throws -> CLIJSONValue {
        try JSONDecoder().decode(CLIJSONValue.self, from: Data(text.utf8))
    }

    // MARK: - Requests

    func testARequestBecomesStrictGenerateArguments() throws {
        let parsed = try CLIGenerateRequest.parse(try json("""
            {"mode":"clone","text":"--looks like a flag","voice":"Nora","confirmConsent":true,"appDelivery":false,
             "seed":18446744073709551615,"stream":false,"variation":"balanced","clientRequestID":"agent-7"}
            """))
        XCTAssertEqual(parsed.clientRequestID, "agent-7")
        let args = try CLIParser.args(parsed.argv, for: "generate")
        XCTAssertEqual(args.string("mode"), "clone")
        XCTAssertEqual(args.string("text"), "--looks like a flag", "a value that starts with -- stays a value")
        XCTAssertEqual(args.string("seed"), "18446744073709551615")
        XCTAssertTrue(args.flag("confirm-consent"))
        XCTAssertFalse(args.flag("app-delivery"))
        XCTAssertTrue(args.flag("no-stream"), "stream: false")
        XCTAssertFalse(parsed.argv.contains { $0.contains("agent-7") }, "the id is not a generate option")
        XCTAssertEqual(try CLIGenerateRequest.parse(try json(#"{"seed":"42"}"#)).argv, ["--seed=42"])
        XCTAssertNil(try CLIGenerateRequest.parse(try json(#"{"clientRequestID":null}"#)).clientRequestID,
                     "null means absent, as for every field")
    }

    func testARequestIsRefusedForWhatTheCommandLineWouldRefuse() throws {
        func refusal(_ text: String) -> CLIError? {
            do {
                let parsed = try CLIGenerateRequest.parse(try json(text))
                _ = try CLIParser.args(parsed.argv, for: "generate")
                return nil
            } catch {
                return error as? CLIError
            }
        }
        XCTAssertEqual(refusal(#"{"txt":"typo"}"#)?.code, .usageError)
        XCTAssertEqual(refusal(#"{"txt":"typo"}"#)?.hint, "did you mean 'text'?")
        XCTAssertEqual(refusal(#"["not","an","object"]"#)?.code, .invalidInput)
        XCTAssertEqual(refusal(#"{"text":42}"#)?.code, .invalidInput)
        XCTAssertEqual(refusal(#"{"seed":-1}"#)?.code, .invalidInput)
        XCTAssertEqual(refusal(#"{"seed":"1.5"}"#)?.code, .invalidInput)
        XCTAssertEqual(refusal(#"{"confirmConsent":"yes"}"#)?.code, .invalidInput)
        XCTAssertEqual(refusal(#"{"text":"-"}"#)?.code, .invalidInput, "stdin carries the requests")
        XCTAssertEqual(refusal(#"{"clientRequestID":"has space"}"#)?.code, .usageError)
        XCTAssertNil(refusal(#"{"text":"Hello","speaker":null}"#), "null means absent")
    }

    func testTheRequestSchemaNamesExactlyTheFieldsARequestTakes() throws {
        let schemaURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("config/cli-contract/v1/generate-request.schema.json")
        let schema = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: schemaURL)) as? [String: Any]
        )
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), CLIGenerateRequest.fieldNames)
        XCTAssertEqual(schema["additionalProperties"] as? Bool, false)
        for (field, option) in CLIGenerateRequest.fields {
            XCTAssertNotNil(
                VocelloCommandTree.spec(at: ["generate"])?.option(named: option.option),
                "\(field) maps to a generate option"
            )
        }
    }

    // MARK: - History takes

    func testATakeNeverReplacesAHistoryTakesAudio() throws {
        let data = URL(fileURLWithPath: "/Users/example/Library/Application Support/QwenVoice", isDirectory: true)
        typealias Destination = GenerateCommand.OutputDestination
        func refused(_ path: String, replaces: Bool = true, folder: String? = nil, history: @escaping (URL) throws -> Bool)
            -> Bool {
            do {
                try GenerateCommand.refuseReplacingTake(
                    Destination(path: path, replacesExistingFile: replaces), dataDir: data, appOutputFolder: folder,
                    isTakeAudio: history
                )
                return false
            } catch {
                XCTAssertEqual((error as? CLIError)?.code, .outputUnavailable)
                return true
            }
        }
        struct Busy: Error {}
        let take = data.appendingPathComponent("outputs/custom/take.wav").path
        XCTAssertTrue(refused("/Users/example/Desktop/take.wav") { _ in true }, "History names it")
        XCTAssertFalse(refused("/Users/example/Desktop/take.wav") { _ in false })
        XCTAssertFalse(refused(take, replaces: false) { _ in throw Busy() }, "a new file is never a take")
        // History unreadable: the app's take folders count as takes.
        XCTAssertTrue(refused(take) { _ in throw Busy() })
        XCTAssertFalse(refused(data.appendingPathComponent("outputs/cli/take.wav").path) { _ in throw Busy() })
        XCTAssertFalse(refused("/Users/example/Desktop/take.wav") { _ in throw Busy() })
        XCTAssertTrue(refused("/Users/example/Takes/Custom/a.wav", folder: "/Users/example/Takes") { _ in throw Busy() })
        // Audit C9: the Mac's default volume ignores letter case, so another spelling of a take
        // folder names the same takes and is protected while the app holds History.
        let respelled = "/Users/example/library/application support/qwenvoice/OUTPUTS/custom/take.wav"
        XCTAssertTrue(refused(respelled) { _ in throw Busy() })
        XCTAssertTrue(refused("/users/example/takes/custom/a.wav", folder: "/Users/example/Takes") { _ in throw Busy() })
        XCTAssertFalse(
            refused("/Users/example/library/application support/qwenvoice/outputs/CLI/take.wav") { _ in throw Busy() },
            "the CLI's own folder stays writable under any spelling"
        )
        XCTAssertTrue(GenerateCommand.isPath("/Data/Outputs/a.wav", inside: "/data/outputs"))
        XCTAssertTrue(GenerateCommand.isPath("/data/outputs/a.wav", inside: "/data/outputs/"))
        XCTAssertFalse(GenerateCommand.isPath("/data/outputs-old/a.wav", inside: "/data/outputs"), "a sibling folder")
        XCTAssertFalse(GenerateCommand.isPath("/data/outputs", inside: "/data/outputs"), "the folder itself is not inside it")
    }

    // MARK: - Identity

    private var contract: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Resources/qwenvoice_contract.json")
    }

    @MainActor
    private func take(_ argv: [String], root: URL) async throws -> GenerateCommand.PreparedTake {
        let args = try CLIParser.args(argv + ["--data-dir=\(root.path)", "--manifest=\(contract.path)"], for: "generate")
        return try await GenerateCommand.prepare(args, interactive: false)
    }

    @MainActor
    private func identity(_ argv: [String], root: URL) async throws -> CLIJSONValue {
        try GenerateCommand.identity(of: try await take(argv, root: root))
    }

    /// Review B1/N7: idempotency compares the take, so text that arrives through a
    /// file is identified by its content, and spellings of one request agree.
    @MainActor
    func testTheIdentityIsTheTakeNotItsSpelling() async throws {
        let root = try makeRoot()
        let script = root.appendingPathComponent("script.txt")
        try "Hello there.".write(to: script, atomically: true, encoding: .utf8)
        let hello = try await identity(["--text", "Hello there."], root: root)
        let fromFile = try await identity(["--text-file", script.path], root: root)
        XCTAssertEqual(fromFile, hello, "a file's text is its content")
        try "Goodbye.".write(to: script, atomically: true, encoding: .utf8)
        let edited = try await identity(["--text-file", script.path], root: root)
        XCTAssertNotEqual(edited, hello, "an edited script is a different request")

        let spelled = try await identity(
            ["--text", "Hello there.", "--variant", "fast", "--seed", "42", "--language", "auto"], root: root
        )
        let respelled = try await identity(
            ["--text", "Hello there.", "--variant", "speed", "--seed", "0042", "--stream"], root: root
        )
        XCTAssertEqual(spelled, respelled, "aliases, number spellings and defaults mean one request")
        let seeded = try await identity(["--text", "Hello there.", "--seed", "42"], root: root)
        XCTAssertNotEqual(seeded, hello)
        let reported = try await identity(["--text", "Hello there.", "--quiet", "--client-request-id", "a"], root: root)
        XCTAssertEqual(reported, hello, "how a command reports is not what it asks for")
        let waiting = try await identity(["--text", "Hello there.", "--wait-for-engine", "--allow-concurrent-engine"], root: root)
        XCTAssertEqual(waiting, hello, "how a take waits for the engine is not what it asks for")
        let elsewhere = try await identity(["--text", "Hello there.", "--line-by-line", "--out-dir", "takes"], root: root)
        let elsewhereAbsolute = try await identity(
            ["--text", "Hello there.", "--line-by-line", "--out-dir", FileManager.default.currentDirectoryPath + "/takes"],
            root: root
        )
        XCTAssertEqual(elsewhere, elsewhereAbsolute, "--out-dir counts as the absolute folder it names")
        let accumulated = try await identity(["--text", "Hello there.", "--no-stream"], root: root)
        XCTAssertNotEqual(accumulated, hello)

        // Review S1: an omitted option is what it resolves to (the app's package,
        // the default speaker), so spelling the default out is the same request;
        // consent never tells two takes apart. Every take samples as Expressive
        // (RF-58), so a retired --variation is the same request too.
        let resolved = try await take(["--text", "Hello there."], root: root)
        let spelledOut = try await identity([
            "--text", "Hello there.", "--variant", resolved.quality ? "quality" : "speed",
            "--variation", "consistent",
            "--speaker", resolved.registry.defaultSpeaker.id, "--confirm-consent",
        ], root: root)
        XCTAssertEqual(spelledOut, hello)
        // RF-59: every mode has one model, so a retired --variant quality is the same request too.
        let retiredVariant = try await identity(["--text", "Hello there.", "--variant", "quality"], root: root)
        XCTAssertFalse(resolved.quality)
        XCTAssertEqual(retiredVariant, hello)
        let relative = try await identity(["--text", "Hello there.", "--out", "take.wav"], root: root)
        let absolute = try await identity(
            ["--text", "Hello there.", "--out", FileManager.default.currentDirectoryPath + "/take.wav"], root: root
        )
        XCTAssertEqual(relative, absolute, "a relative path is the absolute path it names")

        let request = try CLIGenerateRequest.parse(try json(#"{"text":"Hello there.","seed":42,"variant":"speed"}"#))
        let asRequest = try await identity(request.argv, root: root)
        let asCommandLine = try await identity(["--text", "Hello there.", "--seed", "42", "--variant", "speed"], root: root)
        XCTAssertEqual(asRequest, asCommandLine, "a run request and the same generate command line are one request")
    }

    /// Review S4: a request with no text never takes unnamed stdin.
    func testARequestNeverReadsUnnamedStdin() throws {
        let args = try CLIParser.args([], for: "generate")
        var reads = 0
        let piped: () -> String? = {
            reads += 1
            return "Piped text."
        }
        XCTAssertThrowsError(try GenerateCommand.resolveText(args, implicitStdin: false, readImplicitStdin: piped)) {
            XCTAssertEqual(($0 as? CLIError)?.code, .usageError)
        }
        XCTAssertEqual(reads, 0, "stdin is never read for a request")
        XCTAssertEqual(try GenerateCommand.resolveText(args, implicitStdin: true, readImplicitStdin: piped), "Piped text.")
        XCTAssertEqual(reads, 1)
    }

    // MARK: - Ledger

    func testTheLedgerRunsOnceThenReplaysAndRefusesADifferentRequest() throws {
        let ledger = CLIRequestLedger(dataDirectory: try makeRoot())
        let request = try json(#"{"text":"Hello"}"#)
        guard case .fresh(let reservation) = try ledger.claim(id: "job-1", request: request) else {
            return XCTFail("a new id runs")
        }
        guard case .inProgress = try ledger.claim(id: "job-1", request: request) else {
            return XCTFail("the same id while it runs is in progress")
        }
        let take = ledger.directory.appendingPathComponent("sample.wav")
        try Data([1]).write(to: take)
        let result: CLIJSONValue = .object([
            "audioPath": .string(take.path), "seed": "18446744073709551615",
            "outputWAVDigest": .string(try SamplingTakeEvidence.sha256FileDigest(at: take))
        ])
        ledger.complete(reservation, result: result)

        guard case .replay(let stored) = try ledger.claim(id: "job-1", request: request) else {
            return XCTFail("the same id and request replays")
        }
        XCTAssertEqual(stored, result, "a large seed survives storage exactly")
        guard case .conflict = try ledger.claim(id: "job-1", request: try json(#"{"text":"Other"}"#)) else {
            return XCTFail("the same id for another request conflicts")
        }
        let entry = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: ledger.directory, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "json" }
        )
        let mode = try FileManager.default.attributesOfItem(atPath: entry.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600, "a stored result names an output path: private")
        XCTAssertFalse(entry.lastPathComponent.contains("job-1"), "files are named by the id's digest")
    }

    func testAFailedRequestKeepsNothingAndOldEntriesArePruned() throws {
        let ledger = CLIRequestLedger(dataDirectory: try makeRoot())
        let request = try json(#"{"text":"Hello"}"#)
        guard case .fresh(let failed) = try ledger.claim(id: "job-2", request: request) else { return XCTFail() }
        ledger.abandon(failed)
        guard case .fresh(let retry) = try ledger.claim(id: "job-2", request: request) else {
            return XCTFail("a failed request runs again")
        }
        let longAgo = Date(timeIntervalSinceNow: -(CLIRequestLedger.retention + 60))
        XCTAssertTrue(ledger.complete(retry, result: try json(#"{"ok":true}"#), now: longAgo))
        func files() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: ledger.directory.path)
                .filter { !$0.hasPrefix("ledger.") }.sorted()
        }
        XCTAssertEqual(try files().count, 2, "an entry and its lock file")
        guard case .fresh(let next) = try ledger.claim(id: "job-3", request: request) else { return XCTFail() }
        ledger.complete(next, result: try json(#"{"ok":true}"#))
        XCTAssertEqual(try files().count, 2, "the old entry is pruned with its lock file; job-3's remain")
        guard case .fresh(let again) = try ledger.claim(id: "job-2", request: request) else {
            return XCTFail("an entry past retention is pruned, so the id runs again")
        }
        ledger.abandon(again)
        let later = Date(timeIntervalSinceNow: CLIRequestLedger.retention + 3600)
        ledger.prune(now: later, force: true)
        XCTAssertEqual(try files().filter { $0.hasSuffix(".lock") || $0.hasSuffix(".json") }, [],
                       "expired entries and the lock files of ids that kept nothing are pruned")
        XCTAssertThrowsError(try ledger.claim(id: "", request: request))
        XCTAssertThrowsError(try ledger.claim(id: String(repeating: "a", count: 129), request: request))
    }

    /// Review S1, S2, N4: a replay never claims a missing take, a result that
    /// cannot be kept is reported, and a damaged entry fails instead of running again.
    func testTheLedgerFailsClosed() throws {
        let root = try makeRoot()
        let ledger = CLIRequestLedger(dataDirectory: root)
        let request = try json(#"{"text":"Hello"}"#)
        let take = root.appendingPathComponent("take.wav")
        try Data([1]).write(to: take)

        guard case .run(let first) = try ledger.start(id: "job-1", request: request) else { return XCTFail() }
        XCTAssertTrue(ledger.complete(first, result: try Self.published(take)))
        guard case .replay = try ledger.start(id: "job-1", request: request) else { return XCTFail("replays") }
        XCTAssertEqual(code { try ledger.start(id: "job-1", request: try self.json(#"{"text":"Other"}"#)) },
                       .idempotencyConflict)
        try FileManager.default.removeItem(at: take)
        XCTAssertEqual(code { try ledger.start(id: "job-1", request: request) }, .outputMissing,
                       "a replay never claims a take whose file is gone")

        guard case .run(let held) = try ledger.start(id: "job-2", request: request) else { return XCTFail() }
        XCTAssertEqual(code { try ledger.start(id: "job-2", request: request) }, .requestInProgress)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: ledger.directory.path)
        let kept = ledger.complete(held, result: try json(#"{"ok":true}"#))
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: ledger.directory.path)
        XCTAssertFalse(kept, "a result that could not be written is reported")
        guard case .run(let retry) = try ledger.start(id: "job-2", request: request) else {
            return XCTFail("nothing was kept, so the id runs again")
        }
        ledger.abandon(retry)

        let entry = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: ledger.directory, includingPropertiesForKeys: nil)
                .first { $0.pathExtension == "json" }
        )
        try Data("{".utf8).write(to: entry)
        XCTAssertEqual(code { try ledger.start(id: "job-1", request: request) }, .ioError,
                       "a damaged entry fails rather than run a completed request again")
        ledger.prune(now: Date(timeIntervalSinceNow: CLIRequestLedger.retention + 3600), force: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: entry.path), "a damaged entry ages out by its file date")
    }

    func testReplaysRequireOriginalBytesAndARegularFileEvenWithTheSameSize() throws {
        let root = try makeRoot()
        let ledger = CLIRequestLedger(dataDirectory: root)
        let file = root.appendingPathComponent("audio.wav")
        let request: CLIJSONValue = .object(["seed": "12"])
        let words = Data([1, 2, 3, 4])
        try words.write(to: file)
        let receipt = try SamplingTakeEvidence.sha256FileDigest(at: file)
        let report: CLIJSONValue = .object([
            "audioPath": .string(file.path),
            "completionReceipt": .object(["outputWAVDigest": .string(receipt)]),
        ])
        guard case .run(let held) = try ledger.start(id: "take", request: request) else { return XCTFail() }
        XCTAssertTrue(ledger.complete(held, result: report))
        guard case .replay(let stored) = try ledger.start(id: "take", request: request) else { return XCTFail() }
        XCTAssertEqual(stored, report)
        let newer = Data(words.reversed())
        try newer.write(to: file, options: .atomic)
        XCTAssertEqual(code { try ledger.start(id: "take", request: request) }, .outputChanged)
        XCTAssertEqual(try Data(contentsOf: file), newer)
        guard case .run(let lost) = try ledger.start(id: "other", request: request) else { return XCTFail() }
        XCTAssertFalse(ledger.complete(lost, result: report), "a concurrent replacement cannot bind to the old receipt")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertEqual(code { try ledger.start(id: "take", request: request) }, .outputChanged)
    }

    func testLegacyEntryRequiresAnIndependentReceiptAndAcceptsPrivateAliases() throws {
        let root = try makeRoot()
        let ledger = CLIRequestLedger(dataDirectory: root)
        let file = root.appendingPathComponent("recorded.wav")
        try Data([3, 4]).write(to: file)
        let hash = try SamplingTakeEvidence.sha256FileDigest(at: file)
        let request: CLIJSONValue = .object(["take": .object(["out": "/tmp/recorded.wav"])])
        let old: CLIJSONValue = .object(["take": .object(["out": "/private/tmp/recorded.wav"])])
        guard case .run(let token) = try ledger.start(id: "legacy", request: old) else { return XCTFail() }
        let report: CLIJSONValue = .object([
            "audioPath": .string(file.path), "completionReceipt": .object(["outputWAVDigest": .string(hash)]),
        ])
        XCTAssertTrue(ledger.complete(token, result: report))
        let entry = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: ledger.directory, includingPropertiesForKeys: nil
        ).first { $0.pathExtension == "json" })
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: entry)) as? [String: Any])
        json["schemaVersion"] = 1
        json.removeValue(forKey: "outputs")
        try JSONSerialization.data(withJSONObject: json).write(to: entry)
        guard case .replay = try ledger.start(id: "legacy", request: request) else { return XCTFail() }
        json["result"] = ["audioPath": file.path]
        try JSONSerialization.data(withJSONObject: json).write(to: entry)
        XCTAssertEqual(code { try ledger.start(id: "legacy", request: request) }, .outputChanged)
        XCTAssertEqual(code { try ledger.start(id: "legacy", request: .null) }, .idempotencyConflict)
    }

    func testDestinationIdentitySurvivesFileCreationAndAnAliasedParent() throws {
        let root = try makeRoot()
        let dir = root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let link = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        let file = dir.appendingPathComponent("reply.wav")
        let original = CLIRequestLedger.outputPath(file.path, directory: false)
        try Data([1]).write(to: file)
        XCTAssertEqual(CLIRequestLedger.outputPath(file.path, directory: false), original)
        XCTAssertEqual(CLIRequestLedger.outputPath(link.appendingPathComponent("reply.wav").path, directory: false), original)
        XCTAssertEqual(CLIRequestLedger.outputPath("/private/tmp/x.wav", directory: false),
                       CLIRequestLedger.outputPath("/tmp/x.wav", directory: false))
        XCTAssertNotEqual(CLIRequestLedger.outputPath(dir.appendingPathComponent("other.wav").path, directory: false), original)
    }

    func testLongProjectChecksJoinedAndSegmentFilesWithoutPlayingSegmentsTwice() throws {
        let root = try makeRoot()
        let ledger = CLIRequestLedger(dataDirectory: root)
        let joined = root.appendingPathComponent("joined.wav")
        let segment = root.appendingPathComponent("seg.wav")
        try Data([1]).write(to: joined)
        try Data([2]).write(to: segment)
        let digest = try SamplingTakeEvidence.sha256FileDigest(at: joined)
        let report: CLIJSONValue = .object([
            "audioPath": .string(joined.path),
            "longFormAssembly": .object(["outputDigest": .string(digest)]),
            "longFormSegments": .array([try Self.published(segment)])
        ])
        XCTAssertEqual(CLIRequestLedger.audioPaths(of: report), [joined.path])
        guard case .run(let held) = try ledger.start(id: "long", request: .null) else { return XCTFail() }
        XCTAssertTrue(ledger.complete(held, result: report))
        try Data([3]).write(to: segment)
        guard case .run(let concurrent) = try ledger.start(id: "later", request: .null) else { return XCTFail() }
        XCTAssertFalse(ledger.complete(concurrent, result: report))
        guard case .run(let unverifiable) = try ledger.start(id: "no-proof", request: .null) else { return XCTFail() }
        XCTAssertFalse(ledger.complete(unverifiable, result: .object(["audioPath": .string(segment.path)])))
        XCTAssertEqual(code { try ledger.start(id: "long", request: .null) }, .outputChanged)
    }

    func testAReplayChecksEveryTakeItNames() throws {
        let root = try makeRoot()
        let ledger = CLIRequestLedger(dataDirectory: root)
        let request = try json(#"{"text":"Lines"}"#)
        let first = root.appendingPathComponent("0.wav")
        let second = root.appendingPathComponent("1.wav")
        try Data([1]).write(to: first)
        try Data([1]).write(to: second)
        let lines: CLIJSONValue = .object(["items": .array([
            try Self.published(first), try Self.published(second),
        ])])
        XCTAssertEqual(CLIRequestLedger.audioPaths(of: lines), [first.path, second.path])
        guard case .run(let held) = try ledger.start(id: "lines-1", request: request) else { return XCTFail() }
        XCTAssertTrue(ledger.complete(held, result: lines))
        guard case .replay = try ledger.start(id: "lines-1", request: request) else { return XCTFail("replays") }
        try Data([2]).write(to: second)
        XCTAssertEqual(code { try ledger.start(id: "lines-1", request: request) }, .outputChanged)
        try FileManager.default.removeItem(at: second)
        XCTAssertEqual(code { try ledger.start(id: "lines-1", request: request) }, .outputMissing,
                       "a line batch replays only while every take exists")
    }

    /// Audit C7: an entry keeps digests, never script text, and an entry past its retention
    /// goes when the next request is claimed, not only when one completes.
    func testTheLedgerKeepsNoScriptTextAndPrunesWhenARequestIsClaimed() throws {
        let root = try makeRoot()
        let ledger = CLIRequestLedger(dataDirectory: root)
        let request = try json(#"{"text":"Lines"}"#)
        let take = root.appendingPathComponent("0.wav")
        try Data([1]).write(to: take)
        let line = "A sentence only this fixture speaks."
        let lines: CLIJSONValue = .object([
            "lineByLine": true,
            "items": .array([.object([
                "index": 0, "text": .string(line), "audioPath": .string(take.path),
                "outputWAVDigest": .string(try SamplingTakeEvidence.sha256FileDigest(at: take))
            ])]),
        ])
        let longAgo = Date(timeIntervalSinceNow: -(CLIRequestLedger.retention + 60))
        guard case .run(let held) = try ledger.start(id: "lines-2", request: request) else { return XCTFail() }
        XCTAssertTrue(ledger.complete(held, result: lines, now: longAgo))

        func entries() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(at: ledger.directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        }
        let entry = try XCTUnwrap(try entries().first)
        let stored = try String(contentsOf: entry, encoding: .utf8)
        XCTAssertFalse(stored.contains("fixture speaks"), "the entry holds no script text")
        guard case .replay(let replayed) = try ledger.claim(id: "lines-2", request: request, now: longAgo),
              case .array(let items)? = replayed.field("items"), let item = items.first else {
            return XCTFail("the entry replays while it is within its retention")
        }
        XCTAssertNil(item.field("text"))
        XCTAssertEqual(item.field("textCharacters"), .integer(line.count))
        XCTAssertEqual(
            item.field("textDigest"), "d5b9721bc6a5fedd1a8fa6183c39e90f5ded3427260f074627e66470c869a86d",
            "the SHA-256 of the line's UTF-8 bytes"
        )
        XCTAssertEqual(item.field("audioPath"), .string(take.path), "everything else is kept")
        XCTAssertEqual(CLIRequestLedger.audioPaths(of: replayed), [take.path])
        XCTAssertEqual(CLIRequestLedger.storable(.object(["audioPath": "/x.wav"])), .object(["audioPath": "/x.wav"]))
        XCTAssertEqual(CLIRequestLedger.storable(.string("plain")), .string("plain"))

        // Another id is claimed a week later: the old entry and its lock file go with that claim.
        guard case .fresh(let other) = try ledger.claim(id: "other-1", request: request) else { return XCTFail() }
        XCTAssertEqual(try entries(), [], "an entry past retention is pruned by a claim")
        ledger.abandon(other)
        guard case .fresh(let again) = try ledger.claim(id: "lines-2", request: request) else {
            return XCTFail("the pruned id runs again")
        }
        ledger.abandon(again)
    }

    func testARequestWithoutAnIDPrunesAnExistingLedgerAndCreatesNone() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CLIRequestLedgerPrune-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("cli/requests", isDirectory: true)
        let ledger = CLIRequestLedger(dataDirectory: root)
        ledger.pruneIfPresent()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "no ledger is made for a request without an id")

        let request: CLIJSONValue = .object(["text": "Hello."])
        guard case .fresh(let held) = try ledger.claim(id: "old-1", request: request) else { return XCTFail() }
        let longAgo = Date(timeIntervalSinceNow: -(CLIRequestLedger.retention + 60))
        XCTAssertTrue(ledger.complete(held, result: .object(["ok": .bool(true)]), now: longAgo))
        let entries = { try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".json") } }
        XCTAssertEqual(try entries().count, 1)
        // Completing pruned a moment ago, so the next pass waits its hour; a later one removes it.
        ledger.pruneIfPresent(now: Date(timeIntervalSinceNow: 2 * 3600))
        XCTAssertEqual(try entries(), [], "an expired entry goes without any further request that carries an id")
    }

    private func code(_ body: () throws -> CLIRequestLedger.Start) -> VocelloErrorCode? {
        do {
            _ = try body()
            return nil
        } catch {
            return (error as? CLIError)?.code
        }
    }

    // MARK: - run

    /// Review S3/S6: requests fail on their own, a repeated id replays, and a
    /// signal stops the run with every planned row.
    @MainActor
    func testOneJobCannotReplayReplacedAudioOrChangeIdentityAfterPublication() async throws {
        let root = try makeRoot()
        let output = root.appendingPathComponent("shared.wav")
        let shared = ["--data-dir=\(root.path)", "--manifest=\(contract.path)"]
        let first = "{\"text\":\"A.\",\"clientRequestID\":\"one\",\"out\":\"\(output.path)\"}"
        let other = "{\"text\":\"B.\",\"clientRequestID\":\"two\",\"out\":\"\(output.path)\"}"
        var executed = 0
        let job = await RunCommand.runRequests(
            [first, first, other, first], shared: shared, ledger: CLIRequestLedger(dataDirectory: root)
        ) { _ in
            executed += 1
            try Data([UInt8(executed)]).write(to: output, options: .atomic)
            return try Self.published(output)
        }
        XCTAssertEqual(executed, 2)
        XCTAssertEqual(job.rows.map(\.ok), [true, true, true, false])
        XCTAssertEqual(job.rows.map(\.replayed), [false, true, false, false])
        XCTAssertEqual(job.rows.last?.error?.code, .outputChanged)
        XCTAssertEqual(try Data(contentsOf: output), Data([2]))
    }

    @MainActor
    func testRunKeepsEachRequestApartAndEveryRowWhenStopped() async throws {
        let root = try makeRoot()
        let take = root.appendingPathComponent("take.wav")
        try Data([1]).write(to: take)
        let ledger = CLIRequestLedger(dataDirectory: root)
        let shared = ["--data-dir=\(root.path)", "--manifest=\(contract.path)"]
        var executed = 0
        let execute: (GenerateCommand.PreparedTake) async throws -> CLIJSONValue = { _ in
            executed += 1
            return try Self.published(take)
        }
        let documents = [
            #"{"text":"One.","clientRequestID":"r-1"}"#,
            "not json",
            #"{"text":"One.","clientRequestID":"r-1"}"#,
            #"{"txt":"typo"}"#,
        ]
        let outcome = await RunCommand.runRequests(documents, shared: shared, ledger: ledger, execute: execute)
        XCTAssertFalse(outcome.stopped)
        XCTAssertEqual(outcome.rows.map(\.ok), [true, false, true, false])
        XCTAssertEqual(outcome.rows.map(\.replayed), [false, false, true, false])
        XCTAssertEqual(outcome.rows.map { $0.error?.code }, [nil, .invalidInput, nil, .usageError])
        XCTAssertEqual(executed, 1, "the repeated id replays instead of running again")

        var calls = 0
        let stopping: (GenerateCommand.PreparedTake) async throws -> CLIJSONValue = { _ in
            calls += 1
            if calls == 2 {
                // A signal cancels the command's task, then the take.
                unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
                throw CancellationError()
            }
            return try Self.published(take)
        }
        let stopped = await Task { @MainActor in
            await RunCommand.runRequests(
                [#"{"text":"A."}"#, #"{"text":"B.","clientRequestID":"r-2"}"#, #"{"text":"C.","clientRequestID":"r-3"}"#],
                shared: shared, ledger: ledger, execute: stopping
            )
        }.value
        XCTAssertTrue(stopped.stopped)
        XCTAssertEqual(stopped.rows.map(\.index), [0, 1, 2], "every planned row")
        XCTAssertEqual(stopped.rows.map { $0.error?.code }, [nil, .cancelled, .cancelled])
        XCTAssertEqual(stopped.rows.map(\.clientRequestID), [nil, "r-2", "r-3"], "unreached rows keep their ids")
        guard case .run(let retry) = try ledger.start(id: "r-2", request: CLIJSONValue.null) else {
            return XCTFail("a stopped request kept nothing")
        }
        ledger.abandon(retry)
        XCTAssertThrowsError(try RunCommand.report(stopped, single: false)) { XCTAssertTrue($0 is CancellationError) }

        // Review N1: a cancellation no signal caused is the engine's own stop: that
        // request fails with memory_pressure and the others still run.
        var engineStops = 0
        let engineStopping: (GenerateCommand.PreparedTake) async throws -> CLIJSONValue = { _ in
            engineStops += 1
            if engineStops == 1 { throw CancellationError() }
            return try Self.published(take)
        }
        let continued = await RunCommand.runRequests(
            [#"{"text":"A."}"#, #"{"text":"B."}"#], shared: shared, ledger: ledger, execute: engineStopping
        )
        XCTAssertFalse(continued.stopped)
        XCTAssertEqual(continued.rows.map { $0.error?.code }, [.memoryPressure, nil])

        let failing = await RunCommand.runRequests(
            [#"{"text":"A."}"#], shared: shared, ledger: ledger,
            execute: { _ in throw CLIError(.engineBusy, "busy", hint: "wait") }
        )
        XCTAssertThrowsError(try RunCommand.report(failing, single: true)) {
            XCTAssertEqual($0 as? CLIError, CLIError(.engineBusy, "busy", hint: "wait"),
                           "one request fails exactly as generate would")
        }
        // Review N2: with a signal too, the failure still reports itself.
        XCTAssertThrowsError(try RunCommand.report(.init(rows: failing.rows, stopped: true), single: true)) {
            XCTAssertEqual(($0 as? CLIError)?.code, .engineBusy)
        }
    }

    func testRequestsSplitOnNewlinesOnly() throws {
        let file = try makeRoot().appendingPathComponent("requests.jsonl")
        try "{\"text\":\"a\u{2028}b\"}\r\n\n{\"text\":\"c\"}\n".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(try RunCommand.readDocuments(from: file.path, single: false).count, 2,
                       "a raw U+2028 inside a string never splits a request")
    }
}
