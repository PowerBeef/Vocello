import CryptoKit
import Foundation
import QwenVoiceCore

/// A diagnostic-only delivery attempt. Matching a transport error by its
/// message cannot authorize retaining audio. Require the request's typed QC
/// rejection, terminal engine row and matching bytes from the same generation.
public struct CLIBenchmarkRejection: Sendable {
    public let status: String
    public let fileName: String?
    public let sha256: String?
    public let byteCount: Int?

    private init(_ status: String, fileName: String? = nil, evidence: StartupReliabilityArtifactEvidence? = nil) {
        self.status = status
        self.fileName = fileName
        self.sha256 = evidence?.sha256
        self.byteCount = evidence?.byteCount
    }

    public static let notApplicable = Self("not-qc-rejection")

    public static func retain(
        generationID: UUID,
        runID: String,
        takeIndex: Int,
        cell: String,
        dataDirectory: URL,
        outputs: URL
    ) -> Self {
        let log = dataDirectory.appendingPathComponent("diagnostics/engine/generations.jsonl")
        guard let directory = try? StartupReliabilityDiagnosticEvidence.evidenceDirectory(
            appSupportDirectory: dataDirectory, runID: runID, generationID: generationID
        ), let contents = try? String(contentsOf: log, encoding: .utf8) else {
            return Self("unavailable")
        }
        let decoder = JSONDecoder()
        let key = generationID.uuidString
        var rows: [GenerationTelemetryRecord] = []
        for line in contents.split(separator: "\n") where line.contains(key) {
            guard let row = try? decoder.decode(GenerationTelemetryRecord.self, from: Data(line.utf8)) else {
                return Self("unverifiable")
            }
            guard row.layer == .engine, row.generationID == key else { continue }
            guard row.notes["benchRunID"] == runID,
                  row.notes["benchTakeIndex"] == String(takeIndex), row.notes["benchCell"] == cell else {
                return Self("unverifiable")
            }
            rows.append(row)
        }
        guard !rows.isEmpty else { return Self("unavailable") }
        guard let row = CLIBenchmarkRun.terminal(rows, generationID: key, receipt: \.requestReceipt),
              row.finishReason == GenerationTerminalReason.failed.rawValue, row.audioQC?.verdict == .fail else {
            return Self("unverifiable")
        }
        let rejection = GenerationTerminalDiagnosticEvidence.snapshot(from: [row])
        guard let receipt = rejection?.diagnosticArtifacts.first(where: { $0.kind == .rejectedAudio }) else {
            return Self("unavailable")
        }
        // The notes carry six decimal places. The QC report keeps full precision.
        guard row.notes["rejectedAudioSchemaVersion"] == "1",
              receipt.byteCount > 0, let duration = receipt.durationSeconds,
              let measured = row.audioQC?.durationSeconds, measured.isFinite,
              abs(duration - measured) <= 0.000_000_5 + measured.ulp else {
            return Self("unverifiable")
        }
        let source = directory.appendingPathComponent("rejected.wav")
        guard let info = try? source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]) else {
            return Self("unavailable")
        }
        guard info.isRegularFile == true, info.isSymbolicLink == false, info.fileSize == receipt.byteCount,
              let data = try? Data(contentsOf: source),
              data.count == receipt.byteCount,
              SHA256.hash(data: data).map({ unsafe String(format: "%02x", $0) }).joined() == receipt.sha256 else {
            return Self("unverifiable")
        }
        let name = "rejected_\(key).wav"
        do {
            try data.write(to: outputs.appendingPathComponent(name), options: .withoutOverwriting)
            return Self("retained", fileName: name, evidence: receipt)
        } catch {
            return Self("write-failed")
        }
    }
}
