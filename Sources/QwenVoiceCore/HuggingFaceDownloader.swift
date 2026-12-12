import CryptoKit
import Foundation
import OSLog
import Synchronization

/// Trace-only intervals of a model download (DW-03): the whole artifact run,
/// each file's staging and each SHA-256 verification pass. Every interval takes
/// its own signpost ID because files download and verify concurrently. They
/// carry no take correlation and no `timingsMS` key, so the benchmark trace
/// parsers (`scripts/lib/trace_intervals.py`) ignore them.
private enum ModelDownloadSignposts {
    static let signposter = OSSignposter(
        subsystem: "com.qwenvoice.engine",
        category: "model-download"
    )
}

/// Downloads a HuggingFace model repository using native URLSession.
public final class HuggingFaceDownloader: NSObject, URLSessionDownloadDelegate {

    public enum DownloadPhase: String, Equatable, Sendable {
        case queued
        case waitingForConnectivity
        case downloading
        case retrying
        case verifying
        case installing
        case cancelling
    }

    /// A Retry may share the logical request and staging with an earlier run.
    /// Capture this value before crossing from the registry to the UI actor.
    public struct RepositoryOperation: Hashable, Sendable {
        public let request: ModelDownloadRequestIdentity
        public let generation: UInt64

        public init(request: ModelDownloadRequestIdentity, generation: UInt64) {
            self.request = request
            self.generation = generation
        }
    }

    public struct RepositoryProgress: Equatable, Sendable {
        public let downloadedBytes: Int64
        public let totalBytes: Int64
        public let completedFiles: Int
        public let totalFiles: Int
        public let bytesPerSecond: Int64?
        public let isStalled: Bool
        public let estimatedSecondsRemaining: Double?
        public let retryCount: Int
        public let statusMessage: String?
        public let phase: DownloadPhase
        /// Typed reason of the file-level retry; set only while `phase == .retrying`.
        public var retryReason: RetryReason?
        /// Actual shared-component bytes pinned and preverified for this download run
        /// (after `pinReusedSharedComponents` resolves any fallback, R321-07 / BKL-39).
        public var preverifiedBytes: Int64 = 0
        public var operation: RepositoryOperation?
    }

    public struct TransferMetrics: Codable, Equatable, Sendable {
        public let relativePath: String?
        public let protocolName: String?
        public let redirectCount: Int
        public let reusedConnection: Bool
        public let cellular: Bool
        public let constrained: Bool
        public let expensive: Bool
        public let transferredBytes: Int64
        public let durationSeconds: Double
    }

    public struct LifecycleEvent: Sendable {
        public let event: String
        public let taskID: Int?
        public let identity: ModelDownloadTaskIdentity?
        public let transferredBytes: Int64?
        public let taskCount: Int?

        public init(
            event: String,
            taskID: Int? = nil,
            identity: ModelDownloadTaskIdentity? = nil,
            transferredBytes: Int64? = nil,
            taskCount: Int? = nil
        ) {
            self.event = event
            self.taskID = taskID
            self.identity = identity
            self.transferredBytes = transferredBytes
            self.taskCount = taskCount
        }
    }

    /// How byte-range chunk downloads map onto URLSessions. HTTP/2 and HTTP/3 prefer
    /// multiplexing every task for a host onto one connection, which would leave all
    /// chunks sharing a single connection's CDN throughput shaping. `.perWorker` gives
    /// each chunk worker its own foreground URLSession so chunks ride distinct
    /// connections. Ignored on background sessions, where every chunk task must ride
    /// the one background session so it survives process death.
    public enum ChunkSessionStrategy: Sendable {
        case shared
        case perWorker
    }

    /// Tunable download-engine parameters. Defaults match the shipping macOS/CLI profile:
    /// up to 6 files in flight, per-file byte-range chunking ON (the 2026-08-08 controlled
    /// comparison measured an 87% median transfer-time improvement: the CDN shapes
    /// throughput per connection, so the multi-gigabyte long pole must not ride a single
    /// stream), and the foreground URLSession capped at `maxConnectionsPerHost`. iOS also
    /// chunks by default (2026-08-11, maintainer call recorded in model-delivery.md): the
    /// mechanism is background-capable — range-qualified schema-v2 task identities survive
    /// relaunch adoption, and chunk transfers on a background session fan out to the
    /// daemon up front with a larger per-range size set by the caller (128 MiB).
    /// Chunking parameters: files at or above `chunkedDownloadThreshold` split into
    /// `chunkTargetSize` ranges drained by `chunkWorkerCount` workers, with a shrinking
    /// tail (quarter-size ranges over the final `chunkWorkerCount x chunkTargetSize`
    /// bytes) so the last ranges never leave one throttled connection running alone.
    public struct Configuration: Sendable {
        public var maxConcurrentFiles = 6
        public var chunkLargeFiles = true
        public var chunkedDownloadThreshold: Int64 = 96 * 1024 * 1024
        public var chunkTargetSize: Int64 = 64 * 1024 * 1024
        public var chunkWorkerCount = 4
        public var maxConnectionsPerHost = 6
        public var chunkSessionStrategy: ChunkSessionStrategy = .shared
        public var maxDownloadRetries = 3
        /// Background sessions only. `nil` (the default) submits every missing range to
        /// the daemon up front so each survives process death; a value drains ranges
        /// through that many in-flight workers instead, like the foreground pool (the
        /// PA-29 comparison arm: on one multiplexed connection, more in-flight ranges
        /// add latency, not bandwidth). Unsubmitted ranges then wait for relaunch.
        public var backgroundInFlightRangeLimit: Int?
        /// Bounded retries of one byte range after a transient failure (a network or
        /// transport error, a short or mismatched 206 body, HTTP 408/429/5xx) before the
        /// failure escalates to the file-level retry. Each retry re-requests only that
        /// range under the same range-qualified identity; the partial and the
        /// completed-range sidecar are kept.
        public var maxRangeRetries = 3
        /// How long a foreground run waits for another owner of its model's staging
        /// tree (a cancelled run of this process still unwinding, or another process)
        /// before refusing (CORE-13). Background sessions take no staging lock.
        public var stagingLockPatience: Duration = .seconds(5)
        /// Read as each request is built: whether that request may use cellular data.
        /// `nil` leaves every request to the session's `allowsCellularAccess` (macOS and
        /// the CLI). The iPhone allows cellular on its background session and passes the
        /// user's opt-in here (RF-35), so a request built while it is off stays on Wi-Fi.
        public var cellularAccess: (@Sendable () -> Bool)?
        /// Background sessions only (RB-08): when `true`, `finishRun` leaves background
        /// session completion-handler flushing to the caller (`IOSModelDownloadCoordinator`),
        /// and `urlSessionDidFinishEvents` forwards directly to `backgroundSessionCompletionHandler`
        /// so the coordinator can flush strictly after terminal ledger writes and queue advancement.
        public var defersBackgroundEventCompletionToCaller = false
        public init() {}
    }

    /// Typed, privacy-safe reason for a retry. The raw value is the sanitized token the
    /// diagnostics store persists on `retrying` phase records and `range-retry` events.
    public enum RetryReason: String, Equatable, Sendable, CaseIterable {
        /// HTTP 200 on a range request, or a Content-Range naming a different range.
        case rangeResponse = "range-response"
        /// A 206 whose body length (or truncated Content-Range) does not cover the range.
        case shortRange = "short-range"
        case chunkAssembly = "chunk-assembly"
        case integrity
        case network
        case http429 = "http-429"
        case http5xx = "http-5xx"
        case httpOther = "http-other"
        case cancelled
        case configuration

        public init(classifying error: Error) {
            guard let downloadError = error as? DownloadError else {
                self = error is CancellationError ? .cancelled : .network
                return
            }
            switch downloadError {
            case .cancelled: self = .cancelled
            case .httpError(let statusCode, _, _):
                if statusCode == 429 {
                    self = .http429
                } else if (500...599).contains(statusCode) {
                    self = .http5xx
                } else {
                    self = .httpOther
                }
            case .fileDownloadFailed: self = .network
            case .integrityCheckFailed: self = .integrity
            case .rangeUnsupported: self = .rangeResponse
            case .shortRange: self = .shortRange
            case .chunkAssemblyFailed: self = .chunkAssembly
            case .invalidRemotePath, .invalidLocalDestination, .apiError: self = .configuration
            }
        }
    }

    /// One scheduled per-range retry, for privacy-safe delivery diagnostics. The relative
    /// path is the catalog's repository-relative path; no URL or filesystem path is carried.
    public struct RangeRetryEvent: Equatable, Sendable {
        public let relativePath: String
        public let rangeStart: Int64
        public let rangeLength: Int64
        public let attempt: Int
        public let reason: RetryReason
        public let delaySeconds: Double
    }

    public enum DownloadError: LocalizedError {
        case cancelled
        case httpError(statusCode: Int, path: String, retryAfterSeconds: Double? = nil)
        case fileDownloadFailed(path: String, underlying: Error)
        case integrityCheckFailed(path: String, reason: String)
        case rangeUnsupported(path: String)
        /// A 206 for the requested range whose body is shorter than (or otherwise differs
        /// from) the range length, or whose Content-Range was truncated to a prefix of it.
        /// Transient: the range is retried on its own and is never written or recorded.
        case shortRange(path: String, expectedBytes: Int64, receivedBytes: Int64)
        case chunkAssemblyFailed(path: String, reason: String)
        case invalidRemotePath(String)
        case invalidLocalDestination(String)
        case apiError(String)

        /// Names a file by its last path component only: the catalog file name, never
        /// the local folder it was staged in, and an underlying error's text only
        /// after redaction. These descriptions reach the CLI, the Mac model list and
        /// the iPhone installer (AUD-08); diagnostics record the typed summary.
        public var errorDescription: String? {
            switch self {
            case .cancelled:
                return "Download cancelled"
            case .httpError(let code, let path, _):
                return "HTTP \(code) downloading \(Self.fileName(path))"
            case .fileDownloadFailed(let path, let underlying):
                let detail = DiagnosticPrivacy.redactedText(underlying.localizedDescription)
                return "Failed to download \(Self.fileName(path)): \(detail)"
            case .integrityCheckFailed(let path, let reason):
                return "Downloaded file failed integrity checks for \(Self.fileName(path)): \(reason)"
            case .rangeUnsupported(let path):
                return "Server did not honor the byte-range request for \(Self.fileName(path)); retrying as a single stream"
            case .shortRange(let path, let expectedBytes, let receivedBytes):
                return "Byte range for \(Self.fileName(path)) returned \(receivedBytes) bytes instead of \(expectedBytes)"
            case .chunkAssemblyFailed(let path, let reason):
                return "Failed to assemble byte-range chunk for \(Self.fileName(path)): \(DiagnosticPrivacy.redactedText(reason))"
            case .invalidRemotePath(let path):
                return "Rejected unsafe remote path: \(Self.fileName(path))"
            case .invalidLocalDestination(let path):
                return "Rejected unsafe local destination: \(Self.fileName(path))"
            case .apiError(let message):
                return message
            }
        }

        static func fileName(_ path: String) -> String {
            let name = (path as NSString).lastPathComponent
            return name.isEmpty ? "the file" : name
        }
    }

    public struct RepoFile: Sendable, Hashable {
        public let path: String
        public let size: Int64
        public let sha256: String?
        /// If set, download this file from this absolute URL instead of resolving it from
        /// `{resolveBaseURL}/{repo}/resolve/{revision}/{path}`. iOS passes its catalog's validated
        /// per-file URLs here (host allowlist enforced by `IOSModelDeliverySupport.downloadURL`).
        public let absoluteURL: URL?

        public init(path: String, size: Int64, sha256: String?, absoluteURL: URL? = nil) {
            self.path = path
            self.size = size
            self.sha256 = sha256
            self.absoluteURL = absoluteURL
        }
    }

    /// Exact durable-byte provenance for one completed repository installation.
    /// `reusedVerifiedBytes` covers catalog files omitted by shared-component reuse,
    /// already-verified staged files, and verified partial ranges recovered after a
    /// cancellation or process relaunch. It never includes transient wire bytes.
    public struct RepositoryTransferAccounting: Equatable, Sendable {
        public let reusedVerifiedBytes: Int64

        public init(reusedVerifiedBytes: Int64) {
            self.reusedVerifiedBytes = max(0, reusedVerifiedBytes)
        }
    }

    struct DownloadedTemporaryFile: Sendable {
        let url: URL
        let statusCode: Int?
        let retryAfterSeconds: Double?
        let contentRange: String?
    }

    final class RepositoryProgressHandlerBox: Sendable {
        let handler: @Sendable (RepositoryProgress) -> Void

        init(_ handler: @escaping @Sendable (RepositoryProgress) -> Void) {
            self.handler = handler
        }
    }

    final class TransferMetricsHandlerBox: Sendable {
        let handler: @Sendable (TransferMetrics) -> Void

        init(_ handler: @escaping @Sendable (TransferMetrics) -> Void) {
            self.handler = handler
        }
    }

    final class VerifiedArtifactHandlerBox: Sendable {
        let handler: @Sendable @concurrent (VerifiedArtifactReceipt, RepositoryOperation?) async -> Void

        init(_ handler: @escaping @Sendable @concurrent (VerifiedArtifactReceipt, RepositoryOperation?) async -> Void) {
            self.handler = handler
        }
    }

    final class LifecycleEventHandlerBox: Sendable {
        let handler: @Sendable (LifecycleEvent) -> Void

        init(_ handler: @escaping @Sendable (LifecycleEvent) -> Void) {
            self.handler = handler
        }
    }

    final class RangeRetryHandlerBox: Sendable {
        let handler: @Sendable (RangeRetryEvent) -> Void

        init(_ handler: @escaping @Sendable (RangeRetryEvent) -> Void) {
            self.handler = handler
        }
    }

    /// One process at a time stages a model (CORE-13). The app and the CLI share the
    /// models folder, and two concurrent installs of one model would interleave
    /// partials, completed-range sidecars and staged files. The lock file sits beside
    /// the staging tree, which a successful run removes, and is never unlinked, so
    /// every contender locks the same inode. The kernel releases it if its process
    /// dies, and a thread never blocks on it: `acquire` polls.
    final class StagingLock {
        /// Another open description holds the lock: another process, or a run of this
        /// process that has not finished unwinding.
        struct Busy: Error {}

        private var descriptor: Int32

        /// Takes the lock, waiting up to `patience` for its current owner (a cancelled
        /// run of the same model unwinding) to let go, then refusing the run.
        @concurrent static func acquire(
            stagingRoot: URL,
            fileManager: FileManager,
            patience: Duration
        ) async throws -> StagingLock {
            let deadline = ContinuousClock.now + patience
            while true {
                do {
                    return try StagingLock(stagingRoot: stagingRoot, fileManager: fileManager)
                } catch is Busy {
                    guard ContinuousClock.now < deadline else {
                        throw DownloadError.apiError(
                            "Another Vocello process is already downloading this model. Wait for it to finish, then try again."
                        )
                    }
                    do {
                        try await Task.sleep(for: .milliseconds(100))
                    } catch {
                        throw DownloadError.cancelled
                    }
                }
            }
        }

        /// Takes the lock without waiting; throws `Busy` when another owner holds it.
        init(stagingRoot: URL, fileManager: FileManager) throws {
            let lockURL = Self.lockURL(forStagingRoot: stagingRoot)
            try fileManager.createDirectory(
                at: lockURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let descriptor = unsafe lockURL.withUnsafeFileSystemRepresentation { path -> Int32 in
                guard let path = unsafe path else { return -1 }
                return unsafe Darwin.open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            }
            guard descriptor >= 0 else {
                throw DownloadError.invalidLocalDestination(lockURL.lastPathComponent)
            }
            while true {
                let lockResult = flock(descriptor, LOCK_EX | LOCK_NB)
                if lockResult == 0 { break }
                let failure = errno
                if lockResult == -1, failure == EINTR { continue }
                Darwin.close(descriptor)
                if failure == EWOULDBLOCK { throw Busy() }
                throw DownloadError.invalidLocalDestination(lockURL.lastPathComponent)
            }
            self.descriptor = descriptor
        }

        func release() {
            guard descriptor >= 0 else { return }
            flock(descriptor, LOCK_UN)
            Darwin.close(descriptor)
            descriptor = -1
        }

        deinit { release() }

        static func lockURL(forStagingRoot stagingRoot: URL) -> URL {
            stagingRoot.deletingLastPathComponent()
                .appendingPathComponent(".\(stagingRoot.lastPathComponent).lock", isDirectory: false)
        }
    }

    /// Foundation has not annotated FileManager as Sendable. Confine that compatibility gap to
    /// one immutable adapter instead of making the downloader broadly unchecked.
    final class FileManagerBox: @unchecked Sendable {
        let value: FileManager

        init(_ value: FileManager) {
            self.value = value
        }
    }

    final class TaskCancellationBox: @unchecked Sendable {
        private let task: URLSessionDownloadTask
        private let resumeDataURL: URL?

        init(task: URLSessionDownloadTask, resumeDataURL: URL?) {
            self.task = task
            self.resumeDataURL = resumeDataURL
        }

        @concurrent func cancelAndWait() async {
            await withCheckedContinuation { continuation in
                task.cancel { [resumeDataURL] resumeData in
                    guard let resumeDataURL,
                          let resumeData,
                          !resumeData.isEmpty else {
                        continuation.resume()
                        return
                    }
                    try? FileManager.default.createDirectory(
                        at: resumeDataURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    try? resumeData.write(to: resumeDataURL, options: .atomic)
                    continuation.resume()
                }
            }
        }
    }

    /// Monotonic seconds behind every downloader progress window: the delegate ingress
    /// gate's 0.25 s window, and the registry's 0.25 s publication throttle, 0.5 s
    /// speed-sample window and 20 s stall threshold. Production reads the process uptime;
    /// tests inject a manual source and step it without sleeping.
    struct ProgressClock: Sendable {
        let now: @Sendable () -> TimeInterval

        static let processUptime = ProgressClock(now: { ProcessInfo.processInfo.systemUptime })
    }

