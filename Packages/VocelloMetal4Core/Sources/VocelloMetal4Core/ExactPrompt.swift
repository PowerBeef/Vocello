import Foundation
import Metal

/// Builds the Talker's prompt as shipped 3.2.1 did, from text tokens and the voice.
///
/// The text table is a quarter of the model file. Only the rows a prompt names are
/// copied out of the mapped file.
///
/// Not a product path yet. The engine does not call it.
struct ExactPrompt {
    /// One request, as 3.2.1 laid it out for each mode.
    struct Request {
        enum Speaker {
            /// Values that the speaker encoder read from a Clone sample.
            case values([Float])
            /// The codec token of a Built-in Voice.
            case token(Int32)
        }

        enum Text {
            /// Clone with a transcript: the transcript and the script, then every
            /// code group of each frame of the sample.
            case clone([Int32], codes: [[Int32]])
            /// Built-in Voice and Voice Design: the assistant turn, whose script the
            /// model reads before it speaks.
            case whole([Int32])
            /// Clone without a transcript: the assistant turn, whose script follows
            /// one token for each frame.
            case streamed([Int32])
        }

        /// The user turn with the delivery or the voice description. Empty without one.
        var instruction: [Int32] = []
        /// `<|im_start|>assistant` and its line break.
        let role: [Int32]
        let text: Text
        /// The language's codec token, or nil when the model should decide.
        let language: Int32?
        /// Nil for Voice Design.
        let speaker: Speaker?
    }

    struct Output {
        /// BF16 embeddings, one row after another.
        let embeddings: [UInt16]
        let rows: Int
        /// Text rows for the first generated frames, added to their code embeddings.
        let following: [UInt16]
        /// Added to the code embeddings of every later frame, in BF16.
        let pad: [UInt16]
    }

    /// Tokens after the script in an assistant turn: its end, a line break, and the
    /// role again. 3.2.1 projected them with the script and then dropped them, and the
    /// row count of a product decides how it rounds.
    private static let turnEnding = 5

    private let engine: Metal4TalkerEngine
    private let library: ExactKernelLibrary
    private let config: Metal4Qwen3Config
    /// BF16 tables of every code group, the Talker's first.
    private let codeTables: [(address: UInt64, rows: Int)]
    private let text: (weight: UInt64, scales: UInt64, biases: UInt64)

    init(engine: Metal4TalkerEngine, library: ExactKernelLibrary, config: Metal4Qwen3Config) throws {
        try library.requireRuntime(of: engine)
        let width = engine.configuration.hiddenSize
        guard case .q8(let weight, let scales, let biases, ExactKernelRules.groupSize) = engine.textEmbedding.encoding else {
            throw Metal4Error.invalidInput("Exact prompt requires an 8-bit text embedding in groups of 64.")
        }
        let tables = [engine.codecEmbedding] + engine.cpCodecEmbeddings.prefix(engine.cpLMHeads.count)
        codeTables = tables.compactMap { table in table.bfloatTable(width: width).map { ($0, table.vocabSize) } }
        guard codeTables.count == engine.cpLMHeads.count + 1 else {
            throw Metal4Error.invalidInput("Exact prompt requires a BF16 embedding table for every code.")
        }
        text = (weight, scales, biases)
        self.engine = engine
        self.library = library
        self.config = config
    }

    func build(_ request: Request) throws -> Output {
        // A temporary buffer that is read or filled stays in the surrounding pool.
        try autoreleasepool { try buildInPool(request) }
    }

