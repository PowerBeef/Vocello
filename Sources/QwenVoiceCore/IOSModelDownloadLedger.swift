import CryptoKit
import Foundation

public struct IOSModelDownloadLedger: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 2

    public enum Status: String, Codable, Sendable {
        case queued
        case waitingForConnectivity
        case downloading
        case retrying
        case verifying
        case installing
        case cancelRequested
        case installed
        case failed
        case deleted
    }

    /// What a launch does with one durable request (RF-19, NET-1). A launch never restarts a
    /// failed request on its own: requeueing it made a persistent failure re-download
    /// gigabytes at every launch.
    public enum RestoreAction: Equatable, Sendable {
        /// A durable cancel intent or tombstone: the staged files are discarded and the request
        /// stays tombstoned (`deleted`). Only the user's Cancel writes `cancelRequested` (E-02).
        case discard
        /// The request names an artifact this build no longer delivers: it is recorded as
        /// failed and its staged files are discarded, since they can never resume; only an
        /// explicit Install replaces it.
        case markFailed
        /// The target is on disk: the request is recorded as installed.
        case markInstalled
        /// A failed request stays failed and keeps its staged files and verified work for an
        /// explicit Retry, which resumes from them.
        case keepFailed
        /// An installed request whose target has gone stays as it is; Install starts afresh.
        case keepInstalled
        /// Interrupted live work (queued, waiting, downloading, retrying, verifying or
        /// installing) is queued again and resumes.
        case requeue
    }

    public struct VerifiedFile: Codable, Equatable, Sendable {
        public let relativePath: String
        public let expectedSize: Int64
        public let sha256: String?

        public init(relativePath: String, expectedSize: Int64, sha256: String?) {
            self.relativePath = relativePath
            self.expectedSize = expectedSize
            self.sha256 = sha256
        }
    }

    public struct Request: Codable, Equatable, Sendable {
        public let logicalRequestID: String
        public let modelID: String
        public let artifactVersion: String
        public let repo: String
        public let revision: String
        public let targetFolder: String
        public let expectedFiles: [String]
        public var verifiedFiles: [VerifiedFile]
        public var retryCount: Int
        public var receivedBytes: Int64
        public var totalBytes: Int64
        public var status: Status
        /// Cellular opt-in active when this request's background tasks were created
        /// (R321-07 / BKL-39). Optional for backwards-compatible decode of older ledgers.
        public var allowsCellular: Bool?
        /// Legacy v2 rows acquire a permit before any resumed transfer starts.
        public internal(set) var resumePermitID: UUID?

        /// Whether `other` requests the exact same artifact delivery. A request
        /// whose identity differs (an artifact update) must be replaced whole,
        /// never resumed: carried-over `receivedBytes`/`verifiedFiles` from the
        /// superseded artifact are meaningless and can invalidate the ledger
        /// (a fully received larger artifact leaves `receivedBytes` above a
        /// smaller replacement's `totalBytes`).
        public func hasSameArtifactIdentity(as other: Request) -> Bool {
            artifactVersion == other.artifactVersion
                && repo == other.repo
                && revision == other.revision
                && expectedFiles == other.expectedFiles
        }

        /// Returns the durable request that should back an explicit Install/Retry action.
        ///
        /// Interrupted and failed requests retain their logical identity and verified work so
        /// URLSession restoration can resume them. Terminal tombstones do not: Delete and
        /// cancellation deliberately retain their final counters for diagnosis, and reusing
        /// those counters made a subsequent fresh install appear 100% complete before any new
        /// bytes arrived. An installed ledger whose target has disappeared is likewise a new
        /// request rather than resumable work.
        public func queuedForExplicitInstall(replacing replacement: Request) -> Request {
            guard hasSameArtifactIdentity(as: replacement),
                  ![.cancelRequested, .installed, .deleted].contains(status) else {
                return replacement
            }
            var resumed = self
            resumed.status = .queued
            resumed.totalBytes = replacement.totalBytes
            if status == .failed {
                resumed.allowsCellular = replacement.allowsCellular
                resumed.resumePermitID = nil
            }
            return resumed
        }

        /// What a launch does with this request (NET-1).
        /// - Parameters:
        ///   - artifactIsCurrent: this build's descriptor still names the request's model at
        ///     the request's artifact version.
        ///   - targetIsInstalled: the model's files are installed; read only for a current
        ///     artifact.
        public func restoreAction(
            artifactIsCurrent: Bool,
            targetIsInstalled: Bool
        ) -> IOSModelDownloadLedger.RestoreAction {
            // A durable cancel intent or tombstone always discards, whatever the artifact.
            if status == .cancelRequested || status == .deleted { return .discard }
            guard artifactIsCurrent else { return .markFailed }
            if targetIsInstalled { return .markInstalled }
            switch status {
            case .failed:
                return .keepFailed
            case .installed:
                return .keepInstalled
            case .queued, .waitingForConnectivity, .downloading, .retrying, .verifying, .installing:
                return .requeue
            case .cancelRequested, .deleted:
                return .discard
            }
        }

        public init(
            logicalRequestID: String,
            modelID: String,
            artifactVersion: String,
            repo: String,
            revision: String,
            targetFolder: String,
            expectedFiles: [String],
            verifiedFiles: [VerifiedFile],
            retryCount: Int,
            receivedBytes: Int64,
            totalBytes: Int64,
            status: Status,
            allowsCellular: Bool? = nil
        ) {
            self.logicalRequestID = logicalRequestID
            self.modelID = modelID
            self.artifactVersion = artifactVersion
            self.repo = repo
            self.revision = revision
            self.targetFolder = targetFolder
            self.expectedFiles = expectedFiles
            self.verifiedFiles = verifiedFiles
            self.retryCount = retryCount
            self.receivedBytes = receivedBytes
            self.totalBytes = totalBytes
            self.status = status
            self.allowsCellular = allowsCellular
        }
    }

    public let schemaVersion: Int
    public var requests: [Request]

    public init(requests: [Request] = []) {
        self.schemaVersion = Self.currentSchemaVersion
        self.requests = requests
    }

    /// Whether this ledger records a `.failed` request for the exact current artifact
    /// version of `modelID` (NET-1 / RB-06). A superseded artifact from an earlier app
    /// version (e.g. a 3.0 `.installed` request marked `.failed` on 3.1 launch via
    /// `restoreAction(artifactIsCurrent: false, ...)`) must not count as a failure of
    /// the current 3.1 artifact, or the RF-59 upgrade prompt would be suppressed.
    public func isCurrentArtifactFailed(modelID: String, artifactVersion: String) -> Bool {
        requests.first(where: { $0.modelID == modelID }).map { request in
            request.artifactVersion == artifactVersion && request.status == .failed
        } ?? false
    }

    public func validated() throws -> Self {
        guard schemaVersion == Self.currentSchemaVersion else {
            throw IOSModelDownloadLedgerError.unsupportedSchema(schemaVersion)
        }
        var logicalIDs = Set<String>()
        var modelIDs = Set<String>()
        for request in requests {
            let expectedFiles = Set(request.expectedFiles)
            let verifiedPaths = request.verifiedFiles.map(\.relativePath)
            guard isSafeIdentityComponent(request.logicalRequestID),
                  isSafeIdentityComponent(request.modelID),
                  isSafeIdentityComponent(request.artifactVersion),
                  isSafeRepo(request.repo),
                  isImmutableRevision(request.revision),
                  !request.targetFolder.isEmpty,
                  request.targetFolder != ".",
                  request.targetFolder != "..",
                  !request.targetFolder.contains("/"),
                  !request.targetFolder.contains("\\"),
                  request.expectedFiles.count == expectedFiles.count,
                  request.expectedFiles.allSatisfy({ isSafeRelativePath($0) }),
                  request.verifiedFiles.allSatisfy({ isSafeRelativePath($0.relativePath) }),
                  request.verifiedFiles.allSatisfy({ $0.expectedSize > 0 }),
                  request.verifiedFiles.allSatisfy({ isLowercaseSHA256($0.sha256) }),
                  verifiedPaths.count == Set(verifiedPaths).count,
                  Set(verifiedPaths).isSubset(of: expectedFiles),
                  request.receivedBytes >= 0,
                  request.totalBytes > 0,
                  request.receivedBytes <= request.totalBytes,
                  request.retryCount >= 0,
                  logicalIDs.insert(request.logicalRequestID).inserted,
                  modelIDs.insert(request.modelID).inserted else {
                throw IOSModelDownloadLedgerError.invalidDocument
            }
        }
        return self
    }

    private func isSafeRelativePath(_ value: String) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.hasPrefix("/")
            && !value.contains("\\")
            && value.removingPercentEncoding == value
            && value.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
    }

    private func isSafeRepo(_ value: String) -> Bool {
        let components = value.split(separator: "/", omittingEmptySubsequences: false)
        return components.count == 2 && components.allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".."
        }
    }

    private func isSafeIdentityComponent(_ value: String) -> Bool {
        !value.isEmpty
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && !value.contains("/")
            && !value.contains("\\")
            && !value.contains("://")
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    private func isImmutableRevision(_ value: String) -> Bool {
        value.count == 40 && value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }

    private func isLowercaseSHA256(_ value: String?) -> Bool {
        guard let value, value.count == 64 else { return false }
        return value.unicodeScalars.allSatisfy {
            CharacterSet(charactersIn: "0123456789abcdef").contains($0)
        }
    }
}

