import Darwin
import Foundation
import Metal
#if os(iOS)
import os
#endif

/// Process-level XNU VM and Metal allocation telemetry snapshot.
public struct Metal4MemorySnapshot: Sendable, Equatable {
    public let physFootprintBytes: UInt64
    public let internalBytes: UInt64
    public let externalBytes: UInt64
    public let compressedBytes: UInt64
    public let residentBytes: UInt64
    public let metalAllocatedBytes: UInt64
    public let availableHeadroomBytes: UInt64?

    public var physFootprintMB: Double { Double(physFootprintBytes) / 1_048_576.0 }
    public var internalMB: Double { Double(internalBytes) / 1_048_576.0 }
    public var externalMB: Double { Double(externalBytes) / 1_048_576.0 }
    public var compressedMB: Double { Double(compressedBytes) / 1_048_576.0 }
    public var residentMB: Double { Double(residentBytes) / 1_048_576.0 }
    public var metalAllocatedMB: Double { Double(metalAllocatedBytes) / 1_048_576.0 }
    public var availableHeadroomMB: Double? {
        availableHeadroomBytes.map { Double($0) / 1_048_576.0 }
    }

    /// Captures the current process XNU `task_vm_info` and Metal device allocated size.
    public static func capture(device: (any MTLDevice)? = nil) -> Metal4MemorySnapshot {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            unsafe ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                unsafe task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        let metalBytes = UInt64(max(0, device?.currentAllocatedSize ?? 0))
        #if os(iOS)
        let headroom: UInt64? = UInt64(os_proc_available_memory())
        #else
        let headroom: UInt64? = nil
        #endif

        guard kr == KERN_SUCCESS else {
            return Metal4MemorySnapshot(
                physFootprintBytes: 0,
                internalBytes: 0,
                externalBytes: 0,
                compressedBytes: 0,
                residentBytes: 0,
                metalAllocatedBytes: metalBytes,
                availableHeadroomBytes: headroom
            )
        }
        return Metal4MemorySnapshot(
            physFootprintBytes: info.phys_footprint,
            internalBytes: info.internal,
            externalBytes: info.external,
            compressedBytes: info.compressed,
            residentBytes: info.resident_size,
            metalAllocatedBytes: metalBytes,
            availableHeadroomBytes: headroom
        )
    }
}
