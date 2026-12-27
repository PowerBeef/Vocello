import Foundation
import Metal

/// The random state of 3.2.1: Threefry-2x32 keys, split once for each draw.
///
/// It is integer arithmetic, so the CPU gives the same bits as MLX's GPU kernel.
struct ExactRandomState: Equatable {
    private(set) var key: (UInt32, UInt32)

    init(seed: UInt64) {
        key = (UInt32(truncatingIfNeeded: seed >> 32), UInt32(truncatingIfNeeded: seed))
    }

    static func == (a: Self, b: Self) -> Bool { a.key == b.key }

    /// Bits for the next draw. In each frame the Talker draws before the predictor.
    mutating func next() -> UInt32 {
        // MLX fills the four split words as two pairs: counters (0, 2) and (1, 3).
        let first = Self.hash(key, (0, 2)), second = Self.hash(key, (1, 3))
        key = (first.0, second.0)
        return Self.hash((first.1, second.1), (0, 0)).0
    }

    static func hash(_ key: (UInt32, UInt32), _ count: (UInt32, UInt32)) -> (UInt32, UInt32) {
        let rotations: [[UInt32]] = [[13, 15, 26, 6], [17, 29, 16, 24]]
        let keys = [key.0, key.1, key.0 ^ key.1 ^ 0x1BD1_1BDA]
        var x = count.0 &+ keys[0], y = count.1 &+ keys[1]
        for round in 0 ..< 5 {
            for rotation in rotations[round % 2] {
                x = x &+ y
                y = (y << rotation) | (y >> (32 - rotation))
                y ^= x
            }
            x = x &+ keys[(round + 1) % 3]
            y = y &+ keys[(round + 2) % 3] &+ UInt32(round + 1)
        }
        return (x, y)
    }
}

/// One draw as 3.2.1 made it: temperature, top-k and a categorical sample in FP32.
struct ExactSampler {
    struct Settings: Equatable {
        var temperature: Float = 0.9
        var topK = 50
        var repetitionPenalty: Float = 1
    }

    /// Where MLX kept the constants of the draw.
    enum Constants {
        /// Separate operations, as for the Talker. The constants are exact.
        case arrays
        /// Compiled into a kernel, as for the predictor. MLX wrote them into the
        /// kernel source with seven digits, which changes two of them.
        case source

        /// What 2^32 and the largest value below one became.
        var range: (divisor: Float, ceiling: Float) {
            switch self {
            case .arrays: (4_294_967_296, Float(1).nextDown)
            case .source: (4.294967e+09, 0.9999999)
            }
        }

        func temperature(_ value: Float) -> Float {
            switch self {
            case .arrays: value
            case .source:
                Float(unsafe String(format: "%.7g", locale: Locale(identifier: "en_US_POSIX"), Double(value))) ?? value
            }
        }
    }

    /// Working buffers for one vocabulary.
    struct Scratch {
        let scores, negated, order, probabilities, total, running: any MTLBuffer
        /// Sorted values, their tokens and the split points of a two-block sort.
        let blocks: [any MTLBuffer]
        var all: [any MTLBuffer] { [scores, negated, order, probabilities, total, running] + blocks }
    }

    let vocabulary: Int
    private let score, probability, sum, scan, draw: ExactDispatch
    private let sort: [ExactDispatch]

