import Darwin
import Foundation
import Metal

/// Element data types serialized in Hugging Face / MLX safetensors archives.
public enum SafetensorsDType: String, Sendable, Equatable {
    case f32 = "F32"
    case f16 = "F16"
    case bf16 = "BF16"
    case f64 = "F64"
    case u8 = "U8"
    case i8 = "I8"
    case u16 = "U16"
    case i16 = "I16"
    case u32 = "U32"
    case i32 = "I32"
    case u64 = "U64"
    case i64 = "I64"
    case bool = "BOOL"

    public var byteWidth: Int {
        switch self {
        case .u8, .i8, .bool: return 1
        case .f16, .bf16, .u16, .i16: return 2
        case .f32, .u32, .i32: return 4
        case .f64, .u64, .i64: return 8
        }
    }
}

/// Immutable descriptor for one tensor payload inside a safetensors file or aligned staging buffer.
public struct SafetensorsTensorView: Sendable, Equatable {
    public let name: String
    public let dtype: SafetensorsDType
    public let shape: [Int]
    /// Absolute byte offset from the start of the backing `MTLBuffer`.
    public let byteOffset: Int
    public let byteLength: Int
    public let elementCount: Int

    public init(
        name: String,
        dtype: SafetensorsDType,
        shape: [Int],
        byteOffset: Int,
        byteLength: Int,
        elementCount: Int
    ) {
        self.name = name
        self.dtype = dtype
        self.shape = shape
        self.byteOffset = byteOffset
        self.byteLength = byteLength
        self.elementCount = elementCount
    }

    public func isAligned(to alignment: Int) -> Bool {
        alignment > 0 && (byteOffset % alignment) == 0
    }
}

/// Both sources address the same on-disk bytes. The decoder can read its small
/// descriptors and fingerprint slices without a GPU address for the original file.
protocol SafetensorsSource: AnyObject {
    var fileByteLength: Int { get }
    var dataStart: Int { get }
    var tensors: [String: SafetensorsTensorView] { get }
    func tensor(_ name: String) throws -> SafetensorsTensorView
    func readBytes(at offset: Int, count: Int) throws -> Data
    func withSourceMapping(_ body: (UnsafeRawPointer) throws -> Void) throws
}

/// Keep one descriptor from header validation to the last read. Construction,
/// file I/O and GPU mapping are confined to the serial engine owner.
final class SafetensorsFile: SafetensorsSource {
    let url: URL
    let fileByteLength: Int
    let dataStart: Int
    let tensors: [String: SafetensorsTensorView]
    private let handle: FileHandle
    private let metadata: stat
    fileprivate var descriptor: Int32 { handle.fileDescriptor }

