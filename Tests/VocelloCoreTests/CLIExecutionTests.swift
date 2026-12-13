import Foundation
import Synchronization
import QwenVoiceCore
import XCTest
@testable import VocelloCLICore

@MainActor
final class CLIExecutionTests: XCTestCase {
    private enum Failure: Error { case injected }

    func testBenchmarkPolicyResolvesBeforeTheProcessDeviceClassIsLatched() throws {
        XCTAssertNil(try CLIRuntime.benchmarkMemoryClass(flag: nil, inherited: nil))
        for (alias, tier) in [
            ("8gb", NativeDeviceMemoryClass.floor8GBMac), ("16gb", .mid16GBMac),
            ("8", .floor8GBMac), ("16", .mid16GBMac), ("high", .highMemoryMac), ("iphone", .iPhonePro)
        ] {
            XCTAssertEqual(try CLIRuntime.benchmarkMemoryClass(flag: alias, inherited: nil), tier)
            XCTAssertEqual(try CLIRuntime.benchmarkMemoryClass(flag: nil, inherited: tier.rawValue), tier)
            XCTAssertEqual(try CLIRuntime.benchmarkMemoryClass(flag: alias, inherited: tier.rawValue), tier)
        }
        XCTAssertThrowsError(try CLIRuntime.benchmarkMemoryClass(flag: "iphone", inherited: "mid"))
        XCTAssertThrowsError(try CLIRuntime.benchmarkMemoryClass(flag: "bad", inherited: nil))
        XCTAssertThrowsError(try CLIRuntime.benchmarkMemoryClass(flag: "high", inherited: "bad"))
    }

