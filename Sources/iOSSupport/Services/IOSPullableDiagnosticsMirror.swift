import Foundation
#if !(os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS)
import OSLog
import QwenVoiceCore
import Synchronization
#endif

/// Copies App-Group `diagnostics/<layer>/generations.jsonl` into the app's own
/// container at `Library/Caches/Vocello/diagnostics/<layer>/generations.jsonl`.
///
/// devicectl can pull appDataContainer but NOT the App Group, so on-device
/// bench/gate lanes read telemetry from the Caches mirror (see
/// `scripts/ios_device.sh pull` and `IOSDeviceDiagnosticsRunner`).
/// Shipping iOS distribution builds omit internal and device diagnostics
/// (`Guideline 2.5.19`) and compile out the mirror implementation.
enum IOSPullableDiagnosticsMirror {
    #if os(iOS) && !VOCELLO_INTERNAL_DIAGNOSTICS && !QVOICE_DEVICE_DIAGNOSTICS
    static var pullableRoot: URL? { nil }

    static func syncEngineTelemetryIfEnabled() {}

    static func syncGenerationTelemetryIfEnabled(generationID: UUID, publishedAudioURL: URL? = nil) {
        _ = (generationID, publishedAudioURL)
    }

    static func captureAuditOutput(
        from source: URL, generationID: UUID, environment: [String: String],
        telemetryEnabled: Bool, pullableRoot: URL
    ) throws -> URL? {
        _ = (source, generationID, environment, telemetryEnabled, pullableRoot)
        return nil
    }

    enum AuditCaptureError: Error { case outOfBounds, identityCollision }

    static func syncGenerationTelemetry(
        generationID: String,
        from sourceRoot: URL,
        into pullableRoot: URL,
        runID: String? = nil
    ) {
        _ = (generationID, sourceRoot, pullableRoot, runID)
    }

    static func syncEngineTelemetry(from sourceRoot: URL, into pullableRoot: URL) {
        _ = (sourceRoot, pullableRoot)
    }
    #else
    private static let logger = Logger(
        subsystem: "com.patricedery.vocello",
        category: "pullable-diagnostics-mirror"
    )
    /// App-Group diagnostics dir where the in-process engine writes JSONL rows.
    private static var appGroupDiagnosticsRoot: URL {
        AppPaths.appSupportDir.appendingPathComponent("diagnostics", isDirectory: true)
    }