    private func buildInPool(_ request: Request) throws -> Output {
        let codec = config.talkerConfig, width = engine.configuration.hiddenSize, groups = codeTables.count
        let role = request.role, turn: [Int32]?, script: Range<Int>, codes: [[Int32]], streams: Bool
        switch request.text {
        case .clone(let text, let frames):
            guard !frames.isEmpty, frames.allSatisfy({ $0.count == groups }) else {
                throw Metal4Error.shapeMismatch("Exact prompt needs whole code frames.")
            }
            guard request.instruction.isEmpty else {
                throw Metal4Error.invalidInput("3.2.1 gave a Clone no instruction.")
            }
            (turn, script, codes, streams) = (nil, 0 ..< text.count, frames, false)
        case .whole(let tokens), .streamed(let tokens):
            guard tokens.count > role.count + Self.turnEnding, tokens.starts(with: role), tokens.suffix(role.count).elementsEqual(role) else {
                throw Metal4Error.shapeMismatch("Exact prompt needs a whole assistant turn.")
            }
            (turn, script, codes) = (tokens, role.count ..< tokens.count - Self.turnEnding, [])
            if case .streamed = request.text { streams = true } else { streams = false }
        }
        guard role.count == 3, !script.isEmpty else {
            throw Metal4Error.shapeMismatch("Exact prompt needs three role tokens and some text.")
        }
        if case .values(let values) = request.speaker, values.count != width || !values.allSatisfy(\.isFinite) {
            throw Metal4Error.shapeMismatch("Exact prompt speaker embedding does not match the model.")
        }
        let work = try Work(engine, library)

        let special = try [config.ttsBosTokenId, config.ttsEosTokenId, config.ttsPadTokenId].map(Self.token)
        let (bos, eos, pad): (Int32, Int32, Int32) = (0, 1, 2)
        let thinking = try (request.language == nil ? [codec.codecNothinkId, codec.codecThinkBosId]
            : [codec.codecThinkId, codec.codecThinkBosId]).map(Self.token)
        let opening = try thinking + (request.language.map { [$0] } ?? []) + [Self.token(codec.codecThinkEosId)]
        let codecPad = try Self.token(codec.codecPadId), codecBos = try Self.token(codec.codecBosId)

        // The opening codec tokens, the speaker and the codec pad each get a text
        // row. Then come the text with its end, and the codec start with the voice. A
        // streamed script puts only its first token there, on the codec start.
        let roleRow = request.instruction.count, openingRow = roleRow + role.count
        let textRow = openingRow + opening.count + (request.speaker == nil ? 0 : 1) + 1
        let voiceRow = textRow + (streams ? 0 : script.count + 1)
        let rows = voiceRow + 1 + codes.count
        guard rows <= engine.configuration.maxPositionEmbeddings else {
            throw Metal4Error.invalidInput("Exact prompt is longer than the model allows.")
        }
        let out = try work.make("Rows", rows * width * 2), specials = try work.make("Special", special.count * width * 2)
        func row(_ index: Int) -> UInt64 { out.gpuAddress + UInt64(index * width * 2) }

        // 3.2.1 projected each of these lists separately.
        var lists = [(ids: special, out: specials.gpuAddress), (role, row(roleRow))]
        if !request.instruction.isEmpty { lists.append((request.instruction, row(0))) }
        var turnRows: (any MTLBuffer)?
        if let turn {
            let buffer = try work.make("Turn", turn.count * width * 2)
            lists.append((turn, buffer.gpuAddress))
            turnRows = buffer
        } else if case .clone(let text, _) = request.text {
            lists.append((text, row(textRow)))
        }
        try project(lists, work)

        let table = codeTables[0], tokens = (specials.gpuAddress, special.count)
        // One take each, so that an addition always follows the row it adds to.
        try work.take([Int32](repeating: pad, count: textRow - openingRow - 1) + [bos], tokens, to: row(openingRow))
        if let turn, let turnRows {
            let kept = streams ? script.prefix(1) : script
            try work.take(kept.map(Int32.init), (turnRows.gpuAddress, turn.count), to: row(textRow))
        }
        if !streams {
            try work.take([eos], tokens, to: row(voiceRow - 1))
            try work.take([codecBos] + codes.map { $0[0] }, table, to: row(voiceRow))
        }
        work.barrier()
        try work.take(opening, table, to: row(openingRow), adds: true)
        try work.take([codecPad], table, to: row(textRow - 1), adds: true)
        switch request.speaker {
        case .values(let values):
            let buffer = try work.make(copying: values.map(ExactLayerBuilder.bfloat16), "Speaker")
            try work.take([0], (buffer.gpuAddress, 1), to: row(textRow - 2), adds: true)
        case .token(let token): try work.take([token], table, to: row(textRow - 2), adds: true)
        case nil: break
        }
        if streams {
            try work.take([codecBos], table, to: row(voiceRow), adds: true)
        } else {
            for group in 1 ..< groups where !codes.isEmpty {
                try work.take(codes.map { $0[group] }, codeTables[group], to: row(voiceRow + 1), adds: true)
                work.barrier()
            }
            try work.add(table.address + UInt64(Int(codecPad) * width * 2), rows: script.count + 1, to: row(textRow))
            try work.add(specials.gpuAddress + UInt64(Int(pad) * width * 2), rows: 1 + codes.count, to: row(voiceRow))
        }

        try work.submit()
        var following: [UInt16] = []
        if streams, let turnRows {
            following = Self.read(turnRows, count: (script.count - 1) * width, at: (script.lowerBound + 1) * width)
                + Self.read(specials, count: width, at: Int(eos) * width)
        }
        return Output(
            embeddings: Self.read(out, count: rows * width), rows: rows, following: following,
            pad: Self.read(specials, count: width, at: Int(pad) * width)
        )
    }

