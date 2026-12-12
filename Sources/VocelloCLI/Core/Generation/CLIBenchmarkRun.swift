import Darwin
import Foundation
import QwenVoiceCore
import System

/// The working WAV names and diagnostics are shared by all matrix runs in
/// a data directory. Hold the directory lock from before clearing either one
/// through the last archive or publication step. A crash releases the lock.
public final class CLIBenchmarkRun {
    private let directory: FileDescriptor

    public init(dataDirectory: URL) throws {
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        let descriptor = try FileDescriptor.open(
            FilePath(dataDirectory.path), .readOnly, options: [.directory, .closeOnExec]
        )
        while flock(descriptor.rawValue, LOCK_EX | LOCK_NB) != 0 {
            let error = Errno(rawValue: errno)
            if error == .interrupted { continue }
            try? descriptor.close()
            if error.rawValue == EWOULDBLOCK {
                throw CLIError(.engineBusy, "Another benchmark is using this data directory.")
            }
            throw error
        }
        directory = descriptor
    }

    deinit { try? directory.close() }

    /// All analysis helpers for one bench use the same installed interpreter.
    /// With no checkout selector, keep standalone tools on the caller's PATH.
    public static func analysisPython(for script: URL, deliveryAnalyzer: URL?) throws -> String {
        let selector = script.resolvingSymlinksInPath().deletingLastPathComponent()
            .appendingPathComponent("select_python.py")
        var python = "python3"
        if FileManager.default.fileExists(atPath: selector.path) {
            let select = Process()
            select.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            select.arguments = ["python3", selector.path]
            let output = Pipe()
            select.standardOutput = output
            try select.run()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            select.waitUntilExit()
            guard select.terminationStatus == 0,
                  let path = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .newlines),
                  path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else {
                throw CLIError(.configError, "Benchmark Python selection failed. Check scripts/dev.sh doctor --json.")
            }
            python = path
        }
        if let deliveryAnalyzer {
            // Load the analyzer and its NumPy dependency without touching a take.
            let probe = Process()
            probe.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            probe.arguments = [python, deliveryAnalyzer.path, "--help"]
            probe.standardOutput = FileHandle.nullDevice
            probe.standardError = FileHandle.nullDevice
            try probe.run()
            probe.waitUntilExit()
            guard probe.terminationStatus == 0 else {
                throw CLIError(.configError, "Delivery analysis could not start. Check the project Python and NumPy.")
            }
        }
        return python
    }

    public static func resolveDelivery(_ tokens: [String]) throws -> [DeliveryInstructionCell] {
        guard !tokens.isEmpty else { throw CLIError(.usageError, "Specify at least one delivery cell.") }
        var seen: Set<String> = []
        return try tokens.map { token in
            let explicit = token.contains(".") ? token : "\(token).strong"
            let item: DeliveryInstructionCell
            do {
                item = try DeliveryInstructionCell.resolveStrict(explicit)
            } catch {
                throw CLIError(.invalidInput, error.localizedDescription)
            }
            guard seen.insert(item.id).inserted else {
                throw CLIError(.usageError, "Duplicate delivery cell \(item.id).")
            }
            return item
        }
    }

    /// A request to end the run is outside the diagnostic continuation policy.
    /// Preserve the CLI distinction between an operator signal and an engine stop.
    public static func checkForStop(_ error: any Error) throws {
        try Task.checkCancellation()
        if error is CancellationError || error is CLIEngineCancellation { throw error }
        if let cli = error as? CLIError,
           [.cancelled, .memoryPressure, .engineBusy].contains(cli.code) {
            throw cli
        }
    }

    /// Ignore old diagnostics left by --keep. A corrupt row for a requested
    /// generation could be a retry. Dropping it would promote the earlier row.
    public static func engineRows(
        in contents: String, runID: String, generationIDs: Set<String>
    ) throws -> [String: [GenerationTelemetryRecord]] {
        struct Header: Decodable {
            struct Receipt: Decodable { let generationID: String? }
            let generationID: String
            let requestReceipt: Receipt?
        }
        let decoder = JSONDecoder()
        var grouped: [String: [GenerationTelemetryRecord]] = [:]
        let single = generationIDs.count == 1 ? generationIDs.first : nil
        for line in contents.split(separator: "\n") {
            // Rejection retention asks for a single UUID after each refusal.
            if let single, !line.contains(single) { continue }
            let bytes = Data(line.utf8)
            guard let header = try? decoder.decode(Header.self, from: bytes), !header.generationID.isEmpty else {
                guard !generationIDs.contains(where: { line.contains($0) }) else {
                    throw CLIError(.internalError, "Unreadable engine row for a selected benchmark generation.")
                }
                continue
            }
            let id = header.generationID
            if let nested = header.requestReceipt?.generationID, nested != id,
               generationIDs.contains(id) || generationIDs.contains(nested) {
                throw CLIError(.internalError, "Conflicting engine and receipt IDs for a selected benchmark generation.")
            }
            guard generationIDs.contains(id) else { continue }
            guard let row = try? decoder.decode(GenerationTelemetryRecord.self, from: bytes),
                  row.layer == .engine, row.notes["benchRunID"] == runID else {
                throw CLIError(.internalError, "Invalid or mismatched engine evidence for a selected benchmark generation.")
            }
            grouped[id, default: []].append(row)
        }
        return grouped
    }

    /// A journal can contain more than one attempt, in either order. A
    /// duplicate at the highest index is ambiguous. Older rows with no
    /// request receipt belong to attempt zero.
    public static func terminal(
        _ rows: [GenerationTelemetryRecord], generationID: String
    ) -> GenerationTelemetryRecord? {
        var latest = -1
        var result: GenerationTelemetryRecord?
        for row in rows {
            guard row.generationID == generationID else { return nil }
            let identity = row.requestReceipt
            let index = identity?.retryAttempt ?? 0
            guard index >= 0, identity == nil || identity?.generationID == generationID else { return nil }
            if index > latest {
                result = row
                latest = index
            } else if index == latest {
                result = nil
            }
        }
        return result
    }

    /// Save the completed verdict before reporting failure or abstention.
    /// Use the same encoded bytes in both locations even when --keep is set.
    public static func finishQualityReport(
        data: Data, diagnostics: URL, archive: URL, failures: [String], abstentions: [String]
    ) throws {
        let name = "bench-quality-composed.json"
        try data.write(to: archive.appendingPathComponent(name), options: .withoutOverwriting)
        try data.write(to: diagnostics.appendingPathComponent(name), options: .atomic)
        if !failures.isEmpty {
            throw CLIError(.qcRejected, "composed canonical quality FAILED: \(failures.joined(separator: "; "))")
        }
        if !abstentions.isEmpty {
            throw CLIError(
                .qcRejected,
                "composed canonical quality INCONCLUSIVE: \(abstentions.count) take(s) abstained, "
                    + "which is not a pass: \(abstentions.joined(separator: "; "))"
            )
        }
    }
}
