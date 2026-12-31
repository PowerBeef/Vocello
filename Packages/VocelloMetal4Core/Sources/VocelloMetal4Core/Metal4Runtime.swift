import Darwin
import Dispatch
import Foundation
import Metal
import os

/// Diagnostic data only. Synthesis owns one observer and all clocks share
/// the request's uptime origin. Neither a late callback nor an incomplete row
/// can attribute work to the next request. No text, labels, addresses or PCM.
public final class Metal4SubmissionProfile: Sendable {
    public enum Phase: String, Codable, Sendable {
        case other, prefill, decode, mimi, redraw
    }

    public enum Boundary: String, Codable, Sendable {
        case loadBegin, tokenizerBegin, tokenizerOpened, tokenizerReused, tokenizerEnd
        case weightsBegin, weightsEnd, residencyEnd, loadEnd
        case resumeBegin, resumeEnd, modeBegin, modeEnd
        case wakeBegin, wakeEnd, promptBegin, promptEnd, tokenizeBegin, tokenizeEnd
        case projectBegin, projectEnd, codecBegin, codecEnd, primeBegin, primeEnd, prefillBegin, firstCode

        var recordsFaults: Bool {
            switch self {
            case .loadBegin, .loadEnd, .modeBegin, .modeEnd, .wakeBegin, .wakeEnd, .promptBegin, .promptEnd,
                 .primeBegin, .primeEnd, .prefillBegin, .firstCode:
                true
            default:
                false
            }
        }
    }

    /// Task-wide counters. A page fault need not result in a page-in.
    /// Other threads also contribute, so deltas cannot be attributed to a file.
    public struct Faults: Hashable, Codable, Sendable {
        public let faults: Int32
        public let pageins: Int32
        public let copyOnWrite: Int32

        static func snapshot() -> Self? {
            var info = task_events_info_data_t()
            let required = mach_msg_type_number_t(
                MemoryLayout<task_events_info_data_t>.stride / MemoryLayout<natural_t>.stride
            )
            var count = required
            let status = withUnsafeMutablePointer(to: &info) { data in
                unsafe data.withMemoryRebound(to: integer_t.self, capacity: Int(required)) { fields in
                    unsafe task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), fields, &count)
                }
            }
            guard status == KERN_SUCCESS, count == required else { return nil }
            return Self(faults: info.faults, pageins: info.pageins, copyOnWrite: info.cow_faults)
        }
    }

    public struct Startup: Hashable, Codable, Sendable {
        public let stage: Boundary
        public let offsetMS: Double
        public let process: Faults?
    }

    public struct Submission: Hashable, Codable, Sendable {
        public let phase: Phase
        public let encodeStartMS: Double
        public let commitMS: Double
        public fileprivate(set) var gpuStartMS: Double?
        public fileprivate(set) var gpuEndMS: Double?
        public fileprivate(set) var waitStartMS: Double?
        public fileprivate(set) var waitEndMS: Double?
        public fileprivate(set) var frame: Frame?
    }

    /// Four precise in-encoder timestamps. The predictor includes the sum
    /// of next-frame codec embeddings. These are subdivisions of one commit.
    public struct Frame: Hashable, Codable, Sendable {
        public let talkerMS: Double
        public let sampleMS: Double
        public let predictorMS: Double
    }

    public struct Report: Hashable, Codable, Sendable {
        public fileprivate(set) var startup: [Startup]?
        public fileprivate(set) var compilation: Compilation?
        public fileprivate(set) var submissions: [Submission] = []
        public fileprivate(set) var attempted = 0
        public fileprivate(set) var feedbackErrors = 0
        public fileprivate(set) var extraWaitMS = 0.0
        public fileprivate(set) var timed = 0
        public fileprivate(set) var framesSelected = 0
        public fileprivate(set) var framesTimed = 0
        public let requestedTimestampHeap: Bool
    }

    public struct Compilation: Hashable, Codable, Sendable {
        public fileprivate(set) var hits = 0
        public fileprivate(set) var created = 0
        public fileprivate(set) var elapsedMS = 0.0
        public fileprivate(set) var longestMS = 0.0
    }

    fileprivate func recordPipeline(start: TimeInterval?) {
        let elapsed = start.map { (Self.now() - $0) * 1_000 }
        report.withLock { summary in
            var counts = summary.compilation ?? Compilation()
            if let elapsed {
                counts.created += 1
                counts.elapsedMS += elapsed
                counts.longestMS = max(counts.longestMS, elapsed)
            } else {
                counts.hits += 1
            }
            summary.compilation = counts
        }
    }

    private let origin: TimeInterval
    private let report: OSAllocatedUnfairLock<Report>
    fileprivate let limit: Int
    private let claimed = OSAllocatedUnfairLock(initialState: false)
    let sampleFrames: Bool

    public init(originUptime: TimeInterval, sampleFrames: Bool, limit: Int = 1024) {
        self.origin = originUptime.isFinite ? originUptime : Self.now()
        self.sampleFrames = sampleFrames
        self.limit = min(1_024, max(1, limit))
        self.report = OSAllocatedUnfairLock(initialState: Report(requestedTimestampHeap: sampleFrames))
    }

    public func snapshot() -> Report { report.withLock { $0 } }

    public func mark(_ stage: Boundary) {
        let offset = (Self.now() - origin) * 1_000
        let counters = stage.recordsFaults ? Faults.snapshot() : nil
        report.withLock { summary in
            if summary.startup == nil { summary.startup = [] }
            guard (summary.startup?.count ?? 0) < 64, summary.startup?.last?.stage != .firstCode else { return }
            summary.startup?.append(Startup(stage: stage, offsetMS: offset, process: counters))
        }
    }

    fileprivate func claim() -> Bool {
        claimed.withLock { used in
            guard !used else { return false }
            used = true
            return true
        }
    }

    static func now() -> TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) * 1e-9
    }

    func begin(phase: Phase, start: TimeInterval, commit: TimeInterval) -> Int? {
        report.withLock { summary in
            summary.attempted += 1
            guard summary.submissions.count < limit else { return nil }
            let index = summary.submissions.count
            summary.submissions.append(Submission(
                phase: phase, encodeStartMS: (start - origin) * 1_000, commitMS: (commit - origin) * 1_000
            ))
            return index
        }
    }

    func complete(_ index: Int, start: TimeInterval, end: TimeInterval, failed: Bool = false) {
        guard !failed, start.isFinite, end.isFinite, start > 0, end > start else {
            report.withLock { $0.feedbackErrors += 1 }
            return
        }
        report.withLock { summary in
            let lower = (start - origin) * 1_000
            guard summary.submissions.indices.contains(index), summary.submissions[index].gpuStartMS == nil,
                  lower >= summary.submissions[index].commitMS else {
                summary.feedbackErrors += 1
                return
            }
            summary.submissions[index].gpuStartMS = lower
            summary.submissions[index].gpuEndMS = (end - origin) * 1_000
            summary.timed += 1
        }
    }

    func waited(_ index: Int, start: TimeInterval, end: TimeInterval) {
        report.withLock { summary in
            guard summary.submissions.indices.contains(index), summary.submissions[index].waitStartMS == nil else {
                summary.extraWaitMS += max(0, end - start) * 1_000
                return
            }
            summary.submissions[index].waitStartMS = (start - origin) * 1_000
            summary.submissions[index].waitEndMS = (end - origin) * 1_000
        }
    }

    func record(_ index: Int, frame: Frame?) {
        report.withLock { summary in
            guard summary.submissions.indices.contains(index) else { return }
            summary.framesSelected += 1
            if let frame {
                summary.submissions[index].frame = frame
                summary.framesTimed += 1
            }
        }
    }
}