    /// devicectl-pullable export root (`Library/Caches/Vocello/diagnostics`).
    static var pullableRoot: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Vocello", isDirectory: true)
            .appendingPathComponent("diagnostics", isDirectory: true)
    }

    /// Mirror engine/app JSONL telemetry after each debug generation so the
    /// XCUITest benchmark validator can pull and gate without a diagnostics sentinel.
    static func syncEngineTelemetryIfEnabled() {
        guard TelemetryGate.resolvedEnabled else { return }
        guard let pullableRoot else { return }
        syncEngineTelemetry(from: appGroupDiagnosticsRoot, into: pullableRoot)
    }

    /// Export only the rows and verbose sidecar owned by one completed UI
    /// generation. This avoids copying the App Group's historical diagnostics
    /// corpus after every XCUITest take; the shell validator still filters the
    /// pullable log by the benchmark run id.
    static func syncGenerationTelemetryIfEnabled(generationID: UUID, publishedAudioURL: URL? = nil) {
        guard TelemetryGate.resolvedEnabled else { return }
        guard let pullableRoot else { return }
        if let publishedAudioURL {
            do {
                _ = try captureAuditOutput(
                    from: publishedAudioURL, generationID: generationID,
                    environment: ProcessInfo.processInfo.environment,
                    telemetryEnabled: TelemetryGate.resolvedEnabled, pullableRoot: pullableRoot
                )
            } catch {
                // The host requires the exact WAV digest; missing capture fails
                // qualification without misreporting successful synthesis.
                let summary = DiagnosticPrivacy.summary(of: error).description
                logger.error("audit output capture failed: \(summary, privacy: .public)")
            }
        }
        let generationID = generationID.uuidString
        let environment = ProcessInfo.processInfo.environment
        let runID = StartupReliabilityDiagnosticEvidence.captureRunID(
            environment: environment,
            telemetryEnabled: TelemetryGate.resolvedEnabled
        )
        // The headless runner exports parent/child launches with an explicit ID.
        // Never treat conflicting identities as an anonymous UI generation.
        if runID == nil, environment["QVOICE_IOS_DEVICE_RUN_ID"] != nil || environment["QVOICE_MAC_BENCH_RUN_ID"] != nil {
            return
        }
        syncGenerationTelemetry(
            generationID: generationID,
            from: appGroupDiagnosticsRoot,
            into: pullableRoot, runID: runID
        )

        // Run-scoped UI diagnostics are pulled independently from the app's
        // historical telemetry mirror. Export the same generation-filtered
        // rows into that run directory so request-receipt parity can be proven
        // without copying unrelated prior runs. Keep the global destination
        // above for existing benchmark and acceptance consumers.
        if let runID {
            let runRoot = pullableRoot.appendingPathComponent(runID, isDirectory: true)
            syncGenerationTelemetry(
                generationID: generationID,
                from: appGroupDiagnosticsRoot,
                into: runRoot, runID: runID
            )
            syncStartupReliabilityEvidence(
                generationID: generationID,
                runID: runID,
                from: appGroupDiagnosticsRoot,
                into: runRoot
            )
        }
    }

    /// Complete the export before publishing the sentinel. Preserve the global mirror
    /// for existing consumers. The one-take engine probe can collect its own tiny
    /// subtree instead of downloading every prior run over the wireless link.
    static func syncTerminalTelemetry(
        generationID: String, from sourceRoot: URL, into pullableRoot: URL,
        runID: String, singleTakePassed: Bool
    ) {
        syncGenerationTelemetry(generationID: generationID, from: sourceRoot, into: pullableRoot, runID: runID)
        guard singleTakePassed, runID.hasPrefix("ios-engine-"),
              StartupReliabilityDiagnosticEvidence.isValidRunID(runID) else { return }
        syncGenerationTelemetry(
            generationID: generationID, from: sourceRoot,
            into: pullableRoot.appendingPathComponent(runID, isDirectory: true), runID: runID
        )
    }

    /// Diagnostic-only copy of an already published file, before test-owned
    /// History cleanup. No decoding, normalization, model residency or source
    /// removal. The engine's existing samplingWAVDigest authenticates it later.
    static func captureAuditOutput(
        from source: URL, generationID: UUID, environment: [String: String],
        telemetryEnabled: Bool, pullableRoot: URL
    ) throws -> URL? {
        guard let runID = StartupReliabilityDiagnosticEvidence.captureRunID(
            environment: environment, telemetryEnabled: telemetryEnabled
        ), runID.hasPrefix("ios-xcui-control-audit-")
            || runID.hasPrefix("ios-startup-reliability-") else { return nil }
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: source.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (44...64 * 1024 * 1024).contains(size) else { throw AuditCaptureError.outOfBounds }
        let directory = pullableRoot.appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent("outputs", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent("\(generationID.uuidString).wav")
        if fm.fileExists(atPath: destination.path) {
            guard try SamplingTakeEvidence.sha256FileDigest(at: destination)
                == SamplingTakeEvidence.sha256FileDigest(at: source) else { throw AuditCaptureError.identityCollision }
            return destination
        }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let total = try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
        guard files.count < 201, total + size <= 256 * 1024 * 1024 else { throw AuditCaptureError.outOfBounds }
        let staging = directory.appendingPathComponent(".capture-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        try fm.copyItem(at: source, to: staging)
        try fm.moveItem(at: staging, to: destination)
        return destination
    }

    enum AuditCaptureError: Error { case outOfBounds, identityCollision }

    /// The sink appends LF-terminated JSON and prunes by atomic replacement.
    /// Keep byte ranges, never the historical telemetry or decoded objects.
    struct GenerationLogIndex: Sendable {
        private struct Header: Decodable { let generationID: String }

        private struct Ownership: Decodable {
            struct Notes: Decodable {
                let benchRunID: String?
                let benchCell: String?
                let benchLaunchID: String?
            }
            let notes: Notes?

            func belongs(to runID: String) -> Bool {
                // The language planner launches one child per (cell, seed). Both
                // telemetry layers stamp the parent ID and the cell. Match the full
                // child, never just a prefix shared by several launches.
                let cohort = runID.hasPrefix("ios-lang-cohort-")
                if (cohort || runID.hasPrefix("ios-lang-bench-")), runID.contains("--") {
                    guard notes?.benchLaunchID == runID,
                          let parent = notes?.benchRunID, let cell = notes?.benchCell,
                          !parent.contains("--"), !cell.isEmpty else { return false }
                    let child = parent + "--" + cell
                    if !cohort { return runID == child }
                    let prefix = child + "--s"
                    guard runID.hasPrefix(prefix) else { return false }
                    let suffix = runID.dropFirst(prefix.count)
                    guard let seedIndex = Int(suffix), seedIndex > 0 else { return false }
                    return suffix == (seedIndex < 10 ? "0\(seedIndex)" : "\(seedIndex)")
                }
                // UI-only generations need no benchmark context.
                if let launch = notes?.benchLaunchID, launch != runID { return false }
                guard let owner = notes?.benchRunID else { return true }
                return owner == runID
            }
        }

        private struct Stamp: Equatable {
            let volume: UInt64
            let inode: UInt64
            let born: Date?
            let modified: Date?
            let length: Int

            init(_ url: URL) throws {
                let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
                guard let volume = attrs[.systemNumber] as? NSNumber,
                      let inode = attrs[.systemFileNumber] as? NSNumber,
                      let length = attrs[.size] as? NSNumber, length.intValue >= 0
                else { throw LogError.changed }
                self.volume = volume.uint64Value
                self.inode = inode.uint64Value
                born = attrs[.creationDate] as? Date
                modified = attrs[.modificationDate] as? Date
                self.length = length.intValue
            }

            func continues(_ prior: Stamp) -> Bool {
                volume == prior.volume && inode == prior.inode && born == prior.born
                    && (length > prior.length || (length == prior.length && modified == prior.modified))
            }
        }

        private struct Cursor {
            var stamp: Stamp
            var complete = 0
            var anchor = Data()
            var ranges: [String: [Range<Int>]] = [:]
            var count = 0
        }

        private enum LogError: Error { case changed, partialDestination, invalidOwnership }
        private var logs: [URL: Cursor] = [:]
        private(set) var scannedBytes = 0

        private func read(_ handle: FileHandle, _ range: Range<Int>) throws -> Data {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            var data = Data()
            while data.count < range.count {
                guard let part = try handle.read(upToCount: range.count - data.count), !part.isEmpty
                else { throw LogError.changed }
                data.append(part)
            }
            return data
        }

        fileprivate mutating func rows(
            in url: URL, id: String, runID: String?, destination: Bool = false
        ) throws -> (matches: [Data], total: Int) {
            guard FileManager.default.fileExists(atPath: url.path) else {
                logs[url] = nil
                return ([], 0)
            }
            // A file rotated during a read must be revisited under its new identity.
            for _ in 0 ..< 2 {
                let stamp = try Stamp(url)
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                var cursor = logs.removeValue(forKey: url) ?? Cursor(stamp: stamp)
                if !stamp.continues(cursor.stamp) {
                    cursor = Cursor(stamp: stamp)
                } else if stamp.length > cursor.stamp.length, !cursor.anchor.isEmpty {
                    let tail = cursor.complete - cursor.anchor.count ..< cursor.complete
                    if try read(file, tail) != cursor.anchor { cursor = Cursor(stamp: stamp) }
                }
                let decoder = JSONDecoder()
                var extra: [Range<Int>] = []
                var position = cursor.complete
                var pending = Data()
                while position < stamp.length {
                    let limit = position + min(65_536, stamp.length - position)
                    let block = try read(file, position ..< limit)
                    position = limit
                    scannedBytes += block.count
                    let start = pending.endIndex
                    pending.append(block)
                    // The incomplete prefix has no delimiter. Search the new bytes only,
                    // including when a large submission profile spans several blocks.
                    guard let newline = pending[start...].lastIndex(of: 10) else { continue }
                    for line in pending[...newline].split(separator: 10, omittingEmptySubsequences: false).dropLast() {
                        let end = cursor.complete + line.count + 1
                        let range = cursor.complete ..< end
                        cursor.complete = end
                        guard let header = try? decoder.decode(Header.self, from: line) else { continue }
                        if cursor.count < 8_192 {
                            cursor.ranges[header.generationID, default: []].append(range)
                        } else if header.generationID == id {
                            extra.append(range)
                        }
                        cursor.count += 1
                    }
                    pending.removeSubrange(...newline)
                }
                if destination, cursor.complete != stamp.length { throw LogError.partialDestination }
                var matches: [Data] = []
                let ranges = (cursor.ranges[id] ?? []) + extra
                for range in ranges {
                    let row = try read(file, range)
                    guard let header = try? decoder.decode(Header.self, from: row), header.generationID == id
                    else { throw LogError.changed }
                    // Global qualification counts even malformed duplicates.
                    // Only the export to a specific run filters on ownership.
                    if let runID {
                        guard let ownership = try? decoder.decode(Ownership.self, from: row) else { throw LogError.invalidOwnership }
                        guard ownership.belongs(to: runID) else { continue }
                    }
                    matches.append(row)
                }
                let tail = max(0, cursor.complete - 128) ..< cursor.complete
                cursor.anchor = try read(file, tail)
                guard try Stamp(url) == stamp else { continue }
                cursor.stamp = stamp
                // Limit retained file identities and row offsets, including after long test sessions.
                if logs.count >= 12 { logs.removeAll(keepingCapacity: true) }
                if cursor.count <= 8_192 { logs[url] = cursor }
                return (matches, ranges.count)
            }
            throw LogError.changed
        }

        mutating func export(
            generationID: String, runID: String?, from source: URL, into destination: URL,
            updateSidecar: (Bool) throws -> Void = { _ in }
        ) throws -> Bool {
            let lines: [Data], existing: [Data], sourceCount: Int, destinationCount: Int
            do {
                (lines, sourceCount) = try rows(in: source, id: generationID, runID: runID)
                guard !lines.isEmpty else {
                    if sourceCount != 0 { try updateSidecar(false) }
                    return false
                }
                (existing, destinationCount) = try rows(
                    in: destination, id: generationID, runID: runID, destination: true
                )
            } catch let readError {
                // A partial destination must not keep a previously exported sample
                // eligible after the source becomes ambiguous.
                do {
                    try updateSidecar(false)
                } catch {
                    let summary = DiagnosticPrivacy.summary(of: error).description
                    logger.error("could not archive ambiguous samples: \(summary, privacy: .public)")
                }
                throw readError
            }
            let unique = sourceCount == 1 && (destinationCount == 0 || (destinationCount == 1 && existing == lines))
            if !unique { try updateSidecar(false) }
            var copies: [Data: Int] = [:]
            for row in existing { copies[row, default: 0] += 1 }
            var payload = Data()
            // Export is idempotent, but duplicate rows in the source must still fail qualification.
            for row in lines {
                if let count = copies[row], count > 0 {
                    copies[row] = count - 1
                } else {
                    payload.append(row)
                }
            }
            if !payload.isEmpty { try append(payload, to: destination) }
            // Samples identify only a generation. Never assign one sidecar to a
            // duplicate or to a UUID shared by different run owners.
            if unique { try updateSidecar(true) }
            return true
        }

        private func append(_ payload: Data, to destination: URL) throws {
            let manager = FileManager.default
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if manager.fileExists(atPath: destination.path) {
                let file = try FileHandle(forWritingTo: destination)
                defer { try? file.close() }
                let start = try file.seekToEnd()
                do {
                    try file.write(contentsOf: payload)
                } catch {
                    try? file.truncate(atOffset: start)
                    throw error
                }
            } else {
                try payload.write(to: destination, options: .atomic)
            }
        }
    }

    private static let mirror = Mutex(GenerationLogIndex())

    /// Qualification checks all matching records so a duplicate or foreign
    /// run cannot be hidden by the mirror's export filtering.
    static func generationRows(at url: URL, generationID: UUID) throws -> [Data] {
        try mirror.withLock { index in
            try index.rows(in: url, id: generationID.uuidString, runID: nil).matches
        }
    }

    static func syncGenerationTelemetry(
        generationID: String,
        from sourceRoot: URL,
        into pullableRoot: URL,
        runID: String? = nil
    ) {
        guard UUID(uuidString: generationID) != nil else { return }
        mirror.withLock { index in
            for layer in ["engine", "engine-service", "app"] {
                let source = sourceRoot.appendingPathComponent(layer, isDirectory: true)
                let destination = pullableRoot.appendingPathComponent(layer, isDirectory: true)
                do {
                    _ = try index.export(
                        generationID: generationID, runID: runID,
                        from: source.appendingPathComponent("generations.jsonl"),
                        into: destination.appendingPathComponent("generations.jsonl")
                    ) { eligible in
                        guard layer != "engine-service" else { return }
                        let name = "samples-\(generationID).jsonl"
                        let target = destination.appendingPathComponent(name)
                        if eligible {
                            try mirrorFileIfPresent(from: source.appendingPathComponent(name), to: target)
                        } else if destination != source, FileManager.default.fileExists(atPath: target.path) {
                            // Preserve prior evidence but remove it from qualification immediately.
                            let archived = destination.appendingPathComponent(".ambiguous-\(UUID().uuidString)-\(name)")
                            try FileManager.default.moveItem(at: target, to: archived)
                        }
                    }
                } catch {
                    let summary = DiagnosticPrivacy.summary(of: error).description
                    logger.error("could not export \(layer, privacy: .public) diagnostics: \(summary, privacy: .public)")
                }
            }
        }
    }

    private static func mirrorFileIfPresent(from source: URL, to destination: URL) throws {
        let manager = FileManager.default
        guard manager.fileExists(atPath: source.path) else { return }
        let parent = destination.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staged = parent.appendingPathComponent(".mirror-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: staged) }
        try manager.copyItem(at: source, to: staged)
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: staged)
        } else {
            try manager.moveItem(at: staged, to: destination)
        }
    }

    static func syncEngineTelemetry(from sourceRoot: URL, into pullableRoot: URL) {
        mirror.withLock { _ in
            for layer in ["engine", "engine-service", "app"] {
                let from = sourceRoot.appendingPathComponent(layer, isDirectory: true)
                    .appendingPathComponent("generations.jsonl", isDirectory: false)
                let to = pullableRoot.appendingPathComponent(layer, isDirectory: true)
                    .appendingPathComponent("generations.jsonl", isDirectory: false)
                do {
                    try mirrorFileIfPresent(from: from, to: to)
                } catch {
                    let summary = DiagnosticPrivacy.summary(of: error).description
                    logger.error("could not mirror \(layer, privacy: .public) telemetry: \(summary, privacy: .public)")
                }
            }
        }
    }

    private static func syncStartupReliabilityEvidence(
        generationID: String,
        runID: String,
        from sourceRoot: URL,
        into runRoot: URL
    ) {
        let fileManager = FileManager.default
        let source = sourceRoot
            .appendingPathComponent("startup-reliability-evidence", isDirectory: true)
            .appendingPathComponent(runID, isDirectory: true)
            .appendingPathComponent(generationID, isDirectory: true)
        guard fileManager.fileExists(atPath: source.path) else { return }
        let destination = runRoot
            .appendingPathComponent("evidence", isDirectory: true)
            .appendingPathComponent(generationID, isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: destination)
            try fileManager.copyItem(at: source, to: destination)
        } catch {
            let summary = DiagnosticPrivacy.summary(of: error).description
            logger.error("could not export startup evidence: \(summary, privacy: .public)")
        }
    }
    #endif

}