    /// The BF16 embedding of a first code, read from the mapped file.
    func firstCode(_ token: UInt32) throws -> [UInt16] {
        guard token < codeTables[0].rows else { throw Metal4Error.invalidInput("Exact prompt code is out of range.") }
        let width = engine.configuration.hiddenSize
        return unsafe [UInt16](unsafeUninitializedCapacity: width) { target, count in
            if let address = target.baseAddress {
                unsafe engine.copyWeights(
                    at: codeTables[0].address + UInt64(Int(token) * width * 2), count: width * 2, to: UnsafeMutableRawPointer(address)
                )
            }
            count = width
        }
    }

    // MARK: - Text

    /// Looks up each group of tokens and projects it: product, bias, SiLU, product, bias.
    private func project(_ lists: [(ids: [Int32], out: UInt64)], _ work: Work) throws {
        let table = engine.textEmbedding, first = engine.textProjFC1, second = engine.textProjFC2
        let ids = lists.flatMap(\.ids)
        guard ids.allSatisfy({ $0 >= 0 && Int($0) < table.vocabSize }) else {
            throw Metal4Error.invalidInput("Exact prompt text token is out of range.")
        }
        // Eight bits for each weight, and one BF16 scale and bias for each group.
        let sideBytes = table.dim / ExactKernelRules.groupSize * 2
        let sources = try [(text.weight, table.dim), (text.scales, sideBytes), (text.biases, sideBytes)].map { address, bytes in
            let buffer = try work.make("TextRows", ids.count * bytes)
            for (index, id) in ids.enumerated() {
                unsafe engine.copyWeights(
                    at: address + UInt64(Int(id) * bytes), count: bytes, to: buffer.contents().advanced(by: index * bytes)
                )
            }
            return buffer.gpuAddress
        }
        let raw = try work.make("Text", ids.count * table.dim * 2)
        let middle = try work.make("TextMiddle", ids.count * first.outFeatures * 2)
        work.run(
            try ExactDispatch(
                library.pipeline("affine_dequantize_bfloat16_t_gs_64_b_8"), threads: (ids.count * table.dim, 1, 1), per: (256, 1, 1)
            ),
            sources + [raw.gpuAddress]
        )
        work.barrier()
        var starts = [0]
        for list in lists { starts.append(starts[starts.count - 1] + list.ids.count) }
        func offset(_ buffer: any MTLBuffer, _ index: Int, _ width: Int) -> UInt64 {
            buffer.gpuAddress + UInt64(starts[index] * width * 2)
        }
        try work.products(lists.enumerated().map { index, list in
            (first, list.ids.count, offset(raw, index, first.inFeatures), offset(middle, index, first.outFeatures))
        })
        work.run(
            try ExactDispatch(
                library.pipeline("vocello_exact_silu"), threads: (ids.count * first.outFeatures, 1, 1), per: (256, 1, 1)
            ),
            [middle.gpuAddress]
        )
        work.barrier()
        try work.products(lists.enumerated().map { index, list in
            (second, list.ids.count, offset(middle, index, second.inFeatures), list.out)
        })
    }