/// Only synchronous frame commands use these four slots. Resolve them after
/// both event and feedback, before encoding the next frame. Keep the heap
/// in the submission's retention record on a timeout, like any other input.
final class Metal4FrameTimestamps {
    let heap: any MTL4CounterHeap
    private let frequency: UInt64

    init?(device: any MTLDevice) {
        frequency = device.queryTimestampFrequency()
        guard frequency > 0, device.size(ofCounterHeapEntry: .timestamp) == 8 else { return nil }
        let descriptor = MTL4CounterHeapDescriptor()
        descriptor.type = .timestamp
        descriptor.count = 4
        guard let created = try? device.makeCounterHeap(descriptor: descriptor) else { return nil }
        heap = created
    }

    func stamp(_ encoder: any MTL4ComputeCommandEncoder, _ index: Int) {
        encoder.writeTimestamp(granularity: .precise, counterHeap: heap, index: index)
    }

    func resolve() -> Metal4SubmissionProfile.Frame? {
        guard let data = try? heap.resolveCounterRange(0 ..< 4), data.count == 32 else { return nil }
        // The CPU resolve layout was checked at heap creation. Four
        // unaligned 8-byte reads cover exactly the 32 returned bytes.
        return unsafe data.withUnsafeBytes { bytes in
            let t = (0 ..< 4).map { index in
                unsafe bytes.loadUnaligned(fromByteOffset: index * 8, as: UInt64.self)
            }
            guard t[0] > 0, t[0] < t[1], t[1] < t[2], t[2] < t[3], t[3] != .max else { return nil }
            let ms = 1_000 / Double(frequency)
            return .init(
                talkerMS: Double(t[1] - t[0]) * ms,
                sampleMS: Double(t[2] - t[1]) * ms,
                predictorMS: Double(t[3] - t[2]) * ms
            )
        }
    }
}

/// Single-isolation-domain Metal 4 GPU execution context owning the command queue, command
/// allocator, reusable command buffer, compiler, shader library, pipeline cache, and event
/// synchronization.
///
/// Intentionally non-`Sendable` so callers hold it inside a single Swift 6 `actor` (such as
/// `Metal4AudioSealEngine` or `Metal4TalkerEngine`), giving zero-overhead synchronous kernel
/// encoding inside hot loops with zero `@unchecked Sendable` or `@preconcurrency` escapes.
public final class Metal4Runtime {
    /// Thread-safe, zero-per-submission-allocation tracker synchronizing async
    /// `MTL4CommitFeedbackHandler` callbacks against monotonic submission sequence numbers.
    /// Completion advances only across contiguous callbacks. Per-ticket diagnostics
    /// are bounded. The earliest failed submission permanently retires this queue.
    internal final class CommitFeedbackTracker: Sendable {
        enum WaitOutcome: Equatable, Sendable {
            case completed(error: String?)
            case timedOut
        }

        private struct State: Sendable {
            var completedSeq: UInt64 = 0
            /// Sequences whose async feedback callback arrived ahead of an earlier in-flight
            /// submission; drained contiguously into `completedSeq` (empty on in-order fast path).
            var outOfOrderCompleted: Set<UInt64> = []
            var firstFailure: (sequence: UInt64, tag: String)?
            var faultsBySeq: [UInt64: String] = [:]
            var waiter: DispatchSemaphore?
            // Nonzero until the waiting owner consumes or drains the signal.
            // The callback can clear waiter before the signal has been sent.
            var waiterTargetSeq: UInt64 = 0
        }

        private static let maxRetainedFaultEntries = 64
        private let state = OSAllocatedUnfairLock<State>(initialState: State())
        private let semaphore = DispatchSemaphore(value: 0)

        var status: (completed: UInt64, firstFailure: String?) {
            state.withLock { ($0.completedSeq, $0.firstFailure?.tag) }
        }

        var completedSequence: UInt64 { status.completed }

        func recordFeedback(error: String?) {
            let semToSignal: DispatchSemaphore? = state.withLock { st in
                let nextSeq = max(st.completedSeq, st.outOfOrderCompleted.max() ?? 0) &+ 1
                return Self.recordFeedbackLocked(sequence: nextSeq, error: error, in: &st)
            }
            semToSignal?.signal()
        }

        func recordFeedback(sequence: UInt64, error: String?) {
            let semToSignal: DispatchSemaphore? = state.withLock { st in
                Self.recordFeedbackLocked(sequence: sequence, error: error, in: &st)
            }
            semToSignal?.signal()
        }

        private static func recordFeedbackLocked(
            sequence: UInt64,
            error: String?,
            in st: inout State
        ) -> DispatchSemaphore? {
            if let error {
                if st.firstFailure == nil || sequence < (st.firstFailure?.sequence ?? .max) {
                    st.firstFailure = (sequence, error)
                }
                if st.faultsBySeq.count >= Self.maxRetainedFaultEntries, st.faultsBySeq[sequence] == nil,
                   let oldestKey = st.faultsBySeq.keys.min() {
                    st.faultsBySeq.removeValue(forKey: oldestKey)
                }
                st.faultsBySeq[sequence] = error
            }
            if sequence == st.completedSeq &+ 1 {
                st.completedSeq = sequence
                while st.outOfOrderCompleted.remove(st.completedSeq &+ 1) != nil {
                    st.completedSeq &+= 1
                }
            } else if sequence > st.completedSeq {
                st.outOfOrderCompleted.insert(sequence)
            }
            if let waiter = st.waiter, st.completedSeq >= st.waiterTargetSeq {
                st.waiter = nil
                return waiter
            }
            return nil
        }

        /// Reading a result is idempotent. Runtime waits cover the entire prefix
        /// through the ticket. The diagnostic view isolates individual callbacks.
        /// Only the serial owner may block. Callbacks may arrive on any queue.
        func waitForCompletion(
            target: UInt64, deadline: DispatchTime, includingEarlierFailures: Bool = false
        ) -> WaitOutcome {
            @Sendable func failure(in st: borrowing State) -> String? {
                if let first = st.firstFailure,
                   first.sequence == target || (includingEarlierFailures && first.sequence < target) {
                    return first.tag
                }
                return st.faultsBySeq[target]
            }

            let immediate: (done: Bool, error: String?) = state.withLock { st in
                if st.completedSeq >= target {
                    return (true, failure(in: st))
                }
                precondition(st.waiterTargetSeq == 0, "Only one submission wait may be pending")
                st.waiter = semaphore
                st.waiterTargetSeq = target
                return (false, nil)
            }
            if immediate.done {
                return .completed(error: immediate.error)
            }

            let waitResult = semaphore.wait(timeout: deadline)
            if waitResult == .timedOut {
                let needsDrain: Bool = state.withLock { st in
                    if st.waiter != nil {
                        st.waiter = nil
                        return false
                    }
                    // Callback already popped `waiter` right as we timed out and is
                    // calling `semaphore.signal()` right now; drain that single token
                    // so the reused semaphore returns cleanly to count 0.
                    return true
                }
                if needsDrain {
                    semaphore.wait()
                }
            }

            return state.withLock { st in
                st.waiterTargetSeq = 0
                if st.completedSeq >= target {
                    return .completed(error: failure(in: st))
                }
                return .timedOut
            }
        }
    }

