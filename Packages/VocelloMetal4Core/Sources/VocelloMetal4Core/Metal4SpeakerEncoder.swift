import Darwin
import Foundation
import Metal

/// Native Metal 4 implementation of the Qwen3-TTS ECAPA-TDNN speaker encoder.
///
/// Reads all 76 `speaker_encoder.*` BF16 tensors directly zero-copy from `MAP_SHARED`
/// `Base/model.safetensors` (`+0 MB` `phys_footprint` overhead, `< 1 ms` load) and runs
/// the entire TDNN -> 3x SE-Res2Net -> MFA -> Attentive Statistics Pooling -> FC pipeline
/// in a single Metal 4 command buffer using strict IEEE FP32 `simdgroup_float8x8` tiles.
public final class Metal4SpeakerEncoder {
    public struct Configuration: Sendable, Equatable {
        public let melDim: Int
        public let hiddenChannels: Int
        public let mfaChannels: Int
        public let res2netScale: Int
        public let seChannels: Int
        public let attentionChannels: Int
        public let embeddingDimension: Int
        public let kernelSizes: [Int]
        public let dilations: [Int]
    }

    // Mirror structs matching SpeakerEncoderKernels.metal exactly.
    private struct EcapaConv1dParams {
        var inLen: UInt32
        var outLen: UInt32
        var inChannels: UInt32
        var outChannels: UInt32
        var kernelSize: UInt32
        var dilation: UInt32
        var clampedPad: UInt32
        var inChannelStride: UInt32
        var inChannelOffset: UInt32
        var outChannelStride: UInt32
        var outChannelOffset: UInt32
        var flags: UInt32
    }

    private struct EcapaSliceParams {
        var frames: UInt32
        var width: UInt32
        var srcAStride: UInt32
        var srcAOffset: UInt32
        var srcBStride: UInt32
        var srcBOffset: UInt32
        var dstStride: UInt32
        var dstOffset: UInt32
    }

    private struct EcapaLinearParams {
        var inFeatures: UInt32
        var outFeatures: UInt32
        var activation: UInt32
    }

    private struct EcapaSEResidualParams {
        var frames: UInt32
        var channels: UInt32
        var concatStride: UInt32
        var concatOffset: UInt32
    }

    private struct EcapaASPParams {
        var frames: UInt32
        var channels: UInt32
        var eps: Float
    }

    private struct ConvWeights {
        let weightAddress: UInt64
        let biasAddress: UInt64
        let inChannels: Int
        let outChannels: Int
        let kernelSize: Int
        let dilation: Int
    }

    private struct SERes2NetStage {
        let tdnn1: ConvWeights
        let res2Blocks: [ConvWeights] // scale - 1 (= 7)
        let tdnn2: ConvWeights
        let seConv1: ConvWeights
        let seConv2: ConvWeights
    }

    public let configuration: Configuration

    /// Number of bytes copied into a fallback staging buffer (0 when all tensors are read zero-copy from `MAP_SHARED`).
    public var stagedWeightBytes: Int { stagedBuffer?.length ?? 0 }
    public private(set) var isHibernated: Bool = false

    private let runtime: Metal4Runtime
    private let mapped: MappedSafetensors
    private let usesZeroCopyMappedBuffer: Bool
    private let stagedBuffer: (any MTLBuffer)?
    private let persistentBuffers: [any MTLBuffer]
    private let residencySet: any MTLResidencySet
    internal let wakePrefetchByteRanges: [Range<Int>]
    private let melFrontend: Metal4SpeakerMelFrontend

    private let block0: ConvWeights
    private let stages: [SERes2NetStage]
    private let mfa: ConvWeights
    private let aspTdnn: ConvWeights
    private let aspConv: ConvWeights
    private let fc: ConvWeights

    private let conv1dPipe: any MTLComputePipelineState
    private let copySlicePipe: any MTLComputePipelineState
    private let addSlicesPipe: any MTLComputePipelineState
    private let temporalMeanPipe: any MTLComputePipelineState
    private let linearGemvPipe: any MTLComputePipelineState
    private let seScaleResConcatPipe: any MTLComputePipelineState
    private let aspMeanStdPipe: any MTLComputePipelineState
    private let aspBuildInputPipe: any MTLComputePipelineState
    private let aspPoolPipe: any MTLComputePipelineState

    private static func validateArgumentCapacity(_ runtime: Metal4Runtime) throws {
        guard runtime.maxArgumentBuffers >= 6 else {
            throw Metal4Error.invalidInput("Metal4Runtime requires maxArgumentBuffers >= 6 for the speaker encoder.")
        }
    }

    public convenience init(weightsURL: URL, runtime: Metal4Runtime) throws {
        try Self.validateArgumentCapacity(runtime)
        let mapped = try MappedSafetensors(url: weightsURL, device: runtime.device)
        try self.init(mapped: mapped, runtime: runtime)
    }