public enum IOSModelDownloadLedgerError: LocalizedError, Equatable, Sendable {
    case unsupportedSchema(Int)
    case invalidDocument

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version):
            return "Unsupported model-download ledger schema \(version)."
        case .invalidDocument:
            return "The model-download ledger is invalid."
        }
    }
}

public struct IOSModelDownloadLedgerStore {
    public let fileURL: URL
    public let fileManager: FileManager

    private let writeDocument: @Sendable (Data, URL) throws -> Void

    public init(fileURL: URL, fileManager: FileManager = .default) {
        self.init(fileURL: fileURL, fileManager: fileManager) { data, url in
            try data.write(to: url, options: .atomic)
        }
    }

    init(
        fileURL: URL,
        fileManager: FileManager = .default,
        writeDocument: @escaping @Sendable (Data, URL) throws -> Void
    ) {
        self.writeDocument = writeDocument
        self.fileURL = fileURL
        self.fileManager = fileManager
    }

    private func readDocument() throws -> IOSModelDownloadLedger {
        guard let data = try readIfPresent(fileURL) else { return IOSModelDownloadLedger() }
        return try JSONDecoder().decode(IOSModelDownloadLedger.self, from: data).validated()
    }

    public func load() throws -> IOSModelDownloadLedger {
        var ledger = try readDocument()
        for index in ledger.requests.indices {
            let row = ledger.requests[index]
            guard let permit = row.resumePermitID,
                  row.restoreAction(artifactIsCurrent: true, targetIsInstalled: false) == .requeue else { continue }
            if try readIfPresent(permitURL(for: row.modelID)) != Data(permit.uuidString.utf8) {
                ledger.requests[index].status = .failed
            }
        }
        return ledger
    }