    private struct RetainedInFlightSubmission {
        let targetEvent: UInt64
        let buffers: [any MTLBuffer]
        let residencySet: (any MTLResidencySet)?
        let timingHeap: (any MTL4CounterHeap)?
        let fence: (any MTLFence)?
    }

    /// Submissions that share memory. The GPU runs those of one chain in order, without a
    /// wait on the CPU between them. It may run them beside other work, which must not touch
    /// memory that the chain writes, and the other way around.
    public final class Chain {
        fileprivate let fence: any MTLFence
        fileprivate let queueID: UUID
        public fileprivate(set) var last: SubmissionTicket?

        fileprivate init(_ fence: any MTLFence, queueID: UUID) { (self.fence, self.queueID) = (fence, queueID) }
    }

    private struct SubmissionSlot {
        let allocator: any MTL4CommandAllocator
        let commandBuffer: any MTL4CommandBuffer
        let argumentTable: any MTL4ArgumentTable
        var lastEventValue: UInt64 = 0
    }

    public struct SubmissionTicket: Sendable, Equatable {
        public let eventValue: UInt64
        fileprivate let queueID: UUID
    }

    public enum ShaderLibrarySource: String, Sendable, Equatable {
        case precompiledMetallib
        case runtimeCompiledSources
    }

    /// Synchronous, actor-confined observation. A buffer can be gone by the
    /// next sampler tick, so read the device while its creator still owns it.
    /// These are discrete observations, not a continuous driver high water.
    public enum BufferEvent: Sendable { case entry, created, completed }
    public typealias BufferObserver = @Sendable (BufferEvent, Int) -> Void
    private var bufferObserver: BufferObserver?
    private var timing: Metal4SubmissionProfile?
    func markStartup(_ stage: Metal4SubmissionProfile.Boundary) {
        timing?.mark(stage)
    }
    private var timingBase: UInt64 = 0
    private var frameTimestamps: Metal4FrameTimestamps?

    func sampleFrame(_ step: Int) -> Bool {
        guard let timing, timing.sampleFrames, step < 2 || step.isMultiple(of: 16) else { return false }
        return eventValue >= timingBase && eventValue - timingBase < UInt64(timing.limit)
    }

    func prepareFrameTimestamps() -> Metal4FrameTimestamps? {
        frameTimestamps?.heap.invalidateCounterRange(0 ..< 4)
        return frameTimestamps
    }

    func finishFrameTimestamps(_ ticket: SubmissionTicket, counters: Metal4FrameTimestamps?) {
        guard let index = timingIndex(ticket.eventValue) else { return }
        timing?.record(index, frame: counters?.resolve())
    }

    private func timingIndex(_ event: UInt64) -> Int? {
        guard timing != nil, event > timingBase else { return nil }
        return Int(exactly: event - timingBase - 1)
    }

    public func observingBuffers<Result>(
        _ observer: BufferObserver?, timing profile: Metal4SubmissionProfile? = nil,
        during operation: () throws -> Result
    ) rethrows -> Result {
        guard observer != nil || profile != nil else { return try operation() }
        let previous = bufferObserver
        let oldTiming = timing
        let oldBase = timingBase
        let oldCounters = frameTimestamps
        bufferObserver = observer
        timing = profile?.claim() == true ? profile : nil
        timingBase = eventValue
        frameTimestamps = timing?.sampleFrames == true ? Metal4FrameTimestamps(device: device) : nil
        defer {
            bufferObserver = previous
            timing = oldTiming
            timingBase = oldBase
            frameTimestamps = oldCounters
        }
        observer?(.entry, device.currentAllocatedSize)
        let result = try operation()
        observer?(.completed, device.currentAllocatedSize)
        return result
    }

    func observeCreatedBuffer() {
        bufferObserver?(.created, device.currentAllocatedSize)
    }

    /// Submissions that can be on the GPU at once. A further slot is free to encode the next.
    public private(set) var maxInFlightSubmissions = 2
    public var commandSlotCount: Int { slots.count }

    public let device: any MTLDevice
    public let capabilities: Metal4Capabilities
    public let maxArgumentBuffers: Int
    public let shaderLibrarySource: ShaderLibrarySource

    // Device identity and actual allocation limits always come from Metal.
    // Only the standalone Mac test build can decline the optional fast paths.
    var usesApple10Kernels: Bool {
        #if VOCELLO_METAL4_PACKAGE_TESTS && os(macOS)
        if portableSources { return false }
        #endif
        return capabilities.supportsApple10
    }

    #if VOCELLO_METAL4_PACKAGE_TESTS && os(macOS)
    private var portableSources = false

    convenience init(portableKernelSourcesAt directory: URL) throws {
        try self.init(shaderSourceDirectoryURL: directory)
        guard shaderLibrarySource == .runtimeCompiledSources else {
            throw Metal4Error.invalidInput("Portable kernel tests require standalone source compilation.")
        }
        portableSources = true
    }

    var compiledKernelNamesForTesting: Set<String> { Set(pipelines.keys) }
    #endif

    private let queueID = UUID()
    private let queue: any MTL4CommandQueue
    private var slots: [SubmissionSlot]
    private var nextSlotIndex: Int = 0
    private let compiler: any MTL4Compiler
    private let functionOwners: [String: any MTLLibrary]
    private var compilationObserver: Metal4SubmissionProfile?
    private let sharedEvent: any MTLSharedEvent
    private let feedbackTracker = CommitFeedbackTracker()
    private var eventValue: UInt64 = 0
    private var lastCommittedEventValue: UInt64 = 0
    private var inFlightSubmissions: [RetainedInFlightSubmission] = []
    private var pendingDetachResidencySets: [(targetEvent: UInt64, set: any MTLResidencySet)] = []
    private var pipelines: [String: any MTLComputePipelineState] = [:]
    public private(set) var validatedPipelineCount = 0
    /// The kernels of 3.2.1, while something uses them.
    weak var exactLibrary: ExactKernelLibrary?
    /// Checks of these kernels that the GPU did not finish, with the queue, kernel and memory that it may still use.
    var unfinishedChecks: [(queue: Metal4Runtime, check: ExactDispatch)] = []
    /// Whether these kernels may use the GPU's neural accelerators. An M6 gives the same samples
    /// without them. Set it before the first model opens.
    public var allowsNeuralAccelerators = true
    /// Whether they do. Nil while nothing uses these kernels.
    public var usesNeuralAccelerators: Bool? { exactLibrary?.usesAccelerators }
    /// Whether these kernels may use the GPU's own `exp`, `sin` and similar functions, where they give the bits
    /// of the reference. Without them an M6 runs the kernels of an older GPU. Set it before the first model opens.
    public var allowsGPUMaths = true
    /// Whether they compute these functions themselves. Nil while nothing uses these kernels.
    public var usesPortableMaths: Bool? { exactLibrary?.usesPortableMaths }
    public private(set) var peakStaticThreadgroupBytes = 0
    private var attachedResidencySets: [ObjectIdentifier: any MTLResidencySet] = [:]
    /// Set once a GPU submission times out or reports a Metal driver commit-feedback fault,
    /// preventing reuse of an un-reset command allocator or wedged queue until the host
    /// constructs a fresh `Metal4Runtime`.
    public var isPoisoned: Bool { abandoned || feedbackTracker.status.firstFailure != nil }
    private var abandoned = false