    actor DownloadStateRegistry {
        private var isCancelled = false
        // Per-task handle so concurrent files can each be cancelled independently.
        private var activeCancellations: [Int: TaskCancellationBox] = [:]
        private var continuations: [Int: CheckedContinuation<DownloadedTemporaryFile, Error>] = [:]
        private var destinations: [Int: URL] = [:]
        // Maps a URLSession taskID -> the index of the file it is downloading, so the
        // delegate's per-task progress callbacks aggregate into per-file byte counters.
        private var taskFileIndex: [Int: Int] = [:]
        // Per-task bytes written drive speed deltas. Repository progress is instead
        // aggregated by stable logical transfer slot: one whole-file identity or one
        // byte-range identity. A retry gets a new URLSession task ID but the same slot,
        // so duplicate callbacks can never count the same catalog bytes twice.
        private var taskBytes: [Int: Int64] = [:]
        private var taskLogicalSlot: [Int: String] = [:]
        private var logicalSlotBytes: [String: Int64] = [:]
        private var logicalSlotFileIndex: [String: Int] = [:]
        private var completedFilesBytes: Int64 = 0
        private var preverifiedRepositoryBytes: Int64 = 0
        private var reusedVerifiedBytesByFile: [Int: Int64] = [:]
        private let repositoryProgressHandler: RepositoryProgressHandlerBox?
        private let lifecycleEventHandler: LifecycleEventHandlerBox?
        private let clock: ProgressClock
        private var repositoryTotalBytes: Int64 = 0
        private var repositoryTotalFiles = 0
        private var repositoryCompletedFiles = 0
        private var lastProgressAdvanceTime: TimeInterval?
        private var lastSpeedSampleTime: TimeInterval?
        private var lastSpeedSampleBytes: Int64 = 0
        private var lastMeasuredBytesPerSecond: Int64?
        private var lastProgressPublicationTime: TimeInterval?
        private var lastPublishedBytes: Int64 = -1
        private var lastPublishedPhase: DownloadPhase?
        private var phase: DownloadPhase = .downloading
        private var heartbeatTask: Task<Void, Never>?
        private var retryCount = 0
        private var statusMessage: String?
        private var retryReason: RetryReason?
        private var verifyingFileCount = 0
        // A download file callback precedes task metrics and the terminal task callback.
        // Keep the durable file staged until didCompleteWithError so callers cannot publish
        // a success summary before URLSession has delivered its final metrics.
        private var stagedSuccessfulDownloads: [Int: (ModelDownloadTaskIdentity?, DownloadedTemporaryFile)] = [:]
        // Completion parking, expected identities, and adoption are all keyed by
        // `ModelDownloadTaskIdentity.reconciliationKey`: one slot per whole file or
        // per byte-range chunk, so N chunk tasks of one file never collide. The
        // parker's full identity travels with the file so a claim can require exact
        // identity equality — a key alone would let a newer artifact generation
        // claim a stale generation's bytes (the SHA gate would catch it, but only
        // after wasting the whole file's transfer).
        private var unclaimedCompletionsByKey:
            [String: (identity: ModelDownloadTaskIdentity, file: DownloadedTemporaryFile)] = [:]
        // Whole-file identities by URL (a chunked file's single-stream fallback and
        // resume paths look identities up by URL, which chunk identities would break).
        private var expectedTaskIdentityByURL: [URL: ModelDownloadTaskIdentity] = [:]
        // Every expected identity (whole-file and chunk) with its transfer URL.
        private var expectedEntriesByKey: [String: (url: URL, identity: ModelDownloadTaskIdentity)] = [:]
        private var adoptedTasksByKey: [String: URLSessionDownloadTask] = [:]
        private var backgroundCompletionGate = ModelDownloadBackgroundCompletionGate()
        private var pendingInitialBackgroundSlots = 0
        private var pendingBackgroundSubmissionFlush = false
        private var currentOperation: RepositoryOperation?
        private var verifiedReceiptsByPath: [String: VerifiedArtifactReceipt] = [:]
        /// The run's first file failure seen while nothing had asked for cancellation: what
        /// the run reports, so the `.cancelled` its stopped siblings end with cannot hide it
        /// (E-02). A user's cancel sets `isCancelled` first, so it never records one.
        private var rootFailure: (any Error)?

        /// Bytes counted so far: completed files (at their exact size) plus unique logical
        /// transfer slots. Retried URLSession tasks share a slot and therefore cannot
        /// inflate visible progress with transient duplicate wire bytes.
        private var repositoryDownloadedBytes: Int64 {
            completedFilesBytes + logicalSlotBytes.values.reduce(0, +)
        }

        init(
            repositoryProgressHandler: RepositoryProgressHandlerBox?,
            lifecycleEventHandler: LifecycleEventHandlerBox? = nil,
            clock: ProgressClock = .processUptime
        ) {
            self.repositoryProgressHandler = repositoryProgressHandler
            self.lifecycleEventHandler = lifecycleEventHandler
            self.clock = clock
        }

        func resetForNewRepositoryDownload(preserveUnclaimedCompletions: Bool) {
            isCancelled = false
            rootFailure = nil
            activeCancellations.removeAll()
            continuations.removeAll()
            destinations.removeAll()
            taskFileIndex.removeAll()
            taskBytes.removeAll()
            taskLogicalSlot.removeAll()
            logicalSlotBytes.removeAll()
            logicalSlotFileIndex.removeAll()
            completedFilesBytes = 0
            preverifiedRepositoryBytes = 0
            reusedVerifiedBytesByFile.removeAll()
            repositoryTotalBytes = 0
            repositoryTotalFiles = 0
            repositoryCompletedFiles = 0
            lastProgressAdvanceTime = nil
            lastSpeedSampleTime = nil
            lastSpeedSampleBytes = 0
            lastMeasuredBytesPerSecond = nil
            lastProgressPublicationTime = nil
            lastPublishedBytes = -1
            lastPublishedPhase = nil
            phase = .downloading
            retryCount = 0
            statusMessage = nil
            retryReason = nil
            if !preserveUnclaimedCompletions {
                for (_, staged) in stagedSuccessfulDownloads.values {
                    try? FileManager.default.removeItem(at: staged.url)
                }
                stagedSuccessfulDownloads.removeAll()
                for completion in unclaimedCompletionsByKey.values {
                    try? FileManager.default.removeItem(at: completion.file.url)
                }
                unclaimedCompletionsByKey.removeAll()
            }
            expectedTaskIdentityByURL.removeAll()
            expectedEntriesByKey.removeAll()
            // Leftover adopted-but-unconsumed tasks belong to an abandoned run; left
            // uncancelled they would keep streaming in the daemon with no consumer.
            for task in adoptedTasksByKey.values { task.cancel() }
            adoptedTasksByKey.removeAll()
            backgroundCompletionGate.resetForRequest()
            pendingInitialBackgroundSlots = 0
            pendingBackgroundSubmissionFlush = false
            currentOperation = nil
            verifiedReceiptsByPath.removeAll()
            heartbeatTask?.cancel()
            heartbeatTask = nil
        }

        func beginRepositoryDownload(
            totalBytes: Int64,
            totalFiles: Int,
            preverifiedBytes: Int64 = 0,
            preverifiedFiles: Int = 0,
            phase: DownloadPhase = .downloading,
            operation: RepositoryOperation? = nil
        ) {
            currentOperation = operation
            repositoryTotalBytes = max(0, totalBytes)
            repositoryTotalFiles = max(0, totalFiles)
            repositoryCompletedFiles = max(0, min(preverifiedFiles, repositoryTotalFiles))
            completedFilesBytes = max(0, min(preverifiedBytes, repositoryTotalBytes))
            preverifiedRepositoryBytes = completedFilesBytes
            reusedVerifiedBytesByFile.removeAll()
            taskFileIndex.removeAll()
            taskBytes.removeAll()
            taskLogicalSlot.removeAll()
            logicalSlotBytes.removeAll()
            logicalSlotFileIndex.removeAll()
            self.phase = phase
            let now = clock.now()
            lastProgressAdvanceTime = now
            lastSpeedSampleTime = now
            // Reused verified bytes are progress, not network throughput.
            lastSpeedSampleBytes = completedFilesBytes
            lastMeasuredBytesPerSecond = nil
            emitRepositoryProgress(isStalled: false)
            startHeartbeatIfNeeded()
        }

        func register(
            taskKey: Int,
            task: URLSessionDownloadTask,
            destination: URL,
            continuation: CheckedContinuation<DownloadedTemporaryFile, Error>,
            resumeDataURL: URL?,
            fileIndex: Int,
            existingBytes: Int64 = 0,
            taskCancelled: Bool = false
        ) -> Bool {
            let taskID = taskKey
            if isCancelled || taskCancelled {
                task.cancel()
                continuation.resume(throwing: DownloadError.cancelled)
                return false
            }
            if let identity = ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription),
               let parked = unclaimedCompletionsByKey[identity.reconciliationKey] {
                if parked.identity == identity {
                    unclaimedCompletionsByKey.removeValue(forKey: identity.reconciliationKey)
                    lifecycleEventHandler?.handler(.init(
                        event: "parked-completion-claimed",
                        taskID: taskID,
                        identity: identity,
                        transferredBytes: Self.logicalTransferBytes(identity)
                    ))
                    task.cancel()
                    continuation.resume(returning: parked.file)
                    return false
                }
                // Same slot, different request/artifact generation: the parked bytes
                // are not this task's payload. Drop them and transfer fresh.
                unclaimedCompletionsByKey.removeValue(forKey: identity.reconciliationKey)
                try? FileManager.default.removeItem(at: parked.file.url)
            }
            // RF-69: a task cancelled by a structured task cancellation handler
            // (e.g. CLI Ctrl-C) before registration lands enters `.canceling`
            // with `task.error == nil`. Classify it as `.cancelled` rather than
            // hanging or misclassifying it as `URLError(.unknown)`.
            if task.state == .canceling {
                if let error = task.error, (error as NSError).code != NSURLErrorCancelled {
                    continuation.resume(throwing: DownloadError.fileDownloadFailed(
                        path: destination.lastPathComponent,
                        underlying: error
                    ))
                } else {
                    continuation.resume(throwing: DownloadError.cancelled)
                }
                return false
            }
            // An adopted task may already be terminal: its delegate events ran before
            // this registration. A terminal success was parked above and claimed; a
            // terminal failure was dropped by `resumeFailure` (no continuation existed
            // yet), so registering the dead task would park a continuation no future
            // delegate event can ever resume — hanging the whole download. Fail fast
            // instead; the caller's retry loop re-fetches with a fresh task.
            if task.state == .completed {
                if let error = task.error, (error as NSError).code == NSURLErrorCancelled {
                    continuation.resume(throwing: DownloadError.cancelled)
                } else {
                    continuation.resume(throwing: DownloadError.fileDownloadFailed(
                        path: destination.lastPathComponent,
                        underlying: task.error ?? URLError(.unknown)
                    ))
                }
                return false
            }
            activeCancellations[taskID] = TaskCancellationBox(task: task, resumeDataURL: resumeDataURL)
            continuations[taskID] = continuation
            destinations[taskID] = destination
            taskFileIndex[taskID] = fileIndex
            taskBytes[taskID] = existingBytes
            let logicalSlot: String
            if let identity = ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription) {
                logicalSlot = identity.reconciliationKey
            } else if let range = task.originalRequest?.value(forHTTPHeaderField: "Range"), !range.isEmpty {
                logicalSlot = "file-\(fileIndex)-\(range)"
            } else {
                logicalSlot = "file-\(fileIndex)"
            }
            taskLogicalSlot[taskID] = logicalSlot
            logicalSlotFileIndex[logicalSlot] = fileIndex
            logicalSlotBytes[logicalSlot] = max(logicalSlotBytes[logicalSlot] ?? 0, existingBytes)
            if existingBytes > 0 {
                // A resumed partial's bytes are progress, not fresh network throughput:
                // fold them into the speed baseline instead of injecting them as one
                // instantaneous sample that spikes the displayed speed.
                lastSpeedSampleBytes += existingBytes
                emitRepositoryProgress(isStalled: false)
            }
            return true
        }

        func requestCancellation() async {
            guard !isCancelled else { return }
            isCancelled = true
            phase = .cancelling
            statusMessage = nil
            retryReason = nil
            emitRepositoryProgress(isStalled: false, force: true)
            let cancellations = Array(activeCancellations)
            await withTaskGroup(of: Void.self) { group in
                for (taskID, cancellation) in cancellations {
                    lifecycleEventHandler?.handler(.init(
                        event: "task-cancellation-requested",
                        taskID: taskID,
                        transferredBytes: taskBytes[taskID]
                    ))
                    group.addTask { @concurrent in
                        await cancellation.cancelAndWait()
                    }
                }
            }
            let pendingContinuations = Array(continuations.values)
            continuations.removeAll()
            activeCancellations.removeAll()
            destinations.removeAll()
            for continuation in pendingContinuations {
                continuation.resume(throwing: DownloadError.cancelled)
            }
            for (_, staged) in stagedSuccessfulDownloads.values {
                try? FileManager.default.removeItem(at: staged.url)
            }
            stagedSuccessfulDownloads.removeAll()
            for completion in unclaimedCompletionsByKey.values {
                try? FileManager.default.removeItem(at: completion.file.url)
            }
            unclaimedCompletionsByKey.removeAll()
            // Adopted-but-unconsumed tasks are live daemon transfers with no
            // registered continuation; without this drain a user cancel would leave
            // them streaming (bandwidth and battery) until the next app launch.
            for task in adoptedTasksByKey.values {
                lifecycleEventHandler?.handler(.init(
                    event: "adopted-task-cancellation-requested",
                    taskID: task.taskIdentifier,
                    identity: ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription),
                    transferredBytes: task.countOfBytesReceived
                ))
                task.cancel()
            }
            adoptedTasksByKey.removeAll()
        }

        /// One file failed for good: it becomes the run's root failure unless a
        /// cancellation or an earlier failure came first, then every sibling transfer stops.
        func recordFailureAndCancelPeers(_ error: any Error) async {
            if rootFailure == nil, !isCancelled, !ModelDownloadRetryPolicy.isCancellation(error) {
                rootFailure = error
            }
            await requestCancellation()
        }

        /// What a failed run reports: its root failure when it has one, else `error`.
        func failureToReport(for error: any Error) -> any Error {
            rootFailure ?? error
        }

        func cancellationRequested() -> Bool {
            isCancelled
        }

        func activeTaskCount() -> Int {
            activeCancellations.count + adoptedTasksByKey.count
        }

        func setPhase(_ phase: DownloadPhase) {
            self.phase = phase
            if phase != .retrying {
                statusMessage = nil
                retryReason = nil
            }
            emitRepositoryProgress(isStalled: false, force: true)
        }

        func setRetry(number: Int, reason: RetryReason, message: String) {
            retryCount = number
            statusMessage = message
            retryReason = reason
            phase = .retrying
            emitRepositoryProgress(isStalled: false, force: true)
        }

        func setWaitingForConnectivity(_ waiting: Bool, taskID: Int) {
            // Delegate Tasks can reach this actor after the session has moved
            // to a different model or Retry. Only live transfers own the phase.
            guard !isCancelled, activeCancellations[taskID] != nil
                || adoptedTasksByKey.values.contains(where: { $0.taskIdentifier == taskID }) else { return }
            if waiting {
                guard phase != .waitingForConnectivity else { return }
                phase = .waitingForConnectivity
                statusMessage = "Waiting for connectivity"
            } else {
                guard phase == .waitingForConnectivity else { return }
                phase = .downloading
                statusMessage = nil
            }
            emitRepositoryProgress(isStalled: false, force: true)
        }

        /// `values` may contain both whole-file identities and chunk identities of the
        /// same file (same URL); keys are unique per reconciliation slot. Keep-first
        /// uniquing keeps a malformed plan from trapping at runtime.
        func configureExpectedTasks(_ values: [(URL, ModelDownloadTaskIdentity)]) {
            expectedTaskIdentityByURL = Dictionary(
                values.compactMap { url, identity in
                    identity.rangeStart == nil ? (url, identity) : nil
                },
                uniquingKeysWith: { first, _ in first }
            )
            expectedEntriesByKey = Dictionary(
                values.map { ($0.1.reconciliationKey, (url: $0.0, identity: $0.1)) },
                uniquingKeysWith: { first, _ in first }
            )
            for entry in expectedEntriesByKey.values {
                lifecycleEventHandler?.handler(.init(
                    event: "task-expected",
                    identity: entry.identity,
                    transferredBytes: Self.logicalTransferBytes(entry.identity)
                ))
            }
            for task in adoptedTasksByKey.values { task.cancel() }
            adoptedTasksByKey.removeAll()
            // Parked completions no expected slot can claim (an older artifact
            // generation, or a slot shape this run no longer uses) would otherwise
            // hold their durable temp files forever on background sessions.
            for (key, parked) in unclaimedCompletionsByKey
            where expectedEntriesByKey[key]?.identity != parked.identity {
                unclaimedCompletionsByKey.removeValue(forKey: key)
                try? FileManager.default.removeItem(at: parked.file.url)
            }
        }

        func expectedIdentity(for url: URL) -> ModelDownloadTaskIdentity? {
            expectedTaskIdentityByURL[url]
        }

        func expectedEntry(forKey key: String) -> (url: URL, identity: ModelDownloadTaskIdentity)? {
            expectedEntriesByKey[key]
        }

        func adopt(task: URLSessionDownloadTask, identity: ModelDownloadTaskIdentity) -> Bool {
            guard !isCancelled,
                  adoptedTasksByKey[identity.reconciliationKey] == nil else {
                return false
            }
            adoptedTasksByKey[identity.reconciliationKey] = task
            lifecycleEventHandler?.handler(.init(
                event: "task-adopted",
                taskID: task.taskIdentifier,
                identity: identity,
                transferredBytes: task.countOfBytesReceived
            ))
            return true
        }

        private static func logicalTransferBytes(_ identity: ModelDownloadTaskIdentity) -> Int64 {
            guard let start = identity.rangeStart, let end = identity.rangeEnd else {
                return identity.expectedSize
            }
            return max(0, end - start + 1)
        }

        func takeAdoptedTask(for url: URL) -> URLSessionDownloadTask? {
            guard let identity = expectedTaskIdentityByURL[url] else { return nil }
            return adoptedTasksByKey.removeValue(forKey: identity.reconciliationKey)
        }

        func takeAdoptedTask(forKey key: String) -> URLSessionDownloadTask? {
            adoptedTasksByKey.removeValue(forKey: key)
        }

        func markBackgroundEventsFinished() -> Bool {
            backgroundCompletionGate.markEventsFinished()
        }

        func markPostprocessingFinished() -> Bool {
            backgroundCompletionGate.markPostprocessingFinished()
        }

        struct BackgroundSubmissionFlushDecision: Equatable, Sendable {
            let shouldFlush: Bool
            let operation: RepositoryOperation?
        }

        func beginBackgroundSubmissionBatch(slots: Int) {
            pendingInitialBackgroundSlots = max(0, slots)
            pendingBackgroundSubmissionFlush = false
        }

        func expandBackgroundSubmissionBatch(additionalSlots: Int) {
            guard additionalSlots > 0 else { return }
            pendingInitialBackgroundSlots += additionalSlots
        }

        /// Decrements one slot from the initial background submission batch and latches a flush
        /// request when `submittedLiveTask == true`. Returns `shouldFlush == true` once every
        /// initial slot has settled, no unclaimed completions remain, and no file verification is
        /// active (RB-08).
        func completeBackgroundSubmissionSlot(
            submittedLiveTask: Bool
        ) -> BackgroundSubmissionFlushDecision {
            if submittedLiveTask {
                pendingBackgroundSubmissionFlush = true
            }
            if pendingInitialBackgroundSlots > 0 {
                pendingInitialBackgroundSlots -= 1
            }
            return consumeBackgroundSubmissionFlushIfReady()
        }

        /// Records a live `URLSessionDownloadTask` submitted outside an unclaimed initial slot
        /// (e.g. >6-file rollover or resume-data fallback). Latches the flush so even if initial
        /// slots or file verification are still finishing, the flush fires as soon as they drain
        /// (RB-08).
        func recordLiveBackgroundTaskSubmitted() -> BackgroundSubmissionFlushDecision {
            pendingBackgroundSubmissionFlush = true
            return consumeBackgroundSubmissionFlushIfReady()
        }

        private func consumeBackgroundSubmissionFlushIfReady() -> BackgroundSubmissionFlushDecision {
            guard pendingBackgroundSubmissionFlush,
                  pendingInitialBackgroundSlots == 0,
                  unclaimedCompletionsByKey.isEmpty,
                  verifyingFileCount == 0 else {
                return BackgroundSubmissionFlushDecision(shouldFlush: false, operation: nil)
            }
            pendingBackgroundSubmissionFlush = false
            return BackgroundSubmissionFlushDecision(
                shouldFlush: true,
                operation: currentOperation
            )
        }

        func recordVerifiedReceipt(_ receipt: VerifiedArtifactReceipt) -> RepositoryOperation? {
            verifiedReceiptsByPath[receipt.relativePath] = receipt
            return currentOperation
        }

        func verifiedReceipts() -> [String: VerifiedArtifactReceipt] {
            verifiedReceiptsByPath
        }

        /// Per-task progress from the URLSession delegate. Raw task bytes remain monotonic
        /// for speed sampling, while the repository counter advances only the stable
        /// logical slot. Replacing a failed task therefore never double-counts a range.
        func reportProgress(taskID: Int, totalBytesWritten: Int64) {
            guard taskFileIndex[taskID] != nil,
                  let logicalSlot = taskLogicalSlot[taskID] else { return }
            let previousTaskBytes = taskBytes[taskID] ?? 0
            let updatedTaskBytes = max(previousTaskBytes, totalBytesWritten)
            taskBytes[taskID] = updatedTaskBytes
            let previousLogicalBytes = logicalSlotBytes[logicalSlot] ?? 0
            let updatedLogicalBytes = max(previousLogicalBytes, updatedTaskBytes)
            let delta = updatedLogicalBytes - previousLogicalBytes
            let now = clock.now()
            guard delta != 0 else {
                // A range retry restarts its task from zero beneath the failed attempt's
                // bytes in the same logical slot. The wire is live, so it is not a stall.
                if updatedTaskBytes > previousTaskBytes {
                    lastProgressAdvanceTime = now
                    emitRepositoryProgress(isStalled: false)
                }
                return
            }
            logicalSlotBytes[logicalSlot] = updatedLogicalBytes
            applySpeedMeasurement(now: now, totalDownloaded: repositoryDownloadedBytes, advancedDelta: delta)
            emitRepositoryProgress(isStalled: false)
        }

