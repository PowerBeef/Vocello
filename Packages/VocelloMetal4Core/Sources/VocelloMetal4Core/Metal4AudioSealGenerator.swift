import Darwin
import Foundation
import Metal

/// Native Metal 4 implementation of Meta's AudioSeal watermark generator (`audioseal_wm_16bits`).
///
/// Key Vocello 4.0 improvements over the MLX port (`AudioSealGenerator.swift`):
/// 1. Loads `audioseal_wm16_generator_fp16.safetensors` ONCE into a single 256B-aligned
///    resident Metal buffer (~29.4 MB FP16 weights + pre-fused FP32 biases & 0x56C0 message
///    vector), eliminating per-take disk reload, FP16->FP32 cast, and weight transpose.
/// 2. Runs the 2-layer encoder and decoder `SkipLSTM` scans inside a single Metal 4 command
///    buffer with fused 4-gate SIMD-group kernels and `MTL4` dispatch barriers instead of
///    thousands of Swift per-frame graph evaluations.
/// 3. Preserves exact `StreamableConv1d` / `StreamableConvTranspose1d` padding arithmetic,
///    `0x56C0` payload bit order, `P09-04` non-finite sample guard, and `CP-2` bounded-memory
///    windowed execution (`coreFrames = 64, marginFrames = 8`).
public final class Metal4AudioSealGenerator {
    public static let messagePayload: UInt16 = 0x56C0
    public static let sampleRate = 24_000
    public static let totalStride = 320
    public static let defaultCoreFrames = 64
    public static let defaultMarginFrames = 8
    public static let encoderStrides = [2, 4, 5, 8]
    public static let bottleneck = 128
    public static let lstmDim = 512

