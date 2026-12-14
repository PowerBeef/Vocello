import CryptoKit
import Darwin
import Foundation
import Metal

/// Purgable, iCloud-Backup-excluded, read-only `MAP_SHARED` derived weight cache for
/// `Metal4MimiDecoder` (Phase 5 / RF-57).
///
/// Self-contained decoder weight store: packs Mimi's dense 2D/3D matrix weights (`Linear`,
/// `Conv1d` with `inChannels >= 16 && outChannels >= 16`, and `ConvTranspose1d`) pre-transposed
/// into NAX/SIMD-contiguous `[K, outChannels, inChannels]` IEEE `Float16` layout, alongside
/// verbatim bit-identical FP32 copies of all remaining decoder tensors (RVQ codebooks, biases,
/// norms, layer-scales, depthwise conv, and `outputConv`). Because every decoder tensor lives in
/// this single file, a warm decoder only reads the source header, fingerprint slices
/// and the small SnakeBeta arrays. Cold conversion borrows a read-only CPU mapping.
///
/// Memory and App Store compliance:
/// - Stored under `Library/Caches/...` with `NSURLIsExcludedFromBackupKey = true` (Guideline 2.23).
/// - Built atomically via a unique temp file + `fsync` + checked `close` + `rename`, using a
///   bounded 4 MiB staging buffer, then opened `O_RDONLY` + `mmap(PROT_READ, MAP_SHARED)` with
///   `deallocator: { munmap }`. Clean file-backed pages are reclaimable. Measure the
///   process footprint separately from the allocation size.
/// - Metadata and per-tensor boundary payload slices (first and last 4 KiB of every tensor)
///   are covered by a SHA-256 integrity digest verified on every open so torn writes or
///   corrupted files fail closed and atomically rebuild.
internal final class Metal4MimiDerivedWeightsCache {
    enum LayoutKind: UInt32 {
        /// `[outF, inF]` -> `[outF, inF]` row-major `half`.
        case linear = 1
        /// PyTorch `[outC, inC, K]` -> `[K, outC, inC]` row-major `half`.
        case conv1d = 2
        /// PyTorch `[inC, outC, K]` -> `[K, outC, inC]` row-major `half`.
        case convTranspose1d = 3
        /// Verbatim bit-identical FP32 bytes (RVQ codebooks, biases, norms, scales, dwConv, outputConv).
        case rawF32 = 4
    }

    struct TensorSpec {
        let name: String
        let kind: LayoutKind
        let dim0: Int // outF | outC | outC | elemCount
        let dim1: Int // inF  | inC  | inC  | 1
        let dim2: Int // 1    | K    | K    | 1
        let sourceView: SafetensorsTensorView

        func validatedCounts() throws -> (elementCount: Int, storedByteLength: Int, fp32ByteLength: Int) {
            guard dim0 > 0, dim1 > 0, dim2 > 0,
                  UInt32(exactly: dim0) != nil,
                  UInt32(exactly: dim1) != nil,
                  UInt32(exactly: dim2) != nil else {
                throw Metal4Error.invalidInput("Mimi derived FP16 spec \(name) has invalid dimensions.")
            }
            let (d01, ovf1) = dim0.multipliedReportingOverflow(by: dim1)
            guard !ovf1 else {
                throw Metal4Error.invalidInput("Mimi derived FP16 spec \(name) dimensions overflow Int.")
            }
            let (elems, ovf2) = d01.multipliedReportingOverflow(by: dim2)
            guard !ovf2, elems > 0 else {
                throw Metal4Error.invalidInput("Mimi derived FP16 spec \(name) element count overflows Int.")
            }
            let (fp16Bytes, ovf3) = elems.multipliedReportingOverflow(by: MemoryLayout<UInt16>.stride)
            let (fp32Bytes, ovf4) = elems.multipliedReportingOverflow(by: MemoryLayout<Float>.stride)
            guard !ovf3, !ovf4 else {
                throw Metal4Error.invalidInput("Mimi derived FP16 spec \(name) byte length overflows Int.")
            }
            let storedBytes = (kind == .rawF32) ? fp32Bytes : fp16Bytes
            return (elems, storedBytes, fp32Bytes)
        }
    }

    private static let magic: UInt64 = 0x5643_4C4D_4631_3601 // "VCLMF16\x01"
    private static let formatVersion: UInt32 = 2
    private static let headerBytes = 64
    private static let directoryEntryBytes = 48
    private static let payloadSliceBytes = 4_096

    let cacheFileURL: URL
    let buffer: any MTLBuffer
    let mappedByteLength: Int
    let offsetsByName: [String: Int]
    let wasCacheHit: Bool

