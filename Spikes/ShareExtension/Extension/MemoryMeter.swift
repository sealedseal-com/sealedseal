@preconcurrency import Darwin
import Foundation
import Synchronization
import os

/// Memory as the system counts it against the limit of the extension.
struct MemoryUse {
    let used: Int
    /// 0 when the process has no limit.
    let available: Int

    static func now() -> MemoryUse {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return MemoryUse(
            used: status == KERN_SUCCESS ? Int(info.phys_footprint) : 0, available: Int(os_proc_available_memory()))
    }
}

/// Reads the memory every 2 ms on a thread of its own, because decoding of a photo has a short peak.
final class MemoryPeak: Sendable {
    private struct State {
        var peak = 0
        var isRunning = true
    }
    private let state = Mutex(State())

    init() {
        Thread.detachNewThread { [self] in
            while state.withLock({ $0.isRunning }) {
                sample()
                usleep(2000)
            }
        }
    }

    /// The highest use since the start, in bytes.
    func stop() -> Int {
        sample()
        return state.withLock {
            $0.isRunning = false
            return $0.peak
        }
    }

    private func sample() {
        let used = MemoryUse.now().used
        state.withLock { $0.peak = max($0.peak, used) }
    }
}
