import Foundation
import Metal

/// Pipelines built from the shader libraries that hold the 3.2.1 kernels.
///
/// 3.2.1 made its larger products on the GPU's neural accelerators. MLX's kernels for
/// them are in a library of their own, because they round differently when compiled for
/// macOS and iOS 26.0 instead of 26.2. It is opened only on systems and GPUs that have
/// accelerators, and used only if these add as those of the reference did. Everywhere
/// else kernels in ordinary arithmetic take their place. On an M6, which runs both, the
/// two give the same values.
///
/// Metal also leaves the last bits of `exp`, `sin` and similar functions to each GPU. Where these are not
/// those of the reference, the kernels compute the functions themselves, as ExactMaths.h says.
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
    /// MLX's attention with a mask binds the most arguments. Metal does not check a binding
    /// past the end of the argument table, and it overwrites other memory.
    static let argumentBuffers = 16

    /// A kernel that compares what the GPU does with the rules of the reference. It counts the results that
    /// differ and all of them.
    private struct Check {
        let name: String
        let groups: Int
        let results: UInt32

        static let maths = Check(name: "vocello_exact_check_maths", groups: 128, results: 11_534_336)
        static let accelerators = Check(name: "vocello_exact_check_accelerated", groups: 320, results: 294_912)
    }

    let runtime: Metal4Runtime
    /// Whether the kernels leave out the GPU's own maths functions, because one gave other bits.
    let usesPortableMaths: Bool
    /// Whether the larger products run on the neural accelerators. Their kernels have only the GPU's own maths functions.
    let usesAccelerators: Bool
    private let libraries: [any MTLLibrary]
    private var pipelines: [String: any MTLComputePipelineState] = [:]

    /// `accelerator` is empty where there are no accelerators. A check of the GPU ends after its number of milliseconds.
    init(
        runtime: Metal4Runtime, base: [any MTLLibrary], accelerator: [any MTLLibrary],
        mathsTimeoutMS: UInt64 = 10_000, acceleratorTimeoutMS: UInt64 = 10_000
    ) throws {
        guard runtime.maxArgumentBuffers >= Self.argumentBuffers else {
            throw Metal4Error.invalidInput("Exact kernels require maxArgumentBuffers >= \(Self.argumentBuffers).")
        }
        self.runtime = runtime
        usesPortableMaths = try !runtime.allowsGPUMaths || !Self.passes(.maths, base, runtime, timeoutMS: mathsTimeoutMS)
        usesAccelerators = try !usesPortableMaths && runtime.allowsNeuralAccelerators && !accelerator.isEmpty
            && Self.passes(.accelerators, accelerator, runtime, timeoutMS: acceleratorTimeoutMS)
        libraries = base + (usesAccelerators ? accelerator : [])
    }

    convenience init(runtime: Metal4Runtime) throws {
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
        var accelerator: [any MTLLibrary] = []
        if #available(macOS 26.2, iOS 26.2, *), Self.hasAccelerators(architecture: runtime.device.architecture.name) {
            accelerator = [try open(Self.acceleratorBundle)]
        }
        try self.init(runtime: runtime, base: [open(Self.baseBundle)], accelerator: accelerator)
    }

    /// GPUs have the accelerators that MLX used from generation 17 on, and phones from 18 on. The name
    /// of the architecture ends with the generation and the size, as in `applegpu_g18g`.
    static func hasAccelerators(architecture name: String) -> Bool {
        let digits = String(name.dropLast().reversed().prefix(while: \.isNumber).reversed())
        guard let generation = Int(digits) else { return false }
        return generation >= (name.last == "p" ? 18 : 17)
    }

    /// Whether the GPU gives every result that the ordinary kernels expect. These follow the maths functions
    /// and the accelerators of an M6, and Apple promises the same bits for no other GPU or system. The checks
    /// have every shape of product, every function of ExactMaths.h and the quick quotient. They cannot see the part of
    /// `tanh` that ExactMaths.h always leaves to the GPU, or its roots, which an A16 computed as an M6 does. A GPU that cannot build or finish a check does without
    /// them, so it has a queue of its own: a failure stops only that one.
    private static func passes(
        _ kernel: Check, _ libraries: [any MTLLibrary], _ runtime: Metal4Runtime, timeoutMS: UInt64
    ) throws -> Bool {
        guard let library = libraries.first(where: { $0.functionNames.contains(kernel.name) }) else {
            throw Metal4Error.missingShaderFunction(kernel.name)
        }
        guard let state = try? runtime.makePipeline(named: kernel.name, in: library, requiredThreads: 32) else { return false }
        let check = try ExactDispatch(state, groups: (kernel.groups, 1, 1), per: (32, 1, 1))
        let queue = try Metal4Runtime(beside: runtime)
        let counts = try queue.makeSharedBuffer(copying: [UInt32](repeating: 0, count: 2), label: "Exact.Check")
        do {
            try queue.submitAndWait(temporaryBuffers: [counts], timeoutMS: timeoutMS) { encoder, table in
                check.encode(encoder, table, [counts.gpuAddress])
            }
        } catch Metal4Error.gpuExecutionFailed, Metal4Error.gpuExecutionTimeout {
            if !queue.drainAllInFlightSubmissions() { runtime.unfinishedChecks.append((queue, check)) }
            return false
        }
        return counts.read(2) == [0, kernel.results]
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

    /// The more registers a kernel uses, the fewer threads an M1 or M2 allows in a group. So a pipeline asks for
    /// the threads that it needs, and a larger group fails on every GPU.
    ///
    /// - Parameter threads: the most that a group of this kernel has in any call, or nil if its source says it.
    func pipeline(
        _ name: String, _ constants: [Constant] = [], threads: Int? = 256
    ) throws -> any MTLComputePipelineState {
        let key = ([name] + constants.map(\.label)).joined(separator: "_")
        if let cached = pipelines[key] { return cached }
        guard let library = libraries.first(where: { $0.functionNames.contains(name) }) else {
            throw Metal4Error.missingShaderFunction(name)
        }
        // The switch of ExactMaths.h. A kernel without maths functions ignores it.
        let state = try runtime.makePipeline(
            named: name, in: library, constants: constants + [.flag(1_000, usesPortableMaths)], requiredThreads: threads ?? 32
        )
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