    private func readIfPresent(_ url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    /// A bounded, single permit per model. A fresh nonce on Retry prevents an
    /// interrupted Retry write from reviving the previous failed attempt.
    private func permitURL(for modelID: String) -> URL {
        let key = Data(SHA256.hash(data: Data(modelID.utf8))).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
        return fileURL.appendingPathExtension(key + ".resume")
    }

    /// Called by the sole, serialized coordinator before admitting work. Legacy
    /// v2 requests remain readable and are upgraded before automatic resumption.
    public func saveQueuedRequests(_ ledger: inout IOSModelDownloadLedger) throws {
        var next = try ledger.validated()
        try prepareDirectory()
        for index in next.requests.indices {
            let request = next.requests[index]
            guard request.status == .queued, request.resumePermitID == nil else { continue }
            let permit = UUID()
            try Data(permit.uuidString.utf8).write(to: permitURL(for: request.modelID), options: .atomic)
            next.requests[index].resumePermitID = permit
        }
        try save(next)
        ledger = next
    }

    public enum TerminalError: Error, Equatable, Sendable {
        case resumeSuppressionUnavailable
    }

    private func revokeResumePermit(for modelID: String) throws {
        let url = permitURL(for: modelID)
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw CocoaError(.fileWriteUnknown)
            }
            try fileManager.removeItem(at: url)
        } catch CocoaError.fileReadNoSuchFile {
            return
        } catch CocoaError.fileNoSuchFile {
            return
        }
    }

    /// Terminal writes must surface errors. Disarm auto-resume before replacing
    /// the ledger so a full disk cannot leave a live-looking request on disk.
    /// The old JSON still carries the verified work and logical ID for Retry.
    public func saveTerminal(
        modelID: String,
        status: IOSModelDownloadLedger.Status,
        receivedBytes: Int64? = nil
    ) throws {
        guard [.failed, .installed, .deleted].contains(status) else {
            throw IOSModelDownloadLedgerError.invalidDocument
        }
        // The coordinator owns this model until the synchronous transition
        // finishes. Revoke even if the document itself has become unreadable.
        let permitRevoked: Bool
        do {
            try revokeResumePermit(for: modelID)
            permitRevoked = true
        } catch {
            // A durable terminal document also stops recovery. Try it even
            // when this volume refuses to unlink the permit.
            permitRevoked = false
        }
        do {
            try replaceTerminalRow(modelID: modelID, status: status, receivedBytes: receivedBytes)
        } catch {
            guard permitRevoked else { throw TerminalError.resumeSuppressionUnavailable }
            throw error
        }
    }

    private func replaceTerminalRow(
        modelID: String,
        status: IOSModelDownloadLedger.Status,
        receivedBytes: Int64?
    ) throws {
        // Terminal writes never need to read or trust the outgoing permit.
        var ledger = try readDocument()
        guard let index = ledger.requests.firstIndex(where: { $0.modelID == modelID }) else {
            if status == .deleted { return } // Older installations may have no row.
            throw IOSModelDownloadLedgerError.invalidDocument
        }
        if status != .deleted, [.cancelRequested, .deleted].contains(ledger.requests[index].status) {
            throw IOSModelDownloadLedgerError.invalidDocument
        }
        ledger.requests[index].status = status
        ledger.requests[index].resumePermitID = nil
        if let receivedBytes { ledger.requests[index].receivedBytes = receivedBytes }
        try save(ledger)
    }

    /// The outcome of `loadRecoveringUnusableDocument()`: the ledger to use, and the
    /// error that made the stored document unusable when it was moved aside.
    public struct Recovery {
        public let ledger: IOSModelDownloadLedger
        public let setAsideReason: (any Error)?
    }

    /// Loads the ledger; a stored document this build cannot use (undecodable, invalid,
    /// or written by a newer schema) is moved aside to `unusableDocumentURL` and an
    /// empty ledger is returned, so one bad document cannot block every later install
    /// (IOS-20). Only in-flight bookkeeping is lost: installed models are found on disk,
    /// and interrupted downloads restart from their staged partials. A read failure
    /// (the file is protected or the volume failed) is rethrown untouched: that
    /// document may be fine.
    public func loadRecoveringUnusableDocument() throws -> Recovery {
        do {
            return Recovery(ledger: try load(), setAsideReason: nil)
        } catch let error where error is DecodingError || error is IOSModelDownloadLedgerError {
            let aside = unusableDocumentURL
            if fileManager.fileExists(atPath: aside.path) {
                try fileManager.removeItem(at: aside)
            }
            try fileManager.moveItem(at: fileURL, to: aside)
            return Recovery(ledger: IOSModelDownloadLedger(), setAsideReason: error)
        }
    }

    /// Where an unusable document is kept for diagnosis; only the latest is kept.
    public var unusableDocumentURL: URL {
        fileURL.deletingPathExtension().appendingPathExtension("unusable.json")
    }

    private func prepareDirectory() throws {
        try fileManager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
    }

    public func save(_ ledger: IOSModelDownloadLedger) throws {
        let validated = try ledger.validated()
        try prepareDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try writeDocument(encoder.encode(validated), fileURL)
    }
}