        /// Drop any live task state for `fileIndex` (called at the start of each download
        /// attempt). Clears stale bytes from a prior failed attempt so they don't inflate
        /// the counter during a retry; the fresh attempt re-accumulates from zero.
        func resetFileProgress(fileIndex: Int, publishReset: Bool = false) {
            let staleTaskIDs = taskFileIndex.keys.filter { taskFileIndex[$0] == fileIndex }
            for taskID in staleTaskIDs {
                taskBytes.removeValue(forKey: taskID)
                taskFileIndex.removeValue(forKey: taskID)
                taskLogicalSlot.removeValue(forKey: taskID)
            }
            let staleSlots = logicalSlotFileIndex.keys.filter {
                logicalSlotFileIndex[$0] == fileIndex
            }
            let staleBytes = staleSlots.reduce(Int64(0)) { $0 + (logicalSlotBytes[$1] ?? 0) }
            for slot in staleSlots {
                logicalSlotBytes.removeValue(forKey: slot)
                logicalSlotFileIndex.removeValue(forKey: slot)
            }
            if publishReset {
                // A clean retry discards the durable partial represented by this file.
                // A normal retry keeps it: the first attempt's reuse stays counted, and
                // the retry restores its sidecar ranges without counting them again.
                reusedVerifiedBytesByFile.removeValue(forKey: fileIndex)
            } else {
                // Rebase the speed baseline by the bytes just dropped from the total;
                // the retry re-adds its restored ranges to both. Otherwise the baseline
                // stays above the total and speed and ETA freeze for the repository.
                lastSpeedSampleBytes = max(0, lastSpeedSampleBytes - staleBytes)
            }
            if publishReset, !staleTaskIDs.isEmpty || !staleSlots.isEmpty {
                // A clean retry invalidated these logical bytes. Publish the lower
                // durable total before its replacement task begins; otherwise the
                // UI can falsely remain complete throughout the re-download.
                lastSpeedSampleBytes = repositoryDownloadedBytes
                lastMeasuredBytesPerSecond = nil
                emitRepositoryProgress(isStalled: false, force: true)
            }
        }

        /// Bytes of `fileIndex` already durable on disk from completed chunk ranges (per
        /// the completed-range sidecar). Counted under a synthetic logical slot so the
        /// per-file accounting (`resetFileProgress`/`reportFileCompleted`) reconciles
        /// them exactly like live task bytes. Baseline-bumped, not speed-sampled:
        /// recovered bytes are progress, not fresh network throughput.
        /// `countsAsReuse` is true only on a file's first attempt in this run: the ranges
        /// already in the sidecar then, normally a prior process's, but also this
        /// process's own earlier failed run (an explicit Retry), whose bytes the
        /// diagnostics store may still count as wire bytes; that over-count fails the
        /// acceptance allowance closed. A later attempt in the same run restores ranges
        /// this run already put on the wire and never counts them as reuse.
        func reportPreexistingFileBytes(fileIndex: Int, bytes: Int64, countsAsReuse: Bool = true) {
            guard bytes > 0 else { return }
            if countsAsReuse {
                reusedVerifiedBytesByFile[fileIndex] = max(
                    reusedVerifiedBytesByFile[fileIndex] ?? 0,
                    bytes
                )
            }
            let logicalSlot = "recovered-file-\(fileIndex)"
            logicalSlotFileIndex[logicalSlot] = fileIndex
            logicalSlotBytes[logicalSlot] = max(logicalSlotBytes[logicalSlot] ?? 0, bytes)
            lastSpeedSampleBytes += bytes
            emitRepositoryProgress(isStalled: false)
        }

        /// A file finished (downloaded, or already-valid and skipped). Fold its live task
        /// bytes into the completed-files total at the exact expected size, then drop the
        /// file's task entries. Reconciliation is implicit: the live sum loses the file's
        /// task bytes and `completedFilesBytes` gains `expectedSize`. A file that was not
        /// transferred this run (already valid on disk) adjusts the speed baseline instead
        /// of injecting its whole size as one spurious "instantaneous" speed sample.
        func reportFileCompleted(fileIndex: Int, expectedSize: Int64, wasTransferred: Bool = true) {
            let fileTaskIDs = taskFileIndex.keys.filter { taskFileIndex[$0] == fileIndex }
            let fileSlots = logicalSlotFileIndex.keys.filter {
                logicalSlotFileIndex[$0] == fileIndex
            }
            let liveForFile = fileSlots.reduce(Int64(0)) {
                $0 + (logicalSlotBytes[$1] ?? 0)
            }
            for taskID in fileTaskIDs {
                taskBytes.removeValue(forKey: taskID)
                taskFileIndex.removeValue(forKey: taskID)
                taskLogicalSlot.removeValue(forKey: taskID)
            }
            for slot in fileSlots {
                logicalSlotBytes.removeValue(forKey: slot)
                logicalSlotFileIndex.removeValue(forKey: slot)
            }
            completedFilesBytes += expectedSize
            repositoryCompletedFiles += 1
            if !wasTransferred {
                reusedVerifiedBytesByFile[fileIndex] = max(
                    reusedVerifiedBytesByFile[fileIndex] ?? 0,
                    expectedSize
                )
            }
            if wasTransferred {
                let now = clock.now()
                applySpeedMeasurement(now: now, totalDownloaded: repositoryDownloadedBytes, advancedDelta: expectedSize - liveForFile)
            } else {
                lastSpeedSampleBytes += expectedSize - liveForFile
            }
            emitRepositoryProgress(isStalled: false, force: true)
        }

        /// Per-file digest verification window. The SHA-256 pass over a multi-gigabyte
        /// file produces no byte progress, so without a visible status the displayed
        /// speed freezes and the transfer reads as stalled. Counted, because several
        /// files can verify concurrently.
        func beginFileVerification() {
            verifyingFileCount += 1
            if verifyingFileCount == 1 {
                statusMessage = "Verifying downloaded files"
                emitRepositoryProgress(isStalled: false, force: true)
            }
        }

        @discardableResult
        func endFileVerification() -> BackgroundSubmissionFlushDecision {
            verifyingFileCount = max(0, verifyingFileCount - 1)
            if verifyingFileCount == 0, statusMessage == "Verifying downloaded files" {
                statusMessage = nil
                emitRepositoryProgress(isStalled: false, force: true)
            }
            return consumeBackgroundSubmissionFlushIfReady()
        }

        func finishRepositoryDownload() {
            heartbeatTask?.cancel()
            heartbeatTask = nil
        }

        func repositoryTransferAccounting() -> RepositoryTransferAccounting {
            let perFileReuse = reusedVerifiedBytesByFile.values.reduce(Int64(0), +)
            return RepositoryTransferAccounting(
                reusedVerifiedBytes: min(
                    repositoryTotalBytes,
                    max(0, preverifiedRepositoryBytes + perFileReuse)
                )
            )
        }

        func stageSuccess(
            taskID: Int,
            identity: ModelDownloadTaskIdentity?,
            temporaryFile: DownloadedTemporaryFile
        ) {
            if let (_, superseded) = stagedSuccessfulDownloads.updateValue(
                (identity, temporaryFile),
                forKey: taskID
            ) {
                try? FileManager.default.removeItem(at: superseded.url)
            }
        }

        func completeStagedSuccess(taskID: Int) {
            guard let (identity, temporaryFile) = stagedSuccessfulDownloads.removeValue(forKey: taskID) else {
                return
            }
            let continuation = continuations.removeValue(forKey: taskID)
            destinations.removeValue(forKey: taskID)
            activeCancellations.removeValue(forKey: taskID)
            // NOTE: taskFileIndex/taskBytes are intentionally left in place — the file's
            // live bytes stay counted until reportFileCompleted folds them in (success) or
            // resetFileProgress clears them (retry).
            if isCancelled {
                try? FileManager.default.removeItem(at: temporaryFile.url)
                continuation?.resume(throwing: DownloadError.cancelled)
            } else if let continuation {
                continuation.resume(returning: temporaryFile)
            } else if let identity {
                // Background callbacks may arrive before launch reconciliation has registered
                // the adopted task. Keep the durable temporary file until adoption completes.
                // Keyed per reconciliation slot, so chunk completions of one file park
                // side by side instead of superseding each other.
                if let superseded = unclaimedCompletionsByKey.updateValue(
                    (identity, temporaryFile),
                    forKey: identity.reconciliationKey
                ) {
                    try? FileManager.default.removeItem(at: superseded.file.url)
                }
                lifecycleEventHandler?.handler(.init(
                    event: "completion-parked",
                    taskID: taskID,
                    identity: identity,
                    transferredBytes: Self.logicalTransferBytes(identity)
                ))
            } else {
                try? FileManager.default.removeItem(at: temporaryFile.url)
            }
        }

        func resumeFailure(taskID: Int, error: Error) {
            if let (_, staged) = stagedSuccessfulDownloads.removeValue(forKey: taskID) {
                try? FileManager.default.removeItem(at: staged.url)
            }
            let continuation = continuations.removeValue(forKey: taskID)
            destinations.removeValue(forKey: taskID)
            activeCancellations.removeValue(forKey: taskID)
            continuation?.resume(throwing: error)
        }

        func destinationPath(taskID: Int) -> String {
            destinations[taskID]?.lastPathComponent ?? "unknown"
        }

        private func applySpeedMeasurement(now: TimeInterval, totalDownloaded: Int64, advancedDelta: Int64) {
            guard advancedDelta > 0 else { return }
            if let previousSpeedSampleTime = lastSpeedSampleTime {
                let elapsed = now - previousSpeedSampleTime
                guard elapsed >= 0.5 else {
                    lastProgressAdvanceTime = now
                    return
                }
                let deltaBytes = totalDownloaded - lastSpeedSampleBytes
                if deltaBytes > 0 {
                    let instantaneous = Double(deltaBytes) / elapsed
                    if let previous = lastMeasuredBytesPerSecond {
                        lastMeasuredBytesPerSecond = Int64(
                            (Double(previous) * 0.75) + (instantaneous * 0.25)
                        )
                    } else {
                        lastMeasuredBytesPerSecond = Int64(instantaneous)
                    }
                    lastSpeedSampleTime = now
                    lastSpeedSampleBytes = totalDownloaded
                }
            } else {
                lastSpeedSampleTime = now
                lastSpeedSampleBytes = totalDownloaded
            }
            lastProgressAdvanceTime = now
        }

