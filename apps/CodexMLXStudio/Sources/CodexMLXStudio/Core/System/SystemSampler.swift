import Darwin
import Foundation
import Metal

nonisolated struct SystemSnapshot: Sendable, Equatable {
    var physicalBytes: Int64
    var metalCapBytes: Int64
    var wiredBytes: Int64
    var activeBytes: Int64
    var compressedBytes: Int64
    var usedBytes: Int64 { wiredBytes + activeBytes + compressedBytes }
    var swapUsedBytes: Int64
    var swapTotalBytes: Int64
    /// `kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical.
    var pressureLevel: Int

    var pressureLabel: String {
        switch pressureLevel {
        case 4: "critical"
        case 2: "warning"
        default: "normal"
        }
    }

    static let empty = SystemSnapshot(physicalBytes: 0, metalCapBytes: 0, wiredBytes: 0, activeBytes: 0,
                                      compressedBytes: 0, swapUsedBytes: 0, swapTotalBytes: 0, pressureLevel: 1)
}

/// Local machine sampling (F5): Metal working-set cap from `MTLDevice`, VM counters from `host_statistics64`,
/// swap from `vm.swapusage`, pressure from `kern.memorystatus_vm_pressure_level`. Never hardcoded.
nonisolated enum SystemSampler {
    static let physicalMemory: Int64 = Int64(ProcessInfo.processInfo.physicalMemory)

    static let metalCap: Int64 = {
        guard let device = MTLCreateSystemDefaultDevice() else { return 0 }
        return Int64(device.recommendedMaxWorkingSetSize)
    }()

    static let chipName: String = sysctlString("machdep.cpu.brand_string") ?? "Apple silicon"

    static var macOSVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    static func sample() -> SystemSnapshot {
        var snap = SystemSnapshot.empty
        snap.physicalBytes = physicalMemory
        snap.metalCapBytes = metalCap

        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let page = Int64(sysconf(_SC_PAGESIZE))
            snap.wiredBytes = Int64(stats.wire_count) * page
            snap.activeBytes = Int64(stats.active_count) * page
            snap.compressedBytes = Int64(stats.compressor_page_count) * page
        }

        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        if sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 {
            snap.swapUsedBytes = Int64(swap.xsu_used)
            snap.swapTotalBytes = Int64(swap.xsu_total)
        }

        var level: Int32 = 1
        var levelSize = MemoryLayout<Int32>.size
        if sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &levelSize, nil, 0) == 0 {
            snap.pressureLevel = Int(level)
        }
        return snap
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