    public init(mapped: MappedSafetensors, runtime: Metal4Runtime) throws {
        try Self.validateArgumentCapacity(runtime)
        self.runtime = runtime
        self.mapped = mapped
        self.melFrontend = try Metal4SpeakerMelFrontend()

        self.conv1dPipe = try runtime.pipeline(named: "vocello_ecapa_conv1d_tiled_f32_bf16")
        self.copySlicePipe = try runtime.pipeline(named: "vocello_ecapa_copy_slice_f32")
        self.addSlicesPipe = try runtime.pipeline(named: "vocello_ecapa_add_slices_f32")
        self.temporalMeanPipe = try runtime.pipeline(named: "vocello_ecapa_temporal_mean_f32")
        self.linearGemvPipe = try runtime.pipeline(named: "vocello_ecapa_linear_gemv_f32_bf16")
        self.seScaleResConcatPipe = try runtime.pipeline(named: "vocello_ecapa_se_scale_residual_concat_f32")
        self.aspMeanStdPipe = try runtime.pipeline(named: "vocello_ecapa_asp_mean_std_f32")
        self.aspBuildInputPipe = try runtime.pipeline(named: "vocello_ecapa_asp_build_input_f32")
        self.aspPoolPipe = try runtime.pipeline(named: "vocello_ecapa_asp_pool_f32")

        // Index tensors by stripped suffix after "speaker_encoder.".
        var suffixToFullName: [String: String] = [:]
        for key in mapped.tensors.keys {
            let parts = key.split(separator: ".")
            if let idx = parts.firstIndex(of: "speaker_encoder"), idx + 1 < parts.count {
                let suffix = parts[(idx + 1)...].joined(separator: ".")
                suffixToFullName[suffix] = key
            }
        }

        func requireView(_ suffix: String) throws -> (name: String, view: SafetensorsTensorView) {
            guard let fullName = suffixToFullName[suffix] else {
                throw Metal4Error.missingTensor("speaker_encoder.\(suffix)")
            }
            return (fullName, try mapped.tensor(fullName))
        }

        // Infer architecture dimensions directly from shipping weight shapes (handles 0.6B and 1.7B).
        let (_, b0View) = try requireView("blocks.0.conv.weight")
        let (_, fcView) = try requireView("fc.weight")
        let (_, se1View) = try requireView("blocks.1.se_block.conv1.weight")
        let (_, aspTdnnView) = try requireView("asp.tdnn.conv.weight")
        let (_, mfaView) = try requireView("mfa.conv.weight")

        guard b0View.shape.count == 3, fcView.shape.count == 3,
              se1View.shape.count == 3, aspTdnnView.shape.count == 3, mfaView.shape.count == 3 else {
            throw Metal4Error.shapeMismatch("Expected 3D conv weights in speaker_encoder.")
        }

        let hiddenChannels = b0View.shape[0]
        let (b0Kernel, melDim) = Self.resolveKernelAndInChannels(shape: b0View.shape, expectedKernel: 5)
        let encDim = fcView.shape[0]
        let seChannels = se1View.shape[0]
        let attentionChannels = aspTdnnView.shape[0]
        let mfaChannels = mfaView.shape[0]
        let res2netScale = 8

        guard hiddenChannels > 0, melDim > 0, encDim > 0, seChannels > 0,
              attentionChannels > 0, mfaChannels > 0,
              b0Kernel > 0, (b0Kernel & 1) == 1,
              mfaChannels == hiddenChannels * 3, hiddenChannels % res2netScale == 0 else {
            throw Metal4Error.shapeMismatch(
                "Incompatible speaker_encoder dimensions: mel=\(melDim), hidden=\(hiddenChannels), k0=\(b0Kernel), mfa=\(mfaChannels), se=\(seChannels), attn=\(attentionChannels), enc=\(encDim)"
            )
        }

        self.configuration = Configuration(
            melDim: melDim,
            hiddenChannels: hiddenChannels,
            mfaChannels: mfaChannels,
            res2netScale: res2netScale,
            seChannels: seChannels,
            attentionChannels: attentionChannels,
            embeddingDimension: encDim,
            kernelSizes: [b0Kernel, 3, 3, 3, 1],
            dilations: [1, 2, 3, 4, 1]
        )

        // Two-pass staging builder: keep native 8B-aligned BF16 [cOut, K, cIn] tensors zero-copy,
        // and only stage fallback tensors (non-BF16, PyTorch [cOut, cIn, K], or unaligned) into one buffer.
        enum ResolvedSource {
            case zeroCopy(UInt64)
            case stagedOffset(Int)
        }

        var stagedData = Data()
        func alignStaged256() {
            let rem = stagedData.count & 255
            if rem != 0 {
                stagedData.append(Data(count: 256 - rem))
            }
        }
        func appendBF16(_ bits: [UInt16]) -> Int {
            alignStaged256()
            let offset = stagedData.count
            bits.withUnsafeBytes { bytes in
                unsafe stagedData.append(contentsOf: bytes)
            }
            return offset
        }

        func floatToBF16(_ f: Float) -> UInt16 {
            let bits = f.bitPattern
            if (bits & 0x7FFF_FFFF) > 0x7F80_0000 {
                return UInt16(truncatingIfNeeded: (bits >> 16) | 0x0040)
            }
            let roundingBias: UInt32 = 0x7FFF + ((bits >> 16) & 1)
            return UInt16(truncatingIfNeeded: (bits &+ roundingBias) >> 16)
        }

        func resolve1DBias(_ suffix: String, expectedLen: Int) throws -> ResolvedSource {
            let (fullName, view) = try requireView(suffix)
            guard view.shape == [expectedLen] else {
                throw Metal4Error.shapeMismatch("\(fullName): expected [\(expectedLen)], got \(view.shape)")
            }
            if view.dtype == .bf16 && (view.byteOffset & 7) == 0 {
                return .zeroCopy(mapped.buffer.gpuAddress + UInt64(view.byteOffset))
            }
            let vals = try mapped.readFloatArray(named: fullName)
            return .stagedOffset(appendBF16(vals.map(floatToBF16)))
        }

        func resolve3DWeight(
            _ suffix: String,
            cOut: Int,
            kSize: Int,
            cIn: Int
        ) throws -> ResolvedSource {
            let (fullName, view) = try requireView(suffix)
            guard view.shape.count == 3, view.shape[0] == cOut else {
                throw Metal4Error.shapeMismatch("\(fullName): expected cOut=\(cOut), got \(view.shape)")
            }
            let isMLXLayout = (view.shape[1] == kSize && view.shape[2] == cIn)
            let isTorchLayout = (!isMLXLayout && view.shape[1] == cIn && view.shape[2] == kSize)
            guard isMLXLayout || isTorchLayout else {
                throw Metal4Error.shapeMismatch(
                    "\(fullName): expected [\(cOut), \(kSize), \(cIn)] or [\(cOut), \(cIn), \(kSize)], got \(view.shape)"
                )
            }

            if isMLXLayout && view.dtype == .bf16 && (view.byteOffset & 7) == 0 {
                return .zeroCopy(mapped.buffer.gpuAddress + UInt64(view.byteOffset))
            }

            // Fallback: convert to BF16 and transpose [cOut, cIn, K] -> [cOut, K, cIn] if needed.
            let floats = try mapped.readFloatArray(named: fullName)
            var outBits = [UInt16](repeating: 0, count: floats.count)
            if isMLXLayout {
                for i in 0 ..< floats.count {
                    outBits[i] = floatToBF16(floats[i])
                }
            } else {
                for co in 0 ..< cOut {
                    for ci in 0 ..< cIn {
                        for k in 0 ..< kSize {
                            outBits[(co * kSize + k) * cIn + ci] = floatToBF16(floats[(co * cIn + ci) * kSize + k])
                        }
                    }
                }
            }
            return .stagedOffset(appendBF16(outBits))
        }

        struct PendingConv {
            let w: ResolvedSource
            let b: ResolvedSource
            let inC: Int
            let outC: Int
            let k: Int
            let d: Int
        }

        func pendingConv(_ prefix: String, inC: Int, outC: Int, k: Int, d: Int = 1) throws -> PendingConv {
            PendingConv(
                w: try resolve3DWeight("\(prefix).weight", cOut: outC, kSize: k, cIn: inC),
                b: try resolve1DBias("\(prefix).bias", expectedLen: outC),
                inC: inC,
                outC: outC,
                k: k,
                d: d
            )
        }

        let pBlock0 = try pendingConv("blocks.0.conv", inC: melDim, outC: hiddenChannels, k: b0Kernel, d: 1)
        let chunkC = hiddenChannels / res2netScale
        let stageDilations = [2, 3, 4]
        var pStages: [(tdnn1: PendingConv, res2: [PendingConv], tdnn2: PendingConv, se1: PendingConv, se2: PendingConv)] = []
        for s in 0 ..< 3 {
            let idx = s + 1
            let dil = stageDilations[s]
            let tdnn1 = try pendingConv("blocks.\(idx).tdnn1.conv", inC: hiddenChannels, outC: hiddenChannels, k: 1)
            var res2: [PendingConv] = []
            for r in 0 ..< (res2netScale - 1) {
                res2.append(try pendingConv(
                    "blocks.\(idx).res2net_block.blocks.\(r).conv",
                    inC: chunkC, outC: chunkC, k: 3, d: dil
                ))
            }
            let tdnn2 = try pendingConv("blocks.\(idx).tdnn2.conv", inC: hiddenChannels, outC: hiddenChannels, k: 1)
            let se1 = try pendingConv("blocks.\(idx).se_block.conv1", inC: hiddenChannels, outC: seChannels, k: 1)
            let se2 = try pendingConv("blocks.\(idx).se_block.conv2", inC: seChannels, outC: hiddenChannels, k: 1)
            pStages.append((tdnn1, res2, tdnn2, se1, se2))
        }
        let pMFA = try pendingConv("mfa.conv", inC: mfaChannels, outC: mfaChannels, k: 1)
        let pAspTdnn = try pendingConv("asp.tdnn.conv", inC: mfaChannels * 3, outC: attentionChannels, k: 1)
        let pAspConv = try pendingConv("asp.conv", inC: attentionChannels, outC: mfaChannels, k: 1)
        let pFC = try pendingConv("fc", inC: mfaChannels * 2, outC: encDim, k: 1)

        // Materialize staged buffer ONLY if any tensor needed fallback conversion/alignment.
        let stagedBuf: (any MTLBuffer)?
        if stagedData.isEmpty {
            stagedBuf = nil
        } else {
            alignStaged256()
            let buf = try runtime.makeSharedBuffer(byteCount: stagedData.count, label: "Vocello.ECAPA.StagedWeights")
            unsafe stagedData.withUnsafeBytes { src in
                if let base = src.baseAddress {
                    _ = unsafe memcpy(buf.contents(), base, src.count)
                }
            }
            stagedBuf = buf
        }
        self.stagedBuffer = stagedBuf

        var usesZeroCopy = false
        func finalizeAddress(_ src: ResolvedSource, usesZeroCopy: inout Bool) -> UInt64 {
            switch src {
            case .zeroCopy(let addr):
                usesZeroCopy = true
                return addr
            case .stagedOffset(let off):
                return (stagedBuf?.gpuAddress ?? 0) + UInt64(off)
            }
        }
        func finalizeConv(_ p: PendingConv, usesZeroCopy: inout Bool) -> ConvWeights {
            ConvWeights(
                weightAddress: finalizeAddress(p.w, usesZeroCopy: &usesZeroCopy),
                biasAddress: finalizeAddress(p.b, usesZeroCopy: &usesZeroCopy),
                inChannels: p.inC,
                outChannels: p.outC,
                kernelSize: p.k,
                dilation: p.d
            )
        }

        self.block0 = finalizeConv(pBlock0, usesZeroCopy: &usesZeroCopy)
        self.stages = pStages.map { st in
            SERes2NetStage(
                tdnn1: finalizeConv(st.tdnn1, usesZeroCopy: &usesZeroCopy),
                res2Blocks: st.res2.map { finalizeConv($0, usesZeroCopy: &usesZeroCopy) },
                tdnn2: finalizeConv(st.tdnn2, usesZeroCopy: &usesZeroCopy),
                seConv1: finalizeConv(st.se1, usesZeroCopy: &usesZeroCopy),
                seConv2: finalizeConv(st.se2, usesZeroCopy: &usesZeroCopy)
            )
        }
        self.mfa = finalizeConv(pMFA, usesZeroCopy: &usesZeroCopy)
        self.aspTdnn = finalizeConv(pAspTdnn, usesZeroCopy: &usesZeroCopy)
        self.aspConv = finalizeConv(pAspConv, usesZeroCopy: &usesZeroCopy)
        self.fc = finalizeConv(pFC, usesZeroCopy: &usesZeroCopy)

        self.usesZeroCopyMappedBuffer = usesZeroCopy
        var residentBuffers: [any MTLBuffer] = []
        if usesZeroCopy {
            residentBuffers.append(mapped.buffer)
        }
        if let stagedBuf {
            residentBuffers.append(stagedBuf)
        }
        self.wakePrefetchByteRanges = usesZeroCopy
            ? mapped.coalescedPageAlignedRanges(
                suffixToFullName.values.compactMap { fullName in
                    guard let view = mapped.tensors[fullName] else { return nil }
                    return view.byteOffset ..< (view.byteOffset + view.byteLength)
                }
            )
            : []
        self.persistentBuffers = residentBuffers
        self.residencySet = try runtime.makeResidencySet(buffers: residentBuffers, label: "Vocello.ECAPA.Residency")
        runtime.attachResidencySet(self.residencySet)
        if usesZeroCopy {
            mapped.retainResidency()
        } else if mapped.activeResidentOwnerCount == 0 && !runtime.hasInFlightSubmissions {
            mapped.adviseDontNeed()
        }
    }