        private func startHeartbeatIfNeeded() {
            guard heartbeatTask == nil else { return }
            let registry = self
            heartbeatTask = Task { @concurrent in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(750))
                    await registry.emitHeartbeatIfNeeded()
                }
            }
        }

        /// One heartbeat tick's stall check against the injected clock. Internal so tests
        /// can drive the 20 s threshold directly instead of waiting on real ticks.
        func emitHeartbeatIfNeeded() {
            guard repositoryProgressHandler != nil else { return }
            guard !activeCancellations.isEmpty else { return }

            let now = clock.now()
            guard phase == .downloading,
                  let lastProgressAdvanceTime,
                  now - lastProgressAdvanceTime >= 20 else {
                return
            }
            emitRepositoryProgress(isStalled: true, force: true)
        }

        private func emitRepositoryProgress(isStalled: Bool, force: Bool = false) {
            let downloaded = min(repositoryDownloadedBytes, repositoryTotalBytes)
            let now = clock.now()
            let phaseChanged = lastPublishedPhase != phase
            let reachedCompletion = repositoryTotalBytes > 0
                && downloaded == repositoryTotalBytes
                && lastPublishedBytes != downloaded
            if !force, !isStalled, !phaseChanged, !reachedCompletion,
               let lastProgressPublicationTime,
               now - lastProgressPublicationTime < 0.25 {
                return
            }
            let remaining = max(repositoryTotalBytes - downloaded, 0)
            let eta = lastMeasuredBytesPerSecond.flatMap { speed -> Double? in
                guard speed > 0, phase == .downloading else { return nil }
                return Double(remaining) / Double(speed)
            }
            repositoryProgressHandler?.handler(
                RepositoryProgress(
                    downloadedBytes: downloaded,
                    totalBytes: repositoryTotalBytes,
                    completedFiles: min(repositoryCompletedFiles, repositoryTotalFiles),
                    totalFiles: repositoryTotalFiles,
                    bytesPerSecond: lastMeasuredBytesPerSecond,
                    isStalled: isStalled,
                    estimatedSecondsRemaining: eta,
                    retryCount: retryCount,
                    statusMessage: statusMessage,
                    phase: phase,
                    retryReason: phase == .retrying ? retryReason : nil,
                    preverifiedBytes: preverifiedRepositoryBytes,
                    operation: currentOperation
                )
            )
            lastProgressPublicationTime = now
            lastPublishedBytes = downloaded
            lastPublishedPhase = phase
        }
    }

    /// Durable record of which byte ranges of one chunked file have already been written
    /// and length-validated into its partial. A sparse partial with holes is otherwise
    /// indistinguishable from a complete one after a crash, so without this record every
    /// process death would restart the whole file. Written atomically beside the partial
    /// after each chunk lands; a missing or invalid sidecar fails closed to a clean
    /// restart of that file.
    struct ChunkCompletionSidecar: Codable, Equatable, Sendable {
        static let currentSchemaVersion = 1

        let schemaVersion: Int
        let expectedSize: Int64
        /// Sorted, merged, non-overlapping inclusive ranges as `[start, end]` pairs.
        let ranges: [[Int64]]
    }

    /// Serializes writes from concurrently downloaded byte-range chunks into one partial
    /// file. `FileHandle` is not safe for concurrent seek+write on the same descriptor, so
    /// each chunk's bytes are written under actor isolation (the network — not the local
    /// disk — is the bottleneck, so serial writes are cheap). APFS fills sparse holes as
    /// out-of-order chunks land, so no pre-allocation is needed. When a sidecar URL is
    /// provided the actor also maintains the durable completed-range record so a killed
    /// process resumes from the ranges that already landed instead of restarting the file.
    actor ChunkAssemblyCoordinator {
        private let partialURL: URL
        private let sidecarURL: URL?
        private let expectedSize: Int64
        private var completedRanges: [ChunkRange]
        private var writeHandle: FileHandle?

        init(
            partialURL: URL,
            sidecarURL: URL? = nil,
            expectedSize: Int64 = 0,
            initialCompletedRanges: [ChunkRange] = []
        ) {
            self.partialURL = partialURL
            self.sidecarURL = sidecarURL
            self.expectedSize = expectedSize
            self.completedRanges = HuggingFaceDownloader.mergedChunkRanges(initialCompletedRanges)
        }

        /// Record `range` as durably written. Ordering matters: the chunk's bytes are in
        /// the partial before the sidecar mentions them, so a crash between the two only
        /// re-fetches that range (idempotent rewrite), never trusts unwritten bytes.
        func recordCompleted(range: ChunkRange) {
            guard let sidecarURL else { return }
            completedRanges = HuggingFaceDownloader.mergedChunkRanges(completedRanges + [range])
            HuggingFaceDownloader.writeChunkSidecar(
                at: sidecarURL,
                expectedSize: expectedSize,
                ranges: completedRanges
            )
        }

        /// Open the partial for writing, creating it if necessary.
        func open() throws {
            if !FileManager.default.fileExists(atPath: partialURL.path) {
                FileManager.default.createFile(atPath: partialURL.path, contents: nil, attributes: nil)
            }
            writeHandle = try FileHandle(forWritingTo: partialURL)
        }

        /// Stream the contents of `tempURL` into the partial at `range.start`. The temp
        /// file must hold exactly the range's length: a short or oversized body throws
        /// the transient `shortRange` before a single byte is written, so a mismatched
        /// range can never land in the partial or be recorded complete. The bytes written
        /// are then checked against the same length, so a short write (an I/O fault, not
        /// a network one) fails as `chunkAssemblyFailed`.
        func writeChunk(tempURL: URL, range: ChunkRange) throws {
            guard let writeHandle else {
                throw DownloadError.chunkAssemblyFailed(
                    path: tempURL.lastPathComponent,
                    reason: "the partial file is not open"
                )
            }
            let rangeLength = range.end - range.start + 1
            let bodyBytes = try HuggingFaceDownloader.authoritativeFileSize(at: tempURL)
            guard bodyBytes == rangeLength else {
                throw DownloadError.shortRange(
                    path: tempURL.lastPathComponent,
                    expectedBytes: rangeLength,
                    receivedBytes: bodyBytes
                )
            }
            try writeHandle.seek(toOffset: UInt64(range.start))
            // A full disk or I/O error throws here (terminal, not retried) instead
            // of raising an uncatchable Objective-C exception.
            let bytesWritten = try FileStreamIO.copy(contentsOf: tempURL, to: writeHandle)
            guard bytesWritten == rangeLength else {
                throw DownloadError.chunkAssemblyFailed(
                    path: tempURL.lastPathComponent,
                    reason: "expected \(rangeLength) bytes, wrote \(bytesWritten)"
                )
            }
        }

        /// Flushes and closes the partial. A failed flush is a terminal I/O
        /// error (a full disk or a failing device), never retried and never
        /// discarded: the partial's bytes are not known to be durable, so the
        /// file must not be verified or published. The handle is closed and
        /// released either way; closing twice is a no-op.
        func close() throws {
            guard let handle = writeHandle else { return }
            writeHandle = nil
            var synchronizeError: Error?
            do {
                try handle.synchronize()
            } catch {
                synchronizeError = error
            }
            try? handle.close()
            if let synchronizeError {
                throw synchronizeError
            }
        }
    }

    // Foundation's delegate protocols are Sendable, while URLSession is initialized after
    // self so it can retain this delegate. The session reference is assigned once during init;
    // all mutable transfer state remains isolated by DownloadStateRegistry.
    private nonisolated(unsafe) var session: URLSession!
    /// Foreground transfer configuration retained for lazily created per-worker chunk
    /// sessions (`nil` for background sessions, where chunking is unavailable). Assigned
    /// once in init and never mutated afterward.
    private let foregroundTransferConfiguration: URLSessionConfiguration?
    /// The single serial delegate queue shared by every session this downloader owns.
    /// Assigned once in init.
    private let transferDelegateQueue: OperationQueue
    /// Lazily created per-worker chunk sessions (`.perWorker` strategy only). Index i is
    /// worker i's session; the main `session` carries task-key namespace 0 and these carry
    /// namespaces 1...N so task identifiers never collide across sessions.
    private let chunkSessionsBox = Mutex<[URLSession]>([])
    /// Task-key -> relativePath for in-flight chunk tasks. On runs that carry a request
    /// identity, chunk tasks encode a range-qualified `ModelDownloadTaskIdentity` in
    /// their task description (schema v2), which also attributes their metrics; this
    /// in-process map keeps attribution exact on runs without a request identity so
    /// `wireBytes` — delivery-evidence input — never under-counts chunked payload as
    /// control-plane bytes. Entries are removed in `didCompleteWithError`, after the
    /// metrics callback has consumed them.
    private let chunkTaskPathsBox = Mutex<[Int: String]>([:])
    /// Task-key -> the most bytes that task may receive (SEC-16), resolved once from its
    /// production identity: the catalog size for a whole file, the range length for a
    /// chunk. `nil` marks a task without a production identity, which has no bound.
    private let transferCeilingsBox = Mutex<[Int: Int64?]>([:])
    /// Tasks cancelled for receiving more than their ceiling; their terminal callbacks
    /// fail with a typed error instead of a user cancellation.
    private let oversizedTasksBox = Mutex<Set<Int>>([])
    /// A foreground downloader runs once (CORE-14); set by its first `downloadFiles`.
    private let foregroundRunClaimed = Mutex(false)
    let state: DownloadStateRegistry
    /// Internal read/teardown hooks for deterministic unit tests (avoids duplicating background
    /// `URLSession` identifiers or leaking session delegates across XCTest cases).
    var primarySession: URLSession { unsafe session }

    func invalidateSessions() {
        unsafe session.invalidateAndCancel()
        invalidateChunkSessions(cancelling: true)
    }
    /// The one time source for the delegate ingress gate and the registry's windows.
    private let progressClock: ProgressClock
    private let delegateProgressGate = Mutex(ModelDownloadDelegateProgressGate())
    private let terminalEventSequencer = ModelDownloadDelegateTerminalSequencer()
    private let resolveBaseURL: URL
    private let fileManagerBox: FileManagerBox
    private var fileManager: FileManager { fileManagerBox.value }
    private let engineConfiguration: Configuration
    private let isBackgroundSession: Bool
    private let durableTemporaryDirectory: URL
    private let verificationProcessGeneration = UUID().uuidString
    /// Exact-once tracker for one file or chunk slot in a background session's initial task
    /// submission batch (RB-08). Guarantees every primed slot reports once whether it submits a
    /// live `URLSessionDownloadTask`, drains a parked completion, or exits early.
    private final class BackgroundSubmissionSlot: Sendable {
        private let reported = Mutex(false)

        func claimReport() -> Bool {
            reported.withLock { alreadyReported in
                guard !alreadyReported else { return false }
                alreadyReported = true
                return true
            }
        }
    }

    /// Invoked from `urlSessionDidFinishEvents(forBackgroundURLSession:)` (background sessions
    /// only) with the session's identifier so iOS can flush its app-delegate completion handler.
    /// macOS/CLI pass `nil` (foreground sessions never trigger this callback).
    private let backgroundSessionCompletionHandler: (@Sendable (String) -> Void)?
    /// Background sessions only (RB-08): invoked with the run's operation once the
    /// initial batch of live `URLSessionDownloadTask`s for that run (or rollover tasks after a
    /// suspended wake) have been submitted and resumed in `nsurlsessiond`, so the coordinator
    /// can release only that run's submission hold and flush any latched background-wake
    /// completion handler promptly without affecting a subsequent queued model.
    private let backgroundTasksSubmittedHandler: (@Sendable (RepositoryOperation?) -> Void)?
    private let transferMetricsHandler: TransferMetricsHandlerBox?
    private let verifiedArtifactHandler: VerifiedArtifactHandlerBox?
    private let lifecycleEventHandler: LifecycleEventHandlerBox?
    private let rangeRetryHandler: RangeRetryHandlerBox?
    private let artifactURLPolicy: ModelArtifactURLPolicy?

    // MARK: - Transfer sessions and task keys

    /// Keeps task identifiers from distinct URLSessions from colliding in the shared
    /// per-task registries: identifiers are small per-session integers, so one billion of
    /// namespace stride is safe headroom.
    private static let taskKeyNamespaceStride = 1_000_000_000

    /// The registry/gate key for a task: namespace 0 is the main session (so background
    /// sessions and the `.shared` strategy keep today's identifier-equals-key behavior);
    /// per-worker chunk sessions occupy namespaces 1...N.
    private nonisolated func taskKey(for task: URLSessionTask, in candidate: URLSession) -> Int {
        sessionNamespace(of: candidate) * Self.taskKeyNamespaceStride + task.taskIdentifier
    }

    private nonisolated func sessionNamespace(of candidate: URLSession) -> Int {
        if unsafe candidate === session { return 0 }
        return chunkSessionsBox.withLock { sessions in
            guard let index = sessions.firstIndex(where: { $0 === candidate }) else { return 0 }
            return index + 1
        }
    }

    /// The URLSession a chunk worker's ranges ride on. `.shared` (and any background
    /// session) returns the main session. `.perWorker` lazily creates one foreground
    /// session per worker slot: HTTP/2/3 coalesce a host's tasks onto one connection,
    /// which would leave every chunk sharing a single connection's CDN throughput
    /// shaping; distinct sessions force distinct connections.
    private func chunkTransferSession(forWorker workerIndex: Int) -> URLSession {
        guard engineConfiguration.chunkSessionStrategy == .perWorker,
              !isBackgroundSession,
              let configuration = foregroundTransferConfiguration else {
            return unsafe session
        }
        return chunkSessionsBox.withLock { sessions in
            while sessions.count <= workerIndex {
                let workerConfiguration =
                    (configuration.copy() as? URLSessionConfiguration) ?? configuration
                sessions.append(URLSession(
                    configuration: workerConfiguration,
                    delegate: self,
                    delegateQueue: transferDelegateQueue
                ))
            }
            return sessions[workerIndex]
        }
    }

    /// Tear down any lazily created per-worker chunk sessions alongside the main session.
    private func invalidateChunkSessions(cancelling: Bool) {
        let sessions = chunkSessionsBox.withLock { sessions in
            let snapshot = sessions
            sessions.removeAll()
            return snapshot
        }
        for extra in sessions {
            if cancelling {
                extra.invalidateAndCancel()
            } else {
                extra.finishTasksAndInvalidate()
            }
        }
    }

    static func validatedRelativeRepoPath(_ path: String) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DownloadError.invalidRemotePath(path)
        }

        let normalized = trimmed.replacingOccurrences(of: "\\", with: "/")
        guard !normalized.hasPrefix("/") else {
            throw DownloadError.invalidRemotePath(path)
        }

        let components = normalized.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty else {
            throw DownloadError.invalidRemotePath(path)
        }

        var validatedComponents: [String] = []
        for rawComponent in components {
            let component = String(rawComponent)
            guard !component.isEmpty, component != ".", component != ".." else {
                throw DownloadError.invalidRemotePath(path)
            }
            guard !component.hasPrefix(".") else {
                throw DownloadError.invalidRemotePath(path)
            }
            validatedComponents.append(component)
        }

        return validatedComponents.joined(separator: "/")
    }

    static func validatedDestinationURL(for relativePath: String, in root: URL) throws -> URL {
        let validatedRelativePath = try validatedRelativeRepoPath(relativePath)
        let normalizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let destination = normalizedRoot
            .appendingPathComponent(validatedRelativePath, isDirectory: false)
            .standardizedFileURL
            .resolvingSymlinksInPath()
        let rootPrefix = normalizedRoot.path.hasSuffix("/") ? normalizedRoot.path : normalizedRoot.path + "/"

        guard destination.path.hasPrefix(rootPrefix) else {
            throw DownloadError.invalidLocalDestination(relativePath)
        }

        return destination
    }

    static func downloadRequest(
        for url: URL,
        existingBytes: Int64,
        allowsCellularAccess: Bool? = nil
    ) -> URLRequest {
        var request = URLRequest(url: url)
        if existingBytes > 0 {
            request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
        }
        if let allowsCellularAccess {
            request.allowsCellularAccess = allowsCellularAccess
        }
        return request
    }

    static func validateDownloadedFile(
        at url: URL,
        expectedSize: Int64,
        sha256: String?
    ) throws {
        // URL resource values may retain stale metadata across an atomic replacement. The
        // background-session path moves its durable temporary file over an earlier empty
        // partial immediately before this check; on iOS that has been observed returning a
        // cached zero even though the file on disk is exactly the catalog size. FileManager's
        // path attributes are the authoritative post-move stat and prevent a valid multi-GB
        // payload from being discarded and downloaded again.
        let actualSize = try authoritativeFileSize(at: url)
        if expectedSize > 0, actualSize != expectedSize {
            throw DownloadError.integrityCheckFailed(
                path: url.path,
                reason: "expected \(expectedSize) bytes, found \(actualSize)"
            )
        }
        guard let expectedSHA256 = normalizedSHA256(sha256) else {
            throw DownloadError.integrityCheckFailed(
                path: url.path,
                reason: "missing or invalid expected sha256 digest"
            )
        }
        let actualSHA256: String = try {
            let verificationSignpost = ModelDownloadSignposts.signposter.beginInterval(
                "Model File Verification",
                id: ModelDownloadSignposts.signposter.makeSignpostID(),
                "bytes=\(actualSize, privacy: .public)"
            )
            defer {
                ModelDownloadSignposts.signposter.endInterval(
                    "Model File Verification",
                    verificationSignpost
                )
            }
            return try sha256Hex(for: url)
        }()
        guard actualSHA256 == expectedSHA256 else {
            throw DownloadError.integrityCheckFailed(
                path: url.path,
                reason: "expected sha256 \(expectedSHA256), found \(actualSHA256)"
            )
        }
    }

    static func sha256Hex(for url: URL) throws -> String {
        try FileStreamIO.sha256Hex(of: url)
    }

    static func normalizedSHA256(_ value: String?) -> String? {
        guard var value else { return nil }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("sha256:") {
            value.removeFirst("sha256:".count)
        }
        guard value.count == 64,
              value.unicodeScalars.allSatisfy({
                CharacterSet(charactersIn: "0123456789abcdef").contains($0)
              }) else {
            return nil
        }
        return value
    }

    convenience override init() {
        self.init(progressHandler: nil)
    }

    public init(
        progressHandler: (@Sendable (RepositoryProgress) -> Void)?,
        sessionConfiguration: URLSessionConfiguration = .default,
        engineConfiguration: Configuration = Configuration(),
        resolveBaseURL: URL = URL(string: "https://huggingface.co")!,
        fileManager: FileManager = .default,
        durableTemporaryDirectory: URL? = nil,
        transferMetricsHandler: (@Sendable (TransferMetrics) -> Void)? = nil,
        verifiedArtifactHandler: (@Sendable @concurrent (VerifiedArtifactReceipt, RepositoryOperation?) async -> Void)? = nil,
        lifecycleEventHandler: (@Sendable (LifecycleEvent) -> Void)? = nil,
        rangeRetryHandler: (@Sendable (RangeRetryEvent) -> Void)? = nil,
        backgroundSessionCompletionHandler: (@Sendable (String) -> Void)? = nil,
        backgroundTasksSubmittedHandler: (@Sendable (RepositoryOperation?) -> Void)? = nil,
        artifactURLPolicy: ModelArtifactURLPolicy? = nil
    ) {
        let progressBox = progressHandler.map(RepositoryProgressHandlerBox.init)
        let lifecycleBox = lifecycleEventHandler.map(LifecycleEventHandlerBox.init)
        let progressClock = ProgressClock.processUptime
        self.progressClock = progressClock
        state = DownloadStateRegistry(
            repositoryProgressHandler: progressBox,
            lifecycleEventHandler: lifecycleBox,
            clock: progressClock
        )
        self.resolveBaseURL = resolveBaseURL
        self.fileManagerBox = FileManagerBox(fileManager)
        self.engineConfiguration = engineConfiguration
        self.backgroundSessionCompletionHandler = backgroundSessionCompletionHandler
        self.backgroundTasksSubmittedHandler = backgroundTasksSubmittedHandler
        self.transferMetricsHandler = transferMetricsHandler.map(TransferMetricsHandlerBox.init)
        self.verifiedArtifactHandler = verifiedArtifactHandler.map(VerifiedArtifactHandlerBox.init)
        self.lifecycleEventHandler = lifecycleBox
        self.rangeRetryHandler = rangeRetryHandler.map(RangeRetryHandlerBox.init)
        self.artifactURLPolicy = artifactURLPolicy
        self.isBackgroundSession = sessionConfiguration.identifier != nil
        self.durableTemporaryDirectory = durableTemporaryDirectory ?? fileManager.temporaryDirectory

        let config: URLSessionConfiguration
        if sessionConfiguration.identifier != nil {
            // Background configs are effectively singletons-by-identifier; copying/mutating one
            // (e.g. httpMaximumConnectionsPerHost) is unreliable and the key is ignored anyway.
            // Concurrency is bounded by the task group's `maxConcurrentFiles` instead. Callers
            // (iOS) configure the background config fully before passing it in.
            config = sessionConfiguration
            self.foregroundTransferConfiguration = nil
        } else {
            let copy = sessionConfiguration.copy() as? URLSessionConfiguration ?? .default
            copy.timeoutIntervalForResource = 3600
            copy.httpMaximumConnectionsPerHost = engineConfiguration.maxConnectionsPerHost
            config = copy
            self.foregroundTransferConfiguration = copy
        }
        // One serial queue shared by the main session and any per-worker chunk sessions,
        // preserving the ordered-delegate invariant across every transfer.
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .userInitiated
        self.transferDelegateQueue = delegateQueue
        super.init()

        unsafe session = URLSession(configuration: config, delegate: self, delegateQueue: delegateQueue)
    }

    // MARK: - Public API

    /// Download + verify + install a pre-resolved catalog file list (no API call). The caller
    /// supplies each file with an optional validated `absoluteURL` (host-allowlist-enforced by the
    /// catalog) and a request identity so task metrics remain attributable to payload files on
    /// foreground macOS/CLI runs and adoptable across iOS background-session relaunches.
    /// `repo`/`revision` seed the integrity manifest and fallback resolve URL.
    @discardableResult
    @concurrent public func downloadFiles(
        _ files: [RepoFile],
        repo: String,
        revision: String,
        to targetDir: URL,
        requestIdentity: ModelDownloadRequestIdentity? = nil,
        operationGeneration: UInt64 = 0,
        stagingRoot explicitStagingRoot: URL? = nil,
        installedFiles: [RepoFile]? = nil,
        sharedComponentPlan: SharedComponentMigrationPlan? = nil,
        beforeInstall: (@Sendable () async throws -> Void)? = nil
    ) async throws -> RepositoryTransferAccounting {
        // CORE-14: a foreground downloader invalidates its URLSession when its run
        // ends, so it is single-use; a second run fails typed instead of creating
        // tasks on an invalidated session. The iOS background downloader keeps its
        // one session for the app's lifetime and runs any number of requests.
        if !isBackgroundSession {
            let alreadyRan = foregroundRunClaimed.withLock { claimed in
                defer { claimed = true }
                return claimed
            }
            if alreadyRan {
                throw DownloadError.apiError(
                    "This downloader already ran. Create a new downloader for another download."
                )
            }
        }
        let signpostModelID = requestIdentity?.modelID ?? "unspecified"
        let artifactSignpost = ModelDownloadSignposts.signposter.beginInterval(
            "Model Artifact Download",
            id: ModelDownloadSignposts.signposter.makeSignpostID(),
            "model=\(signpostModelID, privacy: .public) files=\(files.count, privacy: .public)"
        )
        defer {
            ModelDownloadSignposts.signposter.endInterval("Model Artifact Download", artifactSignpost)
        }
        await state.resetForNewRepositoryDownload(preserveUnclaimedCompletions: isBackgroundSession)
        let stagingRoot = explicitStagingRoot ?? Self.stagingRoot(forTargetDirectory: targetDir)
        // CORE-13: the Mac app and the CLI share the models folder, so a foreground
        // run owns its model's staging tree until its teardown ends. The iOS
        // background downloader takes no file lock: it would be held in the App
        // Group container across suspension (0xDEAD10CC), and its coordinator
        // already runs one model at a time in the only process that stages there.
        var stagingLock: StagingLock?
        do {
            if !isBackgroundSession {
                stagingLock = try await StagingLock.acquire(
                    stagingRoot: stagingRoot,
                    fileManager: fileManager,
                    patience: engineConfiguration.stagingLockPatience
                )
            }
            let transferAccounting = try await runDownload(
                files: files,
                repo: repo,
                revision: revision,
                targetDir: targetDir,
                operation: requestIdentity.map { RepositoryOperation(request: $0, generation: operationGeneration) },
                stagingRoot: stagingRoot,
                installedFiles: installedFiles,
                sharedComponentPlan: sharedComponentPlan,
                beforeInstall: beforeInstall
            )
            await finishRun(succeeded: true)
            stagingLock?.release()
            return transferAccounting
        } catch {
            // Every failure, including one before any transfer started (an invalid
            // plan, a staging directory that cannot be created, a busy staging lock),
            // stops the heartbeat and releases the URLSessions, which would otherwise
            // keep this downloader alive for the life of the process (CORE-14).
            await finishRun(succeeded: false)
            stagingLock?.release()
            // A sibling stopped by a failed file ends with `.cancelled`, which can reach
            // this point first; report the failure that started the teardown (E-02).
            let reported = await state.failureToReport(for: error)
            throw reported
        }
    }

    /// Ends one repository run. A failure (or cancellation) tears down any remaining
    /// in-flight URLSession tasks so the caller does not wait for them.
    @concurrent private func finishRun(succeeded: Bool) async {
        if !succeeded {
            await state.requestCancellation()
        }
        await state.finishRepositoryDownload()
        if !engineConfiguration.defersBackgroundEventCompletionToCaller {
            await completeBackgroundEventsAfterPostprocessing()
        }
        guard !isBackgroundSession else { return }
        if succeeded {
            unsafe session.finishTasksAndInvalidate()
        } else {
            unsafe session.invalidateAndCancel()
        }
        invalidateChunkSessions(cancelling: !succeeded)
    }

    /// Staging → parallel download → SHA-256 verify → atomic install flow behind
    /// `downloadFiles` (catalog path). `downloadFiles` owns the run's teardown.
    @concurrent private func runDownload(
        files: [RepoFile],
        repo: String,
        revision: String,
        targetDir: URL,
        operation: RepositoryOperation?,
        stagingRoot: URL,
        installedFiles: [RepoFile]? = nil,
        sharedComponentPlan: SharedComponentMigrationPlan? = nil,
        beforeInstall: (@Sendable () async throws -> Void)? = nil
    ) async throws -> RepositoryTransferAccounting {
        let requestIdentity = operation?.request
        let installedFiles = installedFiles ?? files
        let installedPaths = Set(installedFiles.map(\.path))
        let downloadPaths = Set(files.map(\.path))
        guard installedPaths.count == installedFiles.count,
              downloadPaths.count == files.count,
              downloadPaths.isSubset(of: installedPaths) else {
            throw DownloadError.apiError("Invalid authenticated installation file plan")
        }
        // BKL-79: fail closed before staging or network I/O when any file in either
        // the download or installed plan lacks a valid SHA-256 digest (or disagrees on digest).
        if let unauthenticatedFile = (files + installedFiles).first(where: { Self.normalizedSHA256($0.sha256) == nil }) {
            throw DownloadError.integrityCheckFailed(
                path: unauthenticatedFile.path,
                reason: "missing or invalid expected sha256 digest"
            )
        }
        let installedDigestsByPath = Dictionary(
            uniqueKeysWithValues: installedFiles.map { ($0.path, Self.normalizedSHA256($0.sha256)) }
        )
        if let mismatchedFile = files.first(where: { Self.normalizedSHA256($0.sha256) != installedDigestsByPath[$0.path] }) {
            throw DownloadError.integrityCheckFailed(
                path: mismatchedFile.path,
                reason: "download plan sha256 digest disagrees with installed plan"
            )
        }
        if let sharedComponentPlan {
            guard sharedComponentPlan.modelFolder == targetDir.lastPathComponent,
                  Set(sharedComponentPlan.manifest.contentIdentity.files.map(\.relativePath))
                    .isSubset(of: installedPaths) else {
                throw DownloadError.apiError("Shared component installation plan does not match the artifact")
            }
        }
        let filesRoot = stagingRoot.appendingPathComponent("files", isDirectory: true)
        let partialRoot = stagingRoot.appendingPathComponent("partials", isDirectory: true)
        let resumeRoot = stagingRoot.appendingPathComponent("resume-data", isDirectory: true)
        try fileManager.createDirectory(at: filesRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: partialRoot, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: resumeRoot, withIntermediateDirectories: true)
        Self.markExcludedFromBackup(stagingRoot)
        Self.markExcludedFromBackup(filesRoot)
        Self.markExcludedFromBackup(partialRoot)
        Self.markExcludedFromBackup(resumeRoot)
        try fileManager.createDirectory(at: durableTemporaryDirectory, withIntermediateDirectories: true)
        Self.markExcludedFromBackup(durableTemporaryDirectory)

        var files = files
        if let sharedComponentPlan {
            let currentFiles = files
            let modelsRoot = targetDir.deletingLastPathComponent()
            files = try await SharedStorageBackgroundActivity.runRequired(
                reason: "vocello.downloader.pin-shared-components"
            ) { _ in
                try Self.pinReusedSharedComponents(
                    downloadFiles: currentFiles,
                    installedFiles: installedFiles,
                    plan: sharedComponentPlan,
                    store: SharedModelComponentStore(modelsRoot: modelsRoot),
                    filesRoot: filesRoot
                )
            }
        }
        let reusedFiles = installedFiles.filter { file in !files.contains { $0.path == file.path } }
        let totalBytes = installedFiles.reduce(Int64(0)) { $0 + $1.size }
        await state.beginRepositoryDownload(
            totalBytes: totalBytes,
            totalFiles: installedFiles.count,
            preverifiedBytes: reusedFiles.reduce(Int64(0)) { $0 + $1.size },
            preverifiedFiles: reusedFiles.count,
            operation: operation
        )

        if let requestIdentity {
            var expectedTasks: [(URL, ModelDownloadTaskIdentity)] = []
            for file in files {
                let relativePath = try Self.validatedRelativeRepoPath(file.path)
                let url = try file.absoluteURL ?? Self.fileResolveURL(
                    resolveBaseURL: resolveBaseURL,
                    repo: repo,
                    revision: revision,
                    relativePath: relativePath
                )
                // Every file keeps a whole-file identity: the single-stream path — and a
                // chunked file's Range-ignored fallback — labels and adopts by it.
                expectedTasks.append((
                    url,
                    ModelDownloadTaskIdentity(
                        logicalRequestID: requestIdentity.logicalRequestID,
                        modelID: requestIdentity.modelID,
                        artifactVersion: requestIdentity.artifactVersion,
                        relativePath: relativePath,
                        expectedSize: file.size,
                        expectedSHA256: file.sha256
                    )
                ))
                // Chunk-eligible files are additionally expected as range-qualified chunk
                // identities, so relaunch reconciliation adopts every in-flight chunk task
                // instead of reaping them as duplicates of one relative path. The range
                // partition is a pure function of size + configuration, so this plan and
                // `downloadChunkedFile` can never disagree about the expected ranges.
                guard chunkTransferPlanApplies(to: file) else { continue }
                for range in Self.chunkRanges(
                    total: file.size,
                    chunkSize: engineConfiguration.chunkTargetSize,
                    tailWorkerCount: engineConfiguration.chunkWorkerCount
                ) {
                    expectedTasks.append((
                        url,
                        ModelDownloadTaskIdentity(
                            logicalRequestID: requestIdentity.logicalRequestID,
                            modelID: requestIdentity.modelID,
                            artifactVersion: requestIdentity.artifactVersion,
                            relativePath: relativePath,
                            expectedSize: file.size,
                            expectedSHA256: file.sha256,
                            rangeStart: range.start,
                            rangeEnd: range.end
                        )
                    ))
                }
            }
            await state.configureExpectedTasks(expectedTasks)
            if isBackgroundSession {
                await reconcileBackgroundTasks(expected: Dictionary(
                    expectedTasks.map { ($0.1.reconciliationKey, $0.1) },
                    uniquingKeysWith: { first, _ in first }
                ))
            }
        }
        try await downloadAllFiles(
            files,
            repo: repo,
            revision: revision,
            artifactVersion: requestIdentity?.artifactVersion ?? revision,
            filesRoot: filesRoot,
            partialRoot: partialRoot,
            resumeRoot: resumeRoot
        )
        try await throwIfCancellationRequested()
        await state.setPhase(.verifying)
        try await throwIfCancellationRequested()
        try await verifyDownloadedFilesUsingReceipts(
            files,
            artifactVersion: requestIdentity?.artifactVersion ?? revision,
            in: filesRoot
        )
        try await throwIfCancellationRequested()
        try persistInstalledIntegrityManifest(
            repo: repo,
            revision: revision,
            targetDir: targetDir,
            files: installedFiles,
            filesRoot: filesRoot,
            sharedComponentManifest: sharedComponentPlan?.manifest
        )
        try await throwIfCancellationRequested()
        await state.setPhase(.installing)
        try await throwIfCancellationRequested()
        if let beforeInstall {
            try await beforeInstall()
            try await throwIfCancellationRequested()
        }
        let allowedRelativePaths = Set(
            try installedFiles.map { try Self.validatedRelativeRepoPath($0.path) }
        ).union([ModelAssetIntegrityManifest.filename])
        if let sharedComponentPlan {
            let modelsRoot = targetDir.deletingLastPathComponent()
            let targetFolder = targetDir.lastPathComponent
            _ = try await SharedStorageBackgroundActivity.runRequired(
                reason: "vocello.downloader.install-staged-model"
            ) { _ in
                let store = SharedModelComponentStore(modelsRoot: modelsRoot)
                return try store.installStagedModel(
                    sharedComponentPlan,
                    stagedModelURL: filesRoot,
                    allowedRelativePaths: allowedRelativePaths
                ) { stagedModel in
                    try Self.validateStagedRepository(
                        at: stagedModel,
                        repo: repo,
                        revision: revision,
                        targetFolder: targetFolder,
                        files: installedFiles,
                        sharedComponentManifest: sharedComponentPlan.manifest
                    )
                }
            }
        } else {
            try installStagedRepository(
                filesRoot: filesRoot,
                targetDir: targetDir,
                allowedRelativePaths: allowedRelativePaths
            )
        }
        // Installation is synchronous, so check once more before publishing
        // success. The iOS coordinator rolls back a target created by this
        // narrow race before it durably records deletion.
        try await throwIfCancellationRequested()
        Self.markExcludedFromBackup(targetDir)
        // Every file was just verified against its catalog SHA-256; hand those
        // same-process receipts to the status store so its first content pass
        // does not hash the fresh install again (PA-11).
        for (relativePath, receipt) in await state.verifiedReceipts() {
            guard let installedURL = try? Self.validatedDestinationURL(for: relativePath, in: targetDir) else {
                continue
            }
            LocalModelAssetStore.recordVerifiedDigest(for: installedURL, receipt: receipt)
        }
        try? fileManager.removeItem(at: stagingRoot)
        return await state.repositoryTransferAccounting()
    }

    /// Cancel all in-flight downloads. Await before deleting staging so delegate callbacks
    /// don't race against a removed directory.
    @concurrent public func cancel() async {
        await state.requestCancellation()
    }

    /// Privacy-safe active-task count for the opt-in physical-device diagnostic heartbeat.
    /// It exposes no task requests, URLs, paths, or session identifiers.
    @concurrent public func diagnosticActiveTaskCount() async -> Int {
        await state.activeTaskCount()
    }

    @concurrent private func throwIfCancellationRequested() async throws {
        if Task.isCancelled {
            throw DownloadError.cancelled
        }
        if await state.cancellationRequested() {
            throw DownloadError.cancelled
        }
    }

    /// Retry backoff that observes both task cancellation and the downloader's own
    /// cancellation request within a quarter second, so a user cancel never waits out a
    /// multi-second backoff or a server's `Retry-After`. A cancelled wait never retries.
    @concurrent private func sleepBeforeRetry(seconds: Double) async throws {
        var remaining = max(0, seconds)
        repeat {
            let slice = min(remaining, 0.25)
            do {
                try await Task.sleep(for: .seconds(slice))
            } catch {
                throw DownloadError.cancelled
            }
            remaining -= slice
            try await throwIfCancellationRequested()
        } while remaining > 0
    }

    /// Remove orphan or stale tasks when no durable request is eligible for adoption.
    @concurrent public func cancelAllSessionTasks() async {
        let tasks = await withCheckedContinuation { continuation in
            unsafe session.getAllTasks { continuation.resume(returning: $0) }
        }
        await withTaskGroup(of: Void.self) { @concurrent group in
            for case let task as URLSessionDownloadTask in tasks {
                group.addTask { @concurrent in
                    await withCheckedContinuation { continuation in
                        task.cancel { _ in continuation.resume() }
                    }
                }
            }
        }
        await state.requestCancellation()
    }

    @concurrent private func completeBackgroundEventsAfterPostprocessing() async {
        guard isBackgroundSession,
              let identifier = unsafe session.configuration.identifier,
              await state.markPostprocessingFinished() else { return }
        backgroundSessionCompletionHandler?(identifier)
    }

    /// `expected` is keyed by `ModelDownloadTaskIdentity.reconciliationKey`, so one file
    /// may legitimately appear as a whole-file slot plus N chunk slots.
    @concurrent private func reconcileBackgroundTasks(expected: [String: ModelDownloadTaskIdentity]) async {
        let tasks = await withCheckedContinuation { continuation in
            unsafe session.getAllTasks { continuation.resume(returning: $0) }
        }
        var existing: [ModelDownloadExistingTask] = []
        var validIdentityByTaskID: [Int: ModelDownloadTaskIdentity] = [:]
        for task in tasks {
            var validIdentity: ModelDownloadTaskIdentity?
            if let identity = ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription),
               let expectedIdentity = expected[identity.reconciliationKey],
               identity == expectedIdentity,
               let taskURL = task.originalRequest?.url,
               await state.expectedEntry(forKey: identity.reconciliationKey)?.url == taskURL {
                validIdentity = identity
                validIdentityByTaskID[task.taskIdentifier] = identity
            }
            existing.append(ModelDownloadExistingTask(
                taskID: task.taskIdentifier,
                identity: validIdentity
            ))
        }
        let plan = ModelDownloadTaskReconciler.plan(
            expected: Array(expected.values),
            existing: existing
        )
        lifecycleEventHandler?.handler(.init(
            event: "tasks-reconciled",
            taskCount: tasks.count
        ))
        for key in plan.missingReconciliationKeys {
            lifecycleEventHandler?.handler(.init(
                event: "task-missing-after-reconciliation",
                identity: expected[key]
            ))
        }
        let cancelled = Set(plan.cancelledTaskIDs)
        for task in tasks {
            guard !cancelled.contains(task.taskIdentifier),
                  let downloadTask = task as? URLSessionDownloadTask,
                  let identity = validIdentityByTaskID[task.taskIdentifier],
                  await state.adopt(task: downloadTask, identity: identity) else {
                lifecycleEventHandler?.handler(.init(
                    event: "task-cancelled-during-reconciliation",
                    taskID: task.taskIdentifier,
                    identity: validIdentityByTaskID[task.taskIdentifier],
                    transferredBytes: task.countOfBytesReceived
                ))
                task.cancel()
                continue
            }
        }
    }

    static func fileResolveURL(
        resolveBaseURL: URL,
        repo: String,
        revision: String,
        relativePath: String
    ) throws -> URL {
        let validatedRelativePath = try validatedRelativeRepoPath(relativePath)
        return resolveBaseURL
            .appendingPathComponent(repo)
            .appendingPathComponent("resolve")
            .appendingPathComponent(revision)
            .appendingPathComponent(validatedRelativePath)
    }

    @concurrent private func finishBackgroundSubmissionSlot(
        _ slot: BackgroundSubmissionSlot?,
        submittedLiveTask: Bool
    ) async {
        guard isBackgroundSession, let backgroundTasksSubmittedHandler else { return }
        let decision: DownloadStateRegistry.BackgroundSubmissionFlushDecision
        if let slot, slot.claimReport() {
            decision = await state.completeBackgroundSubmissionSlot(submittedLiveTask: submittedLiveTask)
        } else if submittedLiveTask {
            decision = await state.recordLiveBackgroundTaskSubmitted()
        } else {
            return
        }
        if decision.shouldFlush {
            backgroundTasksSubmittedHandler(decision.operation)
        }
    }

    @concurrent private func endFileVerificationAndFlushIfNeeded() async {
        let decision = await state.endFileVerification()
        if decision.shouldFlush, isBackgroundSession {
            backgroundTasksSubmittedHandler?(decision.operation)
        }
    }

    // MARK: - Private: Download Files

    /// Download every file concurrently (up to `maxConcurrentFileDownloads` at a time),
    /// staging each into `filesRoot`. Repository progress aggregates across all files
    /// that are in flight. A single file failure cancels the rest and throws.
    @concurrent private func downloadAllFiles(
        _ files: [RepoFile],
        repo: String,
        revision: String,
        artifactVersion: String,
        filesRoot: URL,
        partialRoot: URL,
        resumeRoot: URL
    ) async throws {
        guard !files.isEmpty else { return }

        // The phase is already `.downloading` (from `beginRepositoryDownload`); any
        // partial files on disk are resumed silently, per-file, via Range requests in
        // `downloadTemporaryFile`. macOS has no pause/resume UI, so we never surface a
        // "Resuming" phase — that was a vestige of the discarded pause/resume feature.
        let maxConcurrent = min(max(1, engineConfiguration.maxConcurrentFiles), files.count)
        let tracksBackgroundSubmission = isBackgroundSession && backgroundTasksSubmittedHandler != nil
        if tracksBackgroundSubmission {
            await state.beginBackgroundSubmissionBatch(slots: maxConcurrent)
        }

        try await withThrowingTaskGroup(of: Void.self) { @concurrent group in
            // Largest first: the multi-gigabyte long pole dominates total transfer time,
            // so its stream (or chunk queue) starts at t=0 instead of waiting behind a
            // catalog position; the small files fill remaining slots either way.
            var fileIterator = files.enumerated()
                .sorted { $0.element.size > $1.element.size }
                .makeIterator()

            // Prime the group with up to `maxConcurrent` file downloads.
            for _ in 0..<maxConcurrent {
                guard let (index, file) = fileIterator.next() else { break }
                let initialSlot = tracksBackgroundSubmission ? BackgroundSubmissionSlot() : nil
                group.addTask { @concurrent [self] in
                    try await self.downloadOneFileCancelingPeers(
                        file,
                        fileIndex: index,
                        repo: repo,
                        revision: revision,
                        artifactVersion: artifactVersion,
                        filesRoot: filesRoot,
                        partialRoot: partialRoot,
                        resumeRoot: resumeRoot,
                        initialSubmissionSlot: initialSlot
                    )
                }
            }

            // Drain: each time a file finishes, start the next (bounded concurrency).
            while try await group.next() != nil {
                if await state.cancellationRequested() {
                    throw DownloadError.cancelled
                }
                guard let (index, file) = fileIterator.next() else { continue }
                group.addTask { @concurrent [self] in
                    try await self.downloadOneFileCancelingPeers(
                        file,
                        fileIndex: index,
                        repo: repo,
                        revision: revision,
                        artifactVersion: artifactVersion,
                        filesRoot: filesRoot,
                        partialRoot: partialRoot,
                        resumeRoot: resumeRoot,
                        initialSubmissionSlot: nil
                    )
                }
            }
        }
    }

    /// Stage a single file (skip if already valid, else download + validate into the
    /// staging tree), then report completion so the shared progress counter reconciles.
    @concurrent private func downloadOneFile(
        _ file: RepoFile,
        fileIndex: Int,
        repo: String,
        revision: String,
        artifactVersion: String,
        filesRoot: URL,
        partialRoot: URL,
        resumeRoot: URL,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        if await state.cancellationRequested() {
            await finishBackgroundSubmissionSlot(initialSubmissionSlot, submittedLiveTask: false)
            throw DownloadError.cancelled
        }

        let relativePath = try Self.validatedRelativeRepoPath(file.path)
        // The catalog's repository-relative path, never a local absolute path.
        let fileSignpost = ModelDownloadSignposts.signposter.beginInterval(
            "Model File Download",
            id: ModelDownloadSignposts.signposter.makeSignpostID(),
            "file=\(relativePath, privacy: .public) bytes=\(file.size, privacy: .public)"
        )
        defer {
            ModelDownloadSignposts.signposter.endInterval("Model File Download", fileSignpost)
        }
        let destURL = try Self.validatedDestinationURL(for: relativePath, in: filesRoot)
        let partialURL = try Self.partialURL(for: relativePath, in: partialRoot)
        let resumeDataURL = Self.resumeDataURL(for: relativePath, in: resumeRoot)
        try fileManager.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fileManager.createDirectory(at: partialURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        if fileIsValid(at: destURL, expectedSize: file.size, sha256: file.sha256) {
            try await recordVerifiedReceipt(
                relativePath: relativePath,
                artifactVersion: artifactVersion,
                expectedSize: file.size,
                expectedSHA256: file.sha256,
                fileURL: destURL
            )
            await state.reportFileCompleted(
                fileIndex: fileIndex,
                expectedSize: file.size,
                wasTransferred: false
            )
            await finishBackgroundSubmissionSlot(initialSubmissionSlot, submittedLiveTask: false)
            return
        }

        if fileManager.fileExists(atPath: destURL.path) {
            try? fileManager.removeItem(at: destURL)
        }

        let downloadURL = try file.absoluteURL ?? Self.fileResolveURL(
            resolveBaseURL: resolveBaseURL,
            repo: repo,
            revision: revision,
            relativePath: relativePath
        )
        if let artifactURLPolicy, !artifactURLPolicy.allowsInitialRequest(downloadURL) {
            throw DownloadError.apiError("Rejected untrusted artifact URL for \(relativePath)")
        }

        try await downloadFile(
            from: downloadURL,
            to: destURL,
            partialURL: partialURL,
            resumeDataURL: resumeDataURL,
            expectedSize: file.size,
            sha256: file.sha256,
            fileIndex: fileIndex,
            relativePath: relativePath,
            initialSubmissionSlot: initialSubmissionSlot
        )

        try await recordVerifiedReceipt(
            relativePath: relativePath,
            artifactVersion: artifactVersion,
            expectedSize: file.size,
            expectedSHA256: file.sha256,
            fileURL: destURL
        )

        await state.reportFileCompleted(fileIndex: fileIndex, expectedSize: file.size)
        await finishBackgroundSubmissionSlot(initialSubmissionSlot, submittedLiveTask: false)
    }

    /// Wraps `downloadOneFile` so that when any file fails it immediately cancels every
    /// other in-flight download. Without this, a `ThrowingTaskGroup` failure would leave
    /// sibling URLSession tasks running until they complete naturally, stalling teardown.
    @concurrent private func downloadOneFileCancelingPeers(
        _ file: RepoFile,
        fileIndex: Int,
        repo: String,
        revision: String,
        artifactVersion: String,
        filesRoot: URL,
        partialRoot: URL,
        resumeRoot: URL,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        do {
            try await downloadOneFile(
                file,
                fileIndex: fileIndex,
                repo: repo,
                revision: revision,
                artifactVersion: artifactVersion,
                filesRoot: filesRoot,
                partialRoot: partialRoot,
                resumeRoot: resumeRoot,
                initialSubmissionSlot: initialSubmissionSlot
            )
        } catch {
            await finishBackgroundSubmissionSlot(initialSubmissionSlot, submittedLiveTask: false)
            await state.recordFailureAndCancelPeers(error)
            throw error
        }
    }

    @concurrent private func downloadFile(
        from url: URL,
        to destination: URL,
        partialURL: URL,
        resumeDataURL: URL,
        expectedSize: Int64,
        sha256: String?,
        fileIndex: Int,
        relativePath: String,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        if fileIsValid(at: partialURL, expectedSize: expectedSize, sha256: sha256) {
            try? fileManager.removeItem(at: Self.chunkSidecarURL(forPartial: partialURL))
            // Crash-recovered bytes are progress, not fresh network throughput:
            // baseline-fold them so the caller's completion report cannot inject
            // the whole file as one instantaneous speed sample.
            await state.reportPreexistingFileBytes(fileIndex: fileIndex, bytes: expectedSize)
            try publishDownloadedFile(partialURL, to: destination)
            return
        }

        // Retry transient failures (network drops, HTTP 5xx/429, integrity mismatches,
        // and one clean recovery from HTTP 416 on a resumed Range request) so a single
        // hiccup no longer fails the whole repo download. The partial already on disk
        // lets each attempt resume via a Range request.
        var retryNumber = 0
        var integrityRetryUsed = false
        var rangeNotSatisfiableRetryUsed = false
        var avoidChunking = false
        while true {
            let attemptedRangeOrResume = (!avoidChunking && chunkTransferPlanApplies(size: expectedSize, sha256: sha256))
                || fileManager.fileExists(atPath: resumeDataURL.path)
                || Self.resumableBytes(
                    partialSize: Self.fileSizeIfPresent(at: partialURL),
                    expectedSize: expectedSize
                ) > 0
                || isBackgroundSession
            do {
                // Clear any stale task state for this file from a prior failed attempt so
                // its bytes don't inflate the progress counter during the retry.
                await state.resetFileProgress(fileIndex: fileIndex)
                try await attemptFileDownload(
                    from: url,
                    to: destination,
                    partialURL: partialURL,
                    resumeDataURL: resumeDataURL,
                    expectedSize: expectedSize,
                    sha256: sha256,
                    fileIndex: fileIndex,
                    relativePath: relativePath,
                    avoidChunking: avoidChunking,
                    isFirstAttempt: retryNumber == 0,
                    initialSubmissionSlot: initialSubmissionSlot
                )
                return
            } catch {
                retryNumber += 1
                let disposition = ModelDownloadRetryPolicy.disposition(
                    error: error,
                    retryNumber: retryNumber,
                    integrityRetryAlreadyUsed: integrityRetryUsed,
                    rangeNotSatisfiableRetryAlreadyUsed: rangeNotSatisfiableRetryUsed || !attemptedRangeOrResume
                )
                // The effective budget is the lower of the engine's and the policy's.
                let lastRetryNumber = min(
                    engineConfiguration.maxDownloadRetries,
                    ModelDownloadRetryPolicy.maxRetryNumber
                )
                if case .fail = disposition { throw error }
                if case .cancelled = disposition { throw error }
                guard retryNumber <= lastRetryNumber else { throw error }
                // Only once another attempt is certain does a fallback discard the
                // resumable partial; a refused retry keeps it for a later resume.
                if let dlError = error as? DownloadError {
                    let adjustment = Self.chunkFallbackAdjustment(
                        for: dlError,
                        nextAttemptIsLast: retryNumber == lastRetryNumber
                    )
                    if adjustment.avoidChunking { avoidChunking = true }
                    if adjustment.clearPartial {
                        try? fileManager.removeItem(at: partialURL)
                        try? fileManager.removeItem(at: Self.chunkSidecarURL(forPartial: partialURL))
                        // The discarded ranges are no longer progress or reuse; publish
                        // the lower total before the single stream starts.
                        await state.resetFileProgress(fileIndex: fileIndex, publishReset: true)
                    }
                }
                let delay: Double
                switch disposition {
                case .cancelled, .fail:
                    throw error
                case .retry(let afterSeconds):
                    delay = afterSeconds
                case .retryClean(let afterSeconds):
                    delay = afterSeconds
                    try? fileManager.removeItem(at: partialURL)
                    try? fileManager.removeItem(at: Self.chunkSidecarURL(forPartial: partialURL))
                    try? fileManager.removeItem(at: resumeDataURL)
                    await state.resetFileProgress(
                        fileIndex: fileIndex,
                        publishReset: true
                    )
                    if let dlError = error as? DownloadError {
                        if case .integrityCheckFailed = dlError {
                            integrityRetryUsed = true
                        } else if case .httpError(let statusCode, _, _) = dlError, statusCode == 416 {
                            rangeNotSatisfiableRetryUsed = true
                        }
                    }
                }

                try await throwIfCancellationRequested()
                await state.setRetry(
                    number: retryNumber,
                    reason: RetryReason(classifying: error),
                    message: retryReason(for: error)
                )
                try await sleepBeforeRetry(seconds: delay)
                await state.setPhase(.downloading)
            }
        }
    }

    /// A single (un-retried) attempt to stage one file.
    @concurrent private func attemptFileDownload(
        from url: URL,
        to destination: URL,
        partialURL: URL,
        resumeDataURL: URL,
        expectedSize: Int64,
        sha256: String?,
        fileIndex: Int,
        relativePath: String,
        avoidChunking: Bool,
        isFirstAttempt: Bool,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        // Large LFS files (known size + sha256) download as parallel byte-range chunks so
        // the biggest file is no longer a single-connection long pole. Smaller / non-LFS
        // files — or chunked attempts that already saw the server ignore Range — use the
        // single-stream path below.
        if !avoidChunking, chunkTransferPlanApplies(size: expectedSize, sha256: sha256) {
            try? fileManager.removeItem(at: resumeDataURL)
            try await downloadChunkedFile(
                from: url,
                to: destination,
                partialURL: partialURL,
                expectedSize: expectedSize,
                sha256: sha256,
                fileIndex: fileIndex,
                relativePath: relativePath,
                recoveredRangesCountAsReuse: isFirstAttempt,
                initialSubmissionSlot: initialSubmissionSlot
            )
            return
        }

        // A chunk-assembled partial is sparse: its logical size does not describe
        // contiguous leading bytes, so it can never be size-resumed by a single
        // stream — a Range resume would bake holes into the file, and a partial
        // whose logical size already equals the expected size would dead-end in
        // HTTP 416. If a chunk sidecar exists, drop both and start this file clean.
        let singleStreamSidecarURL = Self.chunkSidecarURL(forPartial: partialURL)
        if fileManager.fileExists(atPath: singleStreamSidecarURL.path) {
            try? fileManager.removeItem(at: partialURL)
            try? fileManager.removeItem(at: singleStreamSidecarURL)
        }
        var completedBytes = Self.fileSizeIfPresent(at: partialURL)
        if completedBytes > 0,
           Self.resumableBytes(partialSize: completedBytes, expectedSize: expectedSize) == 0 {
            try? fileManager.removeItem(at: partialURL)
            try? fileManager.removeItem(at: resumeDataURL)
            completedBytes = 0
        }
        let downloaded = try await downloadTemporaryFile(
            from: url,
            existingBytes: completedBytes,
            resumeDataURL: resumeDataURL,
            fileIndex: fileIndex,
            initialSubmissionSlot: initialSubmissionSlot
        )

        if await state.cancellationRequested() {
            try? fileManager.removeItem(at: downloaded.url)
            throw DownloadError.cancelled
        }

        if completedBytes > 0, downloaded.statusCode == 206,
           !Self.contentRange(downloaded.contentRange, startsAt: completedBytes) {
            try? fileManager.removeItem(at: downloaded.url)
            try? fileManager.removeItem(at: partialURL)
            throw DownloadError.rangeUnsupported(path: url.path)
        }

        try applyDownloadedTemporaryFile(
            downloaded,
            partialURL: partialURL,
            existingBytes: completedBytes
        )
        await state.beginFileVerification()
        do {
            try Self.validateDownloadedFile(
                at: partialURL,
                expectedSize: expectedSize,
                sha256: sha256
            )
        } catch {
            await endFileVerificationAndFlushIfNeeded()
            throw error
        }
        await endFileVerificationAndFlushIfNeeded()
        try? fileManager.removeItem(at: resumeDataURL)
        try publishDownloadedFile(partialURL, to: destination)
    }

    /// Single source of truth for which files transfer as parallel byte-range chunks,
    /// shared by the expected-task plan and the transfer path so the two can never
    /// disagree about a file's task shape.
    private func chunkTransferPlanApplies(size: Int64, sha256: String?) -> Bool {
        engineConfiguration.chunkLargeFiles
            && size >= engineConfiguration.chunkedDownloadThreshold
            && sha256 != nil
    }

    private func chunkTransferPlanApplies(to file: RepoFile) -> Bool {
        chunkTransferPlanApplies(size: file.size, sha256: file.sha256)
    }

    /// How a failed attempt adjusts the file-level retry: the server ignoring a
    /// byte-range request, an integrity mismatch, or a chunk-assembly error all force
    /// the remaining attempts onto the single-stream path instead of thrashing on
    /// chunks; range/assembly failures may also have left a sparse or holey partial
    /// that must be cleared before the next attempt. A transient range failure that
    /// exhausted its own retries (`shortRange`, a network error, HTTP 408/429/5xx)
    /// keeps chunking and keeps the partial: the completed-range sidecar only ever
    /// records length-validated ranges, so the next attempt fetches just the gaps.
    /// The one exception is a `shortRange` escalation before the last file-level
    /// attempt: a server that always answers a range with a shorter prefix (a 206
    /// with a prefix Content-Range is legal under RFC 9110) would otherwise fail every
    /// attempt, so the last one clears the partial and streams the whole file.
    static func chunkFallbackAdjustment(
        for error: DownloadError,
        nextAttemptIsLast: Bool = false
    ) -> (avoidChunking: Bool, clearPartial: Bool) {
        switch error {
        case .rangeUnsupported, .chunkAssemblyFailed, .httpError(statusCode: 416, _, _):
            return (avoidChunking: true, clearPartial: true)
        case .integrityCheckFailed:
            return (avoidChunking: true, clearPartial: false)
        case .shortRange where nextAttemptIsLast:
            return (avoidChunking: true, clearPartial: true)
        default:
            return (avoidChunking: false, clearPartial: false)
        }
    }

    private func retryReason(for error: Error) -> String {
        if let downloadError = error as? DownloadError {
            switch downloadError {
            case .httpError(let statusCode, _, _): return "HTTP \(statusCode)"
            case .integrityCheckFailed: return "Integrity verification"
            case .rangeUnsupported: return "Range response"
            case .shortRange: return "Network transfer"
            case .chunkAssemblyFailed: return "Chunk assembly"
            case .fileDownloadFailed: return "Network transfer"
            case .cancelled: return "Cancelled"
            case .invalidRemotePath, .invalidLocalDestination, .apiError: return "Configuration"
            }
        }
        return "Network transfer"
    }

    /// One byte range of a chunked file, inclusive on both ends.
    struct ChunkRange: Equatable, Sendable {
        let start: Int64
        let end: Int64
    }

    /// FIFO work queue drained by a bounded pool of chunk workers. Any worker that frees
    /// up pulls the next pending range, so no range ever waits behind a slow sibling
    /// (work-conserving tail). `next()` returns nil once drained, aborted, or when the
    /// pulling task is cancelled, so a failing group never dispatches new ranges.
    actor ChunkWorkQueue {
        private var pending: [ChunkRange]
        private var nextIndex = 0
        private var isAborted = false

        init(ranges: [ChunkRange]) {
            pending = ranges
        }

        func next() -> ChunkRange? {
            guard !isAborted, !Task.isCancelled, nextIndex < pending.count else { return nil }
            defer { nextIndex += 1 }
            return pending[nextIndex]
        }

        func abort() {
            isAborted = true
        }
    }

    /// Download a large file as parallel byte-range chunks, assembling them into the
    /// partial, then validating size + SHA-256 (same gate as the single-stream path).
    /// Each chunk is its own `URLSessionDownloadTask` registered under the same
    /// `fileIndex`, so progress aggregates via the per-task counters. The completed-range
    /// sidecar makes the sparse partial resumable across process death: only ranges the
    /// sidecar does not cover are fetched, recovered bytes are folded into progress, and
    /// stale adopted tasks for recovered ranges (or a superseded whole-file task) are
    /// cancelled so they can never stream duplicate wire bytes unawaited.
    @concurrent private func downloadChunkedFile(
        from url: URL,
        to destination: URL,
        partialURL: URL,
        expectedSize: Int64,
        sha256: String?,
        fileIndex: Int,
        relativePath: String,
        recoveredRangesCountAsReuse: Bool,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        let sidecarURL = Self.chunkSidecarURL(forPartial: partialURL)
        // The sidecar is the only trustworthy record of which ranges landed: a sparse
        // partial's holes are invisible to a size check. No valid sidecar (or an
        // implausibly large partial) fails closed to a clean restart of this file.
        var completed: [ChunkRange] = []
        if fileManager.fileExists(atPath: partialURL.path),
           Self.fileSizeIfPresent(at: partialURL) <= expectedSize,
           let recovered = Self.loadChunkSidecar(at: sidecarURL, expectedSize: expectedSize) {
            completed = recovered
        } else {
            try? fileManager.removeItem(at: partialURL)
            try? fileManager.removeItem(at: sidecarURL)
        }

        let allRanges = Self.chunkRanges(
            total: expectedSize,
            chunkSize: engineConfiguration.chunkTargetSize,
            tailWorkerCount: engineConfiguration.chunkWorkerCount
        )
        var missing: [ChunkRange] = []
        var recoveredBytes: Int64 = 0
        for range in allRanges {
            if Self.chunkRangeCovered(range, by: completed) {
                recoveredBytes += range.end - range.start + 1
                // A live adopted task for an already-recovered range would stream
                // duplicate bytes unawaited; take it out of the adoption map and stop it.
                await state.takeAdoptedTask(
                    forKey: ModelDownloadTaskIdentity.chunkReconciliationKey(
                        relativePath: relativePath,
                        start: range.start,
                        end: range.end
                    )
                )?.cancel()
            } else {
                missing.append(range)
            }
        }
        if recoveredBytes > 0 {
            await state.reportPreexistingFileBytes(
                fileIndex: fileIndex,
                bytes: recoveredBytes,
                countsAsReuse: recoveredRangesCountAsReuse
            )
        }
        // A whole-file task for this file (an earlier single-stream fallback, or a
        // pre-chunking build's task) must not run beside chunk transfers.
        await state.takeAdoptedTask(for: url)?.cancel()

        if !missing.isEmpty {
            let assembly = ChunkAssemblyCoordinator(
                partialURL: partialURL,
                sidecarURL: sidecarURL,
                expectedSize: expectedSize,
                initialCompletedRanges: completed
            )
            try await assembly.open()
            do {
                try await runChunkTransfers(
                    missing: missing,
                    url: url,
                    fileIndex: fileIndex,
                    relativePath: relativePath,
                    assembly: assembly,
                    initialSubmissionSlot: initialSubmissionSlot
                )
                try await assembly.close()
            } catch {
                // The transfer (or flush) error is the one to report; a flush
                // failure while already failing adds nothing.
                try? await assembly.close()
                throw error
            }
        }

        await state.beginFileVerification()
        do {
            try Self.validateDownloadedFile(at: partialURL, expectedSize: expectedSize, sha256: sha256)
        } catch {
            await endFileVerificationAndFlushIfNeeded()
            throw error
        }
        await endFileVerificationAndFlushIfNeeded()
        try? fileManager.removeItem(at: sidecarURL)
        try publishDownloadedFile(partialURL, to: destination)
    }

    /// Transfer the missing ranges. Foreground sessions drain a shared FIFO queue with a
    /// bounded worker pool (work-conserving tail; URLSession's per-host cap schedules the
    /// wire). Background sessions submit every range to the daemon up front instead:
    /// queued-but-unsubmitted work would die with the process, while a submitted task
    /// keeps transferring after termination and is adopted on relaunch — the OS
    /// background scheduler owns concurrency there (per-host caps are inert).
    ///
    /// Failure handling: a non-transient chunk failure (the server ignored Range, an
    /// assembly or I/O fault, cancellation) cancels every sibling's URLSession task via
    /// the group's cancellation handlers, so a file-level retry never overlaps stale
    /// chunk transfers. A transient failure that exhausted its range retries instead
    /// stops dispatching new ranges and lets in-flight siblings finish (their ranges
    /// land in the sidecar) before it escalates, so the file-level retry fetches only
    /// the gaps rather than discarding every partially transferred sibling.
    @concurrent private func runChunkTransfers(
        missing: [ChunkRange],
        url: URL,
        fileIndex: Int,
        relativePath: String,
        assembly: ChunkAssemblyCoordinator,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        if isBackgroundSession, engineConfiguration.backgroundInFlightRangeLimit == nil {
            let expandInitialSlots = initialSubmissionSlot?.claimReport() == true
            if expandInitialSlots, missing.count > 1 {
                await state.expandBackgroundSubmissionBatch(additionalSlots: missing.count - 1)
            }
            try await withThrowingTaskGroup(of: (any Error)?.self) { @concurrent group in
                for range in missing {
                    let chunkSlot = expandInitialSlots ? BackgroundSubmissionSlot() : nil
                    group.addTask { @concurrent [self] in
                        do {
                            unsafe try await self.downloadOneChunkWithRetry(
                                url: url,
                                range: range,
                                fileIndex: fileIndex,
                                relativePath: relativePath,
                                assembly: assembly,
                                transferSession: session,
                                initialSubmissionSlot: chunkSlot
                            )
                            await self.finishBackgroundSubmissionSlot(chunkSlot, submittedLiveTask: false)
                            return nil
                        } catch {
                            await self.finishBackgroundSubmissionSlot(chunkSlot, submittedLiveTask: false)
                            guard Self.isTransientRangeFailure(error) else { throw error }
                            return error
                        }
                    }
                }
                var escalation: (any Error)?
                for try await rangeEscalation in group where escalation == nil {
                    escalation = rangeEscalation
                }
                if let escalation { throw escalation }
            }
            return
        }

        let queue = ChunkWorkQueue(ranges: missing)
        let poolSize = isBackgroundSession
            ? engineConfiguration.backgroundInFlightRangeLimit ?? engineConfiguration.chunkWorkerCount
            : engineConfiguration.chunkWorkerCount
        let workerCount = max(1, min(poolSize, missing.count))
        let expandInitialSlots = initialSubmissionSlot?.claimReport() == true
        if expandInitialSlots, workerCount > 1 {
            await state.expandBackgroundSubmissionBatch(additionalSlots: workerCount - 1)
        }
        do {
            try await withThrowingTaskGroup(of: (any Error)?.self) { @concurrent group in
                for workerIndex in 0..<workerCount {
                    let workerSession = chunkTransferSession(forWorker: workerIndex)
                    let workerSlot = expandInitialSlots ? BackgroundSubmissionSlot() : nil
                    group.addTask { @concurrent [self] in
                        var firstRangeSlot = workerSlot
                        while let range = await queue.next() {
                            try Task.checkCancellation()
                            let slotForRange = firstRangeSlot
                            firstRangeSlot = nil
                            do {
                                try await self.downloadOneChunkWithRetry(
                                    url: url,
                                    range: range,
                                    fileIndex: fileIndex,
                                    relativePath: relativePath,
                                    assembly: assembly,
                                    transferSession: workerSession,
                                    initialSubmissionSlot: slotForRange
                                )
                                await self.finishBackgroundSubmissionSlot(slotForRange, submittedLiveTask: false)
                            } catch {
                                await self.finishBackgroundSubmissionSlot(slotForRange, submittedLiveTask: false)
                                guard Self.isTransientRangeFailure(error) else { throw error }
                                // Stop dispatching; siblings finish their current range.
                                await queue.abort()
                                return error
                            }
                        }
                        await self.finishBackgroundSubmissionSlot(firstRangeSlot, submittedLiveTask: false)
                        return nil
                    }
                }
                var escalation: (any Error)?
                for try await workerEscalation in group where escalation == nil {
                    escalation = workerEscalation
                }
                if let escalation { throw escalation }
            }
        } catch {
            await queue.abort()
            throw error
        }
    }

    /// Whether a range failure is transient, and if so how long to back off before
    /// re-requesting that range: a short or mismatched 206 body, a network or transport
    /// error, or HTTP 408/429/5xx (honoring `Retry-After`). Everything else — the server
    /// ignoring Range, an assembly or I/O fault, cancellation — returns nil and goes
    /// straight to the file-level policy. `ModelDownloadRetryPolicy` stops retrying
    /// after its third retry, so the query clamps there; `maxRangeRetries` bounds the
    /// range loop itself.
    static func rangeRetryDelay(for error: Error, retryNumber: Int) -> Double? {
        guard let downloadError = error as? DownloadError else { return nil }
        switch downloadError {
        case .shortRange, .httpError, .fileDownloadFailed:
            break
        default:
            return nil
        }
        guard case .retry(let afterSeconds) = ModelDownloadRetryPolicy.disposition(
            error: error,
            retryNumber: min(max(1, retryNumber), 3),
            integrityRetryAlreadyUsed: true
        ) else { return nil }
        return afterSeconds
    }

    static func isTransientRangeFailure(_ error: Error) -> Bool {
        rangeRetryDelay(for: error, retryNumber: 1) != nil
    }

    /// One range with a bounded transient-retry loop (`Configuration.maxRangeRetries`),
    /// so a short body or a single 5xx/429/network hiccup re-fetches that one range
    /// instead of restarting a multi-gigabyte file. The retried task carries the same
    /// range-qualified identity, so background relaunch adoption and logical-slot
    /// progress accounting stay exact. Non-transient failures throw immediately to the
    /// file-level fallback; a cancelled task or downloader never retries.
    @concurrent private func downloadOneChunkWithRetry(
        url: URL,
        range: ChunkRange,
        fileIndex: Int,
        relativePath: String,
        assembly: ChunkAssemblyCoordinator,
        transferSession: URLSession,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        var retryNumber = 0
        while true {
            do {
                try await downloadOneChunk(
                    url: url,
                    range: range,
                    fileIndex: fileIndex,
                    relativePath: relativePath,
                    assembly: assembly,
                    transferSession: transferSession,
                    initialSubmissionSlot: initialSubmissionSlot
                )
                return
            } catch {
                guard retryNumber < max(0, engineConfiguration.maxRangeRetries),
                      let delay = Self.rangeRetryDelay(for: error, retryNumber: retryNumber + 1)
                else { throw error }
                // A cancellation that raced the failure wins: never schedule a retry.
                try await throwIfCancellationRequested()
                retryNumber += 1
                let reason = RetryReason(classifying: error)
                rangeRetryHandler?.handler(RangeRetryEvent(
                    relativePath: relativePath,
                    rangeStart: range.start,
                    rangeLength: range.end - range.start + 1,
                    attempt: retryNumber,
                    reason: reason,
                    delaySeconds: delay
                ))
                if let lifecycleEventHandler {
                    let identity = await state.expectedEntry(
                        forKey: ModelDownloadTaskIdentity.chunkReconciliationKey(
                            relativePath: relativePath,
                            start: range.start,
                            end: range.end
                        )
                    )?.identity
                    lifecycleEventHandler.handler(.init(
                        event: "range-retry-scheduled",
                        identity: identity
                    ))
                }
                try await sleepBeforeRetry(seconds: delay)
            }
        }
    }

    /// Download one byte range of `url` and write it into the partial at its offset.
    /// Throws if the server ignores the Range request (200). Cancellation-aware: if the
    /// surrounding task is cancelled (group failure or caller cancellation), the
    /// in-flight URLSession task is cancelled so the delegate resumes the continuation
    /// promptly instead of letting the chunk stream to completion. On runs that carry a
    /// request identity, the chunk task's description encodes its range-qualified
    /// identity, so a background relaunch adopts the live task (consumed here) or claims
    /// its parked completion (inside `register`), and post-relaunch transfer metrics
    /// still attribute the bytes to their file.
    @concurrent private func downloadOneChunk(
        url: URL,
        range: ChunkRange,
        fileIndex: Int,
        relativePath: String,
        assembly: ChunkAssemblyCoordinator,
        transferSession: URLSession,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws {
        let chunkKey = ModelDownloadTaskIdentity.chunkReconciliationKey(
            relativePath: relativePath,
            start: range.start,
            end: range.end
        )
        let task: URLSessionDownloadTask
        let existingBytes: Int64
        if let adopted = await state.takeAdoptedTask(forKey: chunkKey) {
            task = adopted
            existingBytes = max(0, adopted.countOfBytesReceived)
        } else {
            var request = URLRequest(url: url)
            request.setValue("bytes=\(range.start)-\(range.end)", forHTTPHeaderField: "Range")
            if let allowsCellularAccess = engineConfiguration.cellularAccess?() {
                request.allowsCellularAccess = allowsCellularAccess
            }
            let fresh = transferSession.downloadTask(with: request)
            fresh.taskDescription = await state.expectedEntry(forKey: chunkKey)?
                .identity.encodedTaskDescription
            task = fresh
            existingBytes = 0
        }
        let key = taskKey(for: task, in: transferSession)
        chunkTaskPathsBox.withLock { $0[key] = relativePath }
        // Live-path removal happens in didCompleteWithError before the continuation
        // resumes, so this defer is a no-op there; it reaps the entry when no further
        // delegate event can arrive (adopted-already-terminal task, registration
        // fail-fast, parked-completion claim, cancellation).
        defer { _ = chunkTaskPathsBox.withLock { $0.removeValue(forKey: key) } }
        let cancelLatch = TaskCancellationLatch()
        let downloaded: DownloadedTemporaryFile = try await withTaskCancellationHandler { @concurrent in
            try await withCheckedThrowingContinuation { continuation in
                Task { @concurrent in
                    let shouldResume = await state.register(
                        taskKey: key,
                        task: task,
                        destination: url,
                        continuation: continuation,
                        resumeDataURL: nil,
                        fileIndex: fileIndex,
                        existingBytes: existingBytes,
                        taskCancelled: cancelLatch.isCancelled
                    )
                    if shouldResume {
                        if cancelLatch.isCancelled {
                            task.cancel()
                        } else if task.state == .suspended {
                            task.resume()
                        }
                        await self.finishBackgroundSubmissionSlot(
                            initialSubmissionSlot,
                            submittedLiveTask: true
                        )
                    }
                }
            }
        } onCancel: {
            cancelLatch.markCancelled()
            task.cancel()
        }

        if await state.cancellationRequested() {
            try? fileManager.removeItem(at: downloaded.url)
            throw DownloadError.cancelled
        }

        // The delegate treats 200 and 206 as success. For a range request, 200 means the
        // server ignored Range (or a Content-Range names another range): a dedicated error
        // sends the file-level retry to a single stream instead of thrashing on chunks. A
        // 206 for this range with a short or mismatched body is transient: the range is
        // retried on its own and is never written or recorded complete.
        switch Self.rangeResponseVerdict(
            statusCode: downloaded.statusCode,
            contentRange: downloaded.contentRange,
            bodyBytes: Self.fileSizeIfPresent(at: downloaded.url),
            range: range
        ) {
        case .complete:
            break
        case .unsupported:
            try? fileManager.removeItem(at: downloaded.url)
            throw DownloadError.rangeUnsupported(path: url.path)
        case .lengthMismatch(let receivedBytes):
            try? fileManager.removeItem(at: downloaded.url)
            throw DownloadError.shortRange(
                path: relativePath,
                expectedBytes: range.end - range.start + 1,
                receivedBytes: receivedBytes
            )
        }

        try await Self.assembleDownloadedChunk(
            tempURL: downloaded.url,
            range: range,
            into: assembly,
            fileManager: fileManager
        )
        // Bytes are in the partial before the sidecar records them; a crash between
        // the two only re-fetches this range (idempotent rewrite).
        await assembly.recordCompleted(range: range)
        lifecycleEventHandler?.handler(.init(
            event: "chunk-assembled",
            taskID: key,
            identity: ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription),
            transferredBytes: range.end - range.start + 1
        ))
    }

    /// Writes one downloaded range into the partial and removes the downloaded
    /// temp chunk on every exit, including a throwing write (a full disk, a
    /// short write or a closed partial), so a failed range never strands a
    /// range-sized file in the temporary directory.
    @concurrent static func assembleDownloadedChunk(
        tempURL: URL,
        range: ChunkRange,
        into assembly: ChunkAssemblyCoordinator,
        fileManager: FileManager
    ) async throws {
        defer { try? fileManager.removeItem(at: tempURL) }
        try await assembly.writeChunk(tempURL: tempURL, range: range)
    }

    enum RangeResponseVerdict: Equatable, Sendable {
        case complete
        /// The server honored Range for this range but delivered a body shorter or
        /// longer than it spans, or a Content-Range truncated to a prefix of it:
        /// transient, retry the range.
        case lengthMismatch(receivedBytes: Int64)
        /// HTTP 200, a missing or malformed Content-Range, or one naming a different
        /// range: the server does not serve this range, fall back to a single stream.
        case unsupported
    }

    /// Classifies one range response. Only a 206 whose Content-Range starts at the
    /// requested byte can be `complete` or `lengthMismatch`; a Content-Range that ends
    /// early (a truncated prefix of the request) is a mismatch, one that starts
    /// elsewhere or runs past the requested end is a different range.
    static func rangeResponseVerdict(
        statusCode: Int?,
        contentRange: String?,
        bodyBytes: Int64,
        range: ChunkRange
    ) -> RangeResponseVerdict {
        guard statusCode == 206,
              let bounds = contentRangeBounds(contentRange),
              bounds.start == range.start,
              bounds.end <= range.end else {
            return .unsupported
        }
        let rangeLength = range.end - range.start + 1
        guard bounds.end == range.end, bodyBytes == rangeLength else {
            return .lengthMismatch(receivedBytes: max(0, bodyBytes))
        }
        return .complete
    }

    /// Partition `[0, total)` into uniform `chunkSize` ranges, except the final
    /// `tailWorkerCount x chunkSize` bytes, which are emitted as quarter-size ranges.
    /// The shrinking tail bounds the cost of the last-range straggler: with uniform
    /// ranges the file's completion waits on one connection finishing a full chunk at
    /// whatever rate the CDN shapes that single connection to; quarter-size tail ranges
    /// cut that worst case by 4x while adding only ~3 x tailWorkerCount extra requests.
    static func chunkRanges(
        total: Int64,
        chunkSize: Int64,
        tailWorkerCount: Int
    ) -> [ChunkRange] {
        guard total > 0, chunkSize > 0 else { return [] }
        let tailChunkSize = max(1, chunkSize / 4)
        let tailWindow = min(total, Int64(max(0, tailWorkerCount)) * chunkSize)
        let bodyTotal = total - tailWindow

        var ranges: [ChunkRange] = []
        var start: Int64 = 0
        while start < bodyTotal {
            let end = min(start + chunkSize - 1, bodyTotal - 1)
            ranges.append(ChunkRange(start: start, end: end))
            start = end + 1
        }
        start = bodyTotal
        while start < total {
            let end = min(start + tailChunkSize - 1, total - 1)
            ranges.append(ChunkRange(start: start, end: end))
            start = end + 1
        }
        return ranges
    }

    /// Sort and merge inclusive ranges into a minimal non-overlapping set (adjacent
    /// ranges coalesce). Invalid ranges (end < start) are dropped.
    static func mergedChunkRanges(_ ranges: [ChunkRange]) -> [ChunkRange] {
        let sorted = ranges.filter { $0.start <= $0.end }.sorted { $0.start < $1.start }
        var merged: [ChunkRange] = []
        for range in sorted {
            if let last = merged.last, range.start <= last.end + 1 {
                if range.end > last.end {
                    merged[merged.count - 1] = ChunkRange(start: last.start, end: range.end)
                }
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    /// Whether `range` is fully covered by the merged completed set. Coverage-based
    /// (not exact-match) so a chunk-size configuration change across launches degrades
    /// to re-fetching partially covered ranges instead of corrupting resume state.
    static func chunkRangeCovered(_ range: ChunkRange, by merged: [ChunkRange]) -> Bool {
        merged.contains { $0.start <= range.start && range.end <= $0.end }
    }

    static func chunkSidecarURL(forPartial partialURL: URL) -> URL {
        partialURL.appendingPathExtension("ranges")
    }

    /// Load the completed-range record for a partial. Returns the merged ranges only
    /// when the sidecar is structurally valid and matches `expectedSize`; anything
    /// else returns nil so the caller restarts the file cleanly (fail closed).
    static func loadChunkSidecar(at url: URL, expectedSize: Int64) -> [ChunkRange]? {
        guard let data = try? Data(contentsOf: url),
              let sidecar = try? JSONDecoder().decode(ChunkCompletionSidecar.self, from: data),
              sidecar.schemaVersion == ChunkCompletionSidecar.currentSchemaVersion,
              sidecar.expectedSize == expectedSize,
              sidecar.ranges.allSatisfy({ pair in
                  pair.count == 2 && pair[0] >= 0 && pair[0] <= pair[1] && pair[1] < expectedSize
              }) else {
            return nil
        }
        return mergedChunkRanges(sidecar.ranges.map { ChunkRange(start: $0[0], end: $0[1]) })
    }

    /// Best-effort atomic write: a lost sidecar only costs a re-fetch after the next
    /// crash, and the atomic write keeps a torn file from ever validating.
    static func writeChunkSidecar(at url: URL, expectedSize: Int64, ranges: [ChunkRange]) {
        let sidecar = ChunkCompletionSidecar(
            schemaVersion: ChunkCompletionSidecar.currentSchemaVersion,
            expectedSize: expectedSize,
            ranges: ranges.map { [$0.start, $0.end] }
        )
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// The inclusive byte bounds of a `bytes start-end/total` Content-Range value, or nil
    /// when the header is missing, malformed, or names an inverted range.
    static func contentRangeBounds(_ value: String?) -> (start: Int64, end: Int64)? {
        guard let value,
              value.range(
                of: #"^bytes\s+([0-9]+)-([0-9]+)/(?:[0-9]+|\*)$"#,
                options: [.regularExpression, .caseInsensitive]
              ) != nil,
              let rangePart = value.split(whereSeparator: { $0.isWhitespace }).last?
                .split(separator: "/").first else { return nil }
        let bounds = rangePart.split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              start <= end else { return nil }
        return (start, end)
    }

    static func contentRange(_ value: String?, startsAt expectedStart: Int64) -> Bool {
        contentRangeBounds(value)?.start == expectedStart
    }

    static func contentRange(_ value: String?, matchesStart expectedStart: Int64, end expectedEnd: Int64) -> Bool {
        guard let bounds = contentRangeBounds(value) else { return false }
        return bounds.start == expectedStart && bounds.end == expectedEnd
    }

    /// Checked-Sendable cancellation flag bridging `withTaskCancellationHandler`'s
    /// `onCancel` closure into the unstructured registration `Task` (RF-69).
    private final class TaskCancellationLatch: Sendable {
        private let flag = Mutex(false)

        var isCancelled: Bool {
            flag.withLock { $0 }
        }

        func markCancelled() {
            flag.withLock { $0 = true }
        }
    }

    @concurrent private func downloadTemporaryFile(
        from url: URL,
        existingBytes: Int64,
        resumeDataURL: URL,
        fileIndex: Int,
        initialSubmissionSlot: BackgroundSubmissionSlot? = nil
    ) async throws -> DownloadedTemporaryFile {
        if Task.isCancelled {
            throw DownloadError.cancelled
        }
        if await state.cancellationRequested() {
            throw DownloadError.cancelled
        }

        if let adoptedTask = await state.takeAdoptedTask(for: url) {
            let cancelLatch = TaskCancellationLatch()
            return try await withTaskCancellationHandler { @concurrent in
                try await withCheckedThrowingContinuation { continuation in
                    Task { @concurrent in
                        let receivedBytes = max(existingBytes, adoptedTask.countOfBytesReceived)
                        let shouldResume = unsafe await state.register(
                            taskKey: self.taskKey(for: adoptedTask, in: self.session),
                            task: adoptedTask,
                            destination: url,
                            continuation: continuation,
                            resumeDataURL: resumeDataURL,
                            fileIndex: fileIndex,
                            existingBytes: receivedBytes,
                            taskCancelled: cancelLatch.isCancelled
                        )
                        if shouldResume {
                            if cancelLatch.isCancelled {
                                adoptedTask.cancel()
                            } else if adoptedTask.state == .suspended {
                                adoptedTask.resume()
                            }
                            await self.finishBackgroundSubmissionSlot(
                                initialSubmissionSlot,
                                submittedLiveTask: true
                            )
                        }
                    }
                }
            } onCancel: {
                cancelLatch.markCancelled()
                adoptedTask.cancel()
            }
        }

        if fileManager.fileExists(atPath: resumeDataURL.path),
           let resumeData = try? Data(contentsOf: resumeDataURL) {
            let resumedTask = unsafe session.downloadTask(withResumeData: resumeData)
            if let artifactURLPolicy,
               let resumeURL = resumedTask.currentRequest?.url ?? resumedTask.originalRequest?.url,
               !artifactURLPolicy.allowsTransferURL(resumeURL) {
                // SEC-08: resume data names the URL it continues from; one outside
                // the allowlist is discarded and the file restarts from its catalog URL.
                // A task whose request is not populated yet is let through: the URL
                // its bytes finally come from is still checked at completion.
                resumedTask.cancel()
                try? fileManager.removeItem(at: resumeDataURL)
            } else {
                do {
                    let task = resumedTask
                    let cancelLatch = TaskCancellationLatch()
                    return try await withTaskCancellationHandler { @concurrent in
                        try await withCheckedThrowingContinuation { continuation in
                            Task { @concurrent in
                                task.taskDescription = await state.expectedIdentity(for: url)?.encodedTaskDescription
                                let shouldResume = unsafe await state.register(
                                    taskKey: self.taskKey(for: task, in: self.session),
                                    task: task,
                                    destination: url,
                                    continuation: continuation,
                                    resumeDataURL: resumeDataURL,
                                    fileIndex: fileIndex,
                                    existingBytes: existingBytes,
                                    taskCancelled: cancelLatch.isCancelled
                                )
                                if shouldResume {
                                    if cancelLatch.isCancelled {
                                        task.cancel()
                                    } else if task.state == .suspended {
                                        task.resume()
                                    }
                                    await self.finishBackgroundSubmissionSlot(
                                        initialSubmissionSlot,
                                        submittedLiveTask: true
                                    )
                                }
                            }
                        }
                    } onCancel: {
                        cancelLatch.markCancelled()
                        task.cancel()
                    }
                } catch {
                    if Task.isCancelled || ModelDownloadRetryPolicy.isCancellation(error) {
                        throw DownloadError.cancelled
                    }
                    if await state.cancellationRequested() {
                        throw DownloadError.cancelled
                    }
                    try? fileManager.removeItem(at: resumeDataURL)
                }
            }
        }

        if Task.isCancelled {
            throw DownloadError.cancelled
        }
        if await state.cancellationRequested() {
            throw DownloadError.cancelled
        }
        let request = Self.downloadRequest(
            for: url,
            existingBytes: existingBytes,
            allowsCellularAccess: engineConfiguration.cellularAccess?()
        )
        let task = unsafe session.downloadTask(with: request)
        let cancelLatch = TaskCancellationLatch()
        return try await withTaskCancellationHandler { @concurrent in
            try await withCheckedThrowingContinuation { continuation in
                Task { @concurrent in
                    task.taskDescription = await state.expectedIdentity(for: url)?.encodedTaskDescription
                    let shouldResume = unsafe await state.register(
                        taskKey: self.taskKey(for: task, in: self.session),
                        task: task,
                        destination: url,
                        continuation: continuation,
                        resumeDataURL: resumeDataURL,
                        fileIndex: fileIndex,
                        existingBytes: existingBytes,
                        taskCancelled: cancelLatch.isCancelled
                    )
                    if shouldResume {
                        if cancelLatch.isCancelled {
                            task.cancel()
                        } else if task.state == .suspended {
                            task.resume()
                        }
                        await self.finishBackgroundSubmissionSlot(
                            initialSubmissionSlot,
                            submittedLiveTask: true
                        )
                    }
                }
            }
        } onCancel: {
            cancelLatch.markCancelled()
            task.cancel()
        }
    }

    private func applyDownloadedTemporaryFile(
        _ downloaded: DownloadedTemporaryFile,
        partialURL: URL,
        existingBytes: Int64
    ) throws {
        defer { try? fileManager.removeItem(at: downloaded.url) }

        if existingBytes > 0, downloaded.statusCode == 206 {
            let writeHandle = try FileHandle(forWritingTo: partialURL)
            defer { try? writeHandle.close() }
            try FileStreamIO.append(contentsOf: downloaded.url, to: writeHandle)
            // A failed flush means the appended bytes are not known to be on
            // disk: a terminal I/O error (not a network error, so not retried),
            // never silently discarded.
            try writeHandle.synchronize()
            return
        }

        if fileManager.fileExists(atPath: partialURL.path) {
            try fileManager.removeItem(at: partialURL)
        }
        try fileManager.moveItem(at: downloaded.url, to: partialURL)
    }

    private func publishDownloadedFile(_ fileURL: URL, to destination: URL) throws {
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(
                destination,
                withItemAt: fileURL,
                backupItemName: nil,
                options: []
            )
        } else {
            try fileManager.moveItem(at: fileURL, to: destination)
        }
    }

    @concurrent private func recordVerifiedReceipt(
        relativePath: String,
        artifactVersion: String,
        expectedSize: Int64,
        expectedSHA256: String?,
        fileURL: URL
    ) async throws {
        let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let modificationDate = attributes[.modificationDate] as? Date ?? .distantPast
        let fileIdentifier = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        let receipt = VerifiedArtifactReceipt(
            relativePath: relativePath,
            artifactVersion: artifactVersion,
            expectedSize: expectedSize,
            expectedSHA256: Self.normalizedSHA256(expectedSHA256),
            fileSize: fileSize,
            modificationTimeNanoseconds: Int64(modificationDate.timeIntervalSince1970 * 1_000_000_000),
            fileIdentifier: fileIdentifier,
            verificationProcessGeneration: verificationProcessGeneration
        )
        let operation = await state.recordVerifiedReceipt(receipt)
        await verifiedArtifactHandler?.handler(receipt, operation)
    }

    @concurrent private func verifyDownloadedFilesUsingReceipts(
        _ files: [RepoFile],
        artifactVersion: String,
        in root: URL
    ) async throws {
        let receipts = await state.verifiedReceipts()
        for file in files {
            let relativePath = try Self.validatedRelativeRepoPath(file.path)
            let destination = try Self.validatedDestinationURL(for: relativePath, in: root)
            let attributes = try fileManager.attributesOfItem(atPath: destination.path)
            let currentSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let currentModificationDate = attributes[.modificationDate] as? Date ?? .distantPast
            let currentModificationNanoseconds = Int64(
                currentModificationDate.timeIntervalSince1970 * 1_000_000_000
            )
            let currentFileIdentifier = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
            guard let receipt = receipts[relativePath],
                  receipt.matches(
                    relativePath: relativePath,
                    artifactVersion: artifactVersion,
                    expectedSize: file.size,
                    expectedSHA256: Self.normalizedSHA256(file.sha256),
                    fileSize: currentSize,
                    modificationTimeNanoseconds: currentModificationNanoseconds,
                    fileIdentifier: currentFileIdentifier,
                    processGeneration: verificationProcessGeneration
                  ) else {
                throw DownloadError.integrityCheckFailed(
                    path: relativePath,
                    reason: "missing or changed same-process verification receipt"
                )
            }
        }
    }

    func installStagedRepository(
        filesRoot: URL,
        targetDir: URL,
        allowedRelativePaths: Set<String>
    ) throws {
        let installParent = targetDir.deletingLastPathComponent()
        try fileManager.createDirectory(at: installParent, withIntermediateDirectories: true)

        // Named so the component store's startup reclamation sweeps it if the process dies
        // between staging materialization and the final swap below.
        let installingURL = installParent.appendingPathComponent(
            SharedModelComponentStore.workingDirectoryName(
                .plainInstall,
                forModelFolder: targetDir.lastPathComponent
            ),
            isDirectory: true
        )
        if fileManager.fileExists(atPath: installingURL.path) {
            try fileManager.removeItem(at: installingURL)
        }
        try fileManager.createDirectory(at: installingURL, withIntermediateDirectories: true)

        do {
            // E-03: materialize only the exact verified artifact paths (plus the
            // integrity manifest written into `filesRoot`) so stray staged files
            // can never enter the installed model directory.
            for relativePath in allowedRelativePaths.sorted() {
                // Reject any symlink component along `relativePath` (both intermediate
                // directories and leaf) BEFORE `validatedDestinationURL` resolves symlinks,
                // matching `SharedModelComponentStore.isRegularFileWithoutSymlink`.
                var walked = filesRoot
                for component in relativePath.split(separator: "/") where !component.isEmpty {
                    walked = walked.appendingPathComponent(String(component), isDirectory: false)
                    if let walkedValues = try? walked.resourceValues(forKeys: [.isSymbolicLinkKey]),
                       walkedValues.isSymbolicLink == true {
                        throw DownloadError.integrityCheckFailed(
                            path: relativePath,
                            reason: "staged file is a symbolic link"
                        )
                    }
                }
                let unresolvedSource = filesRoot.appendingPathComponent(relativePath, isDirectory: false)
                let source: URL
                let destination: URL
                if relativePath == ModelAssetIntegrityManifest.filename {
                    source = unresolvedSource
                    destination = installingURL.appendingPathComponent(relativePath, isDirectory: false)
                } else {
                    source = try Self.validatedDestinationURL(for: relativePath, in: filesRoot)
                    destination = try Self.validatedDestinationURL(for: relativePath, in: installingURL)
                }
                guard fileManager.fileExists(atPath: source.path) else {
                    throw DownloadError.integrityCheckFailed(
                        path: relativePath,
                        reason: "missing verified staged file during installation"
                    )
                }
                let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw DownloadError.integrityCheckFailed(
                        path: relativePath,
                        reason: "staged file is not a regular file"
                    )
                }
                try fileManager.createDirectory(
                    at: destination.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                do {
                    try fileManager.linkItem(at: source, to: destination)
                } catch {
                    try fileManager.moveItem(at: source, to: destination)
                }
            }

            if fileManager.fileExists(atPath: targetDir.path) {
                _ = try fileManager.replaceItemAt(
                    targetDir,
                    withItemAt: installingURL,
                    backupItemName: nil,
                    options: []
                )
            } else {
                try fileManager.moveItem(at: installingURL, to: targetDir)
            }
        } catch {
            // A failed exchange must not leave a hidden copy of the model behind.
            try? fileManager.removeItem(at: installingURL)
            throw error
        }
    }

    private func persistInstalledIntegrityManifest(
        repo: String,
        revision: String,
        targetDir: URL,
        files: [RepoFile],
        filesRoot: URL,
        sharedComponentManifest: SharedComponentInstalledModelManifest?
    ) throws {
        let manifest = ModelAssetIntegrityManifest(
            repo: repo,
            revision: revision,
            targetFolder: targetDir.lastPathComponent,
            createdAtUTC: ISO8601DateFormatter().string(from: Date()),
            files: files.map {
                ModelAssetIntegrityManifest.FileEntry(
                    path: $0.path,
                    size: $0.size,
                    sha256: $0.sha256
                )
            },
            sharedComponentContentIdentity: sharedComponentManifest?.contentIdentity,
            sharedComponentCompatibilityIdentity: sharedComponentManifest?.compatibilityIdentity
        )
        let data = try JSONEncoder().encode(manifest)
        try data.write(
            to: filesRoot.appendingPathComponent(ModelAssetIntegrityManifest.filename, isDirectory: false),
            options: .atomic
        )
    }

    private static func validateStagedRepository(
        at root: URL,
        repo: String,
        revision: String,
        targetFolder: String,
        files: [RepoFile],
        sharedComponentManifest: SharedComponentInstalledModelManifest
    ) throws {
        let manifestURL = root.appendingPathComponent(ModelAssetIntegrityManifest.filename)
        let manifest = try JSONDecoder().decode(
            ModelAssetIntegrityManifest.self,
            from: Data(contentsOf: manifestURL)
        )
        guard manifest.schemaVersion == ModelAssetIntegrityManifest.currentSchemaVersion,
              manifest.repo == repo,
              manifest.revision == revision,
              manifest.targetFolder == targetFolder,
              manifest.sharedComponentContentIdentity == sharedComponentManifest.contentIdentity,
              manifest.sharedComponentCompatibilityIdentity == sharedComponentManifest.compatibilityIdentity else {
            throw DownloadError.integrityCheckFailed(
                path: ModelAssetIntegrityManifest.filename,
                reason: "installed manifest identity mismatch"
            )
        }
        let expectedEntries = Dictionary(uniqueKeysWithValues: files.map {
            ($0.path, ($0.size, normalizedSHA256($0.sha256)))
        })
        let manifestEntries = Dictionary(uniqueKeysWithValues: manifest.files.map {
            ($0.path, ($0.size, normalizedSHA256($0.sha256)))
        })
        guard expectedEntries.count == files.count,
              manifestEntries.count == expectedEntries.count,
              expectedEntries.allSatisfy({ path, expected in
                  guard let actual = manifestEntries[path] else { return false }
                  return actual.0 == expected.0 && actual.1 == expected.1
              }) else {
            throw DownloadError.integrityCheckFailed(
                path: ModelAssetIntegrityManifest.filename,
                reason: "installed file identity mismatch"
            )
        }
        for file in files {
            let url = try validatedDestinationURL(for: file.path, in: root)
            let values = try url.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
            )
            guard values.isRegularFile == true,
                  values.isSymbolicLink != true,
                  Int64(values.fileSize ?? -1) == file.size else {
                throw DownloadError.integrityCheckFailed(
                    path: file.path,
                    reason: "installed file is missing, linked by pathname, or has the wrong size"
                )
            }
        }
    }

    private func fileIsValid(at url: URL, expectedSize: Int64, sha256: String?) -> Bool {
        do {
            try Self.validateDownloadedFile(at: url, expectedSize: expectedSize, sha256: sha256)
            return true
        } catch {
            return false
        }
    }

    /// A delivery plan reuses verified store blobs instead of downloading them, decided when the
    /// plan is made. Automatic reclamation (every engine start, every other model's delete)
    /// removes an unreferenced blob that has a single link, so without a hold the install would
    /// find the blob gone and fail after the whole transfer. Each reused shared-component file is
    /// therefore hard-linked from the store into this download's staging tree first: the second
    /// link keeps the blob until the install consumes it or the staging is discarded, across
    /// relaunches too, since staging persists. A blob that vanished after planning is downloaded
    /// instead. Returns the files to download.
    static func pinReusedSharedComponents(
        downloadFiles: [RepoFile],
        installedFiles: [RepoFile],
        plan: SharedComponentMigrationPlan,
        store: SharedModelComponentStore,
        filesRoot: URL
    ) throws -> [RepoFile] {
        let downloadPaths = Set(downloadFiles.map(\.path))
        var effective = downloadFiles
        for component in plan.manifest.contentIdentity.files
            where !downloadPaths.contains(component.relativePath) {
            let relativePath = try validatedRelativeRepoPath(component.relativePath)
            let destination = try validatedDestinationURL(for: relativePath, in: filesRoot)
            if store.pinStoredComponent(component, at: destination) {
                continue
            }
            guard let file = installedFiles.first(where: { $0.path == component.relativePath }) else {
                throw DownloadError.apiError("Shared component installation plan does not match the artifact")
            }
            effective.append(file)
        }
        return effective
    }

    static func stagingRoot(forTargetDirectory targetDir: URL) -> URL {
        targetDir
            .deletingLastPathComponent()
            .appendingPathComponent(".qwenvoice-downloads", isDirectory: true)
            .appendingPathComponent(targetDir.lastPathComponent, isDirectory: true)
    }

    /// Remove the staging tree (partials, resume data, staged files) for a target
    /// directory. Call when a model is permanently deleted so failed/partial downloads
    /// don't orphan multi-GB under `.qwenvoice-downloads/`. Best-effort.
    public static func discardStaging(forTargetDirectory targetDir: URL) {
        try? FileManager.default.removeItem(at: stagingRoot(forTargetDirectory: targetDir))
    }

    /// Mark `url` excluded from Time Machine/backup (best-effort). Inlined here so the
    /// downloader has no app-target dependency and can live in the shared QwenVoiceCore
    /// module (used by the macOS app, the iOS app, and the `vocello` CLI alike).
    private static func markExcludedFromBackup(_ url: URL) {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableURL = url
        try? mutableURL.setResourceValues(values)
    }

    private static func partialURL(for relativePath: String, in root: URL) throws -> URL {
        try validatedDestinationURL(for: relativePath, in: root)
            .appendingPathExtension("partial")
    }

    private static func resumeDataURL(for relativePath: String, in root: URL) -> URL {
        let safeName = relativePath
            .replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: ":", with: "_")
        return root.appendingPathComponent("\(safeName).resume")
    }

    /// The leading bytes of a single-stream partial that a Range request may
    /// resume from. A partial already at or past the expected size has nothing
    /// left to fetch: it is only here because it failed validation, and a Range
    /// from its end can only answer HTTP 416 on every retry, so it restarts clean.
    static func resumableBytes(partialSize: Int64, expectedSize: Int64) -> Int64 {
        guard partialSize > 0 else { return 0 }
        if expectedSize > 0, partialSize >= expectedSize { return 0 }
        return partialSize
    }

    private static func fileSizeIfPresent(at url: URL) -> Int64 {
        (try? authoritativeFileSize(at: url)) ?? 0
    }

    static func authoritativeFileSize(at url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? NSNumber else {
            throw DownloadError.integrityCheckFailed(
                path: url.path,
                reason: "file size metadata was unavailable"
            )
        }
        return size.int64Value
    }

    // MARK: - URLSessionDownloadDelegate

    /// Background sessions only: the system calls this when the session has finished delivering
    /// all enqueued events (e.g. after it relaunched the app to complete a background download).
    /// Forward the session's identifier so iOS can flush its app-delegate completion handler.
    /// Foreground sessions (macOS/CLI) never trigger this, so they're unaffected.
    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        if engineConfiguration.defersBackgroundEventCompletionToCaller {
            backgroundSessionCompletionHandler?(identifier)
            return
        }
        Task { @concurrent () async in
            if await state.markBackgroundEventsFinished() {
                backgroundSessionCompletionHandler?(identifier)
            }
        }
    }

    public func urlSession(
        _ session: URLSession,
        taskIsWaitingForConnectivity task: URLSessionTask
    ) {
        let taskID = taskKey(for: task, in: session)
        Task { @concurrent in await state.setWaitingForConnectivity(true, taskID: taskID) }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let artifactURLPolicy else {
            completionHandler(request)
            return
        }
        let sourceURL = response.url ?? task.currentRequest?.url ?? task.originalRequest?.url
        guard let destinationURL = request.url,
              artifactURLPolicy.allowsRedirect(from: sourceURL, to: destinationURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let taskID = taskKey(for: downloadTask, in: session)
        if let ceiling = transferCeiling(for: downloadTask, taskID: taskID),
           ModelDownloadTaskIdentity.exceedsTransferCeiling(
               ceiling,
               totalBytesWritten: totalBytesWritten,
               totalBytesExpectedToWrite: totalBytesExpectedToWrite
           ) {
            // SEC-16: stop a transfer that outgrows its catalog size before it can
            // fill the disk; its terminal callback fails typed, never as a cancel.
            let firstBreach = oversizedTasksBox.withLock { $0.insert(taskID).inserted }
            if firstBreach { downloadTask.cancel() }
            return
        }
        let shouldForward = delegateProgressGate.withLock { gate in
            gate.shouldForward(
                taskID: taskID,
                totalBytesWritten: totalBytesWritten,
                totalBytesExpected: totalBytesExpectedToWrite,
                uptime: progressClock.now()
            )
        }
        guard shouldForward else { return }
        Task(priority: .utility) { @concurrent in
            await state.setWaitingForConnectivity(false, taskID: taskID)
            await state.reportProgress(taskID: taskID, totalBytesWritten: totalBytesWritten)
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let taskID = taskKey(for: downloadTask, in: session)
        lifecycleEventHandler?.handler(.init(
            event: "chunk-landed",
            taskID: taskID,
            identity: ModelDownloadTaskIdentity.decode(taskDescription: downloadTask.taskDescription),
            transferredBytes: downloadTask.countOfBytesReceived
        ))

        let response = downloadTask.response as? HTTPURLResponse
        let statusCode = response?.statusCode
        let retryAfterSeconds = Self.retryAfterSeconds(from: response)
        let contentRange = response?.value(forHTTPHeaderField: "Content-Range")
        if oversizedTasksBox.withLock({ $0.contains(taskID) }) {
            let rangeIgnored = Self.isIgnoredRange(downloadTask)
            terminalEventSequencer.stage(taskID: taskID) { @concurrent [state] in
                let path = await state.destinationPath(taskID: taskID)
                await state.resumeFailure(
                    taskID: taskID,
                    error: HuggingFaceDownloader.oversizedTransferError(path: path, rangeIgnored: rangeIgnored)
                )
            }
            return
        }
        // SEC-08: a background session follows redirects without asking
        // `willPerformHTTPRedirection`, so the host allowlist is enforced on the
        // URL the bytes finally came from.
        if let artifactURLPolicy,
           !artifactURLPolicy.allowsTransferURL(response?.url ?? downloadTask.currentRequest?.url) {
            terminalEventSequencer.stage(taskID: taskID) { @concurrent [state] in
                let path = await state.destinationPath(taskID: taskID)
                await state.resumeFailure(
                    taskID: taskID,
                    error: DownloadError.apiError("Rejected an untrusted artifact redirect for \(path)")
                )
            }
            return
        }
        if let statusCode, ![200, 206].contains(statusCode) {
            terminalEventSequencer.stage(taskID: taskID) { @concurrent [state] in
                let path = await state.destinationPath(taskID: taskID)
                await state.resumeFailure(
                    taskID: taskID,
                    error: DownloadError.httpError(
                        statusCode: statusCode,
                        path: path,
                        retryAfterSeconds: retryAfterSeconds
                    )
                )
            }
            return
        }

        let safeTmp = durableTemporaryDirectory
            .appendingPathComponent("task-\(taskID)-\(UUID().uuidString)")

        do {
            try fileManager.createDirectory(at: durableTemporaryDirectory, withIntermediateDirectories: true)
            try fileManager.moveItem(at: location, to: safeTmp)
            let finalBytes = downloadTask.countOfBytesReceived
            terminalEventSequencer.stage(taskID: taskID) { @concurrent [state] in
                await state.setWaitingForConnectivity(false, taskID: taskID)
                await state.reportProgress(taskID: taskID, totalBytesWritten: finalBytes)
                await state.stageSuccess(
                    taskID: taskID,
                    identity: ModelDownloadTaskIdentity.decode(taskDescription: downloadTask.taskDescription),
                    temporaryFile: DownloadedTemporaryFile(
                        url: safeTmp,
                        statusCode: statusCode,
                        retryAfterSeconds: retryAfterSeconds,
                        contentRange: contentRange
                    )
                )
            }
        } catch {
            terminalEventSequencer.stage(taskID: taskID) { @concurrent [state] in
                await state.resumeFailure(taskID: taskID, error: error)
            }
        }
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let transferMetricsHandler else { return }
        let transactions = metrics.transactionMetrics
        let last = transactions.last
        let identity = ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription)
        // Chunk tasks carry no task-description identity; attribute their bytes to
        // their file via the chunk-path map so wireBytes accounting stays exact.
        let chunkPath = chunkTaskPathsBox.withLock { $0[taskKey(for: task, in: session)] }
        transferMetricsHandler.handler(
            TransferMetrics(
                relativePath: identity?.relativePath ?? chunkPath,
                protocolName: last?.networkProtocolName,
                redirectCount: metrics.redirectCount,
                reusedConnection: transactions.contains(where: { $0.isReusedConnection }),
                cellular: transactions.contains(where: { $0.isCellular }),
                constrained: transactions.contains(where: { $0.isConstrained }),
                expensive: transactions.contains(where: { $0.isExpensive }),
                transferredBytes: task.countOfBytesReceived,
                durationSeconds: metrics.taskInterval.duration
            )
        )
    }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        let taskID = taskKey(for: task, in: session)
        lifecycleEventHandler?.handler(.init(
            event: error == nil ? "task-completed" : "task-failed",
            taskID: taskID,
            identity: ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription),
            transferredBytes: task.countOfBytesReceived
        ))
        delegateProgressGate.withLock { gate in
            gate.finish(taskID: taskID)
        }
        _ = chunkTaskPathsBox.withLock { $0.removeValue(forKey: taskID) }
        _ = transferCeilingsBox.withLock { $0.removeValue(forKey: taskID) }
        let wasOversized = oversizedTasksBox.withLock { $0.remove(taskID) != nil }
        let rangeIgnored = wasOversized && Self.isIgnoredRange(task)
        terminalEventSequencer.complete(taskID: taskID) { @concurrent [state] in
            await state.setWaitingForConnectivity(false, taskID: taskID)
            guard let error else {
                // An oversized task that still finished already staged its failure.
                await state.completeStagedSuccess(taskID: taskID)
                return
            }
            let path = await state.destinationPath(taskID: taskID)
            if wasOversized {
                await state.resumeFailure(
                    taskID: taskID,
                    error: HuggingFaceDownloader.oversizedTransferError(path: path, rangeIgnored: rangeIgnored)
                )
            } else if (error as NSError).code == NSURLErrorCancelled {
                await state.resumeFailure(taskID: taskID, error: DownloadError.cancelled)
            } else {
                await state.resumeFailure(
                    taskID: taskID,
                    error: DownloadError.fileDownloadFailed(path: path, underlying: error)
                )
            }
        }
    }

    /// The task's byte ceiling from its production identity, decoded once per task.
    private func transferCeiling(for task: URLSessionTask, taskID: Int) -> Int64? {
        transferCeilingsBox.withLock { ceilings in
            if let known = ceilings[taskID] { return known }
            let ceiling = ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription)?
                .transferByteCeiling
            ceilings[taskID] = ceiling
            return ceiling
        }
    }

    /// A chunk task answered with the whole file (HTTP 200): the server ignored the
    /// range, which the file-level retry handles by streaming the file once.
    private static func isIgnoredRange(_ task: URLSessionTask) -> Bool {
        ModelDownloadTaskIdentity.decode(taskDescription: task.taskDescription)?.rangeStart != nil
            && (task.response as? HTTPURLResponse)?.statusCode == 200
    }

    private static func oversizedTransferError(path: String, rangeIgnored: Bool) -> DownloadError {
        if rangeIgnored {
            return .rangeUnsupported(path: path)
        }
        return .integrityCheckFailed(path: path, reason: "the transfer exceeded the size in the catalog")
    }

    private static func retryAfterSeconds(from response: HTTPURLResponse?) -> Double? {
        guard let value = response?.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return min(max(seconds, 0), 300)
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        guard let date = formatter.date(from: value) else { return nil }
        return min(max(date.timeIntervalSinceNow, 0), 300)
    }
}