    /// Initializes the Metal 4 runtime from either a precompiled `.metallib` (explicit URL or
    /// the AOT-compiled `VocelloMetal4Shaders.bundle`) or, when explicitly provided by standalone
    /// SwiftPM unit tests, `.metal` shader sources compiled strictly with Metal 4.0 and IEEE-safe
    /// math mode.
    public init(
        device: (any MTLDevice)? = nil,
        precompiledLibraryURL: URL? = nil,
        shaderSourceDirectoryURL: URL? = nil,
        maxArgumentBuffers: Int = 16
    ) throws {
        guard let resolvedDevice = device ?? MTLCreateSystemDefaultDevice() else {
            throw Metal4Error.noMetalDevice
        }
        let caps = Metal4Capabilities(device: resolvedDevice)
        guard caps.supportsMetal4 else {
            throw Metal4Error.metal4Unsupported
        }
        self.device = resolvedDevice
        self.capabilities = caps
        self.maxArgumentBuffers = max(1, maxArgumentBuffers)

        guard let queue = resolvedDevice.makeMTL4CommandQueue() else {
            throw Metal4Error.resourceCreationFailed("makeMTL4CommandQueue returned nil")
        }
        self.queue = queue

        do {
            self.compiler = try resolvedDevice.makeCompiler(descriptor: MTL4CompilerDescriptor())
        } catch {
            throw Metal4Error.resourceCreationFailed("makeCompiler failed (\(Self.sanitizedErrorTag(error)))")
        }

        let loadedLibraries = try Self.loadShaderLibraries(
            device: resolvedDevice,
            precompiledLibraryURL: precompiledLibraryURL,
            shaderSourceDirectoryURL: shaderSourceDirectoryURL
        )
        // Keep the same first-library precedence for duplicate names. Enumerating
        // MTLLibrary.functionNames again on every pipeline miss is avoidable.
        var owners: [String: any MTLLibrary] = [:]
        for library in loadedLibraries.libraries {
            for name in library.functionNames where owners[name] == nil {
                owners[name] = library
            }
        }
        self.functionOwners = owners
        self.shaderLibrarySource = loadedLibraries.source

        guard let event = resolvedDevice.makeSharedEvent() else {
            throw Metal4Error.resourceCreationFailed("makeSharedEvent returned nil")
        }
        self.sharedEvent = event

        self.slots = try (0 ... 2).map { _ in
            try Self.makeSlot(resolvedDevice, argumentBuffers: max(1, maxArgumentBuffers))
        }
    }

    /// A queue of its own beside another runtime, for work that may fail. A failed runtime takes no more work.
    init(beside other: Metal4Runtime) throws {
        (device, capabilities, compiler) = (other.device, other.capabilities, other.compiler)
        (functionOwners, shaderLibrarySource) = (other.functionOwners, other.shaderLibrarySource)
        maxArgumentBuffers = other.maxArgumentBuffers
        guard let queue = other.device.makeMTL4CommandQueue(), let event = other.device.makeSharedEvent() else {
            throw Metal4Error.resourceCreationFailed("A second queue or its event returned nil")
        }
        (self.queue, sharedEvent) = (queue, event)
        slots = try (0 ... 2).map { _ in try Self.makeSlot(other.device, argumentBuffers: other.maxArgumentBuffers) }
    }

    private static func makeSlot(_ device: any MTLDevice, argumentBuffers: Int) throws -> SubmissionSlot {
        guard let allocator = device.makeCommandAllocator() else {
            throw Metal4Error.resourceCreationFailed("makeCommandAllocator returned nil")
        }
        guard let commandBuffer = device.makeCommandBuffer() else {
            throw Metal4Error.resourceCreationFailed("makeCommandBuffer returned nil")
        }
        let descriptor = MTL4ArgumentTableDescriptor()
        descriptor.maxBufferBindCount = argumentBuffers
        do {
            let table = try device.makeArgumentTable(descriptor: descriptor)
            return SubmissionSlot(allocator: allocator, commandBuffer: commandBuffer, argumentTable: table)
        } catch {
            throw Metal4Error.resourceCreationFailed("makeArgumentTable failed (\(sanitizedErrorTag(error)))")
        }
    }

    /// Lets this many submissions run at once from now on. Every slot keeps memory for its commands.
    func allowInFlightSubmissions(_ count: Int) throws {
        while slots.count <= count { slots.append(try Self.makeSlot(device, argumentBuffers: maxArgumentBuffers)) }
        maxInFlightSubmissions = max(maxInFlightSubmissions, count)
    }

    func makeChain(_ label: String) throws -> Chain {
        guard let fence = device.makeFence() else {
            throw Metal4Error.resourceCreationFailed("makeFence returned nil")
        }
        fence.label = label
        return Chain(fence, queueID: queueID)
    }

    public func availableFunctionNames() -> [String] {
        functionOwners.keys.sorted()
    }

    /// Serial, synchronous scope. The async tokenizer load is outside this
    /// interval and keeps no borrowed compiler observer across suspension.
    public func observingCompilation<Result>(
        _ observer: Metal4SubmissionProfile?, _ load: () throws -> Result
    ) rethrows -> Result {
        let previous = compilationObserver
        compilationObserver = observer
        defer { compilationObserver = previous }
        return try load()
    }

    public func memorySnapshot() -> Metal4MemorySnapshot {
        Metal4MemorySnapshot.capture(device: device)
    }

    /// Keep required pipelines strict. An unavailable optional family must
    /// fall back as a unit, without hiding cancellation or unrelated errors.
    static func optionalPipelines<T>(_ make: () throws -> T) throws -> T? {
        do {
            return try make()
        } catch Metal4Error.pipelineCreationFailed, Metal4Error.missingShaderFunction {
            return nil
        }
    }

    public func pipeline(named name: String) throws -> any MTLComputePipelineState {
        if let cached = pipelines[name] {
            compilationObserver?.recordPipeline(start: nil)
            return cached
        }
        guard let ownerLibrary = functionOwners[name] else {
            throw Metal4Error.missingShaderFunction(name)
        }
        let state = try makePipeline(named: name, in: ownerLibrary)
        pipelines[name] = state
        return state
    }

