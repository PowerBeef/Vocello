import Foundation
import Metal

/// Pipelines built from the shader libraries that hold the 3.2.1 kernels.
///
/// The accelerator library is compiled for macOS and iOS 26.2 because its kernels
/// round differently when compiled for 26.0. It is opened only where MLX would
/// have used it, so 26.0 and 26.1 never load it.
final class ExactKernelLibrary {
    enum Constant: Equatable {
        case flag(Int, Bool)
        case integer(Int, Int32)

        var label: String {
            switch self {
            case .flag(let index, let value): "\(index)\(value ? "t" : "n")"
            case .integer(let index, let value): "\(index)=\(value)"
            }
        }
    }

    static let baseBundle = "VocelloExactShaders"
    static let acceleratorBundle = "VocelloExactAcceleratorShaders"
    /// MLX's two-pass attention binds the most arguments. Metal does not check a binding
    /// past the end of the argument table, and it overwrites other memory.
    static let argumentBuffers = 18

    let runtime: Metal4Runtime
    let rules: ExactKernelRules
    private let base: [any MTLLibrary]
    private let accelerator: [any MTLLibrary]
    private var pipelines: [String: any MTLComputePipelineState] = [:]

    init(
        runtime: Metal4Runtime, rules: ExactKernelRules, base: [any MTLLibrary], accelerator: [any MTLLibrary]
    ) throws {
        guard !rules.usesAccelerator || !accelerator.isEmpty else {
            throw Metal4Error.shaderLibraryUnavailable("The accelerator kernels are missing.")
        }
        guard runtime.maxArgumentBuffers >= Self.argumentBuffers else {
            throw Metal4Error.invalidInput("Exact kernels require maxArgumentBuffers >= \(Self.argumentBuffers).")
        }
        self.runtime = runtime
        self.rules = rules
        self.base = base
        self.accelerator = rules.usesAccelerator ? accelerator : []
    }

    convenience init(runtime: Metal4Runtime) throws {
        let rules = try ExactKernelRules(device: runtime.device)
        func open(_ bundle: String) throws -> any MTLLibrary {
            guard let url = Metal4Runtime.findPrecompiledMetallibURL(bundleName: bundle) else {
                throw Metal4Error.shaderLibraryUnavailable("\(bundle).bundle not found.")
            }
            do {
                return try runtime.device.makeLibrary(URL: url)
            } catch {
                throw Metal4Error.shaderLibraryUnavailable("\(bundle).bundle did not load.")
            }
        }
        try self.init(
            runtime: runtime, rules: rules, base: [open(Self.baseBundle)],
            accelerator: rules.usesAccelerator ? [open(Self.acceleratorBundle)] : []
        )
    }

    /// The library that everything on one runtime shares, so that each pipeline is built once. The
    /// runtime does not keep it.
    static func shared(by runtime: Metal4Runtime) throws -> ExactKernelLibrary {
        if let library = runtime.exactLibrary { return library }
        let library = try ExactKernelLibrary(runtime: runtime)
        runtime.exactLibrary = library
        return library
    }

    /// Work goes through the engine's runtime, and only this one's argument table was checked.
    func requireRuntime(of engine: Metal4TalkerEngine) throws {
        guard engine.runtime === runtime else {
            throw Metal4Error.invalidInput("Exact kernels must share the engine's runtime.")
        }
    }

    func pipeline(_ name: String, _ constants: [Constant] = []) throws -> any MTLComputePipelineState {
        let key = ([name] + constants.map(\.label)).joined(separator: "_")
        if let cached = pipelines[key] { return cached }
        guard let library = (accelerator + base).first(where: { $0.functionNames.contains(name) }) else {
            throw Metal4Error.missingShaderFunction(name)
        }
        let state = try runtime.makePipeline(named: name, in: library, constants: constants, requiredThreads: 32)
        pipelines[key] = state
        return state
    }
}

/// Small dispatch parameters in one shared buffer, for one submission or for many.
final class ExactParameters {
    let buffer: any MTLBuffer
    private var used = 0

    init(_ runtime: Metal4Runtime, capacity: Int = 16_384) throws {
        buffer = try runtime.makeSharedBuffer(byteCount: capacity, label: "Exact.Parameters")
    }