    init(url: URL) throws {
        let fileName = url.lastPathComponent
        let fd = unsafe open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw Metal4Error.ioFailed(fileName: fileName, posixErrno: errno)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard unsafe fstat(fd, &st) == 0 else {
            throw Metal4Error.ioFailed(fileName: fileName, posixErrno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size >= 8, let fileLen = Int(exactly: st.st_size) else {
            throw Metal4Error.invalidSafetensors("\(fileName) requires a regular file of at least 8 bytes.")
        }
        let lengthBytes = try Self.read(handle, at: 0, count: 8, name: fileName)
        let length = unsafe lengthBytes.withUnsafeBytes { UInt64(littleEndian: unsafe $0.loadUnaligned(as: UInt64.self)) }
        guard length > 0, length <= 64 * 1_024 * 1_024, length <= UInt64(fileLen - 8),
              let count = Int(exactly: length) else {
            throw Metal4Error.invalidSafetensors(
                "\(fileName) has invalid header length \(length) for file size \(fileLen)."
            )
        }
        self.url = url
        self.fileByteLength = fileLen
        self.dataStart = count + 8
        self.metadata = st
        self.handle = handle
        self.tensors = try MappedSafetensors.parseHeader(
            headerData: Self.read(handle, at: 8, count: count, name: fileName),
            dataStart: count + 8, fileLength: fileLen, fileName: fileName
        )
        try checkUnchanged()
    }

    private static func read(_ file: FileHandle, at offset: Int, count: Int, name: String) throws -> Data {
        do {
            try file.seek(toOffset: UInt64(offset))
            var bytes = Data()
            while bytes.count < count {
                guard let more = try file.read(upToCount: count - bytes.count), !more.isEmpty else {
                    throw Metal4Error.invalidSafetensors("Short read from \(name).")
                }
                if more.count == count { return more }
                bytes.append(more)
            }
            return bytes
        } catch let error as Metal4Error {
            throw error
        } catch {
            throw Metal4Error.ioFailed(fileName: name, posixErrno: EIO)
        }
    }

    func tensor(_ name: String) throws -> SafetensorsTensorView {
        guard let view = tensors[name] else { throw Metal4Error.missingTensor(name) }
        return view
    }

    func checkUnchanged() throws {
        var now = stat()
        guard unsafe fstat(descriptor, &now) == 0,
              now.st_size == metadata.st_size,
              now.st_mtimespec.tv_sec == metadata.st_mtimespec.tv_sec,
              now.st_mtimespec.tv_nsec == metadata.st_mtimespec.tv_nsec,
              now.st_ctimespec.tv_sec == metadata.st_ctimespec.tv_sec,
              now.st_ctimespec.tv_nsec == metadata.st_ctimespec.tv_nsec else {
            throw Metal4Error.invalidSafetensors("Weight source changed during loading.")
        }
    }

    func readBytes(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= fileByteLength, count <= fileByteLength - offset else {
            throw Metal4Error.invalidSafetensors("Weight read outside file.")
        }
        return try Self.read(handle, at: offset, count: count, name: url.lastPathComponent)
    }

    func withSourceMapping(_ body: (UnsafeRawPointer) throws -> Void) throws {
        try unsafe withMappedBytes(body)
    }

    /// Only for synchronous conversion. The address must not escape the closure.
    func withMappedBytes<Result>(_ body: (UnsafeRawPointer) throws -> Result) throws -> Result {
        try checkUnchanged()
        guard let address = unsafe mmap(nil, fileByteLength, PROT_READ, MAP_SHARED, descriptor, 0),
              unsafe address != MAP_FAILED else {
            throw Metal4Error.ioFailed(fileName: url.lastPathComponent, posixErrno: errno)
        }
        defer { _ = unsafe munmap(address, fileByteLength) }
        let result = try unsafe body(address)
        try checkUnchanged()
        return result
    }
}

/// Zero-copy read-only safetensors mapping backed by `mmap(PROT_READ, MAP_SHARED)` and
/// `MTLDevice.makeBuffer(bytesNoCopy:)`.
///
/// Phase 0 empirical proof (2026-12-09): on Darwin XNU + Metal 4, `MAP_SHARED` with
/// `O_RDONLY` keeps the mapped pages in clean, kernel-reclaimable file-backed page cache
/// (`external`), maintaining near-zero `phys_footprint` across both 100% GPU touch and
/// 100% CPU reads. In contrast, `MAP_PRIVATE` promotes CPU-touched pages into dirty
/// `internal` memory that `MADV_DONTNEED` cannot reclaim.
///
/// Lifetime rule for Metal 4: `MTL4CommandBuffer` does not strongly retain referenced
/// buffers. Callers must ensure all GPU submissions referencing `buffer` have completed
/// (and `residencySet` has been detached from any `MTL4CommandQueue`) before releasing
/// `MappedSafetensors`.
/// Keep the mapping and all its resident owners in one isolation domain.
/// The owner serializes retain, release and deferred advice with queue drains.
/// Completion handlers must report to the runtime, never change residency.
public final class MappedSafetensors: SafetensorsSource {
    public let url: URL
    /// File byte range represented by this view, excluding trailing page padding.
    let fileOffset: Int
    public let fileByteLength: Int
    public let mappedByteLength: Int
    public let dataStart: Int
    public let buffer: any MTLBuffer
    public let tensors: [String: SafetensorsTensorView]

    /// Number of awake engines currently keeping this mapped weight buffer attached to a GPU residency set.
    public private(set) var activeResidentOwnerCount: Int = 0
    /// Whether `MADV_DONTNEED` has been issued for this mapping since its last active resident wake.
    public private(set) var isAdvisedDontNeed: Bool = false
    private var needsDeferredDontNeed: Bool = false

    /// The no-copy Metal object is page-rounded. A file that fits by a
    /// handful of bytes can still need one page more than the device allows.
    static func bufferLength(byteCount: Int, alignment: Int, deviceLimit: Int) throws -> Int {
        guard byteCount > 0, alignment > 0 else {
            throw Metal4Error.invalidSafetensors("Invalid weight buffer dimensions.")
        }
        let remainder = byteCount % alignment
        let (length, overflow) = byteCount.addingReportingOverflow(remainder == 0 ? 0 : alignment - remainder)
        guard !overflow else {
            throw Metal4Error.invalidSafetensors("Aligned weight buffer size overflows Int.")
        }
        guard length <= deviceLimit else {
            throw Metal4Error.resourceCreationFailed(
                "Weight buffer needs \(length) bytes, exceeding maxBufferLength \(deviceLimit)."
            )
        }
        return length
    }

    public convenience init(url: URL, device: any MTLDevice) throws {
        try self.init(file: SafetensorsFile(url: url), device: device)
    }

    convenience init(file: SafetensorsFile, device: any MTLDevice, tensorPrefix: String? = nil) throws {
        let selection = try tensorPrefix.map { prefix in
            guard !prefix.isEmpty else { throw Metal4Error.invalidSafetensors("Empty tensor prefix.") }
            return file.tensors.filter { $0.key.hasPrefix(prefix) }
        }
        try self.init(file: file, device: device, selection: selection)
    }

    /// The caller chooses intact named tensors. Only validated file metadata
    /// supplies the absolute range. Byte offsets belong to this view alone.
    convenience init(file: SafetensorsFile, device: any MTLDevice, tensorNames: Set<String>) throws {
        var selection: [String: SafetensorsTensorView] = [:]
        for name in tensorNames { selection[name] = try file.tensor(name) }
        try self.init(file: file, device: device, selection: selection)
    }

    private init(
        file: SafetensorsFile, device: any MTLDevice, selection: [String: SafetensorsTensorView]?
    ) throws {
        try file.checkUnchanged()
        self.url = file.url
        let fileName = file.url.lastPathComponent
        let alignment = Int(getpagesize())
        if let selected = selection {
            // parseHeader has already checked each absolute end against fileByteLength.
            guard let first = selected.values.map(\.byteOffset).min(),
                  let end = selected.values.map({ $0.byteOffset + $0.byteLength }).max(),
                  first >= file.dataStart, end > first, end <= file.fileByteLength else {
                throw Metal4Error.invalidSafetensors("Missing or empty tensor range.")
            }
            let start = first - first % alignment
            self.fileOffset = start
            self.fileByteLength = end - start
            self.dataStart = first - start
            self.tensors = selected.mapValues { view in
                SafetensorsTensorView(
                    name: view.name, dtype: view.dtype, shape: view.shape,
                    byteOffset: view.byteOffset - start, byteLength: view.byteLength,
                    elementCount: view.elementCount
                )
            }
        } else {
            self.fileOffset = 0
            self.fileByteLength = file.fileByteLength
            self.dataStart = file.dataStart
            self.tensors = file.tensors
        }
        let alignedLen = try Self.bufferLength(
            byteCount: fileByteLength, alignment: alignment, deviceLimit: device.maxBufferLength
        )
        self.mappedByteLength = alignedLen

        guard let mappedPtr = unsafe mmap(nil, alignedLen, PROT_READ, MAP_SHARED, file.descriptor, off_t(fileOffset)),
              unsafe mappedPtr != MAP_FAILED else {
            throw Metal4Error.ioFailed(fileName: fileName, posixErrno: errno)
        }

        guard let mtlBuf = unsafe device.makeBuffer(
            bytesNoCopy: mappedPtr,
            length: alignedLen,
            options: [.storageModeShared, .hazardTrackingModeUntracked],
            deallocator: { pointer, length in
                _ = unsafe munmap(pointer, length)
            }
        ) else {
            _ = unsafe munmap(mappedPtr, alignedLen)
            throw Metal4Error.resourceCreationFailed(
                "Metal could not map the \(alignedLen)-byte weight buffer."
            )
        }
        guard mtlBuf.length >= alignedLen else {
            throw Metal4Error.resourceCreationFailed("Mapped weight buffer is shorter than requested.")
        }
        mtlBuf.label = "Vocello.MappedSafetensors.\(fileName)"
        self.buffer = mtlBuf

        try file.checkUnchanged()
    }

    func readBytes(at offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count >= 0, offset <= fileByteLength, count <= fileByteLength - offset else {
            throw Metal4Error.invalidSafetensors("Weight read outside buffer.")
        }
        return unsafe Data(bytes: buffer.contents().advanced(by: offset), count: count)
    }

    func withSourceMapping(_ body: (UnsafeRawPointer) throws -> Void) throws {
        try withExtendedLifetime(buffer) {
            try unsafe body(buffer.contents())
        }
    }

    public func tensor(_ name: String) throws -> SafetensorsTensorView {
        guard let view = tensors[name] else {
            throw Metal4Error.missingTensor(name)
        }
        return view
    }

    public func gpuAddress(for name: String) throws -> UInt64 {
        let view = try tensor(name)
        return buffer.gpuAddress + UInt64(view.byteOffset)
    }

    /// Descriptors from another mapping can have the same name at an
    /// incompatible offset. Only resolve an exact local descriptor.
    public func gpuAddress(for view: SafetensorsTensorView) throws -> UInt64 {
        let local = try tensor(view.name)
        guard local == view else {
            throw Metal4Error.invalidSafetensors("Tensor descriptor does not match this buffer.")
        }
        return buffer.gpuAddress + UInt64(local.byteOffset)
    }

    /// Creates a committed `MTLResidencySet` covering `buffer` on demand for standalone callers
    /// (such as `Metal4Runtime.verifyZeroCopyPageChecksum` or tests). Production engines construct
    /// a single combined residency set containing `buffer` alongside their auxiliary buffers.
    public func makeResidencySet(label: String? = nil) throws -> any MTLResidencySet {
        let resDesc = MTLResidencySetDescriptor()
        resDesc.label = label ?? "Vocello.Residency.\(url.lastPathComponent)"
        resDesc.initialCapacity = 2
        let resSet: any MTLResidencySet
        do {
            resSet = try buffer.device.makeResidencySet(descriptor: resDesc)
        } catch {
            throw Metal4Error.resourceCreationFailed("makeResidencySet failed for \(url.lastPathComponent)")
        }
        resSet.addAllocation(buffer)
        resSet.commit()
        return resSet
    }

    /// Coalesces `byteRanges` into sorted, page-aligned, non-overlapping spans inside
    /// `0 ..< mappedByteLength` for targeted `MADV_WILLNEED` prefetching.
    public func coalescedPageAlignedRanges(_ byteRanges: [Range<Int>]) -> [Range<Int>] {
        let pageSize = max(1, Int(getpagesize()))
        var aligned: [Range<Int>] = []
        aligned.reserveCapacity(byteRanges.count)
        for range in byteRanges {
            let lower = max(0, min(range.lowerBound, mappedByteLength))
            let upper = max(0, min(range.upperBound, mappedByteLength))
            guard lower < upper else { continue }
            let startPage = (lower / pageSize) * pageSize
            let endPages = ((upper - 1) / pageSize) + 1
            let endPage = min(mappedByteLength, endPages * pageSize)
            if startPage < endPage {
                aligned.append(startPage ..< endPage)
            }
        }
        guard !aligned.isEmpty else { return [] }
        aligned.sort { lhs, rhs in
            if lhs.lowerBound != rhs.lowerBound { return lhs.lowerBound < rhs.lowerBound }
            return lhs.upperBound < rhs.upperBound
        }
        var merged: [Range<Int>] = [aligned[0]]
        for span in aligned.dropFirst() {
            let lastIdx = merged.count - 1
            if span.lowerBound <= merged[lastIdx].upperBound {
                merged[lastIdx] = merged[lastIdx].lowerBound ..< max(merged[lastIdx].upperBound, span.upperBound)
            } else {
                merged.append(span)
            }
        }
        return merged
    }

    /// Advises the kernel that clean file-backed pages may be evicted from the page cache.
    /// Call after removing every engine's residency set from the `MTL4CommandQueue`.
    @discardableResult
    public func adviseDontNeed() -> Int32 {
        let rc = unsafe madvise(buffer.contents(), mappedByteLength, MADV_DONTNEED)
        if rc == 0 {
            isAdvisedDontNeed = true
        }
        return rc
    }

    /// Advises the kernel to prefetch file-backed pages ahead of an upcoming synthesis pass.
    @discardableResult
    public func adviseWillNeed() -> Int32 {
        isAdvisedDontNeed = false
        return unsafe madvise(buffer.contents(), mappedByteLength, MADV_WILLNEED)
    }

    /// Advises `MADV_WILLNEED` strictly for the coalesced page-aligned `byteRanges`, avoiding
    /// read-ahead of cold tables (such as the 315 MB `text_embedding` table or unused Mimi
    /// encoder weights) during engine wake.
    @discardableResult
    public func adviseWillNeed(byteRanges: [Range<Int>]) -> Int32 {
        isAdvisedDontNeed = false
        let spans = coalescedPageAlignedRanges(byteRanges)
        guard !spans.isEmpty else { return 0 }
        var lastError: Int32 = 0
        for span in spans {
            let rc = unsafe madvise(buffer.contents().advanced(by: span.lowerBound), span.count, MADV_WILLNEED)
            if rc != 0 {
                lastError = rc
            }
        }
        return lastError
    }

    /// Records an awake engine owning GPU residency on this mapping (e.g. shared between
    /// `Metal4MimiDecoder` and `Metal4MimiEncoder`, or `Metal4TalkerEngine` and `Metal4SpeakerEncoder`).
    /// When `willNeedByteRanges` is provided, advises `MADV_WILLNEED` only for those active tensor
    /// pages (leaving cold tables demand-paged).
    func retainResidency(adviseIfFirst: Bool = false, willNeedByteRanges: [Range<Int>]? = nil) {
        activeResidentOwnerCount += 1
        needsDeferredDontNeed = false
        if let ranges = willNeedByteRanges {
            adviseWillNeed(byteRanges: ranges)
        } else if activeResidentOwnerCount == 1 {
            if adviseIfFirst {
                adviseWillNeed()
            } else {
                isAdvisedDontNeed = false
            }
        }
    }

    /// Releases one engine's GPU residency ownership on this mapping. Issues `MADV_DONTNEED`
    /// only on the `1 -> 0` transition when no GPU submission is in flight; otherwise records
    /// a deferred advice to be flushed once the queue drains.
    func releaseResidency(canAdviseDontNeed: Bool) {
        if activeResidentOwnerCount > 0 {
            activeResidentOwnerCount -= 1
        }
        if activeResidentOwnerCount == 0 {
            if canAdviseDontNeed {
                adviseDontNeed()
                needsDeferredDontNeed = false
            } else {
                needsDeferredDontNeed = true
            }
        }
    }

    /// Flushes a deferred `MADV_DONTNEED` once all resident owners are hibernated and the GPU is idle.
    func flushDeferredDontNeedIfIdle(canAdviseDontNeed: Bool) {
        guard activeResidentOwnerCount == 0, needsDeferredDontNeed, canAdviseDontNeed else { return }
        adviseDontNeed()
        needsDeferredDontNeed = false
    }

    /// Reads an aligned FP32 copy of any F32, F16, or BF16 tensor on CPU (for small configs/tests).
    public func readFloatArray(named name: String) throws -> [Float] {
        try unsafe readFloatArray(named: name, from: buffer.contents())
    }
}

extension SafetensorsSource {
    /// The caller supplies this source's live base for the duration of the copy.
    func readFloatArray(named name: String, from base: UnsafeRawPointer) throws -> [Float] {
        let view = try tensor(name)
        let count = view.elementCount
        guard view.byteOffset >= 0,
              view.byteLength >= 0,
              view.byteLength <= fileByteLength - view.byteOffset else {
            throw Metal4Error.invalidSafetensors("Tensor \(name) exceeds file bounds.")
        }
        let raw = unsafe base.advanced(by: view.byteOffset)
        var out = [Float](repeating: 0, count: count)
        switch view.dtype {
        case .f32:
            guard view.byteLength == count * 4 else {
                throw Metal4Error.shapeMismatch("\(name): expected \(count * 4) bytes, got \(view.byteLength)")
            }
            if view.byteLength > 0 {
                out.withUnsafeMutableBytes { dst in
                    if let base = dst.baseAddress {
                        _ = unsafe memcpy(base, raw, view.byteLength)
                    }
                }
            }
        case .f16:
            guard view.byteLength == count * 2 else {
                throw Metal4Error.shapeMismatch("\(name): expected \(count * 2) bytes, got \(view.byteLength)")
            }
            var rawU16 = [UInt16](repeating: 0, count: count)
            if view.byteLength > 0 {
                rawU16.withUnsafeMutableBytes { dst in
                    if let base = dst.baseAddress {
                        _ = unsafe memcpy(base, raw, view.byteLength)
                    }
                }
            }
            for i in 0 ..< count {
                out[i] = Float(Float16(bitPattern: rawU16[i]))
            }
        case .bf16:
            guard view.byteLength == count * 2 else {
                throw Metal4Error.shapeMismatch("\(name): expected \(count * 2) bytes, got \(view.byteLength)")
            }
            var rawU16 = [UInt16](repeating: 0, count: count)
            if view.byteLength > 0 {
                rawU16.withUnsafeMutableBytes { dst in
                    if let base = dst.baseAddress {
                        _ = unsafe memcpy(base, raw, view.byteLength)
                    }
                }
            }
            for i in 0 ..< count {
                out[i] = Float(bitPattern: UInt32(rawU16[i]) << 16)
            }
        default:
            throw Metal4Error.invalidInput("Cannot read dtype \(view.dtype.rawValue) as Float32 for \(name).")
        }
        return out
    }
}

extension MappedSafetensors {
    static func parseHeader(
        headerData: Data,
        dataStart: Int,
        fileLength: Int,
        fileName: String
    ) throws -> [String: SafetensorsTensorView] {
        let jsonObj: Any
        do {
            jsonObj = try JSONSerialization.jsonObject(with: headerData)
        } catch {
            throw Metal4Error.invalidSafetensors("Failed to parse JSON header in \(fileName).")
        }
        guard let root = jsonObj as? [String: Any] else {
            throw Metal4Error.invalidSafetensors("Safetensors header in \(fileName) is not a JSON object.")
        }

        let payloadBytes = fileLength - dataStart
        var result: [String: SafetensorsTensorView] = [:]
        result.reserveCapacity(root.count)
        for (name, value) in root where name != "__metadata__" {
            guard let entry = value as? [String: Any],
                  let dtypeStr = entry["dtype"] as? String,
                  let dtype = SafetensorsDType(rawValue: dtypeStr),
                  let shape = entry["shape"] as? [Int],
                  let offsets = entry["data_offsets"] as? [Int],
                  offsets.count == 2 else {
                throw Metal4Error.invalidSafetensors("Malformed tensor entry '\(name)' in \(fileName).")
            }
            let relStart = offsets[0]
            let relEnd = offsets[1]
            guard relStart >= 0, relEnd >= relStart, relEnd <= payloadBytes else {
                throw Metal4Error.invalidSafetensors(
                    "Out-of-bounds offsets [\(relStart), \(relEnd)] for '\(name)' in \(fileName)."
                )
            }
            let byteLen = relEnd - relStart

            var expectedElements = 1
            for dim in shape {
                guard dim >= 0 else {
                    throw Metal4Error.shapeMismatch("Negative dimension \(dim) in '\(name)' in \(fileName).")
                }
                let (next, overflow) = expectedElements.multipliedReportingOverflow(by: dim)
                guard !overflow else {
                    throw Metal4Error.shapeMismatch("Shape \(shape) overflows element count for '\(name)' in \(fileName).")
                }
                expectedElements = next
            }
            let (expectedBytes, byteOverflow) = expectedElements.multipliedReportingOverflow(by: dtype.byteWidth)
            guard !byteOverflow, expectedBytes == byteLen else {
                throw Metal4Error.shapeMismatch(
                    "'\(name)' shape \(shape) x \(dtype.rawValue) != \(byteLen) bytes in \(fileName)."
                )
            }
            let (absOffset, offsetOverflow) = dataStart.addingReportingOverflow(relStart)
            guard !offsetOverflow else {
                throw Metal4Error.invalidSafetensors("Absolute offset overflow for '\(name)' in \(fileName).")
            }
            result[name] = SafetensorsTensorView(
                name: name,
                dtype: dtype,
                shape: shape,
                byteOffset: absOffset,
                byteLength: byteLen,
                elementCount: expectedElements
            )
        }
        return result
    }
}

/// Copies a small safetensors archive (such as the 29.4 MB AudioSeal generator whose on-disk
/// `dataStart` is `8296`, `mod 16 == 8`) once at load time into a single power-of-two aligned
/// shared `MTLBuffer`, optionally upcasting `F16` / `BF16` tensors to `F32`.
///
/// The source file on disk remains completely unmodified so SHA-256 verification and
/// hard-link deduplication stay intact.
public final class AlignedStagedSafetensors {
    public let url: URL
    public let buffer: any MTLBuffer
    public let residencySet: any MTLResidencySet
    public let tensors: [String: SafetensorsTensorView]

    /// Number of awake engines currently keeping this mapped weight buffer attached to a GPU residency set.
    public private(set) var activeResidentOwnerCount: Int = 0
    /// Whether `MADV_DONTNEED` has been issued for this mapping since its last active resident wake.
    public private(set) var isAdvisedDontNeed: Bool = false
    private var needsDeferredDontNeed: Bool = false

    public init(
        url: URL,
        device: any MTLDevice,
        upcastHalfToFloat32: Bool = true,
        alignment: Int = 256
    ) throws {
        guard alignment > 0, (alignment & (alignment - 1)) == 0 else {
            throw Metal4Error.invalidInput("Alignment \(alignment) must be a positive power of two.")
        }
        if upcastHalfToFloat32 {
            guard alignment >= MemoryLayout<Float>.alignment else {
                throw Metal4Error.invalidInput(
                    "Alignment \(alignment) must be >= \(MemoryLayout<Float>.alignment) when upcasting to Float32."
                )
            }
        }
        self.url = url
        let fileName = url.lastPathComponent
        let mapped = try MappedSafetensors(url: url, device: device)
        let sortedNames = mapped.tensors.keys.sorted()

        func checkedAlignUp(_ value: Int, to align: Int) throws -> Int {
            let mask = align - 1
            let (sum, overflow) = value.addingReportingOverflow(mask)
            guard !overflow else {
                throw Metal4Error.invalidSafetensors("Staging buffer alignment overflow in \(fileName).")
            }
            return sum & ~mask
        }

        var planned: [(name: String, src: SafetensorsTensorView, dstDType: SafetensorsDType, dstOffset: Int, dstBytes: Int)] = []
        planned.reserveCapacity(sortedNames.count)
        var cursor = 0
        for name in sortedNames {
            guard let src = mapped.tensors[name] else { continue }
            let dstDType: SafetensorsDType
            if upcastHalfToFloat32 && (src.dtype == .f16 || src.dtype == .bf16) {
                dstDType = .f32
            } else {
                dstDType = src.dtype
            }
            let (dstBytes, mulOverflow) = src.elementCount.multipliedReportingOverflow(by: dstDType.byteWidth)
            guard !mulOverflow else {
                throw Metal4Error.shapeMismatch("Staged byte size overflow for '\(name)' in \(fileName).")
            }
            let offset = try checkedAlignUp(cursor, to: alignment)
            let (nextCursor, addOverflow) = offset.addingReportingOverflow(dstBytes)
            guard !addOverflow else {
                throw Metal4Error.invalidSafetensors("Staging buffer total size overflow in \(fileName).")
            }
            planned.append((name, src, dstDType, offset, dstBytes))
            cursor = nextCursor
        }

        let totalBytes = try MappedSafetensors.bufferLength(
            byteCount: max(alignment, cursor), alignment: alignment, deviceLimit: device.maxBufferLength
        )
        guard let stagedBuf = device.makeBuffer(
            length: totalBytes,
            options: [.storageModeShared, .hazardTrackingModeUntracked]
        ) else {
            throw Metal4Error.resourceCreationFailed(
                "Metal could not allocate the \(totalBytes)-byte weight staging buffer."
            )
        }
        guard stagedBuf.length >= totalBytes else {
            throw Metal4Error.resourceCreationFailed("Staged weight buffer is shorter than requested.")
        }
        stagedBuf.label = "Vocello.StagedSafetensors.\(fileName)"

        let srcBase = unsafe mapped.buffer.contents()
        let dstBase = unsafe stagedBuf.contents()
        var outViews: [String: SafetensorsTensorView] = [:]
        outViews.reserveCapacity(planned.count)

        for item in planned {
            let srcPtr = unsafe srcBase.advanced(by: item.src.byteOffset)
            let dstPtr = unsafe dstBase.advanced(by: item.dstOffset)
            if item.dstDType == item.src.dtype {
                if item.dstBytes > 0 {
                    _ = unsafe memcpy(dstPtr, srcPtr, item.dstBytes)
                }
            } else if item.src.dtype == .f16 && item.dstDType == .f32 {
                let count = item.src.elementCount
                var rawU16 = [UInt16](repeating: 0, count: count)
                if item.src.byteLength > 0 {
                    rawU16.withUnsafeMutableBytes { tmp in
                        if let tmpBase = tmp.baseAddress {
                            _ = unsafe memcpy(tmpBase, srcPtr, item.src.byteLength)
                        }
                    }
                }
                let f32Out = unsafe dstPtr.bindMemory(to: Float.self, capacity: count)
                for i in 0 ..< count {
                    unsafe f32Out[i] = Float(Float16(bitPattern: rawU16[i]))
                }
            } else if item.src.dtype == .bf16 && item.dstDType == .f32 {
                let count = item.src.elementCount
                var rawU16 = [UInt16](repeating: 0, count: count)
                if item.src.byteLength > 0 {
                    rawU16.withUnsafeMutableBytes { tmp in
                        if let tmpBase = tmp.baseAddress {
                            _ = unsafe memcpy(tmpBase, srcPtr, item.src.byteLength)
                        }
                    }
                }
                let f32Out = unsafe dstPtr.bindMemory(to: Float.self, capacity: count)
                for i in 0 ..< count {
                    unsafe f32Out[i] = Float(bitPattern: UInt32(rawU16[i]) << 16)
                }
            } else {
                throw Metal4Error.invalidInput(
                    "Unsupported staging conversion \(item.src.dtype.rawValue) -> \(item.dstDType.rawValue) for \(item.name)."
                )
            }
            outViews[item.name] = SafetensorsTensorView(
                name: item.name,
                dtype: item.dstDType,
                shape: item.src.shape,
                byteOffset: item.dstOffset,
                byteLength: item.dstBytes,
                elementCount: item.src.elementCount
            )
        }

        // Advise the kernel it can drop the temporary mmap file pages immediately.
        mapped.adviseDontNeed()

        let resDesc = MTLResidencySetDescriptor()
        resDesc.label = "Vocello.StagedResidency.\(fileName)"
        resDesc.initialCapacity = 2
        let resSet: any MTLResidencySet
        do {
            resSet = try device.makeResidencySet(descriptor: resDesc)
        } catch {
            throw Metal4Error.resourceCreationFailed("makeResidencySet failed for \(fileName)")
        }
        resSet.addAllocation(stagedBuf)
        resSet.commit()

        self.buffer = stagedBuf
        self.residencySet = resSet
        self.tensors = outViews
    }

    public func tensor(_ name: String) throws -> SafetensorsTensorView {
        guard let view = tensors[name] else {
            throw Metal4Error.missingTensor(name)
        }
        return view
    }

    public func gpuAddress(for name: String) throws -> UInt64 {
        let view = try tensor(name)
        return buffer.gpuAddress + UInt64(view.byteOffset)
    }

    /// Descriptors from another mapping can have the same name at an
    /// incompatible offset. Only resolve an exact local descriptor.
    public func gpuAddress(for view: SafetensorsTensorView) throws -> UInt64 {
        let local = try tensor(view.name)
        guard local == view else {
            throw Metal4Error.invalidSafetensors("Tensor descriptor does not match this buffer.")
        }
        return buffer.gpuAddress + UInt64(local.byteOffset)
    }
}