    /// Compiles one pipeline, with function constants when a kernel has them.
    /// The caller owns the cache.
    func makePipeline(
        named name: String, in library: any MTLLibrary, constants: [ExactKernelLibrary.Constant] = [],
        requiredThreads: Int? = nil
    ) throws -> any MTLComputePipelineState {
        let start = compilationObserver == nil ? nil : Metal4SubmissionProfile.now()
        let fnDesc = MTL4LibraryFunctionDescriptor()
        fnDesc.library = library
        fnDesc.name = name

        let pipeDesc = MTL4ComputePipelineDescriptor()
        if constants.isEmpty {
            pipeDesc.computeFunctionDescriptor = fnDesc
        } else {
            let values = MTLFunctionConstantValues()
            for constant in constants {
                switch constant {
                case .flag(let index, var value):
                    unsafe values.setConstantValue(&value, type: .bool, index: index)
                case .integer(let index, var value):
                    unsafe values.setConstantValue(&value, type: .int, index: index)
                }
            }
            let special = MTL4SpecializedFunctionDescriptor()
            special.functionDescriptor = fnDesc
            special.constantValues = values
            pipeDesc.computeFunctionDescriptor = special
        }
        // Without this a GPU may allow fewer threads, as many as fit the registers that it gave each one.
        if let requiredThreads, requiredThreads > 32 { pipeDesc.maxTotalThreadsPerThreadgroup = requiredThreads }

        let state: any MTLComputePipelineState
        do {
            state = try compiler.makeComputePipelineState(
                descriptor: pipeDesc,
                compilerTaskOptions: nil
            )
        } catch {
            throw Metal4Error.pipelineCreationFailed(name: name, detail: Self.sanitizedErrorTag(error))
        }
        try Metal4Capabilities.validatePipeline(
            name, width: state.threadExecutionWidth, maximumThreads: state.maxTotalThreadsPerThreadgroup,
            staticBytes: state.staticThreadgroupMemoryLength, memoryLimit: capabilities.maxThreadgroupMemoryLength,
            threads: requiredThreads
        )
        validatedPipelineCount += 1
        peakStaticThreadgroupBytes = max(peakStaticThreadgroupBytes, state.staticThreadgroupMemoryLength)
        compilationObserver?.recordPipeline(start: start)
        return state
    }

