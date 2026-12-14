import Foundation
import XCTest

final class IOSAuditOutputCaptureTests: XCTestCase {
    #if !os(iOS) || VOCELLO_INTERNAL_DIAGNOSTICS || QVOICE_DEVICE_DIAGNOSTICS
    private func row(_ id: UUID, run: String = "current", outcome: String = "ok") -> String {
        "{\"generationID\":\"\(id.uuidString)\",\"notes\":{\"benchRunID\":\"\(run)\"},\"result\":\"\(outcome)\"}\n"
    }

    private func append(_ string: String, to file: URL) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(string.utf8))
    }

    func testIncrementalExportPreservesOrderRunOwnershipFailuresAndPartialRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("destination")
        let other = root.appendingPathComponent("second-destination")
        let first = UUID()
        let second = UUID()
        let accepted = row(first)
        let failure = row(first, outcome: "failed")
        let incomplete = row(second)
        let prior = row(UUID(), outcome: String(repeating: "x", count: 270_000))
        let initial = prior + row(first, run: "older") + row(UUID(), outcome: first.uuidString)
            + accepted + accepted + failure + String(incomplete.dropLast())
        try Data(initial.utf8).write(to: source)
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        XCTAssertFalse(try index.export(generationID: second.uuidString, runID: "current", from: source, into: target))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertTrue(try index.export(generationID: first.uuidString, runID: "current", from: source, into: target))
        let exported = accepted + accepted + failure
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), exported)
        try append("\n", to: source)
        XCTAssertTrue(try index.export(generationID: second.uuidString, runID: "current", from: source, into: target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), exported + incomplete)
        // The same source feeds both the global mirror and the current run.
        XCTAssertTrue(try index.export(generationID: first.uuidString, runID: "current", from: source, into: other))
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8), exported)
        XCTAssertTrue(try index.export(generationID: second.uuidString, runID: "current", from: source, into: target))
        let scanned = index.scannedBytes
        XCTAssertTrue(try index.export(generationID: second.uuidString, runID: "current", from: source, into: target))
        XCTAssertEqual(index.scannedBytes, scanned)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), exported + incomplete)
        try append(incomplete, to: source)
        XCTAssertTrue(try index.export(generationID: second.uuidString, runID: "current", from: source, into: target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), exported + incomplete + incomplete)
        XCTAssertEqual(try IOSPullableDiagnosticsMirror.generationRows(at: source, generationID: first).count, 4)
    }

    func testLanguageChildrenRequireTheExactParentAndCell() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let id = UUID()
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        for (parent, suffix) in [("ios-lang-bench-test", ""), ("ios-lang-cohort-test", "--s02")] {
            let target = root.appendingPathComponent(parent)
            let child = parent + "--en-short" + suffix
            func entry(_ run: String, _ cell: String, launch: String) -> String {
                "{\"generationID\":\"\(id.uuidString)\",\"notes\":{\"benchRunID\":\"\(run)\","
                    + "\"benchCell\":\"\(cell)\",\"benchLaunchID\":\"\(launch)\"}}\n"
            }
            let match = entry(parent, "en-short", launch: child)
            let full = entry(parent, "en", launch: child) + entry(parent + "-old", "en-short", launch: child)
                + row(id, run: parent) + match
            try Data(full.utf8).write(to: source, options: .atomic)
            for invalid in [child + "-extra", parent + "--en-short--s00", parent + "--en-short--s2", parent + "--en-short--s01"] {
                XCTAssertFalse(try index.export(generationID: id.uuidString, runID: invalid, from: source, into: target))
            }
            XCTAssertTrue(try index.export(generationID: id.uuidString, runID: child, from: source, into: target))
            XCTAssertEqual(try Data(contentsOf: target), Data(match.utf8))
        }
    }

    func testSingleTakeEnginePullIncludesOnlyItsOwnTelemetryAndSamples() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("group")
        let target = root.appendingPathComponent("pull")
        let run = "ios-engine-20261214-012345-12345678"
        let id = UUID()
        let unrelated = UUID()
        let owned = row(id, run: run)
        let sample = "samples-\(id.uuidString).jsonl"
        let historical = "samples-\(unrelated.uuidString).jsonl"
        for layer in ["app", "engine"] {
            let dir = source.appendingPathComponent(layer)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data((row(unrelated) + owned).utf8).write(to: dir.appendingPathComponent("generations.jsonl"))
            try Data(layer.utf8).write(to: dir.appendingPathComponent(sample))
            try Data([0]).write(to: dir.appendingPathComponent(historical))
        }
        func export(_ name: String, single: Bool) {
            IOSPullableDiagnosticsMirror.syncTerminalTelemetry(
                generationID: id.uuidString, from: source, into: target, runID: name, singleTakePassed: single
            )
        }
        let scoped = target.appendingPathComponent(run)
        export(run, single: false)
        XCTAssertFalse(fm.fileExists(atPath: scoped.path))
        export(run, single: true)
        export(run, single: true)
        for mirror in [target, scoped] {
            for layer in ["app", "engine"] {
                let dir = mirror.appendingPathComponent(layer)
                XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("generations.jsonl")), Data(owned.utf8))
                XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(sample)), Data(layer.utf8))
                XCTAssertFalse(fm.fileExists(atPath: dir.appendingPathComponent(historical).path))
            }
        }
    }

    func testMixedOwnersNeverShareASampleSidecar() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source/engine")
        let target = root.appendingPathComponent("mirror")
        let id = UUID()
        let sidecar = "samples-\(id.uuidString).jsonl"
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data((row(id) + row(id, run: "other")).utf8).write(to: source.appendingPathComponent("generations.jsonl"))
        try Data("{}\n".utf8).write(to: source.appendingPathComponent(sidecar))
        IOSPullableDiagnosticsMirror.syncGenerationTelemetry(
            generationID: id.uuidString, from: source.deletingLastPathComponent(), into: target, runID: "current"
        )
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("engine/generations.jsonl")), Data(row(id).utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("engine/" + sidecar).path))
    }

    func testMalformedDuplicateStillCountsAndCannotBeAttributedToTheRun() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("destination")
        let id = UUID()
        let malformed = "{\"generationID\":\"\(id.uuidString)\",\"notes\":{\"benchRunID\":42}}\n"
        try Data((row(id) + malformed).utf8).write(to: source)
        XCTAssertEqual(try IOSPullableDiagnosticsMirror.generationRows(at: source, generationID: id).count, 2)
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        XCTAssertThrowsError(try index.export(generationID: id.uuidString, runID: "current", from: source, into: target))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testArchivalFailureDoesNotReplaceOriginalReadFailure() throws {
        struct ArchiveFailure: Error {}
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try Data(row(id).utf8).write(to: source)
        try Data("partial".utf8).write(to: target)
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        var attempted = false
        XCTAssertThrowsError(try index.export(
            generationID: id.uuidString, runID: "current", from: source, into: target
        ) { eligible in
            XCTAssertFalse(eligible)
            attempted = true
            throw ArchiveFailure()
        }) { XCTAssertFalse($0 is ArchiveFailure) }
        XCTAssertTrue(attempted)
        XCTAssertEqual(try Data(contentsOf: target), Data("partial".utf8))
    }

    func testLateForeignOrMalformedOwnerRevokesOnlyTheMirroredSidecar() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source/engine")
        let target = root.appendingPathComponent("mirror")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let log = source.appendingPathComponent("generations.jsonl")
        let bytes = Data("{}\n".utf8)
        try Data().write(to: log)
        for (malformed, partial) in [(false, false), (true, false), (false, true)] {
            let id = UUID()
            let name = "samples-\(id.uuidString).jsonl"
            let original = source.appendingPathComponent(name)
            let copy = target.appendingPathComponent("engine/" + name)
            func sync() {
                IOSPullableDiagnosticsMirror.syncGenerationTelemetry(
                    generationID: id.uuidString, from: source.deletingLastPathComponent(), into: target, runID: "current"
                )
            }
            try append(row(id), to: log)
            try bytes.write(to: original)
            sync()
            XCTAssertEqual(try Data(contentsOf: copy), bytes)
            let exported = target.appendingPathComponent("engine/generations.jsonl")
            if partial { try append("partial", to: exported) }
            let before = try Data(contentsOf: exported)
            let bad = "{\"generationID\":\"\(id.uuidString)\",\"notes\":{\"benchRunID\":42}}\n"
            try append(malformed ? bad : row(id, run: "other"), to: log)
            sync()
            XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
            XCTAssertEqual(try Data(contentsOf: exported), before)
            XCTAssertEqual(try Data(contentsOf: original), bytes)
            let entries = try FileManager.default.contentsOfDirectory(atPath: copy.deletingLastPathComponent().path)
            XCTAssertEqual(entries.filter { $0.hasPrefix(".ambiguous-") && $0.hasSuffix(name) }.count, 1)
        }
    }

    func testLogCursorResetsOnReplacementTruncationAndDestinationLoss() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("destination")
        let id = UUID()
        let first = row(id, outcome: "first")
        let next = row(id, outcome: "later")
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        try Data(first.utf8).write(to: source)
        XCTAssertTrue(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        try Data(next.utf8).write(to: source, options: .atomic)
        XCTAssertTrue(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), first + next)
        try FileManager.default.removeItem(at: target)
        XCTAssertTrue(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), next)
        let truncated = row(UUID())
        try Data(truncated.utf8).write(to: source)
        XCTAssertFalse(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        // Truncate and regrow past the previous cursor on the same inode.
        try Data((row(UUID(), outcome: "unrelated") + first).utf8).write(to: source)
        XCTAssertTrue(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), next + first)
        try append("partial", to: target)
        XCTAssertThrowsError(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), next + first + "partial")
    }

    func testOffsetLimitKeepsDuplicatesAcrossTheBoundaryAndLaterIDs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("destination")
        let first = UUID()
        let last = UUID()
        let start = row(first)
        let failure = row(first, outcome: "failed")
        let end = row(last, outcome: "completed")
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        let full = String(repeating: row(UUID()), count: 8_191) + start
        try Data(full.utf8).write(to: source)
        XCTAssertTrue(try index.export(generationID: first.uuidString, runID: "current", from: source, into: target))
        try append(failure + row(last, run: "older") + end, to: source)
        XCTAssertTrue(try index.export(generationID: first.uuidString, runID: "current", from: source, into: target))
        XCTAssertTrue(try index.export(generationID: last.uuidString, runID: "current", from: source, into: target))
        XCTAssertEqual(try Data(contentsOf: target), Data((start + failure + end).utf8))
    }

    func testAppendOnlySessionScansAtMostTwoCopiesOfNewRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("destination")
        var index = IOSPullableDiagnosticsMirror.GenerationLogIndex()
        try Data().write(to: source)
        var expected = ""
        for _ in 0 ..< 128 {
            let id = UUID()
            let new = row(id)
            expected += new
            try append(new, to: source)
            XCTAssertTrue(try index.export(generationID: id.uuidString, runID: nil, from: source, into: target))
        }
        XCTAssertLessThanOrEqual(index.scannedBytes, 2 * expected.utf8.count)
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), expected)
    }
    #endif

    func testStartupPublishedOutputSurvivesScratchCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.wav")
        let bytes = Data(repeating: 7, count: 128)
        try bytes.write(to: source)
        let id = UUID()
        let run = "ios-startup-reliability-fixture"
        let environment = ["QVOICE_IOS_DEVICE_RUN_ID": run, "QVOICE_MAC_BENCH_RUN_ID": run]
        let capture = try XCTUnwrap(IOSPullableDiagnosticsMirror.captureAuditOutput(
            from: source, generationID: id, environment: environment,
            telemetryEnabled: true, pullableRoot: root
        ))
        XCTAssertEqual(capture, root.appendingPathComponent(run)
            .appendingPathComponent("outputs").appendingPathComponent("\(id.uuidString).wav"))
        try FileManager.default.removeItem(at: source)
        XCTAssertEqual(try Data(contentsOf: capture), bytes)
    }

    func testGatedAtomicCopyPreservesSourceAndRejectsIdentityCollision() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.wav")
        let bytes = Data(repeating: 7, count: 128)
        try bytes.write(to: source)
        let id = UUID()
        let environment = ["QVOICE_IOS_DEVICE_RUN_ID": "ios-xcui-control-audit-fixture"]
        let capture = try XCTUnwrap(IOSPullableDiagnosticsMirror.captureAuditOutput(
            from: source, generationID: id, environment: environment,
            telemetryEnabled: true, pullableRoot: root
        ))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        XCTAssertEqual(try Data(contentsOf: capture), bytes)
        XCTAssertEqual(try IOSPullableDiagnosticsMirror.captureAuditOutput(
            from: source, generationID: id, environment: environment,
            telemetryEnabled: true, pullableRoot: root
        ), capture)
        try Data(repeating: 8, count: 128).write(to: source)
        XCTAssertThrowsError(try IOSPullableDiagnosticsMirror.captureAuditOutput(
            from: source, generationID: id, environment: environment,
            telemetryEnabled: true, pullableRoot: root
        ))
        XCTAssertEqual(try Data(contentsOf: capture), bytes)
        XCTAssertEqual(try Data(contentsOf: source), Data(repeating: 8, count: 128))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: capture.deletingLastPathComponent().path), [capture.lastPathComponent])
    }

    func testDisabledAnonymousOtherLaneAndConflictingRunNeverReadAudio() throws {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        for (enabled, environment) in [
            (false, ["QVOICE_IOS_DEVICE_RUN_ID": "ios-xcui-control-audit-fixture"]),
            (false, ["QVOICE_IOS_DEVICE_RUN_ID": "ios-startup-reliability-fixture"]),
            (true, ["QVOICE_IOS_DEVICE_RUN_ID": "ios-startup-reliability-fixture", "QVOICE_MAC_BENCH_RUN_ID": "other"]),
            (true, [:]), (true, ["QVOICE_IOS_DEVICE_RUN_ID": "ios-xcui-smoke-fixture"]),
            (true, ["QVOICE_IOS_DEVICE_RUN_ID": "ios-xcui-control-audit-../escape"]),
            (true, ["QVOICE_IOS_DEVICE_RUN_ID": "ios-xcui-control-audit-fixture", "QVOICE_MAC_BENCH_RUN_ID": "other"])
        ] {
            XCTAssertNil(try IOSPullableDiagnosticsMirror.captureAuditOutput(
                from: missing, generationID: UUID(), environment: environment,
                telemetryEnabled: enabled, pullableRoot: missing
            ))
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
        }
    }

    func testCopyFailureAndInvalidFileLeaveSourceUntouched() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.wav")
        let environment = ["QVOICE_IOS_DEVICE_RUN_ID": "ios-xcui-control-audit-fixture"]
        for bytes in [Data([1]), Data(repeating: 1, count: 128)] {
            try bytes.write(to: source)
            XCTAssertThrowsError(try IOSPullableDiagnosticsMirror.captureAuditOutput(
                from: source, generationID: UUID(), environment: environment,
                telemetryEnabled: true, pullableRoot: source
            ))
            XCTAssertEqual(try Data(contentsOf: source), bytes)
        }
    }

    func testSyncGenerationTelemetryMirrorsEngineAndAppRowsAndBothSampleSidecars() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sourceRoot = root.appendingPathComponent("source", isDirectory: true)
        let pullableRoot = root.appendingPathComponent("pullable", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let targetID = UUID().uuidString
        let otherID = UUID().uuidString
        for layer in ["engine", "app"] {
            let layerDir = sourceRoot.appendingPathComponent(layer, isDirectory: true)
            try FileManager.default.createDirectory(at: layerDir, withIntermediateDirectories: true)
            let targetRow = "{\"generationID\":\"\(targetID)\",\"layer\":\"\(layer)\"}"
            let otherRow = "{\"generationID\":\"\(otherID)\",\"layer\":\"\(layer)\"}"
            try (targetRow + "\n" + otherRow + "\n").write(
                to: layerDir.appendingPathComponent("generations.jsonl"),
                atomically: true,
                encoding: .utf8
            )
            let sampleContent = "{\"boundary\":\"\(layer)_submit\",\"tMS\":0}\n"
            try sampleContent.write(
                to: layerDir.appendingPathComponent("samples-\(targetID).jsonl"),
                atomically: true,
                encoding: .utf8
            )
        }

        IOSPullableDiagnosticsMirror.syncGenerationTelemetry(
            generationID: targetID,
            from: sourceRoot,
            into: pullableRoot
        )
        // Second call must be idempotent and must not duplicate rows.
        IOSPullableDiagnosticsMirror.syncGenerationTelemetry(
            generationID: targetID,
            from: sourceRoot,
            into: pullableRoot
        )

        for layer in ["engine", "app"] {
            let rowsURL = pullableRoot
                .appendingPathComponent(layer, isDirectory: true)
                .appendingPathComponent("generations.jsonl")
            let rowsText = try String(contentsOf: rowsURL, encoding: .utf8)
            let lines = rowsText.split(separator: "\n")
            XCTAssertEqual(lines.count, 1, "expected exactly one mirrored \(layer) row")
            XCTAssertTrue(rowsText.contains(targetID))
            XCTAssertFalse(rowsText.contains(otherID))

            let sampleURL = pullableRoot
                .appendingPathComponent(layer, isDirectory: true)
                .appendingPathComponent("samples-\(targetID).jsonl")
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: sampleURL.path),
                "expected mirrored \(layer) raw samples sidecar"
            )
            let sampleText = try String(contentsOf: sampleURL, encoding: .utf8)
            XCTAssertTrue(sampleText.contains("\(layer)_submit"))
        }
    }
}
