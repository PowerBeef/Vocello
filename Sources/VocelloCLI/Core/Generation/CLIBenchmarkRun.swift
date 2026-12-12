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

    /// A journal can contain more than one attempt, in either order. A
    /// duplicate at the highest index is ambiguous. Older rows with no
    /// request receipt belong to attempt zero.
    public static func terminal<Row>(
        _ rows: [Row], generationID: String, receipt: (Row) -> GenerationRequestReceipt?
    ) -> Row? {
        var latest = -1
        var result: Row?
        for row in rows {
            let identity = receipt(row)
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