    init(
        _ library: ExactKernelLibrary, _ parameters: ExactParameters,
        vocabulary: Int, settings: Settings, constants: Constants
    ) throws {
        // MLX sorts 1,025 to 2,048 scores in one block and up to 4,096 in two. Its
        // sums use one group for the same sizes.
        guard (1_025 ... 4_096).contains(vocabulary), vocabulary.isMultiple(of: 128) else {
            throw Metal4Error.invalidInput("Exact sampler does not support this vocabulary.")
        }
        guard settings.temperature > 0, settings.temperature.isFinite, settings.topK > 0,
              settings.repetitionPenalty > 0, settings.repetitionPenalty.isFinite else {
            throw Metal4Error.invalidInput("Exact sampler requires a positive temperature, top-k and penalty.")
        }
        // 3.2.1 compiled no draw with a penalty, so its rounding is unknown.
        if case .source = constants, settings.repetitionPenalty != 1 {
            throw Metal4Error.invalidInput("Exact sampler has no reference for a compiled draw with a penalty.")
        }
        self.vocabulary = vocabulary
        let count = Int32(vocabulary), threads = (vocabulary, 1, 1)
        score = try ExactDispatch(
            library.pipeline("vocello_exact_scores"),
            [(4, try parameters.add([constants.temperature(settings.temperature), settings.repetitionPenalty]))],
            threads: threads, per: (256, 1, 1)
        )
        if vocabulary <= 2_048 {
            let one = try parameters.add(Int32(1)), unused = try parameters.add(Int32.max)
            sort = [try ExactDispatch(
                library.pipeline("carg_block_sort_float32_uint32_bn512_tn4"),
                [(2, try parameters.add(count)), (3, one), (4, one), (5, unused), (6, unused)],
                groups: (1, 1, 1), per: (512, 1, 1)
            )]
        } else {
            let size = try parameters.add(count), one = try parameters.add(Int32(1)), two = try parameters.add(Int32(2))
            sort = [
                try ExactDispatch(
                    library.pipeline("sort_mbsort_float32_uint32_bn512_tn4"),
                    [(3, size), (4, one), (5, one), (6, one), (7, try parameters.add(Int64(vocabulary)))],
                    groups: (2, 1, 1), per: (512, 1, 1)
                ),
                try ExactDispatch(
                    library.pipeline("partition_mbsort_float32_uint32_bn512_tn4"),
                    [(3, size), (4, two), (5, two)], groups: (1, 1, 1), per: (3, 1, 1)
                ),
                try ExactDispatch(
                    library.pipeline("merge_mbsort_float32_uint32_bn512_tn4"),
                    [(5, size), (6, two), (7, two)], groups: (2, 1, 1), per: (512, 1, 1)
                ),
            ]
        }
        probability = try ExactDispatch(
            library.pipeline("vocello_exact_probabilities"),
            [(3, try parameters.add(UInt32(min(settings.topK, vocabulary))))], threads: threads, per: (256, 1, 1)
        )
        let size = try parameters.add(UInt64(vocabulary))
        sum = try ExactDispatch(
            library.pipeline("all_reduce_sumfloat32"), [(2, size), (3, size)],
            threads: (vocabulary / 4, 1, 1), per: (vocabulary / 4, 1, 1)
        )
        scan = try ExactDispatch(
            library.pipeline("contig_scan_exclusive_sum_float32_float32"), [(2, size)],
            threads: (vocabulary / 4, 1, 1), per: (vocabulary / 4, 1, 1)
        )
        let range = constants.range
        draw = try ExactDispatch(
            library.pipeline("vocello_exact_draw"),
            [(5, try parameters.add([UInt32(vocabulary), range.divisor.bitPattern, range.ceiling.bitPattern]))],
            threads: (1, 1, 1), per: (1, 1, 1)
        )
    }

    func makeScratch(_ runtime: Metal4Runtime) throws -> Scratch {
        func make(_ label: String, _ count: Int) throws -> any MTLBuffer {
            try runtime.makeSharedBuffer(byteCount: count * 4, label: "Exact.\(label)")
        }
        return Scratch(
            scores: try make("Scores", vocabulary), negated: try make("Negated", vocabulary),
            order: try make("Order", vocabulary), probabilities: try make("Probabilities", vocabulary),
            total: try make("Total", 1), running: try make("Running", vocabulary),
            blocks: sort.count == 1 ? [] : [
                try make("SortedValues", vocabulary), try make("SortedTokens", vocabulary),
                try make("Splits", 3), try make("MergedValues", vocabulary),
            ]
        )
    }

    /// Reads one row of BF16 scores and one flag byte for each token, then writes
    /// the drawn token and its point in the running sum. Ends with a barrier.
    func encode(
        _ pass: ExactPass, _ scratch: Scratch,
        logits: UInt64, flags: UInt64, bits: UInt64, token: UInt64, point: UInt64
    ) {
        func run(_ dispatch: ExactDispatch, _ buffers: [any MTLBuffer]) { pass.run(dispatch, buffers.map(\.gpuAddress)) }
        pass.run(score, [logits, flags, scratch.scores.gpuAddress, scratch.negated.gpuAddress])
        pass.barrier()
        if sort.count == 1 {
            run(sort[0], [scratch.negated, scratch.order])
        } else {
            let (values, tokens, splits, merged) = (scratch.blocks[0], scratch.blocks[1], scratch.blocks[2], scratch.blocks[3])
            run(sort[0], [scratch.negated, values, tokens])
            pass.barrier()
            run(sort[1], [splits, values, tokens])
            pass.barrier()
            run(sort[2], [splits, values, tokens, merged, scratch.order])
        }
        pass.barrier()
        run(probability, [scratch.scores, scratch.order, scratch.probabilities])
        pass.barrier()
        run(sum, [scratch.probabilities, scratch.total])
        run(scan, [scratch.probabilities, scratch.running])
        pass.barrier()
        pass.run(draw, [scratch.running.gpuAddress, scratch.total.gpuAddress, token, point, bits])
        pass.barrier()
    }
}