    // Mirror structs for Metal constant buffers (must stay layout-identical to AudioSealKernels.metal).
    private struct Conv1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var inChannels: UInt32
        var outChannels: UInt32
        var kernelSize: UInt32
        var stride: UInt32
        var dilation: UInt32
        var padLeft: UInt32
        var flags: UInt32
    }

    private struct ConvTranspose1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var inChannels: UInt32
        var outChannels: UInt32
        var kernelSize: UInt32
        var stride: UInt32
        var padLeft: UInt32
        var flags: UInt32
    }

    private struct LSTMProjectParams {
        var frames: UInt32
        var hidden: UInt32
    }

    private struct LSTMStepParams {
        var frameIndex: UInt32
        var hidden: UInt32
    }

    private struct ConvLayer {
        let weightOffset: Int
        let biasOffset: Int
        let inChannels: Int
        let outChannels: Int
        let kernelSize: Int
        let stride: Int
        let dilation: Int
    }

    private struct ResnetBlock {
        let conv1: ConvLayer
        let conv2: ConvLayer
    }

    private struct LSTMLayer {
        let wIHOffset: Int          // [4H, H] FP16
        let wHHInterleavedOffset: Int // [H, 4, H] FP16 (4 gates adjacent per hidden unit j)
        let fusedBiasOffset: Int    // [4H] FP32 (bias_ih + bias_hh)
    }

    private struct SkipLSTM {
        let layers: [LSTMLayer]
        let hidden: Int
    }

    public private(set) var isHibernated: Bool = false
    /// Cumulative count of `MTLBuffer` allocations performed by the reusable scratch pool
    /// (steady-state warm calls add 0 allocations).
    public private(set) var scratchPoolAllocationCount: Int = 0

    private let runtime: Metal4Runtime
    private let weightBuffer: any MTLBuffer
    private let residencySet: any MTLResidencySet

    private static let maxPooledConvBytes = 16 * 1024 * 1024
    private static let maxPooledIOBytes = 8 * 1024 * 1024
    private static let maxPooledSeqBytes = 8 * 1024 * 1024
    private static let maxPooledProjBytes = 24 * 1024 * 1024
    private static let maxPooledBottleBytes = 2 * 1024 * 1024
    private static let minPooledParamBytes = 16 * 1024
    private static let maxPooledParamBytes = 1 * 1024 * 1024

    // Sequential stages alias the 5 large workspaces so Stage 1/3 conv buffers and Stage 2
    // LSTM/bottleneck buffers never stay resident simultaneously (10 slots total, <= 73 MiB cap):
    // - workspace0: Stage 1/3 conv bufA   <-> Stage 2 LSTM projBuf (up to 24 MiB)
    // - workspace1: Stage 1/3 conv bufB   <-> Stage 2 LSTM seqA    (up to 16 MiB)
    // - workspace2: Stage 1/3 conv bufC   <-> Stage 2 LSTM seqB    (up to 16 MiB)
    // - workspace3: Stage 1/3 ioPrimary   <-> Stage 2 bottleBuf    (up to 8 MiB; 4*N vs 1.6*N)
    // - workspace4: Stage 1/3 ioSecondary <-> Stage 2 LSTM skipBuf (up to 8 MiB; 6.4*N vs 6.4*N)
    private enum ScratchSlot: CaseIterable {
        case workspace0, workspace1, workspace2, workspace3, workspace4
        case hBuf0, hBuf1, cBuf, zeroHiddenBuf
        case paramBuf
    }

    private var pooledScratch: [ScratchSlot: any MTLBuffer] = [:]
    private var scratchResidencySet: (any MTLResidencySet)?
    private var isScratchResidencyAttached: Bool = false
    private var scratchResidencyDirty: Bool = false
    private var scratchBuffersVolatile: Bool = false
    private var zeroHiddenNeedsZeroing: Bool = true

    private struct LayerOffsets {
        let encoderInput: ConvLayer
        let encoderStages: [(ResnetBlock, ConvLayer)]
        let encoderLSTM: SkipLSTM
        let encoderOutput: ConvLayer
        let messageBiasOffset: Int // [128] FP32 pre-summed for 0x56C0
        let decoderInput: ConvLayer
        let decoderLSTM: SkipLSTM
        let decoderStages: [(ConvLayer, ResnetBlock)]
        let decoderOutput: ConvLayer
    }

    private let layers: LayerOffsets

    private let conv1dPipe: any MTLComputePipelineState
    private let conv1dTiledPipe: any MTLComputePipelineState
    private let convT1dTiledPipe: any MTLComputePipelineState
    private let lstmProjPipe: any MTLComputePipelineState
    private let lstmStepPipe: any MTLComputePipelineState
    private let lstmStepSkipPipe: any MTLComputePipelineState
    private let addBiasInplacePipe: any MTLComputePipelineState

    public init(weightsURL: URL, runtime: Metal4Runtime) throws {
        guard runtime.maxArgumentBuffers >= 8 else {
            throw Metal4Error.invalidInput("Metal4Runtime requires maxArgumentBuffers >= 8 for AudioSeal.")
        }
        self.runtime = runtime
        self.conv1dPipe = try runtime.pipeline(named: "vocello_audioseal_conv1d_f32_w16")
        self.conv1dTiledPipe = try runtime.pipeline(named: "vocello_audioseal_conv1d_tiled_f32_w16")
        self.convT1dTiledPipe = try runtime.pipeline(named: "vocello_audioseal_conv_transpose1d_tiled_f32_w16")
        self.lstmProjPipe = try runtime.pipeline(named: "vocello_audioseal_lstm_project_ih_f32_w16")
        self.lstmStepPipe = try runtime.pipeline(named: "vocello_audioseal_lstm_step_f32_w16")
        self.lstmStepSkipPipe = try runtime.pipeline(named: "vocello_audioseal_lstm_step_skip_f32_w16")
        self.addBiasInplacePipe = try runtime.pipeline(named: "vocello_audioseal_add_channel_bias_inplace_f32")

        // Only the packed layout needs GPU residency. Converting from a CPU
        // view avoids an additional source buffer through the first watermark.
        let source = try SafetensorsFile(url: weightsURL)
        let (packed, offsets) = try unsafe source.withMappedBytes { base in
            try unsafe Self.pack(source, base: base)
        }
        self.layers = offsets
        let buf = try runtime.makeSharedBuffer(byteCount: packed.count, label: "Vocello.AudioSeal.Weights")
        unsafe packed.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(buf.contents(), base, src.count)
            }
        }
        self.weightBuffer = buf
        self.residencySet = try runtime.makeResidencySet(buffers: [buf], label: "Vocello.AudioSeal.Residency")
        runtime.attachResidencySet(self.residencySet)
    }

    private static func pack(
        _ mapped: SafetensorsFile, base: UnsafeRawPointer
    ) throws -> (Data, LayerOffsets) {
        // Pack all pre-permuted FP16 weights and pre-fused FP32 biases into one 256B-aligned buffer.
        var packed = Data()
        packed.reserveCapacity(32 * 1024 * 1024)

        func align256() {
            let rem = packed.count & 255
            if rem != 0 {
                packed.append(Data(count: 256 - rem))
            }
        }

        func appendU16(_ values: [UInt16]) -> Int {
            align256()
            let offset = packed.count
            values.withUnsafeBytes { bytes in
                unsafe packed.append(contentsOf: bytes)
            }
            return offset
        }

        func appendF32(_ values: [Float]) -> Int {
            align256()
            let offset = packed.count
            values.withUnsafeBytes { bytes in
                unsafe packed.append(contentsOf: bytes)
            }
            return offset
        }

        func floats(_ name: String) throws -> [Float] {
            try unsafe mapped.readFloatArray(named: name, from: base)
        }

        func readU16Half(_ name: String) throws -> (shape: [Int], values: [UInt16]) {
            let view = try mapped.tensor(name)
            let count = view.elementCount
            let rawPtr = unsafe base.advanced(by: view.byteOffset)
            switch view.dtype {
            case .f16:
                var out = [UInt16](repeating: 0, count: count)
                if view.byteLength > 0 {
                    out.withUnsafeMutableBytes { dst in
                        if let base = dst.baseAddress {
                            _ = unsafe memcpy(base, rawPtr, view.byteLength)
                        }
                    }
                }
                return (view.shape, out)
            case .f32:
                var f32 = [Float](repeating: 0, count: count)
                if view.byteLength > 0 {
                    f32.withUnsafeMutableBytes { dst in
                        if let base = dst.baseAddress {
                            _ = unsafe memcpy(base, rawPtr, view.byteLength)
                        }
                    }
                }
                return (view.shape, f32.map { Float16($0).bitPattern })
            default:
                throw Metal4Error.invalidInput("Unsupported AudioSeal dtype \(view.dtype.rawValue) for \(name).")
            }
        }

        func loadConv(
            _ prefix: String,
            expectedIn: Int,
            expectedOut: Int,
            stride: Int = 1,
            dilation: Int = 1
        ) throws -> ConvLayer {
            let wName = "\(prefix).conv.conv.inner_conv.weight"
            let bName = "\(prefix).conv.conv.inner_conv.bias"
            let (shape, src) = try readU16Half(wName)
            guard shape.count == 3 else {
                throw Metal4Error.shapeMismatch("\(wName): expected 3D [cOut, cIn, K], got \(shape)")
            }
            let cOut = shape[0], cIn = shape[1], kSize = shape[2]
            guard cOut == expectedOut, cIn == expectedIn, kSize > 0, stride > 0, dilation > 0 else {
                throw Metal4Error.shapeMismatch(
                    "\(wName): expected [\(expectedOut), \(expectedIn), K>0], got \(shape)"
                )
            }
            let effectiveKernel = (kSize - 1) * dilation + 1
            guard effectiveKernel >= stride else {
                throw Metal4Error.shapeMismatch(
                    "\(wName): effective kernel \(effectiveKernel) < stride \(stride)"
                )
            }
            let bias = try floats(bName)
            guard bias.count == cOut else {
                throw Metal4Error.shapeMismatch("\(bName): expected \(cOut), got \(bias.count)")
            }
            // Transpose [cOut, cIn, K] -> [cOut, K, cIn] once at load for contiguous channels-last dots.
            var permuted = [UInt16](repeating: 0, count: src.count)
            for co in 0 ..< cOut {
                for ci in 0 ..< cIn {
                    for k in 0 ..< kSize {
                        permuted[(co * kSize + k) * cIn + ci] = src[(co * cIn + ci) * kSize + k]
                    }
                }
            }
            return ConvLayer(
                weightOffset: appendU16(permuted),
                biasOffset: appendF32(bias),
                inChannels: cIn,
                outChannels: cOut,
                kernelSize: kSize,
                stride: stride,
                dilation: dilation
            )
        }

        func loadConvTranspose(
            _ prefix: String,
            expectedIn: Int,
            expectedOut: Int,
            stride: Int
        ) throws -> ConvLayer {
            let wName = "\(prefix).convtr.convtr.inner_conv.weight"
            let bName = "\(prefix).convtr.convtr.inner_conv.bias"
            let (shape, src) = try readU16Half(wName)
            guard shape.count == 3 else {
                throw Metal4Error.shapeMismatch("\(wName): expected 3D [cIn, cOut, K], got \(shape)")
            }
            let cIn = shape[0], cOut = shape[1], kSize = shape[2]
            guard cIn == expectedIn, cOut == expectedOut, (cIn & 3) == 0, kSize >= stride, stride > 0 else {
                throw Metal4Error.shapeMismatch(
                    "\(wName): expected [\(expectedIn), \(expectedOut), K>=\(stride)], got \(shape)"
                )
            }
            let bias = try floats(bName)
            guard bias.count == cOut else {
                throw Metal4Error.shapeMismatch("\(bName): expected \(cOut), got \(bias.count)")
            }
            // Transpose [cIn, cOut, K] -> [cOut, K, cIn] once at load.
            var permuted = [UInt16](repeating: 0, count: src.count)
            for ci in 0 ..< cIn {
                for co in 0 ..< cOut {
                    for k in 0 ..< kSize {
                        permuted[(co * kSize + k) * cIn + ci] = src[(ci * cOut + co) * kSize + k]
                    }
                }
            }
            return ConvLayer(
                weightOffset: appendU16(permuted),
                biasOffset: appendF32(bias),
                inChannels: cIn,
                outChannels: cOut,
                kernelSize: kSize,
                stride: stride,
                dilation: 1
            )
        }

        func loadResnet(_ prefix: String, channels: Int) throws -> ResnetBlock {
            ResnetBlock(
                conv1: try loadConv("\(prefix).block.1", expectedIn: channels, expectedOut: channels / 2),
                conv2: try loadConv("\(prefix).block.3", expectedIn: channels / 2, expectedOut: channels)
            )
        }

        func loadLSTM(_ prefix: String) throws -> SkipLSTM {
            var layers: [LSTMLayer] = []
            layers.reserveCapacity(2)
            for l in 0 ..< 2 {
                let ihName = "\(prefix).lstm.weight_ih_l\(l)"
                let hhName = "\(prefix).lstm.weight_hh_l\(l)"
                let (ihShape, wIH) = try readU16Half(ihName)
                let (hhShape, wHH) = try readU16Half(hhName)
                let hidden = Self.lstmDim
                guard ihShape == [4 * hidden, hidden], hhShape == [4 * hidden, hidden] else {
                    throw Metal4Error.shapeMismatch(
                        "\(prefix).lstm l\(l): expected [\(4 * hidden), \(hidden)], got ih=\(ihShape) hh=\(hhShape)"
                    )
                }
                let bIH = try floats("\(prefix).lstm.bias_ih_l\(l)")
                let bHH = try floats("\(prefix).lstm.bias_hh_l\(l)")
                guard bIH.count == 4 * hidden, bHH.count == 4 * hidden else {
                    throw Metal4Error.shapeMismatch("\(prefix).lstm l\(l) bias length mismatch")
                }
                var fusedBias = [Float](repeating: 0, count: 4 * hidden)
                for i in 0 ..< (4 * hidden) {
                    fusedBias[i] = bIH[i] + bHH[i]
                }

                // Reorder wHH [4*H, H] -> [H, 4, H] so all 4 gate rows for unit j are contiguous.
                var wHHInterleaved = [UInt16](repeating: 0, count: wHH.count)
                for j in 0 ..< hidden {
                    for g in 0 ..< 4 {
                        let srcRow = (g * hidden + j) * hidden
                        let dstRow = (j * 4 + g) * hidden
                        for c in 0 ..< hidden {
                            wHHInterleaved[dstRow + c] = wHH[srcRow + c]
                        }
                    }
                }
                layers.append(
                    LSTMLayer(
                        wIHOffset: appendU16(wIH),
                        wHHInterleavedOffset: appendU16(wHHInterleaved),
                        fusedBiasOffset: appendF32(fusedBias)
                    )
                )
            }
            return SkipLSTM(layers: layers, hidden: Self.lstmDim)
        }

        // Load encoder, message table, and decoder in exact upstream order with strict channel continuity.
        let encoderInput = try loadConv("encoder.model.0", expectedIn: 1, expectedOut: 32)
        var encStages: [(ResnetBlock, ConvLayer)] = []
        var encCh = 32
        for (stage, stride) in Self.encoderStrides.enumerated() {
            let base = 1 + stage * 3
            encStages.append((
                try loadResnet("encoder.model.\(base)", channels: encCh),
                try loadConv("encoder.model.\(base + 2)", expectedIn: encCh, expectedOut: encCh * 2, stride: stride)
            ))
            encCh *= 2
        }
        let encoderLSTM = try loadLSTM("encoder.model.13")
        let encoderOutput = try loadConv("encoder.model.15", expectedIn: Self.lstmDim, expectedOut: Self.bottleneck)

        // Precompute fixed 16-bit 0x56C0 message bias [128] FP32 once at load.
        let msgName = "msg_processor.msg_processor.weight"
        let msgView = try mapped.tensor(msgName)
        guard msgView.shape == [32, Self.bottleneck] else {
            throw Metal4Error.shapeMismatch("\(msgName): expected [32, \(Self.bottleneck)], got \(msgView.shape)")
        }
        let msgFlat = try floats(msgName)
        var msgBias = [Float](repeating: 0, count: Self.bottleneck)
        for bit in 0 ..< 16 {
            let bitVal = (Int(Self.messagePayload) >> (15 - bit)) & 1
            let rowStart = (2 * bit + bitVal) * Self.bottleneck
            for c in 0 ..< Self.bottleneck {
                msgBias[c] += msgFlat[rowStart + c]
            }
        }
        let messageBiasOffset = appendF32(msgBias)

        let decoderInput = try loadConv("decoder.model.0", expectedIn: Self.bottleneck, expectedOut: Self.lstmDim)
        let decoderLSTM = try loadLSTM("decoder.model.1")
        var decStages: [(ConvLayer, ResnetBlock)] = []
        var decCh = Self.lstmDim
        for (stage, stride) in Self.encoderStrides.reversed().enumerated() {
            let base = 2 + stage * 3
            decStages.append((
                try loadConvTranspose("decoder.model.\(base + 1)", expectedIn: decCh, expectedOut: decCh / 2, stride: stride),
                try loadResnet("decoder.model.\(base + 2)", channels: decCh / 2)
            ))
            decCh /= 2
        }
        let decoderOutput = try loadConv("decoder.model.15", expectedIn: 32, expectedOut: 1)

        align256()
        let offsets = LayerOffsets(
            encoderInput: encoderInput, encoderStages: encStages, encoderLSTM: encoderLSTM,
            encoderOutput: encoderOutput, messageBiasOffset: messageBiasOffset, decoderInput: decoderInput,
            decoderLSTM: decoderLSTM, decoderStages: decStages, decoderOutput: decoderOutput
        )
        return (packed, offsets)
    }

    deinit {
        runtime.drainCompletedSubmissions()
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
        }
        if isScratchResidencyAttached, let scratchSet = scratchResidencySet {
            runtime.detachResidencySet(scratchSet)
        }
    }

    /// Detaches GPU weight and scratch residency for fast idle/background hibernation
    /// without discarding weights, and marks pooled scratch buffers purgeable-volatile so
    /// XNU removes idle scratch pages from `phys_footprint`.
    public func hibernate() {
        runtime.drainCompletedSubmissions()
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
            if isScratchResidencyAttached, let scratchSet = scratchResidencySet {
                runtime.detachResidencySet(scratchSet)
                isScratchResidencyAttached = false
            }
            isHibernated = true
        }
        if !runtime.hasInFlightSubmissions, !scratchBuffersVolatile, !pooledScratch.isEmpty {
            for buf in pooledScratch.values {
                _ = buf.setPurgeableState(.volatile)
            }
            scratchBuffersVolatile = true
        }
    }

    /// Test hook: simulates an XNU volatile page purge while hibernated by poisoning
    /// `zeroHiddenBuf` and transitioning all pooled scratch buffers to `.empty`.
    internal func simulateVolatilePurgeWhileHibernatedForTesting() {
        precondition(isHibernated && scratchBuffersVolatile, "Generator must be hibernated with volatile scratch before simulating purge.")
        if let zeroBuf = pooledScratch[.zeroHiddenBuf] {
            _ = zeroBuf.setPurgeableState(.nonVolatile)
            let count = zeroBuf.length / MemoryLayout<Float>.stride
            let ptr = unsafe zeroBuf.contents().bindMemory(to: Float.self, capacity: count)
            for i in 0 ..< count {
                unsafe ptr[i] = 1.0
            }
        }
        for buf in pooledScratch.values {
            _ = buf.setPurgeableState(.empty)
        }
    }

    /// Re-attaches GPU weight and scratch residency ahead of inference (also invoked automatically on demand).
    public func wake() {
        guard isHibernated else { return }
        if scratchBuffersVolatile {
            for buf in pooledScratch.values {
                _ = buf.setPurgeableState(.nonVolatile)
            }
            zeroHiddenNeedsZeroing = true
            scratchBuffersVolatile = false
        }
        runtime.attachResidencySet(residencySet)
        if !scratchResidencyDirty, let scratchSet = scratchResidencySet, !isScratchResidencyAttached {
            runtime.attachResidencySet(scratchSet)
            isScratchResidencyAttached = true
        }
        isHibernated = false
    }

    private func acquireScratchBuffer(
        slot: ScratchSlot,
        byteCount: Int,
        minBytes: Int = 16,
        capBytes: Int,
        label: String,
        temporaries: inout [any MTLBuffer]
    ) throws -> any MTLBuffer {
        guard byteCount >= 0 else {
            throw Metal4Error.invalidInput("\(label) scratch byte count \(byteCount) must be >= 0.")
        }
        let allocMin = max(16, minBytes)
        let requiredBytes = max(allocMin, byteCount)
        guard requiredBytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("\(label) scratch allocation exceeds device buffer limit.")
        }
        if let existing = pooledScratch[slot], existing.length >= requiredBytes {
            return existing
        }
        if requiredBytes <= capBytes {
            let allocated = try runtime.makeSharedBuffer(byteCount: requiredBytes, label: label)
            pooledScratch[slot] = allocated
            scratchPoolAllocationCount += 1
            scratchResidencyDirty = true
            if slot == .zeroHiddenBuf {
                zeroHiddenNeedsZeroing = true
            }
            return allocated
        }
        if pooledScratch.removeValue(forKey: slot) != nil {
            scratchResidencyDirty = true
            if slot == .zeroHiddenBuf {
                zeroHiddenNeedsZeroing = true
            }
        }
        let transient = try runtime.makeSharedBuffer(byteCount: max(16, byteCount), label: label)
        temporaries.append(transient)
        return transient
    }

    private func ensureScratchResidencySynced() throws {
        if scratchResidencyDirty {
            if isScratchResidencyAttached, let oldSet = scratchResidencySet {
                runtime.detachResidencySet(oldSet)
                isScratchResidencyAttached = false
            }
            let buffers = Array(pooledScratch.values)
            if buffers.isEmpty {
                scratchResidencySet = nil
            } else {
                let newSet = try runtime.makeResidencySet(buffers: buffers, label: "Vocello.AudioSeal.ScratchResidency")
                runtime.attachResidencySet(newSet)
                scratchResidencySet = newSet
                isScratchResidencyAttached = true
            }
            scratchResidencyDirty = false
        } else if !isScratchResidencyAttached, let existing = scratchResidencySet {
            runtime.attachResidencySet(existing)
            isScratchResidencyAttached = true
        }
    }

    /// Exact P09-04 finite guard matching `AudioSealGenerator.markedSample`.
    @inline(__always)
    public static func markedSample(_ sample: Float, delta: Float) -> Float {
        guard sample.isFinite, delta.isFinite else { return sample }
        return max(-1, min(1, sample + delta))
    }

    /// Exact audiocraft `StreamableConv1d` padding & output length geometry.
    static func conv1dGeometry(
        inLen: Int,
        kernelSize: Int,
        stride: Int,
        dilation: Int
    ) -> (outLen: Int, padLeft: Int) {
        let effectiveKernel = (kernelSize - 1) * dilation + 1
        let paddingTotal = effectiveKernel - stride
        let frames = Double(inLen - effectiveKernel + paddingTotal) / Double(stride) + 1.0
        let idealLength = (Int(frames.rounded(.up)) - 1) * stride + (effectiveKernel - paddingTotal)
        let extra = idealLength - inLen
        let padRight = paddingTotal / 2
        let padLeft = paddingTotal - padRight
        let paddedLen = inLen + padLeft + padRight + extra
        let outLen = (paddedLen - effectiveKernel) / stride + 1
        return (outLen, padLeft)
    }

    /// Exact audiocraft `StreamableConvTranspose1d` symmetric unpadding geometry.
    static func convTranspose1dGeometry(
        inLen: Int,
        kernelSize: Int,
        stride: Int
    ) -> (outLen: Int, padLeft: Int) {
        let paddingTotal = kernelSize - stride
        let padRight = paddingTotal / 2
        let padLeft = paddingTotal - padRight
        let rawOutLen = (inLen - 1) * stride + kernelSize
        let outLen = rawOutLen - padLeft - padRight
        return (outLen, padLeft)
    }

    // MARK: - Whole-buffer watermark delta (parity reference)

    public func watermarkDelta(pcm: [Float]) throws -> [Float] {
        guard !pcm.isEmpty else { return [] }
        wake()
        let encBottleneck = try runEncoderConvs(samples: pcm)
        let frameOut = try runFrameStages(bottleneck: encBottleneck.values, frames: encBottleneck.frames)
        let rawDelta = try runDecoderConvs(sequence: frameOut, frames: encBottleneck.frames)
        let count = min(pcm.count, rawDelta.count)
        return Array(rawDelta.prefix(count))
    }

    // MARK: - Shipping bounded-memory windowed embedder (CP-2 compliant)

    /// Embedding coverage only. These counts do not measure detectability or
    /// verify the payload. A reference detector is a separate validation step.
    public struct MarkingStatistics: Sendable, Equatable {
        public let sampleCount: Int
        public let windowCount: Int
        public let nonFiniteDeltaCount: Int
        public let changedSampleCount: Int
    }

    /// Keep the original sample for an isolated non-finite delta (P09-04).
    /// A decoder window that changed no sample cannot attest to embedding.
    static func applyDeltas(
        _ deltas: [Float], to pcm: [Float], coreSamples: Int
    ) throws -> (samples: [Float], statistics: MarkingStatistics) {
        guard coreSamples > 0, deltas.count >= pcm.count else {
            throw Metal4Error.gpuExecutionFailed("Incomplete AudioSeal delta output.")
        }
        var samples = [Float](repeating: 0, count: pcm.count)
        var start = 0
        var windows = 0
        var invalid = 0
        var changed = 0
        while start < pcm.count {
            let end = start + min(coreSamples, pcm.count - start)
            let previous = changed
            for index in start ..< end {
                let sample = pcm[index]
                guard sample.isFinite else {
                    throw Metal4Error.invalidInput("AudioSeal requires finite PCM.")
                }
                let delta = deltas[index]
                if !delta.isFinite { invalid += 1 }
                let marked = markedSample(sample, delta: delta)
                // Clipping alone (including PCM16.min / 32767) is not a mark.
                if delta.isFinite, delta != 0, marked != max(-1, min(1, sample)) { changed += 1 }
                samples[index] = marked
            }
            guard changed > previous else {
                throw Metal4Error.gpuExecutionFailed("AudioSeal produced an unusable marking window.")
            }
            start = end
            windows += 1
        }
        return (samples, MarkingStatistics(
            sampleCount: pcm.count, windowCount: windows,
            nonFiniteDeltaCount: invalid, changedSampleCount: changed
        ))
    }

    public struct StageTimingBreakdown: Sendable {
        public let encoderMs: Double
        public let frameStagesMs: Double
        public let decoderMs: Double
    }

    /// The WAV writer checks the same cores after quantization. Short clips
    /// and windows with unrepresentable margins use one whole-buffer pass.
    public static func markingWindowLength(for sampleCount: Int) -> Int {
        guard sampleCount > 0 else { return 0 }
        return markingWindowLength(for: sampleCount, coreFrames: defaultCoreFrames, marginFrames: defaultMarginFrames)
    }

    private static func markingWindowLength(for sampleCount: Int, coreFrames: Int, marginFrames: Int) -> Int {
        let totalFrames = (sampleCount - 1) / totalStride + 1
        let (twoMargins, mOverflow) = marginFrames.multipliedReportingOverflow(by: 2)
        let (threshold, tOverflow) = coreFrames.addingReportingOverflow(twoMargins)
        guard !mOverflow, !tOverflow, totalFrames > threshold else { return sampleCount }
        return coreFrames * totalStride
    }

    public func watermark(
        pcm: [Float],
        coreFrames: Int = Metal4AudioSealGenerator.defaultCoreFrames,
        marginFrames: Int = Metal4AudioSealGenerator.defaultMarginFrames
    ) throws -> [Float] {
        try watermarkWithBreakdown(pcm: pcm, coreFrames: coreFrames, marginFrames: marginFrames).samples
    }

    public func watermarkWithBreakdown(
        pcm: [Float],
        coreFrames: Int = Metal4AudioSealGenerator.defaultCoreFrames,
        marginFrames: Int = Metal4AudioSealGenerator.defaultMarginFrames
    ) throws -> (samples: [Float], timing: StageTimingBreakdown) {
        let result = try watermarkWithStatistics(pcm: pcm, coreFrames: coreFrames, marginFrames: marginFrames)
        return (result.samples, result.timing)
    }

    public func watermarkWithStatistics(
        pcm: [Float],
        coreFrames: Int = Metal4AudioSealGenerator.defaultCoreFrames,
        marginFrames: Int = Metal4AudioSealGenerator.defaultMarginFrames
    ) throws -> (samples: [Float], timing: StageTimingBreakdown, statistics: MarkingStatistics) {
        guard coreFrames > 0 else {
            throw Metal4Error.invalidInput("AudioSeal coreFrames must be > 0 (got \(coreFrames)).")
        }
        guard marginFrames >= 0 else {
            throw Metal4Error.invalidInput("AudioSeal marginFrames must be >= 0 (got \(marginFrames)).")
        }
        guard !pcm.isEmpty else {
            return (
                [], StageTimingBreakdown(encoderMs: 0, frameStagesMs: 0, decoderMs: 0),
                MarkingStatistics(sampleCount: 0, windowCount: 0, nonFiniteDeltaCount: 0, changedSampleCount: 0)
            )
        }
        wake()
        let coreSamples = Self.markingWindowLength(for: pcm.count, coreFrames: coreFrames, marginFrames: marginFrames)
        guard coreSamples < pcm.count else {
            let t0 = ContinuousClock.now
            let enc = try runEncoderConvs(samples: pcm)
            let t1 = ContinuousClock.now
            let mid = try runFrameStages(bottleneck: enc.values, frames: enc.frames)
            let t2 = ContinuousClock.now
            let dec = try runDecoderConvs(sequence: mid, frames: enc.frames)
            let t3 = ContinuousClock.now
            let result = try Self.applyDeltas(dec, to: pcm, coreSamples: pcm.count)
            return (result.samples, StageTimingBreakdown(
                encoderMs: Self.elapsedMs(t0, t1),
                frameStagesMs: Self.elapsedMs(t1, t2),
                decoderMs: Self.elapsedMs(t2, t3)
            ), result.statistics)
        }

        let totalFrames = (pcm.count - 1) / Self.totalStride + 1
        // Stage 1: ALL encoder windows batched in ONE Metal 4 command buffer reusing ONE bounded workspace.
        let t0 = ContinuousClock.now
        let bottleneck = try runWindowedEncoderConvs(
            pcm: pcm,
            totalFrames: totalFrames,
            coreFrames: coreFrames,
            marginFrames: marginFrames
        )
        let t1 = ContinuousClock.now

        // Stage 2: exact full-sequence 75 Hz middle (encoder LSTM -> bottleneck conv -> 0x56C0 bias -> decoder conv -> decoder LSTM).
        let lstmOut = try runFrameStages(bottleneck: bottleneck, frames: totalFrames)
        let t2 = ContinuousClock.now

        // Stage 3: ALL decoder windows batched in ONE Metal 4 command buffer reusing ONE bounded workspace.
        let rawDelta = try runWindowedDecoderConvs(
            sequence: lstmOut,
            totalFrames: totalFrames,
            sampleCount: pcm.count,
            coreFrames: coreFrames,
            marginFrames: marginFrames
        )
        let result = try Self.applyDeltas(rawDelta, to: pcm, coreSamples: coreSamples)
        let t3 = ContinuousClock.now
        return (result.samples, StageTimingBreakdown(
            encoderMs: Self.elapsedMs(t0, t1),
            frameStagesMs: Self.elapsedMs(t1, t2),
            decoderMs: Self.elapsedMs(t2, t3)
        ), result.statistics)
    }

    private static func elapsedMs(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: end)
        return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
    }

    // MARK: - Stage 1: Encoder Convolutions (Single Metal 4 Command Buffer)

    private struct EncoderWindowGeometry {
        let inLen: Int
        let l0OutLen: Int
        let stageLens: [(resMid: Int, resOut: Int, down: Int)]
        let finalFrames: Int
        let maxElems: Int
        let params: [Conv1dParams]
    }

    private func buildEncoderGeometry(inLen: Int) -> EncoderWindowGeometry {
        let l0 = Self.conv1dGeometry(
            inLen: inLen,
            kernelSize: layers.encoderInput.kernelSize,
            stride: layers.encoderInput.stride,
            dilation: layers.encoderInput.dilation
        )
        var curLen = l0.outLen
        var maxElems = max(inLen, curLen * layers.encoderInput.outChannels)
        var stageLens: [(resMid: Int, resOut: Int, down: Int)] = []
        var params: [Conv1dParams] = []
        params.append(makeConvParams(layer: layers.encoderInput, inLen: inLen, outLen: l0.outLen, padLeft: l0.padLeft, flags: 0))
        for (block, down) in layers.encoderStages {
            let g1 = Self.conv1dGeometry(inLen: curLen, kernelSize: block.conv1.kernelSize, stride: block.conv1.stride, dilation: block.conv1.dilation)
            let g2 = Self.conv1dGeometry(inLen: g1.outLen, kernelSize: block.conv2.kernelSize, stride: block.conv2.stride, dilation: block.conv2.dilation)
            let gd = Self.conv1dGeometry(inLen: g2.outLen, kernelSize: down.kernelSize, stride: down.stride, dilation: down.dilation)
            maxElems = max(maxElems, g1.outLen * block.conv1.outChannels)
            maxElems = max(maxElems, g2.outLen * block.conv2.outChannels)
            maxElems = max(maxElems, gd.outLen * down.outChannels)
            stageLens.append((g1.outLen, g2.outLen, gd.outLen))
            params.append(makeConvParams(layer: block.conv1, inLen: curLen, outLen: g1.outLen, padLeft: g1.padLeft, flags: 1))
            params.append(makeConvParams(layer: block.conv2, inLen: g1.outLen, outLen: g2.outLen, padLeft: g2.padLeft, flags: 3))
            params.append(makeConvParams(layer: down, inLen: g2.outLen, outLen: gd.outLen, padLeft: gd.padLeft, flags: 1))
            curLen = gd.outLen
        }
        return EncoderWindowGeometry(
            inLen: inLen,
            l0OutLen: l0.outLen,
            stageLens: stageLens,
            finalFrames: curLen,
            maxElems: maxElems,
            params: params
        )
    }

    private func encodeEncoderWindow(
        encoder: any MTL4ComputeCommandEncoder,
        args: any MTL4ArgumentTable,
        geom: EncoderWindowGeometry,
        bufA: any MTLBuffer,
        bufB: any MTLBuffer,
        bufC: any MTLBuffer,
        paramBaseAddr: UInt64
    ) {
        let paramStride = 64
        var pIdx = 0
        encodeConv1d(
            encoder: encoder, args: args, layer: layers.encoderInput,
            inBuf: bufA, outBuf: bufB, resBuf: bufB,
            paramAddr: paramBaseAddr + UInt64(pIdx * paramStride),
            outLen: geom.l0OutLen
        )
        pIdx += 1
        let curBuf: any MTLBuffer = bufB
        let scratch1: any MTLBuffer = bufA
        let scratch2: any MTLBuffer = bufC

        for (idx, (block, down)) in layers.encoderStages.enumerated() {
            let sl = geom.stageLens[idx]
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: block.conv1,
                inBuf: curBuf, outBuf: scratch1, resBuf: curBuf,
                paramAddr: paramBaseAddr + UInt64(pIdx * paramStride),
                outLen: sl.resMid
            )
            pIdx += 1

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: block.conv2,
                inBuf: scratch1, outBuf: scratch2, resBuf: curBuf,
                paramAddr: paramBaseAddr + UInt64(pIdx * paramStride),
                outLen: sl.resOut
            )
            pIdx += 1

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: down,
                inBuf: scratch2, outBuf: curBuf, resBuf: curBuf,
                paramAddr: paramBaseAddr + UInt64(pIdx * paramStride),
                outLen: sl.down
            )
            pIdx += 1
        }
    }

    private func checkedElementProduct(_ a: Int, _ b: Int, label: String) throws -> Int {
        guard a >= 0, b >= 0 else {
            throw Metal4Error.invalidInput("\(label) dimensions (\(a) x \(b)) must be >= 0.")
        }
        let (product, overflow) = a.multipliedReportingOverflow(by: b)
        guard !overflow, product <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("\(label) element count overflow (\(a) x \(b)).")
        }
        return product
    }

    private func checkedParamBufferBytes(slotCount: Int, slotSize: Int = 64, label: String) throws -> Int {
        guard slotCount >= 0, slotSize > 0 else {
            throw Metal4Error.invalidInput("\(label) parameter slot count \(slotCount) out of bounds.")
        }
        let (bytes, overflow) = slotCount.multipliedReportingOverflow(by: slotSize)
        guard !overflow, bytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("\(label) parameter buffer exceeds device limit.")
        }
        return max(slotSize, bytes)
    }

    private func checkedFloatBufferBytes(elements: Int, label: String) throws -> Int {
        guard elements >= 0, elements <= Int(UInt32.max) else {
            throw Metal4Error.invalidInput("\(label) element count \(elements) out of bounds.")
        }
        let (bytes, overflow) = elements.multipliedReportingOverflow(by: 4)
        guard !overflow, bytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("\(label) allocation exceeds device buffer limit.")
        }
        return bytes
    }

    private func runEncoderConvs(samples: [Float]) throws -> (values: [Float], frames: Int) {
        try runtime.requireIdle()
        let geom = buildEncoderGeometry(inLen: samples.count)
        let scratchBytes = try checkedFloatBufferBytes(elements: geom.maxElems, label: "AudioSeal.Enc")
        var temps: [any MTLBuffer] = []
        let bufA = try acquireScratchBuffer(
            slot: .workspace0, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.0", temporaries: &temps
        )
        let bufB = try acquireScratchBuffer(
            slot: .workspace1, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.1", temporaries: &temps
        )
        let bufC = try acquireScratchBuffer(
            slot: .workspace2, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.2", temporaries: &temps
        )
        let paramBuf = try acquireAlignedParamsBuffer(
            geom.params, label: "AudioSeal.Params", temporaries: &temps
        )
        samples.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(bufA.contents(), base, src.count)
            }
        }
        try ensureScratchResidencySynced()
        try runtime.submitAndWait(
            temporaryBuffers: temps,
            retainedBuffers: [weightBuffer, bufA, bufB, bufC, paramBuf]
        ) { encoder, args in
            encodeEncoderWindow(
                encoder: encoder, args: args, geom: geom,
                bufA: bufA, bufB: bufB, bufC: bufC,
                paramBaseAddr: paramBuf.gpuAddress
            )
        }
        let outCount = try checkedElementProduct(geom.finalFrames, Self.lstmDim, label: "AudioSeal.Enc.Out")
        var result = [Float](repeating: 0, count: outCount)
        let ptr = unsafe bufB.contents().bindMemory(to: Float.self, capacity: outCount)
        result.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, outCount * 4)
            }
        }
        return (result, geom.finalFrames)
    }

    private func runWindowedEncoderConvs(
        pcm: [Float],
        totalFrames: Int,
        coreFrames: Int,
        marginFrames: Int
    ) throws -> [Float] {
        let stride = Self.totalStride
        let lstmDim = Self.lstmDim
        struct EncWindowPlan {
            let sampleStart: Int
            let sampleLen: Int
            let srcFrameLo: Int
            let dstFrame: Int
            let copyFrames: Int
            let paramStartIdx: Int
            let geom: EncoderWindowGeometry
        }

        var plans: [EncWindowPlan] = []
        var allParams: [Conv1dParams] = []
        var maxElems = 1
        var frame = 0
        while frame < totalFrames {
            let coreEnd = min(frame + coreFrames, totalFrames)
            let winStartFrame = max(0, frame - marginFrames)
            let sampleStart = winStartFrame * stride
            let sampleEnd = min(pcm.count, (coreEnd + marginFrames) * stride)
            let sampleLen = sampleEnd - sampleStart
            let geom = buildEncoderGeometry(inLen: sampleLen)
            let lo = frame - winStartFrame
            let copyFrames = coreEnd - frame
            guard copyFrames > 0, geom.finalFrames - lo >= copyFrames else {
                throw Metal4Error.gpuExecutionFailed("Incomplete AudioSeal encoder window.")
            }
            maxElems = max(maxElems, geom.maxElems)
            plans.append(EncWindowPlan(
                sampleStart: sampleStart,
                sampleLen: sampleLen,
                srcFrameLo: lo,
                dstFrame: frame,
                copyFrames: copyFrames,
                paramStartIdx: allParams.count,
                geom: geom
            ))
            allParams.append(contentsOf: geom.params)
            frame = coreEnd
        }

        try runtime.requireIdle()
        let totalElems = try checkedElementProduct(totalFrames, lstmDim, label: "AudioSeal.WinEnc.Out")
        let pcmBytes = try checkedFloatBufferBytes(elements: pcm.count, label: "AudioSeal.WinEnc.PCM")
        let bottleneckBytes = try checkedFloatBufferBytes(elements: totalElems, label: "AudioSeal.WinEnc.Out")
        let scratchBytes = try checkedFloatBufferBytes(elements: maxElems, label: "AudioSeal.WinEnc")
        var temps: [any MTLBuffer] = []
        let pcmBuf = try acquireScratchBuffer(
            slot: .workspace3, byteCount: pcmBytes, capBytes: Self.maxPooledIOBytes,
            label: "AudioSeal.Workspace.3", temporaries: &temps
        )
        pcm.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(pcmBuf.contents(), base, src.count)
            }
        }
        let bottleneckBuf = try acquireScratchBuffer(
            slot: .workspace4, byteCount: bottleneckBytes, capBytes: Self.maxPooledIOBytes,
            label: "AudioSeal.Workspace.4", temporaries: &temps
        )
        let bufA = try acquireScratchBuffer(
            slot: .workspace0, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.0", temporaries: &temps
        )
        let bufB = try acquireScratchBuffer(
            slot: .workspace1, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.1", temporaries: &temps
        )
        let bufC = try acquireScratchBuffer(
            slot: .workspace2, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.2", temporaries: &temps
        )
        let paramBuf = try acquireAlignedParamsBuffer(
            allParams, label: "AudioSeal.Params", temporaries: &temps
        )
        let paramStride = 64

        try ensureScratchResidencySynced()
        try runtime.submitAndWait(
            temporaryBuffers: temps,
            retainedBuffers: [weightBuffer, pcmBuf, bottleneckBuf, bufA, bufB, bufC, paramBuf]
        ) { encoder, args in
            for (idx, plan) in plans.enumerated() {
                if idx > 0 {
                    encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .blit, visibilityOptions: .device)
                }
                encoder.copy(
                    sourceBuffer: pcmBuf,
                    sourceOffset: plan.sampleStart * 4,
                    destinationBuffer: bufA,
                    destinationOffset: 0,
                    size: plan.sampleLen * 4
                )
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeEncoderWindow(
                    encoder: encoder, args: args, geom: plan.geom,
                    bufA: bufA, bufB: bufB, bufC: bufC,
                    paramBaseAddr: paramBuf.gpuAddress + UInt64(plan.paramStartIdx * paramStride)
                )
                if plan.copyFrames > 0 {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                    encoder.copy(
                        sourceBuffer: bufB,
                        sourceOffset: plan.srcFrameLo * lstmDim * 4,
                        destinationBuffer: bottleneckBuf,
                        destinationOffset: plan.dstFrame * lstmDim * 4,
                        size: plan.copyFrames * lstmDim * 4
                    )
                }
            }
        }

        var bottleneck = [Float](repeating: 0, count: totalElems)
        let ptr = unsafe bottleneckBuf.contents().bindMemory(to: Float.self, capacity: totalElems)
        bottleneck.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, totalElems * 4)
            }
        }
        return bottleneck
    }

    // MARK: - Stage 2: Frame-Rate Middle (Encoder SkipLSTM -> Bottleneck -> 0x56C0 -> Decoder SkipLSTM)

    private func runFrameStages(bottleneck: [Float], frames: Int) throws -> [Float] {
        try runtime.requireIdle()
        let hidden = Self.lstmDim
        guard frames > 0 else {
            throw Metal4Error.invalidInput("AudioSeal frame count \(frames) out of bounds.")
        }
        let seqElems = try checkedElementProduct(frames, hidden, label: "AudioSeal.Mid.Seq")
        let projElems = try checkedElementProduct(seqElems, 4, label: "AudioSeal.Mid.Proj")
        let seqBytes = try checkedFloatBufferBytes(elements: seqElems, label: "AudioSeal.Mid.Seq")
        let projBytes = try checkedFloatBufferBytes(elements: projElems, label: "AudioSeal.Mid.Proj")

        var temps: [any MTLBuffer] = []
        let seqA = try acquireScratchBuffer(
            slot: .workspace1, byteCount: seqBytes, capBytes: Self.maxPooledSeqBytes,
            label: "AudioSeal.Workspace.1", temporaries: &temps
        )
        bottleneck.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(seqA.contents(), base, src.count)
            }
        }
        let seqB = try acquireScratchBuffer(
            slot: .workspace2, byteCount: seqBytes, capBytes: Self.maxPooledSeqBytes,
            label: "AudioSeal.Workspace.2", temporaries: &temps
        )
        let skipBuf = try acquireScratchBuffer(
            slot: .workspace4, byteCount: seqBytes, capBytes: Self.maxPooledSeqBytes,
            label: "AudioSeal.Workspace.4", temporaries: &temps
        )
        let projBuf = try acquireScratchBuffer(
            slot: .workspace0, byteCount: projBytes, capBytes: Self.maxPooledProjBytes,
            label: "AudioSeal.Workspace.0", temporaries: &temps
        )
        let hiddenBytes = hidden * 4
        let hBuf0 = try acquireScratchBuffer(
            slot: .hBuf0, byteCount: hiddenBytes, capBytes: hiddenBytes,
            label: "AudioSeal.Mid.H0", temporaries: &temps
        )
        let hBuf1 = try acquireScratchBuffer(
            slot: .hBuf1, byteCount: hiddenBytes, capBytes: hiddenBytes,
            label: "AudioSeal.Mid.H1", temporaries: &temps
        )
        let cBuf = try acquireScratchBuffer(
            slot: .cBuf, byteCount: hiddenBytes, capBytes: hiddenBytes,
            label: "AudioSeal.Mid.C", temporaries: &temps
        )
        let zeroHiddenBuf = try acquireScratchBuffer(
            slot: .zeroHiddenBuf, byteCount: hiddenBytes, capBytes: hiddenBytes,
            label: "AudioSeal.Mid.ZeroH", temporaries: &temps
        )
        if zeroHiddenNeedsZeroing {
            _ = unsafe memset(zeroHiddenBuf.contents(), 0, hiddenBytes)
            zeroHiddenNeedsZeroing = false
        }

        let encOutGeom = Self.conv1dGeometry(
            inLen: frames,
            kernelSize: layers.encoderOutput.kernelSize,
            stride: layers.encoderOutput.stride,
            dilation: layers.encoderOutput.dilation
        )
        let decInGeom = Self.conv1dGeometry(
            inLen: encOutGeom.outLen,
            kernelSize: layers.decoderInput.kernelSize,
            stride: layers.decoderInput.stride,
            dilation: layers.decoderInput.dilation
        )
        let bottleElems = try checkedElementProduct(encOutGeom.outLen, Self.bottleneck, label: "AudioSeal.Mid.Bottle")
        let bottleBytes = try checkedFloatBufferBytes(elements: bottleElems, label: "AudioSeal.Mid.Bottle")
        let bottleBuf = try acquireScratchBuffer(
            slot: .workspace3, byteCount: bottleBytes, capBytes: Self.maxPooledBottleBytes,
            label: "AudioSeal.Workspace.3", temporaries: &temps
        )

        // Pack all middle-stage constants into one 64B-aligned reusable param buffer:
        // slot 0: projParams, 1: encOutParams, 2: decInParams, 3: msgDims,
        // slots 4..<(4 + frames): LSTMStepParams[0..<frames].
        let stepStride = 64
        let (totalParamSlots, slotsOverflow) = frames.addingReportingOverflow(4)
        guard !slotsOverflow else {
            throw Metal4Error.invalidInput("AudioSeal.Params slot count overflow for \(frames) frames.")
        }
        let paramBytes = try checkedParamBufferBytes(
            slotCount: totalParamSlots, slotSize: stepStride, label: "AudioSeal.Params"
        )
        let paramBuf = try acquireScratchBuffer(
            slot: .paramBuf, byteCount: paramBytes, minBytes: Self.minPooledParamBytes,
            capBytes: Self.maxPooledParamBytes, label: "AudioSeal.Params", temporaries: &temps
        )
        let paramBase = unsafe paramBuf.contents()
        func writeParamSlot<T>(_ value: T, slot: Int) {
            precondition(MemoryLayout<T>.stride <= stepStride)
            withUnsafeBytes(of: value) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(paramBase.advanced(by: slot * stepStride), srcBase, src.count)
                }
            }
        }
        writeParamSlot(LSTMProjectParams(frames: UInt32(frames), hidden: UInt32(hidden)), slot: 0)
        writeParamSlot(
            makeConvParams(layer: layers.encoderOutput, inLen: frames, outLen: encOutGeom.outLen, padLeft: encOutGeom.padLeft, flags: 1),
            slot: 1
        )
        writeParamSlot(
            makeConvParams(layer: layers.decoderInput, inLen: encOutGeom.outLen, outLen: decInGeom.outLen, padLeft: decInGeom.padLeft, flags: 0),
            slot: 2
        )
        writeParamSlot(SIMD2<UInt32>(UInt32(encOutGeom.outLen), UInt32(Self.bottleneck)), slot: 3)
        for t in 0 ..< frames {
            writeParamSlot(LSTMStepParams(frameIndex: UInt32(t), hidden: UInt32(hidden)), slot: 4 + t)
        }

        let projParamsAddr = paramBuf.gpuAddress
        let encOutParamsAddr = paramBuf.gpuAddress + UInt64(1 * stepStride)
        let decInParamsAddr = paramBuf.gpuAddress + UInt64(2 * stepStride)
        let msgDimsAddr = paramBuf.gpuAddress + UInt64(3 * stepStride)
        let stepParamsBaseAddr = paramBuf.gpuAddress + UInt64(4 * stepStride)

        let retained: [any MTLBuffer] = [
            weightBuffer, seqA, seqB, skipBuf, projBuf, hBuf0, hBuf1, cBuf,
            zeroHiddenBuf, bottleBuf, paramBuf,
        ]

        func encodeSkipLSTM(
            encoder: any MTL4ComputeCommandEncoder,
            args: any MTL4ArgumentTable,
            lstm: SkipLSTM,
            inBuf: any MTLBuffer,
            outBuf: any MTLBuffer
        ) {
            precondition(inBuf.gpuAddress != outBuf.gpuAddress, "encodeSkipLSTM requires distinct inBuf and outBuf")
            // Layer 0 writes inBuf -> skipBuf (preserving original inBuf untouched as the SkipLSTM residual).
            // Layer 1 writes skipBuf -> outBuf with fused `+ inBuf` epilogue (zero copies, zero trailing add dispatch).
            let layerCount = lstm.layers.count
            var curIn: any MTLBuffer = inBuf
            for (layerIdx, layer) in lstm.layers.enumerated() {
                let isLastLayer = (layerIdx == layerCount - 1)
                let curOut: any MTLBuffer = isLastLayer ? outBuf : skipBuf
                if layerIdx > 0 {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                }
                // Zero hBuf0 and cBuf at start of each LSTM layer.
                encoder.copy(sourceBuffer: zeroHiddenBuf, sourceOffset: 0, destinationBuffer: hBuf0, destinationOffset: 0, size: hidden * 4)
                encoder.copy(sourceBuffer: zeroHiddenBuf, sourceOffset: 0, destinationBuffer: cBuf, destinationOffset: 0, size: hidden * 4)
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)

                // Batch W_ih * curIn + fusedBias across all F frames.
                args.setAddress(curIn.gpuAddress, index: 0)
                args.setAddress(weightBuffer.gpuAddress + UInt64(layer.wIHOffset), index: 1)
                args.setAddress(weightBuffer.gpuAddress + UInt64(layer.fusedBiasOffset), index: 2)
                args.setAddress(projBuf.gpuAddress, index: 3)
                args.setAddress(projParamsAddr, index: 4)
                encoder.setComputePipelineState(lstmProjPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (4 * hidden + 31) / 32, height: (frames + 31) / 32, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
                )

                // Recurrent scan t = 0 ..< frames with threadgroup-staged hShared (8 simdgroups = 256 threads/TG).
                var hRead: any MTLBuffer = hBuf0
                var hWrite: any MTLBuffer = hBuf1
                encoder.setComputePipelineState(isLastLayer ? lstmStepSkipPipe : lstmStepPipe)
                args.setAddress(projBuf.gpuAddress, index: 0)
                args.setAddress(weightBuffer.gpuAddress + UInt64(layer.wHHInterleavedOffset), index: 1)
                args.setAddress(cBuf.gpuAddress, index: 3)
                args.setAddress(curOut.gpuAddress, index: 5)
                if isLastLayer {
                    args.setAddress(inBuf.gpuAddress, index: 7)
                }
                let tgCount = (hidden + 7) / 8

                for t in 0 ..< frames {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(hRead.gpuAddress, index: 2)
                    args.setAddress(hWrite.gpuAddress, index: 4)
                    args.setAddress(stepParamsBaseAddr + UInt64(t * stepStride), index: 6)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: tgCount, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )
                    swap(&hRead, &hWrite)
                }

                curIn = curOut
            }
        }

        try ensureScratchResidencySynced()
        try runtime.submitAndWait(
            temporaryBuffers: temps,
            retainedBuffers: retained
        ) { encoder, args in
            // 1. Encoder SkipLSTM: seqA -> seqB
            encodeSkipLSTM(encoder: encoder, args: args, lstm: layers.encoderLSTM, inBuf: seqA, outBuf: seqB)

            // 2. ELU + encoder.model.15 (512 -> 128): seqB -> bottleBuf
            encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: layers.encoderOutput,
                inBuf: seqB, outBuf: bottleBuf, resBuf: bottleBuf,
                paramAddr: encOutParamsAddr,
                outLen: encOutGeom.outLen
            )

            // 3. Add 0x56C0 message bias [128] across all frames in bottleBuf
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(bottleBuf.gpuAddress, index: 0)
            args.setAddress(weightBuffer.gpuAddress + UInt64(layers.messageBiasOffset), index: 1)
            args.setAddress(msgDimsAddr, index: 2)
            encoder.setComputePipelineState(addBiasInplacePipe)
            encoder.setArgumentTable(args)
            let totalBottle = encOutGeom.outLen * Self.bottleneck
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (totalBottle + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            // 4. decoder.model.0 (128 -> 512): bottleBuf -> seqA
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: layers.decoderInput,
                inBuf: bottleBuf, outBuf: seqA, resBuf: seqA,
                paramAddr: decInParamsAddr,
                outLen: decInGeom.outLen
            )

            // 5. Decoder SkipLSTM: seqA -> seqB
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: [.dispatch, .blit], visibilityOptions: .device)
            encodeSkipLSTM(encoder: encoder, args: args, lstm: layers.decoderLSTM, inBuf: seqA, outBuf: seqB)
        }

        var result = [Float](repeating: 0, count: seqElems)
        let ptr = unsafe seqB.contents().bindMemory(to: Float.self, capacity: seqElems)
        result.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, seqElems * 4)
            }
        }
        return result
    }

    // MARK: - Stage 3: Decoder Convolutions (Single Metal 4 Command Buffer)

    private struct DecoderWindowGeometry {
        let frames: Int
        let stageLens: [(up: Int, padLeft: Int, resMid: Int, resOut: Int)]
        let finalSamples: Int
        let maxElems: Int
        let upParams: [ConvTranspose1dParams]
        let convParams: [Conv1dParams]
    }

    private func buildDecoderGeometry(frames: Int) -> DecoderWindowGeometry {
        var curLen = frames
        var maxElems = frames * Self.lstmDim
        var stageLens: [(up: Int, padLeft: Int, resMid: Int, resOut: Int)] = []
        var upParams: [ConvTranspose1dParams] = []
        var convParams: [Conv1dParams] = []
        for (up, block) in layers.decoderStages {
            let gu = Self.convTranspose1dGeometry(inLen: curLen, kernelSize: up.kernelSize, stride: up.stride)
            let g1 = Self.conv1dGeometry(inLen: gu.outLen, kernelSize: block.conv1.kernelSize, stride: block.conv1.stride, dilation: block.conv1.dilation)
            let g2 = Self.conv1dGeometry(inLen: g1.outLen, kernelSize: block.conv2.kernelSize, stride: block.conv2.stride, dilation: block.conv2.dilation)
            maxElems = max(maxElems, gu.outLen * up.outChannels)
            maxElems = max(maxElems, g1.outLen * block.conv1.outChannels)
            maxElems = max(maxElems, g2.outLen * block.conv2.outChannels)
            stageLens.append((gu.outLen, gu.padLeft, g1.outLen, g2.outLen))
            upParams.append(
                ConvTranspose1dParams(
                    inLen: UInt32(curLen),
                    outLen: UInt32(gu.outLen),
                    inChannels: UInt32(up.inChannels),
                    outChannels: UInt32(up.outChannels),
                    kernelSize: UInt32(up.kernelSize),
                    stride: UInt32(up.stride),
                    padLeft: UInt32(gu.padLeft),
                    flags: 1 // preElu
                )
            )
            convParams.append(makeConvParams(layer: block.conv1, inLen: gu.outLen, outLen: g1.outLen, padLeft: g1.padLeft, flags: 1))
            convParams.append(makeConvParams(layer: block.conv2, inLen: g1.outLen, outLen: g2.outLen, padLeft: g2.padLeft, flags: 3))
            curLen = g2.outLen
        }
        let gOut = Self.conv1dGeometry(
            inLen: curLen,
            kernelSize: layers.decoderOutput.kernelSize,
            stride: layers.decoderOutput.stride,
            dilation: layers.decoderOutput.dilation
        )
        maxElems = max(maxElems, gOut.outLen * layers.decoderOutput.outChannels)
        convParams.append(makeConvParams(layer: layers.decoderOutput, inLen: curLen, outLen: gOut.outLen, padLeft: gOut.padLeft, flags: 1))
        return DecoderWindowGeometry(
            frames: frames,
            stageLens: stageLens,
            finalSamples: gOut.outLen,
            maxElems: maxElems,
            upParams: upParams,
            convParams: convParams
        )
    }

    private func encodeDecoderWindow(
        encoder: any MTL4ComputeCommandEncoder,
        args: any MTL4ArgumentTable,
        geom: DecoderWindowGeometry,
        bufA: any MTLBuffer,
        bufB: any MTLBuffer,
        bufC: any MTLBuffer,
        upParamBaseAddr: UInt64,
        convParamBaseAddr: UInt64
    ) {
        let paramStride = 64
        let curBuf: any MTLBuffer = bufA
        let scratch1: any MTLBuffer = bufB
        let scratch2: any MTLBuffer = bufC
        var convIdx = 0

        for (idx, (up, block)) in layers.decoderStages.enumerated() {
            let sl = geom.stageLens[idx]
            if idx > 0 {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            }
            encodeConvTranspose1d(
                encoder: encoder, args: args, layer: up,
                inBuf: curBuf, outBuf: scratch1,
                paramAddr: upParamBaseAddr + UInt64(idx * paramStride),
                outLen: sl.up, padLeft: sl.padLeft
            )

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: block.conv1,
                inBuf: scratch1, outBuf: scratch2, resBuf: scratch1,
                paramAddr: convParamBaseAddr + UInt64(convIdx * paramStride),
                outLen: sl.resMid
            )
            convIdx += 1

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv1d(
                encoder: encoder, args: args, layer: block.conv2,
                inBuf: scratch2, outBuf: curBuf, resBuf: scratch1,
                paramAddr: convParamBaseAddr + UInt64(convIdx * paramStride),
                outLen: sl.resOut
            )
            convIdx += 1
        }

        encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
        encodeConv1d(
            encoder: encoder, args: args, layer: layers.decoderOutput,
            inBuf: curBuf, outBuf: scratch1, resBuf: scratch1,
            paramAddr: convParamBaseAddr + UInt64(convIdx * paramStride),
            outLen: geom.finalSamples
        )
    }

    private func runDecoderConvs(sequence: [Float], frames: Int) throws -> [Float] {
        try runtime.requireIdle()
        let geom = buildDecoderGeometry(frames: frames)
        let scratchBytes = try checkedFloatBufferBytes(elements: geom.maxElems, label: "AudioSeal.Dec")
        var temps: [any MTLBuffer] = []
        let bufA = try acquireScratchBuffer(
            slot: .workspace0, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.0", temporaries: &temps
        )
        let bufB = try acquireScratchBuffer(
            slot: .workspace1, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.1", temporaries: &temps
        )
        let bufC = try acquireScratchBuffer(
            slot: .workspace2, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.2", temporaries: &temps
        )
        sequence.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(bufA.contents(), base, src.count)
            }
        }
        let (paramBuf, convParamOffset) = try acquirePackedDecoderParamsBuffer(
            upParams: geom.upParams, convParams: geom.convParams,
            label: "AudioSeal.Params", temporaries: &temps
        )

        try ensureScratchResidencySynced()
        try runtime.submitAndWait(
            temporaryBuffers: temps,
            retainedBuffers: [weightBuffer, bufA, bufB, bufC, paramBuf]
        ) { encoder, args in
            encodeDecoderWindow(
                encoder: encoder, args: args, geom: geom,
                bufA: bufA, bufB: bufB, bufC: bufC,
                upParamBaseAddr: paramBuf.gpuAddress,
                convParamBaseAddr: paramBuf.gpuAddress + UInt64(convParamOffset)
            )
        }

        let outCount = geom.finalSamples
        var result = [Float](repeating: 0, count: outCount)
        let ptr = unsafe bufB.contents().bindMemory(to: Float.self, capacity: outCount)
        result.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, outCount * 4)
            }
        }
        return result
    }

    private func runWindowedDecoderConvs(
        sequence: [Float],
        totalFrames: Int,
        sampleCount: Int,
        coreFrames: Int,
        marginFrames: Int
    ) throws -> [Float] {
        let stride = Self.totalStride
        let lstmDim = Self.lstmDim
        struct DecWindowPlan {
            let winStartFrame: Int
            let winFrames: Int
            let sampleLo: Int
            let coreSampleStart: Int
            let copySamples: Int
            let upParamStartIdx: Int
            let convParamStartIdx: Int
            let geom: DecoderWindowGeometry
        }

        var plans: [DecWindowPlan] = []
        var allUpParams: [ConvTranspose1dParams] = []
        var allConvParams: [Conv1dParams] = []
        var maxElems = 1
        var frame = 0
        while frame < totalFrames {
            let coreEnd = min(frame + coreFrames, totalFrames)
            let winStartFrame = max(0, frame - marginFrames)
            let winEndFrame = min(totalFrames, coreEnd + marginFrames)
            let winFrames = winEndFrame - winStartFrame
            let geom = buildDecoderGeometry(frames: winFrames)
            let sampleLo = (frame - winStartFrame) * stride
            let coreStart = frame * stride
            let coreEndSample = min(coreEnd * stride, sampleCount)
            let copySamples = coreEndSample - coreStart
            guard copySamples > 0, geom.finalSamples - sampleLo >= copySamples else {
                throw Metal4Error.gpuExecutionFailed("Incomplete AudioSeal decoder window.")
            }
            maxElems = max(maxElems, geom.maxElems)
            plans.append(DecWindowPlan(
                winStartFrame: winStartFrame,
                winFrames: winFrames,
                sampleLo: sampleLo,
                coreSampleStart: coreStart,
                copySamples: copySamples,
                upParamStartIdx: allUpParams.count,
                convParamStartIdx: allConvParams.count,
                geom: geom
            ))
            allUpParams.append(contentsOf: geom.upParams)
            allConvParams.append(contentsOf: geom.convParams)
            frame = coreEnd
        }

        try runtime.requireIdle()
        let seqBytes = try checkedFloatBufferBytes(elements: sequence.count, label: "AudioSeal.WinDec.Seq")
        let outBytes = try checkedFloatBufferBytes(elements: sampleCount, label: "AudioSeal.WinDec.Out")
        let scratchBytes = try checkedFloatBufferBytes(elements: maxElems, label: "AudioSeal.WinDec")
        var temps: [any MTLBuffer] = []
        let seqBuf = try acquireScratchBuffer(
            slot: .workspace4, byteCount: seqBytes, capBytes: Self.maxPooledIOBytes,
            label: "AudioSeal.Workspace.4", temporaries: &temps
        )
        sequence.withUnsafeBytes { src in
            if let base = src.baseAddress {
                _ = unsafe memcpy(seqBuf.contents(), base, src.count)
            }
        }
        let outDeltaBuf = try acquireScratchBuffer(
            slot: .workspace3, byteCount: outBytes, capBytes: Self.maxPooledIOBytes,
            label: "AudioSeal.Workspace.3", temporaries: &temps
        )
        let bufA = try acquireScratchBuffer(
            slot: .workspace0, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.0", temporaries: &temps
        )
        let bufB = try acquireScratchBuffer(
            slot: .workspace1, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.1", temporaries: &temps
        )
        let bufC = try acquireScratchBuffer(
            slot: .workspace2, byteCount: scratchBytes, capBytes: Self.maxPooledConvBytes,
            label: "AudioSeal.Workspace.2", temporaries: &temps
        )
        let (paramBuf, convParamOffset) = try acquirePackedDecoderParamsBuffer(
            upParams: allUpParams, convParams: allConvParams,
            label: "AudioSeal.Params", temporaries: &temps
        )
        let paramStride = 64

        try ensureScratchResidencySynced()
        try runtime.submitAndWait(
            temporaryBuffers: temps,
            retainedBuffers: [weightBuffer, seqBuf, outDeltaBuf, bufA, bufB, bufC, paramBuf]
        ) { encoder, args in
            for (idx, plan) in plans.enumerated() {
                if idx > 0 {
                    encoder.barrier(afterEncoderStages: [.dispatch, .blit], beforeEncoderStages: .blit, visibilityOptions: .device)
                }
                encoder.copy(
                    sourceBuffer: seqBuf,
                    sourceOffset: plan.winStartFrame * lstmDim * 4,
                    destinationBuffer: bufA,
                    destinationOffset: 0,
                    size: plan.winFrames * lstmDim * 4
                )
                encoder.barrier(afterEncoderStages: .blit, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeDecoderWindow(
                    encoder: encoder, args: args, geom: plan.geom,
                    bufA: bufA, bufB: bufB, bufC: bufC,
                    upParamBaseAddr: paramBuf.gpuAddress + UInt64(plan.upParamStartIdx * paramStride),
                    convParamBaseAddr: paramBuf.gpuAddress + UInt64(convParamOffset + plan.convParamStartIdx * paramStride)
                )
                if plan.copySamples > 0 {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .blit, visibilityOptions: .device)
                    encoder.copy(
                        sourceBuffer: bufB,
                        sourceOffset: plan.sampleLo * 4,
                        destinationBuffer: outDeltaBuf,
                        destinationOffset: plan.coreSampleStart * 4,
                        size: plan.copySamples * 4
                    )
                }
            }
        }

        var result = [Float](repeating: 0, count: sampleCount)
        let ptr = unsafe outDeltaBuf.contents().bindMemory(to: Float.self, capacity: sampleCount)
        result.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, sampleCount * 4)
            }
        }
        return result
    }

    // MARK: - Encoding Helpers

    private func makeConvParams(
        layer: ConvLayer,
        inLen: Int,
        outLen: Int,
        padLeft: Int,
        flags: UInt32
    ) -> Conv1dParams {
        Conv1dParams(
            inLen: UInt32(inLen),
            outLen: UInt32(outLen),
            inChannels: UInt32(layer.inChannels),
            outChannels: UInt32(layer.outChannels),
            kernelSize: UInt32(layer.kernelSize),
            stride: UInt32(layer.stride),
            dilation: UInt32(layer.dilation),
            padLeft: UInt32(padLeft),
            flags: flags
        )
    }

    private func acquireAlignedParamsBuffer<T>(
        _ items: [T],
        label: String,
        temporaries: inout [any MTLBuffer]
    ) throws -> any MTLBuffer {
        let slotSize = 64
        precondition(MemoryLayout<T>.stride <= slotSize)
        let totalBytes = try checkedParamBufferBytes(slotCount: items.count, slotSize: slotSize, label: label)
        let buf = try acquireScratchBuffer(
            slot: .paramBuf, byteCount: totalBytes, minBytes: Self.minPooledParamBytes,
            capBytes: Self.maxPooledParamBytes, label: label, temporaries: &temporaries
        )
        let base = unsafe buf.contents()
        for (i, item) in items.enumerated() {
            withUnsafeBytes(of: item) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: i * slotSize), srcBase, src.count)
                }
            }
        }
        return buf
    }

    private func acquirePackedDecoderParamsBuffer(
        upParams: [ConvTranspose1dParams],
        convParams: [Conv1dParams],
        label: String,
        temporaries: inout [any MTLBuffer]
    ) throws -> (buffer: any MTLBuffer, convParamOffset: Int) {
        let slotSize = 64
        precondition(MemoryLayout<ConvTranspose1dParams>.stride <= slotSize)
        precondition(MemoryLayout<Conv1dParams>.stride <= slotSize)
        let (convOffset, convOffsetOverflow) = upParams.count.multipliedReportingOverflow(by: slotSize)
        let (totalSlots, slotsOverflow) = upParams.count.addingReportingOverflow(convParams.count)
        guard !convOffsetOverflow, !slotsOverflow else {
            throw Metal4Error.invalidInput("\(label) parameter slot count overflow.")
        }
        let totalBytes = try checkedParamBufferBytes(slotCount: totalSlots, slotSize: slotSize, label: label)
        let buf = try acquireScratchBuffer(
            slot: .paramBuf, byteCount: totalBytes, minBytes: Self.minPooledParamBytes,
            capBytes: Self.maxPooledParamBytes, label: label, temporaries: &temporaries
        )
        let base = unsafe buf.contents()
        for (i, item) in upParams.enumerated() {
            withUnsafeBytes(of: item) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: i * slotSize), srcBase, src.count)
                }
            }
        }
        for (i, item) in convParams.enumerated() {
            withUnsafeBytes(of: item) { src in
                if let srcBase = src.baseAddress {
                    _ = unsafe memcpy(base.advanced(by: convOffset + i * slotSize), srcBase, src.count)
                }
            }
        }
        return (buf, convOffset)
    }

    private func encodeConv1d(
        encoder: any MTL4ComputeCommandEncoder,
        args: any MTL4ArgumentTable,
        layer: ConvLayer,
        inBuf: any MTLBuffer,
        outBuf: any MTLBuffer,
        resBuf: any MTLBuffer,
        paramAddr: UInt64,
        outLen: Int
    ) {
        args.setAddress(inBuf.gpuAddress, index: 0)
        args.setAddress(weightBuffer.gpuAddress + UInt64(layer.weightOffset), index: 1)
        args.setAddress(weightBuffer.gpuAddress + UInt64(layer.biasOffset), index: 2)
        args.setAddress(outBuf.gpuAddress, index: 3)
        args.setAddress(resBuf.gpuAddress, index: 4)
        args.setAddress(paramAddr, index: 5)
        if layer.inChannels >= 16 && (layer.inChannels & 3) == 0 && layer.outChannels >= 16 {
            encoder.setComputePipelineState(conv1dTiledPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (layer.outChannels + 31) / 32, height: (outLen + 31) / 32, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        } else {
            let total = outLen * layer.outChannels
            encoder.setComputePipelineState(conv1dPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (total + 255) / 256, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )
        }
    }

    private func encodeConvTranspose1d(
        encoder: any MTL4ComputeCommandEncoder,
        args: any MTL4ArgumentTable,
        layer: ConvLayer,
        inBuf: any MTLBuffer,
        outBuf: any MTLBuffer,
        paramAddr: UInt64,
        outLen: Int,
        padLeft: Int
    ) {
        args.setAddress(inBuf.gpuAddress, index: 0)
        args.setAddress(weightBuffer.gpuAddress + UInt64(layer.weightOffset), index: 1)
        args.setAddress(weightBuffer.gpuAddress + UInt64(layer.biasOffset), index: 2)
        args.setAddress(outBuf.gpuAddress, index: 3)
        args.setAddress(paramAddr, index: 4)
        let qCount = (outLen + padLeft + layer.stride - 1) / layer.stride
        encoder.setComputePipelineState(convT1dTiledPipe)
        encoder.setArgumentTable(args)
        encoder.dispatchThreadgroups(
            threadgroupsPerGrid: MTLSize(
                width: (layer.outChannels + 31) / 32,
                height: (qCount + 31) / 32,
                depth: layer.stride
            ),
            threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
        )
    }
}