    func testProductionBatchRequestsPassRealSingleTakeSupportPolicy() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let runtime = try NativeRuntimeFactory.make(
            manifestURL: source.appendingPathComponent("Sources/Resources/qwenvoice_contract.json"),
            paths: .rooted(at: root), storeVersionSeed: "batch-policy-fixture"
        )
        defer { runtime.engine.stop() }
        // No initialize, model load or synthesis: exercise the real admission policy.
        let cases: [(GenerationMode, GenerationRequest.Payload)] = [
            (.custom, .custom(speakerID: "aiden", deliveryStyle: nil)),
            (.design, .design(voiceDescription: "A clear narrator.", deliveryStyle: nil)),
            (.clone, .clone(reference: CloneReference(audioPath: root.appendingPathComponent("reference.wav").path)))
        ]
        for (mode, payload) in cases {
            let requests = CLIBatchExecution.makeRequests(
                lines: ["First clip.", "Second clip."], mode: mode, modelID: "pro_\(mode.rawValue)_speed",
                outputDirectory: root, filenamePrefix: "fixed", payload: payload,
                seed: 30_000_005, deliveryInstructionCellID: nil
            )
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(Set(requests.compactMap(\.generationID)).count, 2)
            for (index, request) in requests.enumerated() {
                XCTAssertEqual(request.text, index == 0 ? "First clip." : "Second clip.")
                XCTAssertEqual(request.mode, mode)
                XCTAssertEqual(request.modelID, "pro_\(mode.rawValue)_speed")
                XCTAssertTrue(request.outputPath.hasSuffix(unsafe "_\(String(format: "%03d", index)).wav"))
                XCTAssertEqual(request.payload, payload)
                XCTAssertEqual(request.seed, 30_000_005)
                XCTAssertFalse(request.shouldStream)
                XCTAssertNil(request.languageHint)
                XCTAssertNil(request.batchIndex)
                XCTAssertNil(request.batchTotal)
                guard case .supported = runtime.engine.supportDecision(for: request) else {
                    XCTFail("Production batch request must use the single-take API contract: \(mode)")
                    continue
                }
            }
        }
        for fields in [(0 as Int?, nil as Int?), (nil, 2), (0, 2)] {
            let invalid = GenerationRequest(mode: .custom, modelID: "fixture", text: "test",
                outputPath: root.appendingPathComponent("invalid.wav").path, shouldStream: false,
                batchIndex: fields.0, batchTotal: fields.1,
                payload: .custom(speakerID: "aiden", deliveryStyle: nil))
            guard case .unsupported = runtime.engine.supportDecision(for: invalid) else {
                return XCTFail("Keep the single-take engine guard intact")
            }
        }
    }

    func testBatchBuilderPreservesDeliveryIdentityAndUnpinnedDefaults() {
        let root = URL(fileURLWithPath: "/fixture/batch with spaces")
        let style = "Speak gently."
        let request = CLIBatchExecution.makeRequests(
            lines: ["Exact text."], mode: .custom, modelID: "custom",
            outputDirectory: root, filenamePrefix: "run", payload: .custom(speakerID: "ryan", deliveryStyle: style),
            seed: nil, deliveryInstructionCellID: "custom-fixture"
        )[0]
        XCTAssertEqual(request.deliveryInstructionCellID, "custom-fixture")
        XCTAssertEqual(request.payload.deliveryInstructionText, style)
        XCTAssertNil(request.seed)
        XCTAssertEqual(request.outputPath, root.appendingPathComponent("run_custom_000.wav").path)
        XCTAssertTrue(CLIBatchExecution.makeRequests(lines: [], mode: .custom, modelID: "custom",
            outputDirectory: root, filenamePrefix: "run", payload: request.payload,
            seed: nil, deliveryInstructionCellID: nil).isEmpty)
    }

    func testAppDeliveryDefaultsSendTheNeutralPresetOnlyWhereNobodyStyledTheItem() {
        let neutral = EmotionPreset.neutralPresetInstruction
        XCTAssertEqual(CLIBatchExecution.applyingAppDefaultDelivery(
            to: .design(voiceDescription: "A calm narrator.", deliveryStyle: nil)).deliveryInstructionText, neutral)
        XCTAssertEqual(CLIBatchExecution.applyingAppDefaultDelivery(
            to: .custom(speakerID: "ryan", deliveryStyle: nil)).deliveryInstructionText, neutral)
        // An explicit delivery wins, and Clone has no instruction channel.
        XCTAssertEqual(CLIBatchExecution.applyingAppDefaultDelivery(
            to: .design(voiceDescription: "A calm narrator.", deliveryStyle: "Speak gently.")).deliveryInstructionText,
            "Speak gently.")
        let clone = GenerationRequest.Payload.clone(reference: CloneReference(audioPath: "/fixture/reference.wav"))
        XCTAssertEqual(CLIBatchExecution.applyingAppDefaultDelivery(to: clone), clone)
    }

    func testLongFormSegmentRequestsStreamAtTheAppCadenceWithTheirSubseed() {
        let identifier = UUID()
        let custom = CLIBatchExecution.makeLongFormSegmentRequest(
            mode: .custom, modelID: "custom", text: "One segment.", outputPath: "/fixture/project_segment_000.wav",
            payload: .custom(speakerID: "ryan", deliveryStyle: nil), generationID: identifier, subseed: 42,
            deliveryInstructionCellID: "custom-fixture"
        )
        XCTAssertTrue(custom.shouldStream)
        XCTAssertEqual(custom.streamingInterval, GenerationSemantics.appStreamingInterval)
        XCTAssertEqual(custom.seed, 42)
        XCTAssertEqual(custom.generationID, identifier)
        XCTAssertEqual(custom.deliveryInstructionCellID, "custom-fixture")
        XCTAssertEqual(custom.longFormSegment, true, "a segment keeps the trailing-text layout (RF-21)")
        let design = CLIBatchExecution.makeLongFormSegmentRequest(
            mode: .design, modelID: "design", text: "One segment.", outputPath: "/fixture/project_segment_000.wav",
            payload: .design(voiceDescription: "A calm narrator.", deliveryStyle: nil), generationID: UUID(),
            subseed: 7, deliveryInstructionCellID: "custom-fixture"
        )
        XCTAssertNil(design.deliveryInstructionCellID)
    }

    /// Invoked only by the native subprocess test below; never a product route.
    func testNativeSignalWorker() async throws {
        guard let path = ProcessInfo.processInfo.environment["VOCELLO_TEST_SIGNAL_ROOT"] else { return }
        let root = URL(fileURLWithPath: path)
        let code = await CLIProcessSupervisor.run {
            do {
                try Data("ready".utf8).write(to: root.appendingPathComponent("ready"), options: .atomic)
                try await Task.sleep(for: .seconds(30))
                return 1
            } catch is CancellationError {
                do { try Data("owned cleanup".utf8).write(to: root.appendingPathComponent("cleaned"), options: .atomic) }
                catch { return 1 }
                return 0
            } catch { return 1 }
        }
        try Data(String(code).utf8).write(to: root.appendingPathComponent("status"), options: .atomic)
    }

    func testRealSignalsReachNativeSupervisorAndAwaitCleanup() async throws {
        try NativeHelperProcess.skipUnderThreadSanitizer()
        for number in [SIGINT, SIGTERM] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let child = NativeHelperProcess.xctest(
                running: "VocelloCoreTests.CLIExecutionTests/testNativeSignalWorker", in: Bundle(for: Self.self))
            var environment = ProcessInfo.processInfo.environment
            environment["VOCELLO_TEST_SIGNAL_ROOT"] = root.path
            child.environment = environment
            child.standardOutput = FileHandle.nullDevice
            child.standardError = FileHandle.nullDevice
            try child.run()
            defer { if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() } }
            let deadline = ContinuousClock.now + .seconds(15)
            while !FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path),
                  child.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("ready").path))
            XCTAssertEqual(kill(child.processIdentifier, number), 0)
            while child.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertFalse(child.isRunning, "Native signal cleanup exceeded its test bound")
            guard !child.isRunning else { continue }
            XCTAssertEqual(child.terminationStatus, 0)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("status"), encoding: .utf8), String(128 + number))
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("cleaned"), encoding: .utf8), "owned cleanup")
        }
    }

    func testSuccessfulBatchPreservesEveryResultInRequestOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let requests = (0..<3).map { request($0, root: root) }
        var progress: [[Int]] = []
        let outcome = await CLIBatchExecution.run(requests, progress: { progress.append([$0, $1]) }) { request in
            try Data([1, 2, 3]).write(to: URL(fileURLWithPath: request.outputPath))
            return self.result(request)
        }
        XCTAssertTrue(outcome.passed)
        XCTAssertFalse(outcome.cancelled)
        XCTAssertEqual(outcome.results.map(\.audioPath), requests.map(\.outputPath))
        XCTAssertEqual(outcome.rows.map(\.status), [.completed, .completed, .completed])
        XCTAssertEqual(outcome.rows.map(\.generationID), requests.map(\.generationID))
        XCTAssertEqual(progress, [[0, 3], [1, 3], [2, 3]])
    }

    func testBatchFailureRetainsCompletedRowsAndNeverAttemptsLaterRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let requests = (0..<4).map { request($0, root: root) }
        var attempted: [UInt64?] = []
        let result = await CLIBatchExecution.run(requests) { request in
            attempted.append(request.seed)
            if request.seed == 2 { throw Failure.injected }
            try Data([1, 2, 3]).write(to: URL(fileURLWithPath: request.outputPath))
            return self.result(request)
        }
        XCTAssertEqual(attempted, [0, 1, 2])
        XCTAssertEqual(result.rows.map(\.status), [.completed, .completed, .failed, .notAttempted])
        XCTAssertEqual(result.rows.map(\.generationID), requests.map(\.generationID))
        XCTAssertEqual(result.results.count, 2)
        XCTAssertFalse(result.passed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: requests[0].outputPath)), Data([1, 2, 3]))
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(result.rows)) as? [[String: Any]]
        XCTAssertEqual(encoded?[3]["status"] as? String, "not_attempted")
        XCTAssertNil(encoded?[2]["audioPath"])
    }

    func testBatchMissingOutputFailsClosedAndCancellationIsDistinct() async {
        let requests = (0..<2).map { request($0, root: URL(fileURLWithPath: "/missing/\(UUID())")) }
        let missing = await CLIBatchExecution.run(requests) { self.result($0) }
        XCTAssertEqual(missing.rows.map(\.status), [.failed, .notAttempted])
        XCTAssertEqual(missing.rows[0].errorCode, "output_missing")
        let cancelled = await CLIBatchExecution.run(requests) { _ in throw CancellationError() }
        XCTAssertEqual(cancelled.rows.map(\.status), [.cancelled, .notAttempted])
        XCTAssertTrue(cancelled.cancelled)
    }

    /// P15-02: a take the engine stopped on its own under memory pressure is a
    /// failed row with its reason, never a `cancelled` row like a Ctrl-C, and the
    /// outcome carries it so the command exits with its own status.
    func testABatchTheEngineStoppedIsAFailedRowWithItsReason() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let requests = (0..<3).map { request($0, root: root) }
        let outcome = await CLIBatchExecution.run(requests) { request in
            if request.seed == 1 { throw CLIEngineCancellation(reason: .memoryPressure) }
            try Data([1, 2, 3]).write(to: URL(fileURLWithPath: request.outputPath))
            return self.result(request)
        }
        XCTAssertEqual(outcome.rows.map(\.status), [.completed, .failed, .notAttempted])
        XCTAssertEqual(outcome.rows[1].errorCode, "memory_pressure")
        XCTAssertNil(outcome.rows[1].cancellationRequested, "no signal reached the batch")
        XCTAssertFalse(outcome.cancelled)
        XCTAssertFalse(outcome.passed)
        XCTAssertEqual(outcome.engineCancellation, CLIEngineCancellation(reason: .memoryPressure))
        XCTAssertEqual(outcome.results.count, 1, "the completed take is kept")

        let interrupted = await CLIBatchExecution.run(requests) { _ in throw CancellationError() }
        XCTAssertNil(interrupted.engineCancellation)
        XCTAssertTrue(interrupted.cancelled)
    }

    func testFailureCoincidingWithCancellationStaysFailedAndNotesIt() async throws {
        let requests = (0..<2).map { request($0, root: URL(fileURLWithPath: "/missing/\(UUID())")) }
        let failed = await Task {
            await CLIBatchExecution.run(requests) { _ in
                unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
                throw Failure.injected
            }
        }.value
        XCTAssertEqual(failed.rows.map(\.status), [.failed, .notAttempted])
        XCTAssertEqual(failed.rows[0].errorCode, "generation_failed")
        XCTAssertEqual(failed.rows[0].cancellationRequested, true)
        XCTAssertFalse(failed.cancelled)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(failed.rows)) as? [[String: Any]]
        XCTAssertEqual(encoded?[0]["cancellationRequested"] as? Bool, true)
        XCTAssertNil(encoded?[1]["cancellationRequested"])

        let cancelled = await Task {
            await CLIBatchExecution.run(requests) { _ in
                unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
                throw CancellationError()
            }
        }.value
        XCTAssertEqual(cancelled.rows.map(\.status), [.cancelled, .notAttempted])
        XCTAssertEqual(cancelled.rows[0].errorCode, "cancelled")
        XCTAssertNil(cancelled.rows[0].cancellationRequested)
        XCTAssertTrue(cancelled.cancelled)
    }

    func testSignalCancellationWaitsForOwnedCleanupAndPreservesSignalStatus() async {
        for number in [SIGINT, SIGTERM] {
            let forced = Mutex<[Int32]>([])
            let supervisor = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
            let entered = expectation(description: "command entered")
            var release: CheckedContinuation<Void, Never>?
            var cleaned = false
            let command = Task<Int32, Never> {
                await withCheckedContinuation { release = $0; entered.fulfill() }
                XCTAssertTrue(Task.isCancelled)
                cleaned = true
                return 1
            }
            supervisor.attach(command)
            await fulfillment(of: [entered], timeout: 2)
            supervisor.receive(number)
            XCTAssertFalse(cleaned)
            XCTAssertTrue(forced.withLock { $0.isEmpty })
            release?.resume()
            let result = await command.value
            XCTAssertTrue(cleaned)
            XCTAssertEqual(supervisor.finish(code: result), 128 + number)
            supervisor.enforceDeadline()
            XCTAssertTrue(forced.withLock { $0.isEmpty })
        }
    }

    func testSecondSignalAndDeadlineAreExplicitForcedExits() {
        let forced = Mutex<[Int32]>([])
        let supervisor = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        supervisor.receive(SIGTERM)
        supervisor.receive(SIGINT)
        supervisor.enforceDeadline()
        supervisor.receive(SIGINT)
        XCTAssertEqual(forced.withLock { $0 }, [130], "a forced exit must fire at most once")
        XCTAssertNil(supervisor.finish(code: 0), "the forced path alone owns the exit")

        let deadlineForced = Mutex<[Int32]>([])
        let deadline = CLIProcessSupervisor(forceExit: { code in deadlineForced.withLock { $0.append(code) } })
        deadline.receive(SIGTERM)
        deadline.enforceDeadline()
        deadline.receive(SIGINT)
        deadline.enforceDeadline()
        XCTAssertEqual(deadlineForced.withLock { $0 }, [143], "deadline forced exit fires once and blocks re-entry")
        XCTAssertNil(deadline.finish(code: 143), "a command that ends after the deadline must not exit too")
    }

    /// RF-25: a closed stdout stops the command like a first signal (exit 141), but never
    /// escalates: after a real signal it changes nothing, so that signal's cleanup and status stand.
    func testABrokenStdoutStopsTheCommandOnceAndNeverForcesAnExit() async {
        let forced = Mutex<[Int32]>([])
        let supervisor = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        let command = Task<Int32, Never> {
            while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
            return 1
        }
        supervisor.attach(command)
        XCTAssertTrue(supervisor.receiveBrokenOutput())
        XCTAssertFalse(supervisor.receiveBrokenOutput(), "a second EPIPE changes nothing")
        let status = await command.value
        XCTAssertEqual(supervisor.finish(code: status), 141)
        XCTAssertTrue(forced.withLock { $0.isEmpty })

        let signalled = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        signalled.receive(SIGINT)
        XCTAssertFalse(signalled.receiveBrokenOutput(), "the reader died with the signal; cleanup continues")
        XCTAssertTrue(forced.withLock { $0.isEmpty }, "never a forced exit")
        XCTAssertEqual(signalled.finish(code: 1), 130, "the signal's status stands")
    }

    /// Audit C6: what the command reported decides the exit status, so the process never exits
    /// against its own report; a signal decides it only when nothing was reported.
    func testAReportedStatusStandsAgainstASignal() {
        let forced = Mutex<[Int32]>([])
        let succeeded = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        succeeded.receive(SIGINT)
        XCTAssertEqual(succeeded.finish(code: 0, reported: 0), 0, "ok: true went out, so the run exits 0")

        let cancelled = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        cancelled.receive(SIGTERM)
        XCTAssertEqual(cancelled.finish(code: 143, reported: 143), 143)

        let silent = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        silent.receive(SIGINT)
        XCTAssertEqual(silent.finish(code: 0, reported: nil), 130, "nothing reported: the signal decides")
        XCTAssertTrue(forced.withLock { $0.isEmpty })

        let escalated = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        escalated.receive(SIGINT)
        escalated.receive(SIGINT)
        XCTAssertNil(escalated.finish(code: 0, reported: 0), "the forced path alone owns the exit")
        XCTAssertEqual(forced.withLock { $0 }, [130])
    }

    func testSignalBeforeAttachmentCancelsTheLateCommand() async {
        let forced = Mutex<[Int32]>([])
        let supervisor = CLIProcessSupervisor(forceExit: { code in forced.withLock { $0.append(code) } })
        supervisor.receive(SIGINT)
        let command = Task<Int32, Never> { Task.isCancelled ? 1 : 0 }
        supervisor.attach(command)
        let result = await command.value
        XCTAssertEqual(result, 1)
        XCTAssertEqual(supervisor.finish(code: result), 130)
        XCTAssertTrue(forced.withLock { $0.isEmpty })
    }

    /// SIGUSR1's default action kills the process, so the command signals
    /// itself only after proving the disposition is already owned.
    func testSignalHandlingIsArmedBeforeCommandWorkStarts() async {
        let number = SIGUSR1
        let observed = EventLog()
        let code = await CLIProcessSupervisor.run(signals: [number]) {
            var current = sigaction()
            unsafe sigaction(number, nil, &current)
            let handler = withValueBytes(of: current.__sigaction_u) { unsafe $0.load(as: UInt.self) }
            let ignore = withValueBytes(of: SIG_IGN) { unsafe $0.load(as: UInt.self) }
            let armed = handler == ignore
            observed.append(armed ? "armed" : "unarmed")
            guard armed else { return 1 }
            kill(getpid(), number)
            do {
                try await Task.sleep(for: .seconds(10))
                observed.append("not cancelled")
                return 1
            } catch {
                observed.append("cancelled")
                return 0
            }
        }
        XCTAssertEqual(observed.all, ["armed", "cancelled"])
        XCTAssertEqual(code, 128 + number)
    }

    // MARK: - Interactive picker (P15-10)

    func testThePickerReadsANumberOrANameAndDefaultsToCustom() async throws {
        let design = try await GenerateCommand.promptForMode(readLine: { "2" })
        XCTAssertEqual(design, GenerationMode.allCases[1])
        let clone = try await GenerateCommand.promptForMode(readLine: { "Clone" })
        XCTAssertEqual(clone, .clone)
        let fallback = try await GenerateCommand.promptForMode(readLine: { nil })
        XCTAssertEqual(fallback, .custom)
    }

    /// A Ctrl-C at the picker cancels the command task while `readLine` still
    /// blocks (SIGINT is ignored at the process level): the wait ends at once,
    /// not at the supervisor's 30-second forced exit.
    func testThePickerReadEndsAtOnceWhenTheCommandIsCancelled() async throws {
        let release = DispatchSemaphore(value: 0)
        let entered = expectation(description: "read started")
        // Non-throwing tasks returning the error: the pinned CI compiler rejects
        // a throwing `Task` that returns a value here.
        let reading = Task { () -> (any Error)? in
            do {
                _ = try await GenerateCommand.readLineCancellably {
                    entered.fulfill()
                    release.wait()
                    return "1"
                }
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [entered], timeout: 5)
        let cancelled = ContinuousClock.now
        reading.cancel()
        let readError = await reading.value
        XCTAssertTrue(readError is CancellationError, "a cancelled read must not return a line")
        XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(5))
        release.signal()

        let preCancelled = Task { () -> (any Error)? in
            unsafe withUnsafeCurrentTask { unsafe $0?.cancel() }
            do {
                _ = try await GenerateCommand.readLineCancellably {
                    XCTFail("no read starts once the command is cancelled")
                    return nil
                }
                return nil
            } catch {
                return error
            }
        }
        let preCancelledError = await preCancelled.value
        XCTAssertTrue(preCancelledError is CancellationError)
    }

    func testPlaybackCancellationTerminatesAndReapsThePlayerBeforeReportingCancellation() async {
        let log = EventLog()
        let children = CLIChildProcesses()
        let child = FakeChild(log: log, honoursTerminate: true)
        let launched = expectation(description: "player launched")
        let launcher: CLIProcessLauncher = { executable, arguments in
            log.append("launch \(executable.lastPathComponent) \(arguments.joined(separator: " "))")
            launched.fulfill()
            return child
        }
        let playback = Task {
            try await CLIPlayback.play(["/fixture/a.wav", "/fixture/b.wav"], children: children, launch: launcher)
        }
        await fulfillment(of: [launched], timeout: 2)
        XCTAssertEqual(children.liveCount, 1)
        playback.cancel()
        guard case .failure(let error) = await playback.result else {
            return XCTFail("cancelled playback must report cancellation")
        }
        XCTAssertTrue(error is CancellationError)
        XCTAssertEqual(log.all, ["launch afplay /fixture/a.wav", "terminate", "reaped"])
        XCTAssertEqual(children.liveCount, 0)
    }

    func testForcedExitKillsAndReapsThePlayerFirstAndRefusesLaterLaunches() async {
        let log = EventLog()
        let children = CLIChildProcesses()
        let launched = expectation(description: "player launched")
        let terminated = expectation(description: "graceful stop requested")
        // A player that ignores SIGTERM, so only the forced exit can stop it.
        let child = FakeChild(log: log, honoursTerminate: false, terminated: terminated)
        let launcher: CLIProcessLauncher = { executable, arguments in
            log.append("launch \(executable.lastPathComponent) \(arguments.joined(separator: " "))")
            launched.fulfill()
            return child
        }
        let supervisor = CLIProcessSupervisor(children: children, forceExit: { log.append("exit \($0)") })
        let command = Task<Int32, Never> {
            do {
                try await CLIPlayback.play(["/fixture/a.wav"], children: children, launch: launcher)
                return 0
            } catch { return 1 }
        }
        supervisor.attach(command)
        await fulfillment(of: [launched], timeout: 2)
        supervisor.receive(SIGINT)
        await fulfillment(of: [terminated], timeout: 2)
        XCTAssertEqual(children.liveCount, 1)
        XCTAssertFalse(children.forcedExitBegan)
        supervisor.receive(SIGINT)
        XCTAssertEqual(log.all, ["launch afplay /fixture/a.wav", "terminate", "kill", "reaped", "exit 130"])
        XCTAssertTrue(children.forcedExitBegan)
        // The reap also unwinds the command, but it must not report or exit.
        let result = await command.value
        XCTAssertEqual(result, 1)
        XCTAssertNil(supervisor.finish(code: result), "the forced path alone owns the exit")
        XCTAssertEqual(children.liveCount, 0)
        do {
            try await children.run(CLIPlayback.player, arguments: ["/fixture/b.wav"], launch: launcher)
            XCTFail("no child may start once a forced exit began")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(log.all.contains("launch afplay /fixture/b.wav"))
    }

    func testPlayerThatCannotStartIsANoteNotAnError() async throws {
        let attempts = EventLog()
        let children = CLIChildProcesses()
        try await CLIPlayback.play(["/fixture/a.wav", "/fixture/b.wav"], children: children) { _, arguments in
            attempts.append(arguments.joined(separator: " "))
            throw CocoaError(.fileNoSuchFile)
        }
        XCTAssertEqual(attempts.all, ["/fixture/a.wav"])
        XCTAssertEqual(children.liveCount, 0)
    }

    /// Launch failure must not leave the exit wait entered: libdispatch traps
    /// when an entered group is released.
    func testRealLauncherThatCannotStartThrowsAndLeavesNoChild() async {
        let children = CLIChildProcesses()
        do {
            try await children.run(URL(fileURLWithPath: "/nonexistent/vocello-player"), arguments: [],
                launch: CLIFoundationChildProcess.launch)
            XCTFail("a missing player cannot start")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
        XCTAssertEqual(children.liveCount, 0)
    }

    /// The production launcher with a real child: cancellation's SIGTERM and
    /// the forced SIGKILL each end in a reap that the matching wait observes.
    func testRealChildIsStoppedAndReapedThroughTheProductionLauncher() async throws {
        let sleeper = URL(fileURLWithPath: "/bin/sleep")
        let killed = try CLIFoundationChildProcess.launch(sleeper, ["30"])
        defer { killed.forceKill() }
        XCTAssertFalse(killed.waitUntilExit(timeout: .now() + .milliseconds(50)), "the child must be running")
        killed.forceKill()
        XCTAssertTrue(killed.waitUntilExit(timeout: .now() + 5))

        let children = CLIChildProcesses()
        let launched = expectation(description: "child launched")
        let launcher: CLIProcessLauncher = { executable, arguments in
            let child = try CLIFoundationChildProcess.launch(executable, arguments)
            launched.fulfill()
            return child
        }
        let started = ContinuousClock.now
        let command = Task {
            try await children.run(sleeper, arguments: ["30"], launch: launcher)
        }
        await fulfillment(of: [launched], timeout: 5)
        command.cancel()
        guard case .failure(let error) = await command.result else {
            return XCTFail("a cancelled child must report cancellation")
        }
        XCTAssertTrue(error is CancellationError)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10), "SIGTERM, not the child's own exit")
        XCTAssertEqual(children.liveCount, 0)
    }

    private func request(_ index: Int, root: URL) -> GenerationRequest {
        CLIBatchExecution.makeRequests(lines: ["test"], mode: .custom, modelID: "fixture",
            outputDirectory: root, filenamePrefix: "fixture-\(index)",
            payload: .custom(speakerID: "aiden", deliveryStyle: nil), seed: UInt64(index),
            deliveryInstructionCellID: nil)[0]
    }
    private func result(_ request: GenerationRequest) -> GenerationResult {
        GenerationResult(audioPath: request.outputPath, durationSeconds: 1, streamSessionDirectory: nil, usedStreaming: false)
    }
}

