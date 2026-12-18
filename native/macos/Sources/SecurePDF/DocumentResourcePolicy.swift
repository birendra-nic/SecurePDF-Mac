import AppKit
import Darwin

/// Admission limits are safety budgets, not evidence of the blackout's cause.
enum DocumentMemoryPressure {case normal, warning, critical}

struct DocumentResourcePolicy {
    static let baseReservation:UInt64 = 64 * 1024 * 1024
    static let minimumOpenReservation:UInt64 = 32 * 1024 * 1024
    static func openingCost(_ url:URL) async -> UInt64 {
        await Task.detached(priority:.userInitiated) {
            let scoped=url.startAccessingSecurityScopedResource()
            defer {if scoped {url.stopAccessingSecurityScopedResource()}}
            let size=(try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
            return estimate(fileSize:UInt64(max(0,size)))
        }.value
    }
    static func estimate(fileSize:UInt64)->UInt64 {
        let (scaled,overflow)=fileSize.multipliedReportingOverflow(by:2)
        let (total,overflow2)=scaled.addingReportingOverflow(baseReservation)
        return overflow || overflow2 ? UInt64.max : total
    }
    static func rejection(open: Int, pending: Int, pressure: DocumentMemoryPressure, resident: UInt64, physical: UInt64,
                          pendingBytes:UInt64?=nil,incoming:UInt64=baseReservation,available:UInt64?=nil) -> String? {
        let budget = min(UInt64(2 * 1024 * 1024 * 1024), physical / 4)
        if pressure == .critical {
            return "macOS reports critical memory pressure. Wait for memory pressure to ease, then try again. Existing documents and unsaved edits remain open."
        }
        let admissionBudget = pressure == .warning ? budget / 2 : budget
        let committed=max(resident,UInt64(max(0,open))*minimumOpenReservation)
        let reserved=pendingBytes ?? UInt64(max(0,pending))*baseReservation
        // Compare using subtraction so hostile sizes cannot overflow a sum.
        guard committed < admissionBudget,reserved < admissionBudget-committed,
              incoming <= admissionBudget-committed-reserved else {
            return "There is not enough estimated document memory for this PDF. Close an unused document or wait for processing to finish, then try again. Existing documents and unsaved edits remain open."
        }
        if let available {
            // Free + inactive pages are a reclaimability estimate, not a promise.
            // Reserve half for macOS/other apps and all in-flight opens first.
            let usable=available/2
            if reserved >= usable || incoming > usable-reserved {
                return "Available system memory is too low for the estimated PDF opening cost. Close an unused document or try again after other work finishes. Existing documents remain open."
            }
        }
        return nil
    }
    static func availableMemory()->UInt64? {
        var info=vm_statistics64()
        var count=mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size/MemoryLayout<integer_t>.size)
        let host=mach_host_self();defer{mach_port_deallocate(mach_task_self_,host)}
        let result=withUnsafeMutablePointer(to:&info) {
            $0.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
                host_statistics64(host,host_flavor_t(HOST_VM_INFO64),$0,&count)
            }
        }
        guard result == KERN_SUCCESS else{return nil}
        return (UInt64(info.free_count)+UInt64(info.inactive_count))*UInt64(vm_kernel_page_size)
    }
    static func useNativeTab(requested:Bool,parentFullscreen:Bool)->Bool {
        requested
    }
    // Optional read-only kernel signal. Unknown/unavailable values fall back
    // to DispatchSource notifications; never confuse internal enum values
    // with the userspace dispatch flags returned by this sysctl.
    static func pressureState(raw:UInt32)->DocumentMemoryPressure? {
        switch raw {
        case UInt32(DispatchSource.MemoryPressureEvent.normal.rawValue): return .normal
        case UInt32(DispatchSource.MemoryPressureEvent.warning.rawValue): return .warning
        case UInt32(DispatchSource.MemoryPressureEvent.critical.rawValue): return .critical
        default: return nil
        }
    }
    static func currentPressure()->DocumentMemoryPressure? {
        var raw:UInt32=0
        var size=MemoryLayout<UInt32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level",&raw,&size,nil,0) == 0,
              size == MemoryLayout<UInt32>.size else{return nil}
        return pressureState(raw:raw)
    }
    static func residentBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.resident_size) : 0
    }
}