    private init(
        cacheFileURL: URL,
        buffer: any MTLBuffer,
        mappedByteLength: Int,
        offsetsByName: [String: Int],
        wasCacheHit: Bool
    ) {
        self.cacheFileURL = cacheFileURL
        self.buffer = buffer
        self.mappedByteLength = mappedByteLength
        self.offsetsByName = offsetsByName
        self.wasCacheHit = wasCacheHit
    }

    static func openOrBuild(
        mapped: any SafetensorsSource,
        specs: [TensorSpec],
        directoryURL: URL,
        device: any MTLDevice
    ) throws -> Metal4MimiDerivedWeightsCache {
        try unsafe openOrBuild(mapped: mapped, specs: specs, directoryURL: directoryURL, device: device) { fd, length in
            unsafe mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0)
        }
    }

    // A successful mapping transfers ownership to the loader. The callback must
    // return a read-only mmap of this descriptor, or the syscall failure result.
    static func openOrBuild(
        mapped: any SafetensorsSource, specs: [TensorSpec], directoryURL: URL, device: any MTLDevice,
        mapCache: (Int32, Int) -> UnsafeMutableRawPointer?
    ) throws -> Metal4MimiDerivedWeightsCache {
        guard !specs.isEmpty else {
            throw Metal4Error.invalidInput("Mimi derived FP16 cache requires at least one tensor spec.")
        }
        try validateSpecs(specs, against: mapped)
        let layout = try plannedLayout(specs)
        let alignedLen = try MappedSafetensors.bufferLength(
            byteCount: layout.totalFileBytes, alignment: Int(getpagesize()), deviceLimit: device.maxBufferLength
        )
        try ensureExcludedCacheDirectory(directoryURL)

        let fingerprint = try computeSourceFingerprint(mapped: mapped, specs: specs)
        let finalURL = directoryURL.appendingPathComponent(fileName(fingerprint, version: formatVersion))
        // Recover scratch space before a miss can fail for lack of storage.
        // A hot open also retires leftovers from a previous interrupted build.
        pruneStaleFiles(
            in: directoryURL,
            currentName: finalURL.lastPathComponent,
            obsoleteName: try obsoleteFileName(mapped: mapped, specs: specs)
        )

        if let existing = try unsafe tryOpenValidated(
            url: finalURL,
            expectedFingerprint: fingerprint,
            layout: layout, alignedLen: alignedLen,
            specs: specs,
            device: device,
            wasCacheHit: true, mapCache: mapCache
        ) {
            try (mapped as? SafetensorsFile)?.checkUnchanged()
            return existing
        }

        try unsafe mapped.withSourceMapping { base in
            try unsafe buildAtomically(
                srcBase: base, file: mapped as? SafetensorsFile, layout: layout, specs: specs,
                fingerprint: fingerprint, directoryURL: directoryURL, finalURL: finalURL
            )
        }
        guard let opened = try unsafe tryOpenValidated(
            url: finalURL,
            expectedFingerprint: fingerprint,
            layout: layout, alignedLen: alignedLen,
            specs: specs,
            device: device,
            wasCacheHit: false, mapCache: mapCache
        ) else {
            throw Metal4Error.resourceCreationFailed("Failed to reopen newly built Mimi derived FP16 weight cache.")
        }
        return opened
    }

    func adviseWillNeed() {
        _ = unsafe madvise(buffer.contents(), mappedByteLength, MADV_WILLNEED)
    }

    func adviseDontNeed(canAdvise: Bool) {
        guard canAdvise else { return }
        _ = unsafe madvise(buffer.contents(), mappedByteLength, MADV_DONTNEED)
    }

    // MARK: - Spec Validation

    private static func validateSpecs(
        _ specs: [TensorSpec],
        against mapped: any SafetensorsSource
    ) throws {
        var seenNames = Set<String>()
        seenNames.reserveCapacity(specs.count)
        for spec in specs {
            guard seenNames.insert(spec.name).inserted else {
                throw Metal4Error.invalidInput("Duplicate Mimi derived FP16 spec for \(spec.name).")
            }
            let (_, _, fp32Bytes) = try spec.validatedCounts()
            let view = spec.sourceView
            guard mapped.tensors[spec.name] == view else {
                throw Metal4Error.invalidInput("Mimi source tensor descriptor mismatch.")
            }
            guard view.dtype == .f32 else {
                throw Metal4Error.invalidInput("Mimi derived FP16 source \(spec.name) must be F32.")
            }
            guard view.byteOffset >= 0, (view.byteOffset & 3) == 0 else {
                throw Metal4Error.invalidInput("Mimi derived FP16 source \(spec.name) offset is not 4-byte aligned.")
            }
            guard view.byteLength == fp32Bytes else {
                throw Metal4Error.invalidInput("Mimi derived FP16 source \(spec.name) byte length mismatch.")
            }
            let (endOff, endOvf) = view.byteOffset.addingReportingOverflow(view.byteLength)
            guard !endOvf, endOff <= mapped.fileByteLength else {
                throw Metal4Error.invalidInput("Mimi derived FP16 source \(spec.name) exceeds safetensors bounds.")
            }
        }
    }

    // MARK: - Directory & Backup Exclusion (Guideline 2.23)

    private static func ensureExcludedCacheDirectory(_ directoryURL: URL) throws {
        let dirName = directoryURL.lastPathComponent
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = directoryURL
            try mutableURL.setResourceValues(values)
        } catch {
            throw Metal4Error.resourceCreationFailed(
                "Failed to prepare backup-excluded cache directory \(dirName)."
            )
        }
    }

    private static func excludeFileFromBackup(_ fileURL: URL) throws {
        let fileName = fileURL.lastPathComponent
        do {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableURL = fileURL
            try mutableURL.setResourceValues(values)
        } catch {
            throw Metal4Error.resourceCreationFailed(
                "Failed to set backup-exclusion attribute on \(fileName)."
            )
        }
    }

    private static func fileName(_ fingerprint: [UInt8], version: UInt32) -> String {
        let digits = Array("0123456789abcdef")
        var prefix = ""
        for byte in fingerprint.prefix(8) {
            prefix.append(digits[Int(byte >> 4)])
            prefix.append(digits[Int(byte & 0x0f)])
        }
        return "mimi-dec-fp16-v\(version)-\(prefix).bin"
    }

    /// v1 used the same source and layout ordering but omitted the FP32 copies.
    /// Recreate its exact key so another model's older cache stays untouched.
    static func obsoleteFileName(mapped: any SafetensorsSource, specs: [TensorSpec]) throws -> String? {
        let oldSpecs = specs.filter { $0.kind != .rawF32 }
        guard !oldSpecs.isEmpty else { return nil }
        return try fileName(computeSourceFingerprint(mapped: mapped, specs: oldSpecs, version: 1), version: 1)
    }

    private static func pruneStaleFiles(in directoryURL: URL, currentName: String, obsoleteName: String?) {
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        let cutoff = Date().addingTimeInterval(-60)
        func removeOldFile(_ url: URL) {
            guard let attributes = try? url.resourceValues(forKeys: keys),
                  attributes.isRegularFile == true, attributes.isSymbolicLink == false,
                  let modified = attributes.contentModificationDate, modified < cutoff else { return }
            // A single-file unlink cannot recurse through a replacement directory.
            _ = unsafe unlink(url.path)
        }

        if let obsoleteName {
            removeOldFile(directoryURL.appendingPathComponent(obsoleteName))
        }
        guard let entries = FileManager.default.enumerator(
            at: directoryURL, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]
        ) else { return }
        let prefixes = [currentName, obsoleteName].compactMap { $0 }.map { $0 + "." }
        for case let url as URL in entries.prefix(256) {
            let name = url.lastPathComponent
            guard name.hasSuffix(".tmp"), let prefix = prefixes.first(where: { name.hasPrefix($0) }) else { continue }
            let parts = name.dropFirst(prefix.count).dropLast(4).split(
                separator: "-", maxSplits: 1, omittingEmptySubsequences: false
            )
            guard parts.count == 2, let pid = pid_t(parts[0]), pid > 0, pid != getpid(),
                  String(pid) == parts[0], UUID(uuidString: String(parts[1])) != nil else { continue }
            #if os(macOS)
            // Desktop hosts can build simultaneously. Signal zero checks existence
            // without sending a signal. Ambiguous ownership is never pruned.
            guard kill(pid, 0) == -1, errno == ESRCH else { continue }
            #endif
            removeOldFile(url)
        }
    }

    // MARK: - Fingerprint & Integrity Hashing

    private static func hashName64(_ name: String) -> UInt64 {
        var digest = SHA256()
        digest.update(data: Data(name.utf8))
        let bytes = Array(digest.finalize())
        var out: UInt64 = 0
        for i in 0 ..< 8 {
            out |= UInt64(bytes[i]) << (i * 8)
        }
        return out
    }

    private static func computeSourceFingerprint(
        mapped: any SafetensorsSource,
        specs: [TensorSpec],
        version: UInt32 = formatVersion
    ) throws -> [UInt8] {
        var hasher = SHA256()
        hasher.update(data: Data("vocello-mimi-dec-fp16-v\(version)".utf8))
        var fileLen = UInt64(mapped.fileByteLength).littleEndian
        var dataStart = UInt64(mapped.dataStart).littleEndian
        withUnsafeBytes(of: &fileLen) { unsafe hasher.update(bufferPointer: $0) }
        withUnsafeBytes(of: &dataStart) { unsafe hasher.update(bufferPointer: $0) }

        let headerLen = min(mapped.dataStart, mapped.fileByteLength)
        if headerLen > 0 {
            hasher.update(data: try mapped.readBytes(at: 0, count: headerLen))
        }
        let payloadLen = max(0, mapped.fileByteLength - headerLen)
        let sampleLen = min(payloadSliceBytes, payloadLen)
        if sampleLen > 0 {
            let starts = [
                headerLen,
                headerLen + max(0, (payloadLen - sampleLen) / 2),
                headerLen + max(0, payloadLen - sampleLen),
            ]
            for off in starts {
                hasher.update(data: try mapped.readBytes(at: off, count: sampleLen))
            }
        }
        for spec in specs {
            hasher.update(data: Data(spec.name.utf8))
            var tuple: (UInt32, UInt32, UInt32, UInt32, UInt64, UInt64) = (
                spec.kind.rawValue.littleEndian,
                UInt32(spec.dim0).littleEndian,
                UInt32(spec.dim1).littleEndian,
                UInt32(spec.dim2).littleEndian,
                UInt64(spec.sourceView.byteOffset).littleEndian,
                UInt64(spec.sourceView.byteLength).littleEndian
            )
            withUnsafeBytes(of: &tuple) { unsafe hasher.update(bufferPointer: $0) }
        }
        return Array(hasher.finalize())
    }

    /// Computes a fast (`< 0.3 ms`) integrity checksum covering the header `[0..<56]`, directory
    /// table, and the leading and trailing 4 KiB slices of every tensor payload.
    private static func computeIntegrityChecksum(
        fileBase: UnsafeRawPointer,
        dirTotalBytes: Int,
        tensorRanges: [(offset: Int, length: Int)]
    ) -> UInt64 {
        var hasher = SHA256()
        unsafe hasher.update(bufferPointer: UnsafeRawBufferPointer(start: fileBase, count: 56))
        unsafe hasher.update(
            bufferPointer: UnsafeRawBufferPointer(start: fileBase.advanced(by: headerBytes), count: dirTotalBytes)
        )
        for range in tensorRanges {
            let leadLen = min(payloadSliceBytes, range.length)
            if leadLen > 0 {
                unsafe hasher.update(
                    bufferPointer: UnsafeRawBufferPointer(start: fileBase.advanced(by: range.offset), count: leadLen)
                )
            }
            if range.length > payloadSliceBytes {
                let tailStart = range.offset + range.length - payloadSliceBytes
                unsafe hasher.update(
                    bufferPointer: UnsafeRawBufferPointer(
                        start: fileBase.advanced(by: tailStart),
                        count: payloadSliceBytes
                    )
                )
            }
        }
        let digest = Array(hasher.finalize())
        var checksum: UInt64 = 0
        for i in 0 ..< 8 {
            checksum |= UInt64(digest[i]) << (i * 8)
        }
        return checksum
    }

    private static func checkedAlign16(_ value: Int) -> Int? {
        guard value >= 0 else { return nil }
        let (sum, ovf) = value.addingReportingOverflow(15)
        guard !ovf else { return nil }
        return sum & ~15
    }

    // MARK: - Open & Validate Existing Read-Only MAP_SHARED Cache

    private static func tryOpenValidated(
        url: URL,
        expectedFingerprint: [UInt8],
        layout: Layout, alignedLen: Int,
        specs: [TensorSpec],
        device: any MTLDevice,
        wasCacheHit: Bool, mapCache: (Int32, Int) -> UnsafeMutableRawPointer?
    ) throws -> Metal4MimiDerivedWeightsCache? {
        // Opening a stale non-regular entry must reach the file-type check without waiting.
        let fd = unsafe open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw Metal4Error.ioFailed(fileName: url.lastPathComponent, posixErrno: code)
        }
        defer { _ = close(fd) }

        var st = stat()
        guard unsafe fstat(fd, &st) == 0 else {
            let code = errno
            throw Metal4Error.ioFailed(fileName: url.lastPathComponent, posixErrno: code)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG,
              let fileLen = Int(exactly: st.st_size),
              fileLen == layout.totalFileBytes else {
            return nil
        }

        let dirTotalBytes = layout.dirTotalBytes
        let expectedDataStart = layout.dataStart

        guard let mappedPtr = unsafe mapCache(fd, alignedLen),
              unsafe mappedPtr != MAP_FAILED else {
            // A retry as a miss would map the larger source and repeat conversion.
            let code = errno
            throw Metal4Error.ioFailed(fileName: url.lastPathComponent, posixErrno: code)
        }

        func readU32(_ off: Int) -> UInt32 {
            var val: UInt32 = 0
            _ = unsafe memcpy(&val, mappedPtr.advanced(by: off), 4)
            return UInt32(littleEndian: val)
        }
        func readU64(_ off: Int) -> UInt64 {
            var val: UInt64 = 0
            _ = unsafe memcpy(&val, mappedPtr.advanced(by: off), 8)
            return UInt64(littleEndian: val)
        }

        let fileMagic = readU64(0)
        let fileVersion = readU32(8)
        let fileEntries = readU32(12)
        let payloadBytes = readU64(16)
        let storedChecksum = readU64(56)

        // Overflow-safe check: `fileLen >= expectedDataStart` is already verified above.
        guard fileMagic == magic,
              fileVersion == formatVersion,
              Int(fileEntries) == specs.count,
              payloadBytes == UInt64(fileLen - expectedDataStart) else {
            _ = unsafe munmap(mappedPtr, alignedLen)
            return nil
        }

        var fileFingerprint = [UInt8](repeating: 0, count: 32)
        fileFingerprint.withUnsafeMutableBytes { dst in
            if let dstBase = dst.baseAddress {
                _ = unsafe memcpy(dstBase, mappedPtr.advanced(by: 24), 32)
            }
        }
        guard fileFingerprint == expectedFingerprint else {
            _ = unsafe munmap(mappedPtr, alignedLen)
            return nil
        }

        // Validate every directory entry (overflow-safe) BEFORE hashing payload slices.
        var offsets: [String: Int] = [:]
        offsets.reserveCapacity(specs.count)
        var tensorRanges: [(offset: Int, length: Int)] = []
        tensorRanges.reserveCapacity(specs.count)
        for (i, spec) in specs.enumerated() {
            guard let (_, expectedStoredBytes, _) = try? spec.validatedCounts() else {
                _ = unsafe munmap(mappedPtr, alignedLen)
                return nil
            }
            let entryBase = headerBytes + i * directoryEntryBytes
            let nameHash = readU64(entryBase + 0)
            let byteOffset = readU64(entryBase + 8)
            let byteLength = readU64(entryBase + 16)
            let d0 = readU32(entryBase + 24)
            let d1 = readU32(entryBase + 28)
            let d2 = readU32(entryBase + 32)
            let kindRaw = readU32(entryBase + 36)
            let (endOffset, endOvf) = byteOffset.addingReportingOverflow(byteLength)
            guard nameHash == hashName64(spec.name),
                  kindRaw == spec.kind.rawValue,
                  Int(d0) == spec.dim0,
                  Int(d1) == spec.dim1,
                  Int(d2) == spec.dim2,
                  byteLength == UInt64(expectedStoredBytes),
                  byteOffset == UInt64(layout.offsets[i]),
                  (byteOffset & 15) == 0,
                  !endOvf,
                  endOffset <= UInt64(fileLen),
                  let intOffset = Int(exactly: byteOffset) else {
                _ = unsafe munmap(mappedPtr, alignedLen)
                return nil
            }
            offsets[spec.name] = intOffset
            tensorRanges.append((offset: intOffset, length: expectedStoredBytes))
        }

        let computedChecksum = unsafe computeIntegrityChecksum(
            fileBase: mappedPtr,
            dirTotalBytes: dirTotalBytes,
            tensorRanges: tensorRanges
        )
        guard computedChecksum == storedChecksum else {
            _ = unsafe munmap(mappedPtr, alignedLen)
            return nil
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
            throw Metal4Error.resourceCreationFailed("Failed to map the verified Mimi cache.")
        }
        guard mtlBuf.length >= alignedLen else {
            throw Metal4Error.resourceCreationFailed("Truncated mapped Mimi cache.")
        }
        mtlBuf.label = "Vocello.MimiDec.DerivedFP16"
        return Metal4MimiDerivedWeightsCache(
            cacheFileURL: url,
            buffer: mtlBuf,
            mappedByteLength: alignedLen,
            offsetsByName: offsets,
            wasCacheHit: wasCacheHit
        )
    }

    // MARK: - Atomic Build (Pre-Transposed `[K, outC, inC]` FP16)

    private struct Layout {
        let count: UInt32
        let dirTotalBytes: Int
        let dataStart: Int
        let totalFileBytes: Int
        let offsets: [Int]
        let lengths: [Int]
        let counts: [Int]
    }

    private static func plannedLayout(_ specs: [TensorSpec]) throws -> Layout {
        guard let specCountU32 = UInt32(exactly: specs.count) else {
            throw Metal4Error.invalidInput("Mimi derived cache tensor count overflows UInt32.")
        }
        let (dirTotalBytes, dirOvf) = specs.count.multipliedReportingOverflow(by: directoryEntryBytes)
        guard !dirOvf else {
            throw Metal4Error.invalidInput("Mimi derived cache directory size overflows Int.")
        }
        let (metaRaw, metaOvf) = headerBytes.addingReportingOverflow(dirTotalBytes)
        guard !metaOvf, let dataStart = checkedAlign16(metaRaw) else {
            throw Metal4Error.invalidInput("Mimi derived cache header alignment overflows Int.")
        }

        var layoutOffsets: [Int] = []
        var tensorLengths: [Int] = []
        var tensorElemCounts: [Int] = []
        layoutOffsets.reserveCapacity(specs.count)
        tensorLengths.reserveCapacity(specs.count)
        tensorElemCounts.reserveCapacity(specs.count)
        var cursor = dataStart
        for spec in specs {
            let (elems, storedBytes, _) = try spec.validatedCounts()
            guard let alignedCursor = checkedAlign16(cursor) else {
                throw Metal4Error.invalidInput("Mimi derived FP16 cache offset alignment overflows Int.")
            }
            cursor = alignedCursor
            layoutOffsets.append(cursor)
            tensorLengths.append(storedBytes)
            tensorElemCounts.append(elems)
            let (nextCursor, ovf) = cursor.addingReportingOverflow(storedBytes)
            guard !ovf else {
                throw Metal4Error.invalidInput("Mimi derived FP16 cache total size overflows Int.")
            }
            cursor = nextCursor
        }
        guard let totalFileBytes = checkedAlign16(cursor) else {
            throw Metal4Error.invalidInput("Mimi derived FP16 cache total aligned size overflows Int.")
        }
        return Layout(
            count: specCountU32, dirTotalBytes: dirTotalBytes, dataStart: dataStart,
            totalFileBytes: totalFileBytes, offsets: layoutOffsets, lengths: tensorLengths, counts: tensorElemCounts
        )
    }

    private static func buildAtomically(
        srcBase: UnsafeRawPointer,
        file: SafetensorsFile?,
        layout: Layout,
        specs: [TensorSpec],
        fingerprint: [UInt8],
        directoryURL: URL,
        finalURL: URL
    ) throws {
        let specCountU32 = layout.count
        let dirTotalBytes = layout.dirTotalBytes
        let dataStart = layout.dataStart
        let layoutOffsets = layout.offsets
        let tensorLengths = layout.lengths
        let tensorElemCounts = layout.counts
        let totalFileBytes = layout.totalFileBytes
        let payloadBytes = totalFileBytes - dataStart

        // Build header (checksum placeholder 0 at offset 56, patched via pwrite after streaming) + directory table.
        var meta = Data(count: dataStart)
        unsafe meta.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            func writeU32(_ off: Int, _ v: UInt32) {
                var le = v.littleEndian
                _ = unsafe memcpy(base.advanced(by: off), &le, 4)
            }
            func writeU64(_ off: Int, _ v: UInt64) {
                var le = v.littleEndian
                _ = unsafe memcpy(base.advanced(by: off), &le, 8)
            }
            writeU64(0, magic)
            writeU32(8, formatVersion)
            writeU32(12, specCountU32)
            writeU64(16, UInt64(payloadBytes))
            fingerprint.withUnsafeBytes { fp in
                if let fpBase = fp.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: 24), fpBase, 32)
                }
            }
            writeU64(56, 0)
            for (i, spec) in specs.enumerated() {
                let entryBase = headerBytes + i * directoryEntryBytes
                writeU64(entryBase + 0, hashName64(spec.name))
                writeU64(entryBase + 8, UInt64(layoutOffsets[i]))
                writeU64(entryBase + 16, UInt64(tensorLengths[i]))
                writeU32(entryBase + 24, UInt32(spec.dim0))
                writeU32(entryBase + 28, UInt32(spec.dim1))
                writeU32(entryBase + 32, UInt32(spec.dim2))
                writeU32(entryBase + 36, spec.kind.rawValue)
                writeU64(entryBase + 40, 0)
            }
        }

        let tmpName = "\(finalURL.lastPathComponent).\(getpid())-\(UUID().uuidString).tmp"
        let tmpURL = directoryURL.appendingPathComponent(tmpName)
        let fd = unsafe open(tmpURL.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: errno)
        }

        var fdClosed = false
        var cleanupTemp = true
        defer {
            if !fdClosed {
                _ = close(fd)
            }
            if cleanupTemp {
                _ = unsafe unlink(tmpURL.path)
            }
        }

        func writeAll(_ ptr: UnsafeRawPointer, count: Int) throws {
            var written = 0
            while written < count {
                let n = unsafe write(fd, ptr.advanced(by: written), count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: errno)
                }
                if n == 0 {
                    throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: EIO)
                }
                written += n
            }
        }

        // Incremental integrity hasher matching `computeIntegrityChecksum`:
        // header [0..<56] + directory table + first & last 4 KiB of every tensor payload.
        var integrityHasher = SHA256()
        unsafe meta.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                unsafe integrityHasher.update(bufferPointer: UnsafeRawBufferPointer(start: base, count: 56))
                unsafe integrityHasher.update(
                    bufferPointer: UnsafeRawBufferPointer(start: base.advanced(by: headerBytes), count: dirTotalBytes)
                )
            }
        }

        try unsafe meta.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                try unsafe writeAll(base, count: raw.count)
            }
        }

        let zeroPad = [UInt8](repeating: 0, count: 16)
        // Bounded 2M-element (4 MiB) reusable staging buffer keeps temporary dirty RAM tiny.
        var chunkBuf = [UInt16]()
        let maxChunkElems = 2_097_152
        chunkBuf.reserveCapacity(min(maxChunkElems, tensorElemCounts.max() ?? 1024))
        var tailWindow = Data()
        tailWindow.reserveCapacity(payloadSliceBytes)

        @inline(__always)
        func convertToFP16Bits(_ value: Float, tensorName: String) throws -> UInt16 {
            let h = Float16(value)
            guard h.isFinite else {
                throw Metal4Error.invalidInput(
                    "Mimi weight \(tensorName) overflows or is non-finite in Float16."
                )
            }
            return h.bitPattern
        }

        var fileCursor = dataStart
        for (idx, spec) in specs.enumerated() {
            let targetOff = layoutOffsets[idx]
            if targetOff > fileCursor {
                let padLen = targetOff - fileCursor
                try zeroPad.withUnsafeBytes { raw in
                    if let base = raw.baseAddress {
                        try unsafe writeAll(base, count: padLen)
                    }
                }
                fileCursor = targetOff
            }

            let expectedBytes = tensorLengths[idx]
            var tensorBytesWritten = 0
            tailWindow.removeAll(keepingCapacity: true)

            func writeAndHashBytes(_ base: UnsafeRawPointer, count: Int) throws {
                guard count > 0 else { return }
                try unsafe writeAll(base, count: count)

                // Feed leading 4 KiB of this tensor into `integrityHasher`.
                if tensorBytesWritten < payloadSliceBytes {
                    let leadNeed = min(count, payloadSliceBytes - tensorBytesWritten)
                    unsafe integrityHasher.update(
                        bufferPointer: UnsafeRawBufferPointer(start: base, count: leadNeed)
                    )
                }
                // Track trailing 4 KiB of this tensor (when total tensor bytes > 4 KiB).
                if expectedBytes > payloadSliceBytes {
                    if count >= payloadSliceBytes {
                        tailWindow.removeAll(keepingCapacity: true)
                        unsafe tailWindow.append(
                            contentsOf: UnsafeRawBufferPointer(
                                start: base.advanced(by: count - payloadSliceBytes),
                                count: payloadSliceBytes
                            )
                        )
                    } else {
                        let overflow = (tailWindow.count + count) - payloadSliceBytes
                        if overflow > 0 {
                            tailWindow.removeFirst(overflow)
                        }
                        unsafe tailWindow.append(
                            contentsOf: UnsafeRawBufferPointer(start: base, count: count)
                        )
                    }
                }
                tensorBytesWritten += count
            }

            func flushChunk() throws {
                guard !chunkBuf.isEmpty else { return }
                try chunkBuf.withUnsafeBytes { raw in
                    guard let base = raw.baseAddress else { return }
                    try unsafe writeAndHashBytes(base, count: raw.count)
                }
                chunkBuf.removeAll(keepingCapacity: true)
            }

            let elemCount = tensorElemCounts[idx]
            let tensorRawPtr = unsafe srcBase.advanced(by: spec.sourceView.byteOffset)

            switch spec.kind {
            case .linear:
                let srcPtr = unsafe tensorRawPtr.bindMemory(to: Float.self, capacity: elemCount)
                for i in 0 ..< elemCount {
                    chunkBuf.append(try convertToFP16Bits(unsafe srcPtr[i], tensorName: spec.name))
                    if chunkBuf.count >= maxChunkElems { try flushChunk() }
                }

            case .conv1d:
                let srcPtr = unsafe tensorRawPtr.bindMemory(to: Float.self, capacity: elemCount)
                // Source: [outC, inC, K] -> Dest: [K, outC, inC]
                let outC = spec.dim0
                let inC = spec.dim1
                let kSize = spec.dim2
                if kSize == 1 {
                    for i in 0 ..< elemCount {
                        chunkBuf.append(try convertToFP16Bits(unsafe srcPtr[i], tensorName: spec.name))
                        if chunkBuf.count >= maxChunkElems { try flushChunk() }
                    }
                } else {
                    for k in 0 ..< kSize {
                        for co in 0 ..< outC {
                            let rowBase = (co * inC) * kSize + k
                            for ci in 0 ..< inC {
                                let val = unsafe srcPtr[rowBase + ci * kSize]
                                chunkBuf.append(try convertToFP16Bits(val, tensorName: spec.name))
                                if chunkBuf.count >= maxChunkElems { try flushChunk() }
                            }
                        }
                    }
                }

            case .convTranspose1d:
                let srcPtr = unsafe tensorRawPtr.bindMemory(to: Float.self, capacity: elemCount)
                // Source: [inC, outC, K] -> Dest: [K, outC, inC]
                let outC = spec.dim0
                let inC = spec.dim1
                let kSize = spec.dim2
                let ciStride = outC * kSize
                for k in 0 ..< kSize {
                    for co in 0 ..< outC {
                        let colBase = co * kSize + k
                        for ci in 0 ..< inC {
                            let val = unsafe srcPtr[ci * ciStride + colBase]
                            chunkBuf.append(try convertToFP16Bits(val, tensorName: spec.name))
                            if chunkBuf.count >= maxChunkElems { try flushChunk() }
                        }
                    }
                }

            case .rawF32:
                // Verbatim bit-identical FP32 copy in bounded 4 MiB chunks.
                let maxRawChunkBytes = 4_194_304
                var copied = 0
                while copied < expectedBytes {
                    let sliceLen = min(maxRawChunkBytes, expectedBytes - copied)
                    try unsafe writeAndHashBytes(tensorRawPtr.advanced(by: copied), count: sliceLen)
                    copied += sliceLen
                }
            }
            try flushChunk()
            if expectedBytes > payloadSliceBytes {
                unsafe tailWindow.withUnsafeBytes { raw in
                    unsafe integrityHasher.update(bufferPointer: raw)
                }
            }
            fileCursor += expectedBytes
        }

        if totalFileBytes > fileCursor {
            let padLen = totalFileBytes - fileCursor
            try zeroPad.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    try unsafe writeAll(base, count: padLen)
                }
            }
        }

        // Patch final metadata+payload integrity checksum into header offset 56 before fsync + rename.
        let finalDigest = Array(integrityHasher.finalize())
        var checksum: UInt64 = 0
        for i in 0 ..< 8 {
            checksum |= UInt64(finalDigest[i]) << (i * 8)
        }
        var checksumLE = checksum.littleEndian
        try withUnsafeBytes(of: &checksumLE) { raw in
            guard let base = raw.baseAddress else { return }
            var patched = 0
            while patched < 8 {
                let n = unsafe pwrite(fd, base.advanced(by: patched), 8 - patched, off_t(56 + patched))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: errno)
                }
                if n == 0 {
                    throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: EIO)
                }
                patched += n
            }
        }

        while true {
            if fsync(fd) == 0 { break }
            if errno == EINTR { continue }
            throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: errno)
        }

        fdClosed = true
        guard close(fd) == 0 else {
            throw Metal4Error.ioFailed(fileName: tmpName, posixErrno: errno)
        }

        try file?.checkUnchanged()
        try excludeFileFromBackup(tmpURL)
        guard unsafe rename(tmpURL.path, finalURL.path) == 0 else {
            throw Metal4Error.ioFailed(fileName: finalURL.lastPathComponent, posixErrno: errno)
        }
        cleanupTemp = false
    }
}