    deinit {
        runtime.drainCompletedSubmissions()
        if !isHibernated {
            runtime.detachResidencySet(residencySet)
            if usesZeroCopyMappedBuffer {
                mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
            }
        } else if usesZeroCopyMappedBuffer {
            mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        }
    }

    /// Detaches weight residency and advises Darwin VM (`MADV_DONTNEED`) to reclaim clean weight pages
    /// when no sibling engine shares residency on the underlying mapping.
    public func hibernate() {
        runtime.drainCompletedSubmissions()
        if isHibernated {
            if usesZeroCopyMappedBuffer {
                mapped.flushDeferredDontNeedIfIdle(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
            }
            return
        }
        runtime.detachResidencySet(residencySet)
        if usesZeroCopyMappedBuffer {
            mapped.releaseResidency(canAdviseDontNeed: !runtime.hasInFlightSubmissions)
        }
        isHibernated = true
    }

    /// Re-attaches weight residency ahead of speaker encoding (also invoked automatically on demand),
    /// prefetching only `speaker_encoder.*` pages when zero-copy mapped.
    public func wake() {
        guard isHibernated else { return }
        runtime.attachResidencySet(residencySet)
        if usesZeroCopyMappedBuffer {
            mapped.retainResidency(willNeedByteRanges: wakePrefetchByteRanges)
        }
        isHibernated = false
    }

    /// End-to-end speaker embedding extraction from mono 24 kHz reference audio.
    /// Returns `[embeddingDimension]` strict FP32 embedding (2048 for 1.7B, 1024 for 0.6B).
    public func extractEmbedding(monoPCM audio: [Float], beforeSubmit: () throws -> Void = {}) throws -> [Float] {
        let (mels, frames) = try melFrontend.extract(monoPCM: audio)
        return try encode(melFeatures: mels, frameCount: frames, beforeSubmit: beforeSubmit)
    }

    /// Runs the ECAPA-TDNN GPU graph on precomputed `[frameCount, melDim]` natural-log mel features
    /// inside a single Metal 4 command buffer.
    public func encode(
        melFeatures: [Float], frameCount: Int, beforeSubmit: () throws -> Void = {}
    ) throws -> [Float] {
        try encode(
            melFeatures: melFeatures, frameCount: frameCount,
            compactPooling: runtime.capabilities.supportsApple10 && frameCount >= 256, beforeSubmit: beforeSubmit
        )
    }

    func encode(
        melFeatures: [Float], frameCount: Int, compactPooling: Bool, beforeSubmit: () throws -> Void = {}
    ) throws -> [Float] {
        let melDim = configuration.melDim
        let (expectedElems, elemOverflow) = frameCount.multipliedReportingOverflow(by: melDim)
        guard frameCount > 0, !elemOverflow, melFeatures.count == expectedElems else {
            throw Metal4Error.invalidInput(
                "Invalid melFeatures count \(melFeatures.count) for frameCount=\(frameCount), melDim=\(melDim)."
            )
        }
        guard melFeatures.allSatisfy(\.isFinite) else {
            throw Metal4Error.invalidInput("ECAPA melFeatures contain non-finite values.")
        }
        wake()

        let H = configuration.hiddenChannels     // 512
        let chunkC = H / configuration.res2netScale // 64
        let mfaC = configuration.mfaChannels     // 1536
        let attnC = configuration.attentionChannels // 128
        let seC = configuration.seChannels       // 128
        let encDim = configuration.embeddingDimension // 2048 or 1024

        // Compute exact frame lengths after reflect-padded convs (equals frameCount for all normal clips).
        func reflectConvOutLen(inLen: Int, k: Int, d: Int) throws -> (outLen: Int, clampedPad: Int) {
            let pad = (k - 1) * d / 2
            let clamped = inLen > 1 ? min(pad, max(inLen - 1, 0)) : 0
            let outLen = inLen + 2 * clamped - (k - 1) * d
            guard outLen > 0 else {
                throw Metal4Error.invalidInput("ECAPA input too short (\(inLen) frames) for k=\(k), d=\(d).")
            }
            return (outLen, clamped)
        }

        let b0Geom = try reflectConvOutLen(inLen: frameCount, k: block0.kernelSize, d: block0.dilation)
        let T = b0Geom.outLen
        // Verify Res2Net dilated convs preserve T (clampedPad == pad when T > 4).
        for st in stages {
            let g = try reflectConvOutLen(inLen: T, k: st.res2Blocks[0].kernelSize, d: st.res2Blocks[0].dilation)
            guard g.outLen == T else {
                throw Metal4Error.invalidInput(
                    "ECAPA input too short (\(frameCount) frames) to preserve Res2Net sequence length at dilation \(st.res2Blocks[0].dilation)."
                )
            }
        }

        // With a virtual ASP input the last two MFA rows hold the statistics.
        // The scalar/vector input loads use identical addressing within each 4-wide group.
        let compact = compactPooling && mfaC.isMultiple(of: 4) && attnC <= H
        let (mfaElems, mfaOverflow) = T.multipliedReportingOverflow(by: mfaC)
        let (maxRows, rowOverflow) = compact ? T.addingReportingOverflow(2) : T.multipliedReportingOverflow(by: 3)
        let (maxElems, aspOverflow) = maxRows.multipliedReportingOverflow(by: mfaC)
        let (maxBytes, byteOverflow) = maxElems.multipliedReportingOverflow(by: 4)
        guard !mfaOverflow, !rowOverflow, !aspOverflow, !byteOverflow, mfaC <= Int(UInt32.max) / 3,
              mfaElems <= Int(UInt32.max), T <= Int(Int32.max) / 2,
              maxBytes <= runtime.capabilities.maxBufferLength else {
            throw Metal4Error.invalidInput("ECAPA sequence length \(T) exceeds device buffer/dispatch limits.")
        }

        // Allocate transient activation buffers for one single-command-buffer pass.
        let melBuf = try runtime.makeSharedBuffer(copying: melFeatures, label: "ECAPA.MelIn")
        let curBuf = try runtime.makeSharedBuffer(byteCount: T * H * 4, label: "ECAPA.Cur")
        let nextBuf = try runtime.makeSharedBuffer(byteCount: T * H * 4, label: "ECAPA.Next")
        let tdnn1Buf = try runtime.makeSharedBuffer(byteCount: T * H * 4, label: "ECAPA.TDNN1")
        let res2OutBuf = try runtime.makeSharedBuffer(byteCount: T * H * 4, label: "ECAPA.Res2Out")
        let res2AddBuf = try runtime.makeSharedBuffer(byteCount: T * chunkC * 4, label: "ECAPA.Res2Add")
        let tdnn2Buf = try runtime.makeSharedBuffer(byteCount: T * H * 4, label: "ECAPA.TDNN2")
        let seMeanBuf = try runtime.makeSharedBuffer(byteCount: H * 4, label: "ECAPA.SEMean")
        let seMidBuf = try runtime.makeSharedBuffer(byteCount: seC * 4, label: "ECAPA.SEMid")
        let seGateBuf = try runtime.makeSharedBuffer(byteCount: H * 4, label: "ECAPA.SEGate")
        let concatBuf = try runtime.makeSharedBuffer(byteCount: T * mfaC * 4, label: "ECAPA.Concat")
        let mfaBuf = try runtime.makeSharedBuffer(byteCount: compact ? maxBytes : mfaElems * 4, label: "ECAPA.MFA")
        let meanAddress: UInt64
        let stdAddress: UInt64
        let aspInBuf: any MTLBuffer
        let aspMidBuf: any MTLBuffer
        let aspLogitsBuf: any MTLBuffer
        let aspStorage: [any MTLBuffer]
        if compact {
            meanAddress = mfaBuf.gpuAddress + UInt64(mfaElems * 4)
            stdAddress = meanAddress + UInt64(mfaC * 4)
            aspInBuf = mfaBuf
            // The Res2Net and MFA passes have finished reading TDNN1 and
            // the concatenation before dispatching either ASP convolution.
            aspMidBuf = tdnn1Buf
            aspLogitsBuf = concatBuf
            aspStorage = []
        } else {
            let mean = try runtime.makeSharedBuffer(byteCount: mfaC * 4, label: "ECAPA.ASPMean")
            let std = try runtime.makeSharedBuffer(byteCount: mfaC * 4, label: "ECAPA.ASPStd")
            meanAddress = mean.gpuAddress
            stdAddress = std.gpuAddress
            aspInBuf = try runtime.makeSharedBuffer(byteCount: maxBytes, label: "ECAPA.ASPIn")
            aspMidBuf = try runtime.makeSharedBuffer(byteCount: T * attnC * 4, label: "ECAPA.ASPMid")
            aspLogitsBuf = try runtime.makeSharedBuffer(byteCount: mfaElems * 4, label: "ECAPA.ASPLogits")
            aspStorage = [mean, std, aspInBuf, aspMidBuf, aspLogitsBuf]
        }
        let pooledBuf = try runtime.makeSharedBuffer(byteCount: mfaC * 2 * 4, label: "ECAPA.Pooled")
        let outBuf = try runtime.makeSharedBuffer(byteCount: encDim * 4, label: "ECAPA.Out")

        // Pre-pack all parameter structs into aligned constant buffers (64B slots).
        var convParams: [EcapaConv1dParams] = []
        var sliceParams: [EcapaSliceParams] = []
        var linearParams: [EcapaLinearParams] = []
        var seResParams: [EcapaSEResidualParams] = []

        func pushConv(
            inLen: Int, outLen: Int, layer: ConvWeights, clampedPad: Int,
            inStride: Int? = nil, inOffset: Int = 0,
            outStride: Int? = nil, outOffset: Int = 0,
            flags: UInt32
        ) -> Int {
            let idx = convParams.count
            convParams.append(EcapaConv1dParams(
                inLen: UInt32(inLen),
                outLen: UInt32(outLen),
                inChannels: UInt32(layer.inChannels),
                outChannels: UInt32(layer.outChannels),
                kernelSize: UInt32(layer.kernelSize),
                dilation: UInt32(layer.dilation),
                clampedPad: UInt32(clampedPad),
                inChannelStride: UInt32(inStride ?? layer.inChannels),
                inChannelOffset: UInt32(inOffset),
                outChannelStride: UInt32(outStride ?? layer.outChannels),
                outChannelOffset: UInt32(outOffset),
                flags: flags
            ))
            return idx
        }

        let b0ParamIdx = pushConv(inLen: frameCount, outLen: T, layer: block0, clampedPad: b0Geom.clampedPad, flags: 1)

        struct StageIndices {
            let tdnn1Idx: Int
            let copy0Idx: Int
            let res2Conv1Idx: Int
            let res2AddConvPairs: [(addIdx: Int, convIdx: Int)]
            let tdnn2Idx: Int
            let se1LinIdx: Int
            let se2LinIdx: Int
            let seResIdx: Int
        }

        var stageIndices: [StageIndices] = []
        for (sIdx, st) in stages.enumerated() {
            let tdnn1Idx = pushConv(inLen: T, outLen: T, layer: st.tdnn1, clampedPad: 0, flags: 1)
            let copy0Idx = sliceParams.count
            sliceParams.append(EcapaSliceParams(
                frames: UInt32(T), width: UInt32(chunkC),
                srcAStride: UInt32(H), srcAOffset: 0,
                srcBStride: 0, srcBOffset: 0,
                dstStride: UInt32(H), dstOffset: 0
            ))
            let rPad = (st.res2Blocks[0].kernelSize - 1) * st.res2Blocks[0].dilation / 2
            let res2Conv1Idx = pushConv(
                inLen: T, outLen: T, layer: st.res2Blocks[0], clampedPad: rPad,
                inStride: H, inOffset: chunkC,
                outStride: H, outOffset: chunkC,
                flags: 1
            )
            var pairs: [(Int, Int)] = []
            for chunk in 2 ..< configuration.res2netScale {
                let addIdx = sliceParams.count
                sliceParams.append(EcapaSliceParams(
                    frames: UInt32(T), width: UInt32(chunkC),
                    srcAStride: UInt32(H), srcAOffset: UInt32(chunk * chunkC),
                    srcBStride: UInt32(H), srcBOffset: UInt32((chunk - 1) * chunkC),
                    dstStride: UInt32(chunkC), dstOffset: 0
                ))
                let convIdx = pushConv(
                    inLen: T, outLen: T, layer: st.res2Blocks[chunk - 1], clampedPad: rPad,
                    inStride: chunkC, inOffset: 0,
                    outStride: H, outOffset: chunk * chunkC,
                    flags: 1
                )
                pairs.append((addIdx, convIdx))
            }
            let tdnn2Idx = pushConv(inLen: T, outLen: T, layer: st.tdnn2, clampedPad: 0, flags: 1)
            let se1LinIdx = linearParams.count
            linearParams.append(EcapaLinearParams(inFeatures: UInt32(H), outFeatures: UInt32(seC), activation: 1))
            let se2LinIdx = linearParams.count
            linearParams.append(EcapaLinearParams(inFeatures: UInt32(seC), outFeatures: UInt32(H), activation: 2))
            let seResIdx = seResParams.count
            seResParams.append(EcapaSEResidualParams(
                frames: UInt32(T), channels: UInt32(H),
                concatStride: UInt32(mfaC), concatOffset: UInt32(sIdx * H)
            ))
            stageIndices.append(StageIndices(
                tdnn1Idx: tdnn1Idx,
                copy0Idx: copy0Idx,
                res2Conv1Idx: res2Conv1Idx,
                res2AddConvPairs: pairs,
                tdnn2Idx: tdnn2Idx,
                se1LinIdx: se1LinIdx,
                se2LinIdx: se2LinIdx,
                seResIdx: seResIdx
            ))
        }

        let mfaParamIdx = pushConv(inLen: T, outLen: T, layer: mfa, clampedPad: 0, flags: 1)
        // Keep the same logical channel count, order, ReLU and tanh. Bit 2
        // selects the physical row stride and the two shared statistics rows.
        let aspTdnnParamIdx = pushConv(
            inLen: T, outLen: T, layer: aspTdnn, clampedPad: 0, inStride: compact ? mfaC : nil, flags: compact ? 7 : 3
        )
        let aspConvParamIdx = pushConv(inLen: T, outLen: T, layer: aspConv, clampedPad: 0, flags: 0)
        let fcLinIdx = linearParams.count
        linearParams.append(EcapaLinearParams(inFeatures: UInt32(mfaC * 2), outFeatures: UInt32(encDim), activation: 0))

        let seMeanParamBuf = try runtime.makeConstantBuffer(
            EcapaASPParams(frames: UInt32(T), channels: UInt32(H), eps: 1e-12),
            label: "ECAPA.SEMeanParams"
        )
        let aspParamBuf = try runtime.makeConstantBuffer(
            EcapaASPParams(frames: UInt32(T), channels: UInt32(mfaC), eps: 1e-12),
            label: "ECAPA.ASPParams"
        )
        let convParamBuf = try makeAlignedParamsBuffer(convParams, label: "ECAPA.ConvParams")
        let sliceParamBuf = try makeAlignedParamsBuffer(sliceParams, label: "ECAPA.SliceParams")
        let linearParamBuf = try makeAlignedParamsBuffer(linearParams, label: "ECAPA.LinearParams")
        let seResParamBuf = try makeAlignedParamsBuffer(seResParams, label: "ECAPA.SEResParams")
        let slotStride = 64

        let temps: [any MTLBuffer] = [
            melBuf, curBuf, nextBuf, tdnn1Buf, res2OutBuf, res2AddBuf, tdnn2Buf,
            seMeanBuf, seMidBuf, seGateBuf, concatBuf, mfaBuf,
            pooledBuf, outBuf,
            seMeanParamBuf, aspParamBuf, convParamBuf, sliceParamBuf, linearParamBuf, seResParamBuf,
        ] + aspStorage

        func encodeConv(
            encoder: any MTL4ComputeCommandEncoder,
            args: any MTL4ArgumentTable,
            layer: ConvWeights,
            inBuf: any MTLBuffer,
            outBuf: any MTLBuffer,
            paramIdx: Int,
            outLen: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(layer.weightAddress, index: 1)
            args.setAddress(layer.biasAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(convParamBuf.gpuAddress + UInt64(paramIdx * slotStride), index: 4)
            encoder.setComputePipelineState(conv1dPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (layer.outChannels + 31) / 32, height: (outLen + 31) / 32, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        }

        func encodeLinear(
            encoder: any MTL4ComputeCommandEncoder,
            args: any MTL4ArgumentTable,
            layer: ConvWeights,
            inBuf: any MTLBuffer,
            outBuf: any MTLBuffer,
            paramIdx: Int
        ) {
            args.setAddress(inBuf.gpuAddress, index: 0)
            args.setAddress(layer.weightAddress, index: 1)
            args.setAddress(layer.biasAddress, index: 2)
            args.setAddress(outBuf.gpuAddress, index: 3)
            args.setAddress(linearParamBuf.gpuAddress + UInt64(paramIdx * slotStride), index: 4)
            encoder.setComputePipelineState(linearGemvPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: (layer.outChannels + 3) / 4, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 128, height: 1, depth: 1)
            )
        }

        try beforeSubmit()
        try runtime.submitAndWait(
            temporaryBuffers: temps,
            retainedBuffers: persistentBuffers
        ) { encoder, args in
            // 1. blocks[0]: TimeDelayNetBlock (melDim -> 512, k=5, d=1, reflectPad + ReLU)
            encodeConv(encoder: encoder, args: args, layer: block0, inBuf: melBuf, outBuf: curBuf, paramIdx: b0ParamIdx, outLen: T)

            // 2. blocks[1..3]: SqueezeExcitationRes2NetBlock
            var stageIn: any MTLBuffer = curBuf
            var stageOut: any MTLBuffer = nextBuf
            let chunkTotal = T * chunkC
            let fullTotal = T * H

            for (sIdx, st) in stages.enumerated() {
                let si = stageIndices[sIdx]

                // tdnn1 (512 -> 512, k=1, ReLU)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeConv(encoder: encoder, args: args, layer: st.tdnn1, inBuf: stageIn, outBuf: tdnn1Buf, paramIdx: si.tdnn1Idx, outLen: T)

                // Res2Net chunk 0 copy + chunk 1 conv (independent of each other!)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tdnn1Buf.gpuAddress, index: 0)
                args.setAddress(res2OutBuf.gpuAddress, index: 1)
                args.setAddress(sliceParamBuf.gpuAddress + UInt64(si.copy0Idx * slotStride), index: 2)
                encoder.setComputePipelineState(copySlicePipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (chunkTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                encodeConv(
                    encoder: encoder, args: args, layer: st.res2Blocks[0],
                    inBuf: tdnn1Buf, outBuf: res2OutBuf, paramIdx: si.res2Conv1Idx, outLen: T
                )

                // Res2Net chunks 2..7 sequentially (each depends on previous output chunk)
                for (pairIdx, pair) in si.res2AddConvPairs.enumerated() {
                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    args.setAddress(tdnn1Buf.gpuAddress, index: 0)
                    args.setAddress(res2OutBuf.gpuAddress, index: 1)
                    args.setAddress(res2AddBuf.gpuAddress, index: 2)
                    args.setAddress(sliceParamBuf.gpuAddress + UInt64(pair.addIdx * slotStride), index: 3)
                    encoder.setComputePipelineState(addSlicesPipe)
                    encoder.setArgumentTable(args)
                    encoder.dispatchThreadgroups(
                        threadgroupsPerGrid: MTLSize(width: (chunkTotal + 255) / 256, height: 1, depth: 1),
                        threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                    )

                    encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                    encodeConv(
                        encoder: encoder, args: args, layer: st.res2Blocks[pairIdx + 1],
                        inBuf: res2AddBuf, outBuf: res2OutBuf, paramIdx: pair.convIdx, outLen: T
                    )
                }

                // tdnn2 (512 -> 512, k=1, ReLU)
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeConv(encoder: encoder, args: args, layer: st.tdnn2, inBuf: res2OutBuf, outBuf: tdnn2Buf, paramIdx: si.tdnn2Idx, outLen: T)

                // SE: temporal mean -> conv1+ReLU -> conv2+Sigmoid -> fused scale + residual + concat write
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tdnn2Buf.gpuAddress, index: 0)
                args.setAddress(seMeanBuf.gpuAddress, index: 1)
                args.setAddress(seMeanParamBuf.gpuAddress, index: 2)
                encoder.setComputePipelineState(temporalMeanPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: H, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeLinear(encoder: encoder, args: args, layer: st.seConv1, inBuf: seMeanBuf, outBuf: seMidBuf, paramIdx: si.se1LinIdx)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                encodeLinear(encoder: encoder, args: args, layer: st.seConv2, inBuf: seMidBuf, outBuf: seGateBuf, paramIdx: si.se2LinIdx)

                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(tdnn2Buf.gpuAddress, index: 0)
                args.setAddress(seGateBuf.gpuAddress, index: 1)
                args.setAddress(stageIn.gpuAddress, index: 2)
                args.setAddress(stageOut.gpuAddress, index: 3)
                args.setAddress(concatBuf.gpuAddress, index: 4)
                args.setAddress(seResParamBuf.gpuAddress + UInt64(si.seResIdx * slotStride), index: 5)
                encoder.setComputePipelineState(seScaleResConcatPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (fullTotal + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )

                swap(&stageIn, &stageOut)
            }

            // 3. MFA: TimeDelayNetBlock (1536 -> 1536, k=1, ReLU)
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv(encoder: encoder, args: args, layer: mfa, inBuf: concatBuf, outBuf: mfaBuf, paramIdx: mfaParamIdx, outLen: T)

            // 4. ASP: mean/std -> concat [x, mean, std] -> tdnn(ReLU+tanh) -> conv -> softmax weighted mean/std
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(mfaBuf.gpuAddress, index: 0)
            args.setAddress(meanAddress, index: 1)
            args.setAddress(stdAddress, index: 2)
            args.setAddress(aspParamBuf.gpuAddress, index: 3)
            encoder.setComputePipelineState(aspMeanStdPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: mfaC, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            if !compact {
                encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
                args.setAddress(mfaBuf.gpuAddress, index: 0)
                args.setAddress(meanAddress, index: 1)
                args.setAddress(stdAddress, index: 2)
                args.setAddress(aspInBuf.gpuAddress, index: 3)
                args.setAddress(aspParamBuf.gpuAddress, index: 4)
                encoder.setComputePipelineState(aspBuildInputPipe)
                encoder.setArgumentTable(args)
                encoder.dispatchThreadgroups(
                    threadgroupsPerGrid: MTLSize(width: (mfaElems + 255) / 256, height: 1, depth: 1),
                    threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
                )
            }

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv(encoder: encoder, args: args, layer: aspTdnn, inBuf: aspInBuf, outBuf: aspMidBuf, paramIdx: aspTdnnParamIdx, outLen: T)

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeConv(encoder: encoder, args: args, layer: aspConv, inBuf: aspMidBuf, outBuf: aspLogitsBuf, paramIdx: aspConvParamIdx, outLen: T)

            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            args.setAddress(mfaBuf.gpuAddress, index: 0)
            args.setAddress(aspLogitsBuf.gpuAddress, index: 1)
            args.setAddress(pooledBuf.gpuAddress, index: 2)
            args.setAddress(aspParamBuf.gpuAddress, index: 3)
            encoder.setComputePipelineState(aspPoolPipe)
            encoder.setArgumentTable(args)
            encoder.dispatchThreadgroups(
                threadgroupsPerGrid: MTLSize(width: mfaC, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            // 5. Final FC: [3072] -> [encDim]
            encoder.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch, visibilityOptions: .device)
            encodeLinear(encoder: encoder, args: args, layer: fc, inBuf: pooledBuf, outBuf: outBuf, paramIdx: fcLinIdx)
        }

        var result = [Float](repeating: 0, count: encDim)
        let ptr = unsafe outBuf.contents().bindMemory(to: Float.self, capacity: encDim)
        result.withUnsafeMutableBytes { dst in
            if let base = dst.baseAddress {
                _ = unsafe memcpy(base, ptr, encDim * 4)
            }
        }
        guard result.allSatisfy(\.isFinite) else {
            throw Metal4Error.gpuExecutionFailed("ECAPA speaker encoder produced non-finite embedding values.")
        }
        return result
    }

    // MARK: - Helpers

    private static func resolveKernelAndInChannels(shape: [Int], expectedKernel: Int) -> (kernel: Int, inChannels: Int) {
        if shape[1] == expectedKernel {
            return (shape[1], shape[2])
        }
        if shape[2] == expectedKernel {
            return (shape[2], shape[1])
        }
        return shape[1] < shape[2] ? (shape[1], shape[2]) : (shape[2], shape[1])
    }

    private func makeAlignedParamsBuffer<T>(_ items: [T], label: String) throws -> any MTLBuffer {
        let slotSize = 64
        precondition(MemoryLayout<T>.stride <= slotSize)
        let buf = try runtime.makeSharedBuffer(byteCount: max(slotSize, items.count * slotSize), label: label)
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
}