    /// Creates a shared untracked `MTLBuffer` with zeroed bytes.
    public func makeSharedBuffer(byteCount: Int, label: String? = nil) throws -> any MTLBuffer {
        guard byteCount >= 0 else {
            throw Metal4Error.invalidInput("Buffer byteCount must be non-negative (got \(byteCount)).")
        }
        let clamped = max(16, byteCount)
        guard clamped <= capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("Buffer size \(clamped) bytes exceeds device maxBufferLength (\(capabilities.maxBufferLength)).")
        }
        guard let buffer = device.makeBuffer(
            length: clamped,
            options: [.storageModeShared, .hazardTrackingModeUntracked]
        ) else {
            throw Metal4Error.resourceCreationFailed("makeBuffer(\(clamped) bytes) returned nil")
        }
        buffer.label = label
        observeCreatedBuffer()
        return buffer
    }

    /// Creates a shared untracked `MTLBuffer` initialized with a copy of `values`.
    public func makeSharedBuffer<T: BitwiseCopyable>(copying values: [T], label: String? = nil) throws -> any MTLBuffer {
        let (rawBytes, overflow) = values.count.multipliedReportingOverflow(by: MemoryLayout<T>.stride)
        guard !overflow else {
            throw Metal4Error.invalidInput("Buffer byte length overflow for \(values.count) elements.")
        }
        let byteCount = max(16, rawBytes)
        let buffer = try makeSharedBuffer(byteCount: byteCount, label: label)
        if !values.isEmpty {
            values.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    _ = unsafe memcpy(buffer.contents(), base, src.count)
                }
            }
        }
        return buffer
    }

    /// Creates a shared untracked `MTLBuffer` initialized with a single scalar/struct value.
    public func makeConstantBuffer<T: BitwiseCopyable>(_ value: T, label: String? = nil) throws -> any MTLBuffer {
        let byteCount = max(16, MemoryLayout<T>.stride)
        let buffer = try makeSharedBuffer(byteCount: byteCount, label: label)
        withUnsafeBytes(of: value) { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(buffer.contents(), base, src.count)
            }
        }
        return buffer
    }

    /// Creates a committed `MTLResidencySet` holding the provided buffers.
    public func makeResidencySet(
        buffers: [any MTLBuffer],
        label: String? = nil
    ) throws -> any MTLResidencySet {
        let desc = MTLResidencySetDescriptor()
        desc.label = label
        desc.initialCapacity = max(1, buffers.count)
        let set: any MTLResidencySet
        do {
            set = try device.makeResidencySet(descriptor: desc)
        } catch {
            throw Metal4Error.resourceCreationFailed("makeResidencySet failed (\(Self.sanitizedErrorTag(error)))")
        }
        for buffer in buffers {
            set.addAllocation(buffer)
        }
        set.commit()
        return set
    }

    public var hasInFlightSubmissions: Bool {
        sharedEvent.signaledValue < lastCommittedEventValue ||
            feedbackTracker.completedSequence < lastCommittedEventValue
    }

    public var attachedResidencySetCount: Int {
        attachedResidencySets.count
    }

    /// Read-only ownership probe. Contains neither strong Metal references nor persistent
    /// identifiers. Taking a snapshot must never advance a fence or trigger a drain.
    struct OwnershipSnapshot {
        let committed: UInt64
        let signaled: UInt64
        let feedback: UInt64
        let slots: [UInt64]
        let retained: Set<ObjectIdentifier>
        let attached: Set<ObjectIdentifier>
        let retiring: Set<ObjectIdentifier>
    }

    var ownershipForTesting: OwnershipSnapshot {
        OwnershipSnapshot(
            committed: lastCommittedEventValue, signaled: sharedEvent.signaledValue,
            feedback: feedbackTracker.completedSequence, slots: slots.map(\.lastEventValue),
            retained: Set(inFlightSubmissions.flatMap { entry in
                entry.buffers.map { ObjectIdentifier($0) }
            }),
            attached: Set(attachedResidencySets.keys),
            retiring: Set(pendingDetachResidencySets.map { ObjectIdentifier($0.set) })
        )
    }

    public func drainCompletedSubmissions() {
        drainCompletedInFlightResources()
    }

    /// Boundedly waits for any in-flight GPU submission (for example, a recently timed-out
    /// command buffer) to complete and drains retained submission resources and deferred
    /// residency-set removals. Fast-paths in `< 1 µs` when no submission is in flight.
    /// Returns `true` once work and callbacks have finished, including failed
    /// work. Check `isPoisoned` before reuse or call `requireIdle()` to throw
    /// the earliest retained driver error. Draining never acknowledges a fault.
    @discardableResult
    public func drainAllInFlightSubmissions(timeoutMS: UInt64 = 100) -> Bool {
        let target = lastCommittedEventValue
        guard drainCompletedInFlightResources().completed < target else { return true }
        let clampedTimeoutMS = Int(min(timeoutMS, UInt64(Int.max / 2)))
        let deadline = DispatchTime.now() + .milliseconds(clampedTimeoutMS)
        if sharedEvent.signaledValue < target {
            _ = sharedEvent.wait(untilSignaledValue: target, timeoutMS: timeoutMS)
        }
        if feedbackTracker.completedSequence < target {
            _ = feedbackTracker.waitForCompletion(target: target, deadline: deadline)
        }
        return drainCompletedInFlightResources().completed >= target
    }

    internal func markPoisoned() {
        abandoned = true
    }

    internal func markPoisonedForTesting(failedTicket ticket: SubmissionTicket? = nil) {
        guard let ticket else { return markPoisoned() }
        // A late error on an already completed ticket cannot advance a fence.
        precondition(ticket.queueID == queueID && ticket.eventValue > 0 && ticket.eventValue <= feedbackTracker.completedSequence)
        feedbackTracker.recordFeedback(sequence: ticket.eventValue, error: "synthetic GPU fault")
    }

    private func checkHealth(firstFailure: String?) throws {
        if let firstFailure { throw Metal4Error.gpuExecutionFailed(firstFailure) }
        guard !abandoned else { throw Metal4Error.gpuExecutionTimeout(eventValue: lastCommittedEventValue) }
    }

    private func verifiedCompletedEvent() throws -> UInt64 {
        let status = drainCompletedInFlightResources()
        try checkHealth(firstFailure: status.firstFailure)
        return status.completed
    }

    public func requireIdle() throws {
        guard try verifiedCompletedEvent() >= lastCommittedEventValue else {
            throw Metal4Error.gpuStillBusy(eventValue: lastCommittedEventValue)
        }
    }

    /// Verifies that the runtime has not been poisoned by a prior timeout or GPU fault,
    /// draining any already-completed submissions without stalling on other engines' in-flight work.
    public func requireNotPoisoned() throws {
        _ = try verifiedCompletedEvent()
    }

    /// Verifies that the runtime is unpoisoned and that `targetEvent` (typically the caller's own
    /// prior submission touching its persistent scratch buffers) has completed on the GPU.
    public func requireEventCompleted(_ targetEvent: UInt64) throws {
        guard try verifiedCompletedEvent() >= targetEvent else {
            throw Metal4Error.gpuStillBusy(eventValue: targetEvent)
        }
    }

    public func isResidencySetAttached(_ set: any MTLResidencySet) -> Bool {
        attachedResidencySets[ObjectIdentifier(set as AnyObject)] != nil
    }

    public func attachResidencySet(_ set: any MTLResidencySet) {
        let id = ObjectIdentifier(set as AnyObject)
        guard attachedResidencySets[id] == nil else { return }
        if let pendingIdx = pendingDetachResidencySets.firstIndex(where: { ObjectIdentifier($0.set as AnyObject) == id }) {
            // Still attached on the queue while waiting for prior GPU work; reclaim it without double-adding.
            pendingDetachResidencySets.remove(at: pendingIdx)
            attachedResidencySets[id] = set
            return
        }
        queue.addResidencySet(set)
        attachedResidencySets[id] = set
    }

    public func detachResidencySet(_ set: any MTLResidencySet) {
        let id = ObjectIdentifier(set as AnyObject)
        guard attachedResidencySets.removeValue(forKey: id) != nil else { return }
        if !hasInFlightSubmissions {
            queue.removeResidencySet(set)
        } else {
            // Defer queue removal until all currently committed GPU work completes.
            pendingDetachResidencySets.append((targetEvent: lastCommittedEventValue, set: set))
        }
    }

    /// Releases any temporarily retained submissions and deferred residency-set detaches whose GPU work has finished.
    @discardableResult
    private func drainCompletedInFlightResources() -> (completed: UInt64, firstFailure: String?) {
        let event = sharedEvent.signaledValue
        let feedback = feedbackTracker.status
        let completed = min(event, feedback.completed)
        if !inFlightSubmissions.isEmpty {
            var remaining: [RetainedInFlightSubmission] = []
            remaining.reserveCapacity(inFlightSubmissions.count)
            for item in inFlightSubmissions {
                if completed >= item.targetEvent {
                    if let set = item.residencySet {
                        queue.removeResidencySet(set)
                    }
                } else {
                    remaining.append(item)
                }
            }
            inFlightSubmissions = remaining
        }
        if !pendingDetachResidencySets.isEmpty {
            var remainingDetaches: [(targetEvent: UInt64, set: any MTLResidencySet)] = []
            remainingDetaches.reserveCapacity(pendingDetachResidencySets.count)
            for entry in pendingDetachResidencySets {
                if completed >= entry.targetEvent {
                    queue.removeResidencySet(entry.set)
                } else {
                    remainingDetaches.append(entry)
                }
            }
            pendingDetachResidencySets = remainingDetaches
        }
        return (completed, feedback.firstFailure)
    }

    /// Encodes and commits a Metal 4 command buffer onto the next available slot of the bounded
    /// `MTL4CommandAllocator` ring (`maxInFlightSubmissions`, and one slot more) without waiting for GPU
    /// completion, returning a `SubmissionTicket` that the caller MUST eventually wait on via
    /// `waitForSubmission(_:timeoutMS:)` (or drain via `drainAllInFlightSubmissions(timeoutMS:)`).
    /// Without a `chain` the GPU can run it beside everything already committed.
    public func submitAsync(
        temporaryBuffers: [any MTLBuffer] = [],
        retainedBuffers: [any MTLBuffer] = [],
        chain: Chain? = nil,
        timeoutMS: UInt64 = 30_000,
        phase: Metal4SubmissionProfile.Phase = .other,
        encode: (any MTL4ComputeCommandEncoder, any MTL4ArgumentTable) throws -> Void
    ) throws -> SubmissionTicket {
        guard chain == nil || chain?.queueID == queueID else {
            throw Metal4Error.invalidInput("Submission chain belongs to a different Metal runtime.")
        }
        let completed = try verifiedCompletedEvent()

        let slotIdx = nextSlotIndex
        var waitTarget = slots[slotIdx].lastEventValue
        if inFlightSubmissions.count >= maxInFlightSubmissions {
            let retireIndex = inFlightSubmissions.count - maxInFlightSubmissions
            waitTarget = max(waitTarget, inFlightSubmissions[retireIndex].targetEvent)
        }
        if waitTarget > completed {
            try waitForSubmission(SubmissionTicket(eventValue: waitTarget, queueID: queueID), timeoutMS: timeoutMS)
            // Reclaiming an earlier healthy slot does not clear a later callback's fault.
            try checkHealth(firstFailure: feedbackTracker.status.firstFailure)
        }

        let profile = timing
        let encodeStart = profile == nil ? 0 : Metal4SubmissionProfile.now()
        var tempResidency: (any MTLResidencySet)?
        if !temporaryBuffers.isEmpty {
            let set = try makeResidencySet(buffers: temporaryBuffers, label: "Vocello.TempSubmission")
            queue.addResidencySet(set)
            tempResidency = set
        }

        var caughtError: (any Error)?
        var committedTarget: UInt64 = 0

        autoreleasepool {
            let slot = slots[slotIdx]
            slot.allocator.reset()
            slot.commandBuffer.beginCommandBuffer(allocator: slot.allocator)
            guard let encoder = slot.commandBuffer.makeComputeCommandEncoder() else {
                slot.commandBuffer.endCommandBuffer()
                caughtError = Metal4Error.resourceCreationFailed("makeComputeCommandEncoder returned nil")
                return
            }
            do {
                // A pass may only wait for a fence that an earlier pass updates.
                if let chain, chain.last != nil {
                    encoder.waitForFence(chain.fence, beforeEncoderStages: .dispatch)
                }
                try encode(encoder, slot.argumentTable)
                // Encoding can outlast another command's feedback callback.
                // Unwind this encoder before assigning an event to failed work.
                try checkHealth(firstFailure: feedbackTracker.status.firstFailure)
                if let chain { encoder.updateFence(chain.fence, afterEncoderStages: .dispatch) }
            } catch {
                encoder.endEncoding()
                slot.commandBuffer.endCommandBuffer()
                caughtError = error
                return
            }
            encoder.endEncoding()
            slot.commandBuffer.endCommandBuffer()

            eventValue &+= 1
            let target = eventValue
            committedTarget = target
            lastCommittedEventValue = target
            slots[slotIdx].lastEventValue = target
            nextSlotIndex = (slotIdx + 1) % slots.count
            chain?.last = SubmissionTicket(eventValue: target, queueID: queueID)

            let tracker = self.feedbackTracker
            let commitOptions = MTL4CommitOptions()
            let index = profile?.begin(phase: phase, start: encodeStart, commit: Metal4SubmissionProfile.now())
            commitOptions.addFeedbackHandler { feedback in
                let errTag = feedback.error.map { Self.sanitizedErrorTag($0) }
                if let index {
                    profile?.complete(
                        index, start: feedback.gpuStartTime, end: feedback.gpuEndTime, failed: errTag != nil
                    )
                }
                tracker.recordFeedback(sequence: target, error: errTag)
            }

            queue.commit([slot.commandBuffer], options: commitOptions)
            queue.signalEvent(sharedEvent, value: target)
            inFlightSubmissions.append(
                RetainedInFlightSubmission(
                    targetEvent: target,
                    buffers: temporaryBuffers + retainedBuffers,
                    residencySet: tempResidency,
                    timingHeap: frameTimestamps?.heap,
                    fence: chain?.fence
                )
            )
        }

        if let caughtError {
            if let tempResidency {
                queue.removeResidencySet(tempResidency)
            }
            throw caughtError
        }
        return SubmissionTicket(eventValue: committedTarget, queueID: queueID)
    }

    /// Whether the GPU has finished a submission and everything committed before it. Never waits.
    public func hasCompleted(_ ticket: SubmissionTicket) -> Bool {
        min(sharedEvent.signaledValue, feedbackTracker.completedSequence) >= ticket.eventValue
    }

    /// Waits for a previously committed `SubmissionTicket` to complete on both `MTLSharedEvent`
    /// and `MTL4CommitFeedbackHandler`, draining completed resources and poisoning the runtime on
    /// timeout or GPU driver fault. A ticket covers earlier submissions in this
    /// queue. A later fault cannot change the result of an earlier good ticket.
    public func waitForSubmission(
        _ ticket: SubmissionTicket,
        timeoutMS: UInt64 = 30_000
    ) throws {
        guard ticket.queueID == queueID else {
            throw Metal4Error.invalidInput("Submission ticket belongs to a different Metal runtime.")
        }
        let target = ticket.eventValue
        let index = timingIndex(target)
        let start = index == nil ? 0 : Metal4SubmissionProfile.now()
        defer {
            if let index { timing?.waited(index, start: start, end: Metal4SubmissionProfile.now()) }
        }
        let clampedTimeoutMS = Int(min(timeoutMS, UInt64(Int.max / 2)))
        let overallDeadline = DispatchTime.now() + .milliseconds(clampedTimeoutMS)

        if sharedEvent.signaledValue < target {
            let signaled = sharedEvent.wait(untilSignaledValue: target, timeoutMS: timeoutMS)
            if !signaled && sharedEvent.signaledValue < target {
                markPoisoned()
                throw Metal4Error.gpuExecutionTimeout(eventValue: target)
            }
        }

        let graceDeadline = DispatchTime.now() + .milliseconds(50)
        let feedbackDeadline = max(overallDeadline, graceDeadline)
        switch feedbackTracker.waitForCompletion(
            target: target, deadline: feedbackDeadline, includingEarlierFailures: true
        ) {
        case .completed(let gpuFailure):
            drainCompletedInFlightResources()
            if let gpuFailure { throw Metal4Error.gpuExecutionFailed(gpuFailure) }
        case .timedOut:
            markPoisoned()
            throw Metal4Error.gpuExecutionTimeout(eventValue: target)
        }
    }

    /// Waits for a submission during cleanup, whatever its result. After a timeout nothing waits
    /// again: the runtime refuses all work and keeps the memory that the GPU may still use.
    func settle(_ ticket: SubmissionTicket) {
        guard !abandoned else { return }
        try? waitForSubmission(ticket)
    }

    /// Encodes a single Metal 4 command buffer, commits it with `MTL4CommitFeedback` error
    /// tracking, and waits on `MTLSharedEvent`.
    ///
    /// - Refuses `allocator.reset()` if a previously timed-out GPU command buffer is still in flight.
    /// - Retains `temporaryBuffers`, `retainedBuffers`, and temporary residency until `sharedEvent`
    ///   reaches the submission's signal value (preventing Metal 4 unretained-resource faults on timeout).
    /// - Drains an autorelease pool around every submission so transient ObjC objects never accumulate.
    public func submitAndWait(
        temporaryBuffers: [any MTLBuffer] = [],
        retainedBuffers: [any MTLBuffer] = [],
        timeoutMS: UInt64 = 30_000,
        encode: (any MTL4ComputeCommandEncoder, any MTL4ArgumentTable) throws -> Void
    ) throws {
        try requireIdle()
        let ticket = try submitAsync(
            temporaryBuffers: temporaryBuffers,
            retainedBuffers: retainedBuffers,
            timeoutMS: timeoutMS,
            encode: encode
        )
        try waitForSubmission(ticket, timeoutMS: timeoutMS)
    }

    /// Computes a GPU 128-bit XOR checksum across every 16-byte chunk of `mapped`,
    /// touching 100% of its VM pages through the Metal 4 command queue.
    public func verifyZeroCopyPageChecksum(for mapped: MappedSafetensors) throws -> UInt32 {
        let resSet = try mapped.makeResidencySet(label: "Vocello.PageChecksum.\(mapped.url.lastPathComponent)")
        attachResidencySet(resSet)
        defer { detachResidencySet(resSet) }

        let pipe = try pipeline(named: "vocello_page_checksum")
        let blockCount = 1024
        let outBuf = try makeSharedBuffer(
            byteCount: blockCount * MemoryLayout<UInt32>.stride,
            label: "pageChecksum.out"
        )
        let numVec4 = UInt64(mapped.fileByteLength / 16)
        let countBuf = try makeConstantBuffer(numVec4, label: "pageChecksum.count")

        try submitAndWait(temporaryBuffers: [outBuf, countBuf], retainedBuffers: [mapped.buffer]) { encoder, args in
            args.setAddress(mapped.buffer.gpuAddress, index: 0)
            args.setAddress(outBuf.gpuAddress, index: 1)
            args.setAddress(countBuf.gpuAddress, index: 2)
            encoder.setComputePipelineState(pipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: blockCount, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }

        let ptr = unsafe outBuf.contents().bindMemory(to: UInt32.self, capacity: blockCount)
        var acc: UInt32 = 0
        for i in 0 ..< blockCount {
            acc ^= unsafe ptr[i]
        }
        return acc
    }

    // MARK: - Library loading & privacy-safe error formatting

    private static func sanitizedErrorTag(_ error: any Error) -> String {
        let nsError = error as NSError
        return "\(nsError.domain) code \(nsError.code)"
    }

    private static func isRegularFile(at url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func isDirectory(at url: URL) -> Bool {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    internal static func findPrecompiledMetallibURL(
        bundleName: String = "VocelloMetal4Shaders",
        candidateBundles: [Bundle]? = nil,
        siblingDirectories: [URL]? = nil
    ) -> URL? {
        let preferredNames = ["vocello_metal4", "default"]

        func metallib(in bundle: Bundle) -> URL? {
            for name in preferredNames {
                if let url = bundle.url(forResource: name, withExtension: "metallib"),
                   isRegularFile(at: url) {
                    return url
                }
            }
            return nil
        }

        func metallib(insideShaderBundleURL url: URL) -> URL? {
            guard isDirectory(at: url) else {
                return nil
            }
            if let shaderBundle = Bundle(url: url), let url = metallib(in: shaderBundle) {
                return url
            }
            for relative in [
                "Contents/Resources/vocello_metal4.metallib",
                "Contents/Resources/default.metallib",
                "vocello_metal4.metallib",
                "default.metallib",
            ] {
                let candidate = url.appendingPathComponent(relative)
                if isRegularFile(at: candidate) {
                    return candidate
                }
            }
            return nil
        }

        // When a flat CLI binary runs through a symlink (e.g. `/usr/local/bin/vocello` ->
        // `/usr/local/lib/vocello/vocello`), `Bundle.main` resolves to the symlink's directory
        // (`/usr/local/bin`, often user-writable). Probe the symlink-resolved install directory
        // first so a stray bundle next to the symlink cannot shadow the sealed payload.
        if candidateBundles == nil, let execURL = Bundle.main.executableURL {
            let resolvedDir = execURL.resolvingSymlinksInPath().deletingLastPathComponent().standardizedFileURL
            let rawDir = execURL.deletingLastPathComponent().standardizedFileURL
            if resolvedDir != rawDir {
                let sealedBundle = resolvedDir.appendingPathComponent("\(bundleName).bundle")
                if let url = metallib(insideShaderBundleURL: sealedBundle) {
                    return url
                }
            }
        }

        let bundlesToSearch: [Bundle]
        if let candidateBundles {
            bundlesToSearch = candidateBundles
        } else {
            var list: [Bundle] = [Bundle.main, Bundle(for: Metal4Runtime.self)]
            list.append(contentsOf: Bundle.allBundles)
            list.append(contentsOf: Bundle.allFrameworks)
            bundlesToSearch = list
        }

        var seenBundleURLs = Set<URL>()
        for bundle in bundlesToSearch {
            let standardized = bundle.bundleURL.standardizedFileURL
            guard seenBundleURLs.insert(standardized).inserted else { continue }
            if standardized.lastPathComponent == "\(bundleName).bundle",
               let url = metallib(in: bundle) {
                return url
            }
            if let nestedURL = bundle.url(forResource: bundleName, withExtension: "bundle"),
               let url = metallib(insideShaderBundleURL: nestedURL) {
                return url
            }
            if bundleName == "VocelloMetal4Shaders",
               let direct = bundle.url(forResource: "vocello_metal4", withExtension: "metallib"),
               isRegularFile(at: direct) {
                return direct
            }
        }

        // Command-line tools (`vocello`) and unit-test hosts can place
        // `VocelloMetal4Shaders.bundle` directly beside the executable. Always check
        // the symlink-resolved executable directory first (e.g. root-owned
        // `/usr/local/lib/vocello`) ahead of the unresolved symlink directory
        // (e.g. user-writable `/usr/local/bin`) so a stray bundle never shadows
        // the sealed install payload.
        let dirsToSearch: [URL]
        if let siblingDirectories {
            dirsToSearch = siblingDirectories
        } else {
            var dirs: [URL] = []
            if let execURL = Bundle.main.executableURL {
                dirs.append(execURL.resolvingSymlinksInPath().deletingLastPathComponent())
                dirs.append(execURL.deletingLastPathComponent())
            }
            dirs.append(Bundle.main.bundleURL)
            dirsToSearch = dirs
        }
        var seenDirs = Set<URL>()
        for dir in dirsToSearch {
            let standardized = dir.standardizedFileURL
            guard seenDirs.insert(standardized).inserted else { continue }
            let bundleURL = standardized.appendingPathComponent("\(bundleName).bundle")
            if let url = metallib(insideShaderBundleURL: bundleURL) {
                return url
            }
        }
        return nil
    }

    private static func loadShaderLibraries(
        device: any MTLDevice,
        precompiledLibraryURL: URL?,
        shaderSourceDirectoryURL: URL?
    ) throws -> (libraries: [any MTLLibrary], source: ShaderLibrarySource) {
        if let explicitURL = precompiledLibraryURL {
            do {
                return ([try device.makeLibrary(URL: explicitURL)], .precompiledMetallib)
            } catch {
                throw Metal4Error.shaderLibraryUnavailable(
                    "Explicit metallib \(explicitURL.lastPathComponent) failed (\(sanitizedErrorTag(error)))"
                )
            }
        }

        // Prefer the AOT-precompiled metallib shipped in `VocelloMetal4Shaders.bundle`.
        if let bundledMetallib = findPrecompiledMetallibURL() {
            do {
                return ([try device.makeLibrary(URL: bundledMetallib)], .precompiledMetallib)
            } catch {
                throw Metal4Error.shaderLibraryUnavailable(
                    "Bundled metallib failed (\(sanitizedErrorTag(error)))"
                )
            }
        }

        // Only compile `.metal` sources at runtime when explicitly requested (e.g., standalone
        // `swift test --package-path Packages/VocelloMetal4Core` outside Xcode).
        guard let shadersDir = shaderSourceDirectoryURL else {
            throw Metal4Error.shaderLibraryUnavailable(
                "Precompiled VocelloMetal4Shaders.bundle metallib not found."
            )
        }
        let fileURLs: [URL]
        do {
            fileURLs = try FileManager.default.contentsOfDirectory(
                at: shadersDir,
                includingPropertiesForKeys: nil
            )
            .filter { $0.pathExtension == "metal" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        } catch {
            throw Metal4Error.shaderLibraryUnavailable(
                "Failed to enumerate Shaders directory (\(sanitizedErrorTag(error)))"
            )
        }
        guard !fileURLs.isEmpty else {
            throw Metal4Error.shaderLibraryUnavailable("No .metal shader sources found in \(shadersDir.lastPathComponent).")
        }

        let options = MTLCompileOptions()
        options.languageVersion = .version4_0
        options.mathMode = .safe
        options.mathFloatingPointFunctions = .precise

        var compiled: [any MTLLibrary] = []
        compiled.reserveCapacity(fileURLs.count)
        for url in fileURLs {
            let text: String
            do {
                text = try String(contentsOf: url, encoding: .utf8)
            } catch {
                throw Metal4Error.shaderLibraryUnavailable(
                    "Failed to read \(url.lastPathComponent) (\(sanitizedErrorTag(error)))"
                )
            }
            do {
                compiled.append(try device.makeLibrary(source: text, options: options))
            } catch {
                throw Metal4Error.shaderCompilationFailed(
                    "\(url.lastPathComponent): \(sanitizedErrorTag(error))"
                )
            }
        }
        return (compiled, .runtimeCompiledSources)
    }
}
