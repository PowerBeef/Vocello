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

        /// Refuses a draw that 3.2.1 made in a way that is not ported.
        func check(_ constants: Constants, vocabulary: Int) throws {
            guard temperature > 0, temperature.isFinite, topK > 0, repetitionPenalty > 0, repetitionPenalty.isFinite else {
                throw Metal4Error.invalidInput("Exact sampler requires a positive temperature, top-k and penalty.")
            }
            // It compiled no draw with a penalty, or from the whole vocabulary.
            if case .source = constants, repetitionPenalty != 1 || topK >= vocabulary {
                throw Metal4Error.invalidInput("Exact sampler has no reference for this compiled draw.")
            }
        }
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

    let vocabulary: Int
    private let draw: ExactDispatch

    init(
        _ library: ExactKernelLibrary, _ parameters: ExactParameters,
        vocabulary: Int, settings: Settings, constants: Constants
    ) throws {
        // MLX's sums use one group for these sizes, with four values for each thread.
        guard (1_025 ... 4_096).contains(vocabulary), vocabulary.isMultiple(of: 128) else {
            throw Metal4Error.invalidInput("Exact sampler does not support this vocabulary.")
        }
        try settings.check(constants, vocabulary: vocabulary)
        self.vocabulary = vocabulary
        let range = constants.range
        let values = [
            constants.temperature(settings.temperature), settings.repetitionPenalty, range.divisor, range.ceiling,
        ]
        draw = try ExactDispatch(
            library.pipeline("vocello_exact_sample", threads: nil),
            [(5, try parameters.add([UInt32(vocabulary), UInt32(min(settings.topK, vocabulary))] + values.map(\.bitPattern)))],
            groups: (1, 1, 1), per: (vocabulary / 4, 1, 1)
        )
    }

    /// Reads one row of BF16 scores and one flag byte for each token, then writes
    /// the drawn token and its point in the running sum. Ends with a barrier.
    func encode(_ pass: ExactPass, logits: UInt64, flags: UInt64, bits: UInt64, token: UInt64, point: UInt64) {
        pass.run(draw, [logits, flags, bits, token, point])
        pass.barrier()
    }
}