private final class EventLog: Sendable {
    private let events = Mutex<[String]>([])
    var all: [String] { events.withLock { $0 } }
    func append(_ event: String) { events.withLock { $0.append(event) } }
}

/// Stands in for afplay: it exits only when stopped, and records each stop
/// and its reap in the shared log.
private final class FakeChild: CLIChildProcess {
    private struct State: Sendable {
        var exited = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())
    private let log: EventLog
    private let honoursTerminate: Bool
    private let terminated: XCTestExpectation?

    init(log: EventLog, honoursTerminate: Bool, terminated: XCTestExpectation? = nil) {
        self.log = log
        self.honoursTerminate = honoursTerminate
        self.terminated = terminated
    }

    func terminate() {
        log.append("terminate")
        terminated?.fulfill()
        if honoursTerminate { markExited() }
    }

    func forceKill() {
        log.append("kill")
        markExited()
    }

    @concurrent func waitUntilExit() async {
        await withCheckedContinuation { (reaped: CheckedContinuation<Void, Never>) in
            let exited = state.withLock { state -> Bool in
                if !state.exited { state.waiters.append(reaped) }
                return state.exited
            }
            if exited { reaped.resume() }
        }
    }

    func waitUntilExit(timeout: DispatchTime) -> Bool { state.withLock { $0.exited } }

    private func markExited() {
        let waiters = state.withLock { state -> [CheckedContinuation<Void, Never>]? in
            guard !state.exited else { return nil }
            state.exited = true
            defer { state.waiters.removeAll() }
            return state.waiters
        }
        guard let waiters else { return }
        log.append("reaped")
        for waiter in waiters { waiter.resume() }
    }
}