    private static func token(_ value: Int) throws -> Int32 {
        guard let token = Int32(exactly: value), token >= 0 else {
            throw Metal4Error.invalidInput("Exact prompt token is out of range.")
        }
        return token
    }

    private static func read(_ buffer: any MTLBuffer, count: Int, at index: Int = 0) -> [UInt16] {
        unsafe [UInt16](unsafeUninitializedCapacity: count) { target, used in
            if let address = target.baseAddress {
                _ = unsafe memcpy(address, buffer.contents().advanced(by: index * 2), count * 2)
            }
            used = count
        }
    }
}

// MARK: - One submission

extension ExactPrompt {
    /// Collects the steps of one prompt, with the buffers they use, and submits them.
    fileprivate final class Work {
        private enum Step {
            case barrier
            case dispatch(ExactDispatch, [UInt64])
            case products([ExactPass.Product])
        }

        private let engine: Metal4TalkerEngine
        private let library: ExactKernelLibrary
        private let parameters: ExactParameters
        private var buffers: [any MTLBuffer]
        private var steps: [Step] = []

        init(_ engine: Metal4TalkerEngine, _ library: ExactKernelLibrary) throws {
            self.engine = engine
            self.library = library
            parameters = try ExactParameters(engine.runtime)
            buffers = [parameters.buffer]
        }

        func make(_ label: String, _ bytes: Int) throws -> any MTLBuffer {
            let buffer = try engine.runtime.makeSharedBuffer(byteCount: bytes, label: "Exact.Prompt.\(label)")
            buffers.append(buffer)
            return buffer
        }

        func make<T: BitwiseCopyable>(copying values: [T], _ label: String) throws -> any MTLBuffer {
            let buffer = try engine.runtime.makeSharedBuffer(copying: values, label: "Exact.Prompt.\(label)")
            buffers.append(buffer)
            return buffer
        }

        func barrier() { steps.append(.barrier) }

        func run(_ dispatch: ExactDispatch, _ tensors: [UInt64]) { steps.append(.dispatch(dispatch, tensors)) }

        /// Copies the named rows of a BF16 table, or adds them to the rows there.
        func take(_ ids: [Int32], _ table: (address: UInt64, rows: Int), to out: UInt64, adds: Bool = false) throws {
            guard ids.allSatisfy({ $0 >= 0 && Int($0) < table.rows }) else {
                throw Metal4Error.invalidInput("Exact prompt code is out of range.")
            }
            let width = engine.configuration.hiddenSize
            let dispatch = try ExactDispatch(
                library.pipeline("vocello_exact_take_rows"), [(3, try parameters.add([UInt32(width), adds ? 1 : 0]))],
                threads: (width, ids.count, 1), per: (256, 1, 1)
            )
            run(dispatch, [try make(copying: ids, "Indices").gpuAddress, table.address, out])
        }

        /// Adds one row to each of `rows` rows.
        func add(_ value: UInt64, rows: Int, to out: UInt64) throws {
            let width = engine.configuration.hiddenSize
            run(try ExactDispatch(
                library.pipeline("vocello_exact_add_bias"), [(2, try parameters.add(UInt32(width)))],
                threads: (rows * width, 1, 1), per: (256, 1, 1)
            ), [out, value])
        }

        /// Independent projections, then a barrier.
        func products(_ list: [(Metal4TalkerEngine.LinearWeights, rows: Int, x: UInt64, out: UInt64)]) throws {
            steps.append(.products(try list.map { weights, rows, x, out in
                let linear = try ExactLinear(library, parameters, weights, rows: rows)
                let parts = linear.partBytes == 0 ? nil : try make("Parts", linear.partBytes).gpuAddress
                return (linear, weights, x: x, out: out, parts: parts)
            }))
        }

        func submit() throws {
            engine.wake()
            try engine.runtime.submitAndWait(
                temporaryBuffers: buffers, retainedBuffers: [engine.mapped.buffer]
            ) { encoder, table in
                let pass = ExactPass(encoder: encoder, table: table)
                for step in steps {
                    switch step {
                    case .barrier: pass.barrier()
                    case .dispatch(let dispatch, let tensors): pass.run(dispatch, tensors)
                    case .products(let list): pass.products(list)
                    }
                }
            }
        }
    }
}