    func add<T: BitwiseCopyable>(_ values: [T]) throws -> UInt64 {
        let start = (used + 15) & ~15
        let count = values.count * MemoryLayout<T>.stride
        guard count > 0, start + count <= buffer.length else {
            throw Metal4Error.invalidInput("Exact dispatch parameters exceed their buffer.")
        }
        buffer.write(values, atByte: start)
        used = start + count
        return buffer.gpuAddress + UInt64(start)
    }

    func add<T: BitwiseCopyable>(_ value: T) throws -> UInt64 { try add([value]) }

    /// Makes room for the next submission. The GPU must have finished the last one.
    func clear() { used = 0 }
}

extension MTLBuffer {
    func write<T: BitwiseCopyable>(_ values: [T], atByte start: Int = 0) {
        values.withUnsafeBytes { source in
            precondition(start >= 0 && start + source.count <= length)
            if let address = source.baseAddress { _ = unsafe memcpy(contents().advanced(by: start), address, source.count) }
        }
    }

    func read<T: BitwiseCopyable>(_ count: Int, atByte start: Int = 0) -> [T] {
        let bytes = count * MemoryLayout<T>.stride
        precondition(count >= 0 && start >= 0 && start + bytes <= length)
        return unsafe [T](unsafeUninitializedCapacity: count) { target, filled in
            if let address = target.baseAddress { _ = unsafe memcpy(address, contents().advanced(by: start), bytes) }
            filled = count
        }
    }
}

/// One prepared dispatch. Tensor addresses are supplied when it is encoded.
struct ExactDispatch {
    let state: any MTLComputePipelineState
    /// Fixed parameters as (argument index, address).
    let parameters: [(index: Int, address: UInt64)]
    let grid: MTLSize
    let group: MTLSize
    /// MLX dispatches some kernels by thread count and others by group count.
    let countsThreads: Bool

    init(
        _ state: any MTLComputePipelineState, _ parameters: [(index: Int, address: UInt64)] = [],
        groups: (Int, Int, Int), per group: (Int, Int, Int)
    ) throws {
        try Self.check(state, parameters, group)
        self.state = state
        self.parameters = parameters
        self.grid = MTLSize(width: groups.0, height: groups.1, depth: groups.2)
        self.group = MTLSize(width: group.0, height: group.1, depth: group.2)
        self.countsThreads = false
    }

    init(
        _ state: any MTLComputePipelineState, _ parameters: [(index: Int, address: UInt64)] = [],
        threads: (Int, Int, Int), per group: (Int, Int, Int)
    ) throws {
        try Self.check(state, parameters, group)
        self.state = state
        self.parameters = parameters
        self.grid = MTLSize(width: threads.0, height: threads.1, depth: threads.2)
        self.group = MTLSize(width: group.0, height: group.1, depth: group.2)
        self.countsThreads = true
    }

    private static func check(
        _ state: any MTLComputePipelineState, _ parameters: [(index: Int, address: UInt64)], _ group: (Int, Int, Int)
    ) throws {
        guard parameters.allSatisfy({ $0.index < ExactKernelLibrary.argumentBuffers }) else {
            throw Metal4Error.invalidInput("An exact kernel has too many arguments.")
        }
        guard group.0 * group.1 * group.2 <= state.maxTotalThreadsPerThreadgroup else {
            throw Metal4Error.pipelineCreationFailed(name: "exact kernel", detail: "threadgroup is too large")
        }
    }

    /// Binds `tensors` from argument 0 up, then the fixed parameters.
    func encode(
        _ encoder: any MTL4ComputeCommandEncoder, _ table: any MTL4ArgumentTable, _ tensors: [UInt64]
    ) {
        for (index, address) in tensors.enumerated() { table.setAddress(address, index: index) }
        for parameter in parameters { table.setAddress(parameter.address, index: parameter.index) }
        encoder.setComputePipelineState(state)
        encoder.setArgumentTable(table)
        if countsThreads {
            encoder.dispatchThreads(threadsPerGrid: grid, threadsPerThreadgroup: group)
        } else {
            encoder.dispatchThreadgroups(threadgroupsPerGrid: grid, threadsPerThreadgroup: group)
        }
    }
}
