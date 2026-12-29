import Darwin
import Foundation
import QwenVoiceCore
import Synchronization
@testable import VocelloCLICore
import XCTest

/// The CLI's command handlers, run in-process over an empty data folder with no model and no
/// engine (RF-61, audit finding T8). Until they moved into `VocelloCLICore`, `models`, `history`,
/// `settings` and `doctor` were outside every test, and only three read-only commands of the
/// packaged binary were ever run. Each envelope is checked against the shape contract v1 promises.
@MainActor
final class CLICommandHandlerTests: XCTestCase {
    private var root: URL!

    private static let contract = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Resources/qwenvoice_contract.json")

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CLICommandHandlers-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// The ids contract v1's rows carry: each mode's base id, then its model's own id.
    private static let everyID = [
        "pro_custom", "pro_custom_speed", "pro_design", "pro_design_speed", "pro_clone", "pro_clone_speed",
    ]

    private func arguments(_ extra: [String] = [], for path: String...) throws -> Args {
        try CLIParser.parse(
            path + ["--data-dir", root.path, "--manifest", Self.contract.path, "--json"] + extra
        ).args
    }

    /// Runs `body` as the command `name` in json mode and returns its one envelope.
    private func envelope(
        of name: String, _ body: () async throws -> Void
    ) async throws -> [String: Any] {
        let captured = Mutex<[Data]>([])
        CLIPresenter.begin(format: .json, command: name, requestID: "fixture") { data in
            captured.withLock { $0.append(data) }
            return true
        }
        try await body()
        CLIPresenter.finishSuccessIfUnreported()
        let lines = captured.withLock { $0 }
        XCTAssertEqual(lines.count, 1, "\(name) writes exactly one envelope")
        let envelope = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(lines.first)) as? [String: Any]
        )
        XCTAssertEqual(envelope["schemaVersion"] as? Int, 1)
        XCTAssertEqual(envelope["ok"] as? Bool, true, "\(name): \(String(describing: envelope["error"]))")
        XCTAssertEqual(envelope["command"] as? String, name)
        XCTAssertEqual(envelope["requestID"] as? String, "fixture")
        XCTAssertTrue(envelope["error"] is NSNull)
        XCTAssertNotNil(envelope["warnings"] as? [Any])
        XCTAssertNotNil(envelope["meta"] as? [String: Any])
        return envelope
    }

    func testModelsListNamesEachModesOneModelAsNotInstalledInAnEmptyFolder() async throws {
        let args = try arguments(for: "models", "list")
        let envelope = try await envelope(of: "models.list") {
            try await ModelsCommand.run(action: "list", args)
        }
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let models = try XCTUnwrap(result["models"] as? [[String: Any]])
        XCTAssertEqual(models.compactMap { $0["id"] as? String }, Self.everyID, "each mode has one model since RF-59")
        XCTAssertTrue(models.allSatisfy { ($0["installed"] as? Bool) == false })
    }

    func testModelsActiveResolvesEachModeToItsOneModel() async throws {
        let args = try arguments(for: "models", "active")
        let envelope = try await envelope(of: "models.active") {
            try await ModelsCommand.run(action: "active", args)
        }
        XCTAssertNotNil(envelope["result"] as? [String: Any])
    }

    func testHistoryListOverAFolderWithoutAHistoryIsEmptyNotAnError() async throws {
        let args = try arguments(for: "history", "list")
        let envelope = try await envelope(of: "history.list") {
            try await HistoryCommand.run(action: "list", args)
        }
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        XCTAssertEqual((result["items"] as? [Any])?.count, 0)
    }

    func testDoctorReportsItsChecksWithoutAModelOrAnEngine() async throws {
        let args = try arguments(for: "doctor")
        let envelope = try await envelope(of: "doctor") {
            try await DoctorCommand.run(args)
        }
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let checks = try XCTUnwrap(result["checks"] as? [[String: Any]])
        XCTAssertFalse(checks.isEmpty)
        XCTAssertTrue(checks.allSatisfy { $0["name"] is String && $0["status"] is String })
    }

    func testTextNamesAndCountsEachModelOnceWhileTheJSONKeepsEveryID() async throws {
        let context = try CLIRuntime.bootstrapRegistryOnly(dataDirectory: root, manifestOverride: Self.contract)
        let all = context.registry.models
        XCTAssertEqual(ModelsCommand.reported(all, onlyID: nil, machine: true).map(\.id), Self.everyID)
        XCTAssertEqual(
            ModelsCommand.reported(all, onlyID: nil, machine: false).map(\.id),
            ["pro_custom_speed", "pro_design_speed", "pro_clone_speed"]
        )
        XCTAssertEqual(ModelsCommand.reported(all, onlyID: "pro_custom", machine: false).map(\.id), ["pro_custom"])
        XCTAssertTrue(ModelsCommand.reported(all, onlyID: "no_such_model", machine: false).isEmpty)
        // Alone, a base id is the only name its model has, so it stays.
        XCTAssertEqual(ModelsCommand.reported([all[0]], onlyID: nil, machine: false).map(\.id), ["pro_custom"])

        try installEmptyModels(for: [.custom, .design])
        let args = try arguments(for: "doctor")
        let envelope = try await envelope(of: "doctor") {
            try await DoctorCommand.run(args)
        }
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let checks = try XCTUnwrap(result["checks"] as? [[String: Any]])
        let models = try XCTUnwrap(checks.first { $0["name"] as? String == "models" })
        XCTAssertEqual(models["message"] as? String, "2 of 3 models installed")
        XCTAssertEqual(result["installedModels"] as? [String], Array(Self.everyID.prefix(4)))
        XCTAssertEqual(result["modelCount"] as? Int, 6)
    }

    func testVerifyKeepsEveryRowAndCountsADamagedModelOnce() async throws {
        let args = try arguments(for: "models", "verify")
        let envelope = try await envelope(of: "models.verify") {
            try await ModelsCommand.run(action: "verify", args)
        }
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        let rows = try XCTUnwrap(result["models"] as? [[String: Any]])
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, Self.everyID)

        try installEmptyModels(for: [.design])
        for format in [CLIOutputFormat.json, .text] {
            let captured = Mutex<[Data]>([])
            CLIPresenter.begin(format: format, command: "models.verify", requestID: "fixture") { data in
                captured.withLock { $0.append(data) }
                return true
            }
            do {
                try await ModelsCommand.run(action: "verify", args)
                XCTFail("empty files must not verify (\(format))")
            } catch let error as CLIError {
                if format == .json {
                    CLIPresenter.fail(CLIFailure.classify(error))
                    let data = try XCTUnwrap(captured.withLock { $0.first })
                    let failure = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let kept = try XCTUnwrap((failure["result"] as? [String: Any])?["models"] as? [[String: Any]])
                    XCTAssertEqual(kept.compactMap { $0["id"] as? String }, Self.everyID)
                }
                XCTAssertEqual(error.code, .integrityFailed)
                XCTAssertTrue(error.description.hasPrefix("1 installed model(s) differ"), error.description)
                XCTAssertTrue(error.description.hasSuffix(": pro_design_speed"), error.description)
            }
        }
    }

    /// `availability` looks for the files only, so empty ones count as installed.
    private func installEmptyModels(for modes: Set<GenerationMode>) throws {
        let context = try CLIRuntime.bootstrapRegistryOnly(dataDirectory: root, manifestOverride: Self.contract)
        for model in context.registry.models where modes.contains(model.mode) {
            for path in model.requiredRelativePaths {
                let file = model.installDirectory(in: context.modelsDirectory).appendingPathComponent(path)
                try FileManager.default.createDirectory(
                    at: file.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try Data().write(to: file)
            }
        }
    }

    func testRemovingAnUnknownModelIsTheContractsErrorNotACrash() async throws {
        let args = try arguments(["no_such_model"], for: "models", "remove")
        CLIPresenter.begin(format: .json, command: "models.remove", requestID: "fixture") { _ in true }
        do {
            try await ModelsCommand.run(action: "remove", args)
            XCTFail("an unknown model id must be refused")
        } catch let error as CLIError {
            XCTAssertEqual(error.code, .modelUnknown)
        }
    }

    /// R321-05 / M-7: read-only `voices list` reads the saved-voice store directly
    /// without booting an engine, taking an engine lease, or creating a lock file
    /// in an empty data folder.
    func testVoicesListReadsStoreWithoutBootingEngineOrCreatingLock() async throws {
        let emptyArgs = try arguments(for: "voices", "list")
        let emptyEnvelope = try await envelope(of: "voices.list") {
            try await VoicesCommand.run(action: "list", emptyArgs)
        }
        let emptyResult = try XCTUnwrap(emptyEnvelope["result"] as? [String: Any])
        XCTAssertEqual((emptyResult["voices"] as? [Any])?.count, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent(".voice-store.lock").path),
            "empty read must not create .voice-store.lock"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: root.appendingPathComponent("voices").path),
            "empty read must not create voices/"
        )

        let voicesDir = root.appendingPathComponent("voices", isDirectory: true)
        try FileManager.default.createDirectory(at: voicesDir, withIntermediateDirectories: true)
        try Data("RIFF".utf8).write(to: voicesDir.appendingPathComponent("Nora.wav"))
        try "Hello from Nora.".write(
            to: voicesDir.appendingPathComponent("Nora.txt"),
            atomically: true,
            encoding: .utf8
        )
        try Data("RIFF".utf8).write(to: voicesDir.appendingPathComponent("Nora (Happy).wav"))

        let warm = CLIWarmEngine(
            dataDirectory: root,
            manifestOverride: Self.contract,
            concurrency: CLIEngineConcurrency()
        )
        try await CLIEngineScope.$warm.withValue(warm) {
            let populatedArgs = try arguments(for: "voices", "list")
            let populatedEnvelope = try await envelope(of: "voices.list") {
                try await VoicesCommand.run(action: "list", populatedArgs)
            }
            let populatedResult = try XCTUnwrap(populatedEnvelope["result"] as? [String: Any])
            let voices = try XCTUnwrap(populatedResult["voices"] as? [[String: Any]])
            XCTAssertEqual(Set(voices.compactMap { $0["id"] as? String }), Set(["Nora", "Nora (Happy)"]))
            let nora = try XCTUnwrap(voices.first { ($0["id"] as? String) == "Nora" })
            XCTAssertEqual(nora["hasTranscript"] as? Bool, true)

            let banksArgs = try arguments(for: "voices", "banks")
            let banksEnvelope = try await envelope(of: "voices.banks") {
                try await VoicesCommand.run(action: "banks", banksArgs)
            }
            let banksResult = try XCTUnwrap(banksEnvelope["result"] as? [String: Any])
            let banks = try XCTUnwrap(banksResult["banks"] as? [[String: Any]])
            XCTAssertEqual(banks.map { $0["name"] as? String }, ["Nora"])

            let showArgs = try arguments(["Nora"], for: "voices", "show")
            let showEnvelope = try await envelope(of: "voices.show") {
                try await VoicesCommand.run(action: "show", showArgs)
            }
            let showResult = try XCTUnwrap(showEnvelope["result"] as? [String: Any])
            let shownVoice = try XCTUnwrap(showResult["voice"] as? [String: Any])
            XCTAssertEqual(shownVoice["id"] as? String, "Nora")
            XCTAssertEqual(showResult["transcript"] as? String, "Hello from Nora.")
            XCTAssertFalse(warm.isBooted, "read-only voices list/banks/show must never boot the warm engine")
            XCTAssertFalse(warm.holdsLease, "read-only voices list/banks/show must never acquire a lease")
        }

        // Transient `.voice-store.lock` contention recovers on retry; sustained contention
        // surfaces `CLIError(.storeBusy)`.
        let lockURL = root.appendingPathComponent(".voice-store.lock")
        let lockFD = unsafe open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertNotEqual(lockFD, -1)
        defer { if lockFD != -1 { close(lockFD) } }
        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)

        let releaser = Task.detached {
            try? await Task.sleep(for: .milliseconds(35))
            _ = flock(lockFD, LOCK_UN)
        }
        let recovered = try await MLXTTSEngine.readPreparedVoices(
            in: root,
            maxBusyAttempts: 10,
            busyRetryDelay: .milliseconds(15)
        )
        await releaser.value
        XCTAssertEqual(Set(recovered.map(\.id)), Set(["Nora", "Nora (Happy)"]))

        XCTAssertEqual(flock(lockFD, LOCK_EX | LOCK_NB), 0)
        defer { _ = flock(lockFD, LOCK_UN) }
        let busyArgs = try arguments(for: "voices", "list")
        CLIPresenter.begin(format: .json, command: "voices.list", requestID: "fixture") { _ in true }
        do {
            try await VoicesCommand.run(action: "list", busyArgs)
            XCTFail("sustained .voice-store.lock contention must surface storeBusy")
        } catch let error as CLIError {
            XCTAssertEqual(error.code, .storeBusy)
        }
    }
}
