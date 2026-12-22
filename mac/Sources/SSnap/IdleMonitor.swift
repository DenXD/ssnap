import AppKit
import IOKit.ps

/// Tells when the Mac has nothing better to do, so background work goes unnoticed.
final class IdleMonitor {
    /// Seconds without keyboard or mouse input.
    static let quietTime = 60.0
    /// Share of all cores used by other apps, 0...1. Catches games played with a controller, builds and renders.
    private static let maxOtherLoad = 0.3

    private var last: (busy: Double, total: Double, own: Double, helper: pid_t?)?
    private(set) var otherLoad = 1.0

    /// Call every few seconds: the load is measured between calls. `helper` is SSnap's own encoder process, if any.
    func isIdle(helper: pid_t?) -> Bool {
        updateLoad(helper)
        let anyInput = CGEventType(rawValue: ~0)!
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput) >= Self.quietTime
            && otherLoad < Self.maxOtherLoad
            && !ProcessInfo.processInfo.isLowPowerModeEnabled
            && [.nominal, .fair].contains(ProcessInfo.processInfo.thermalState)
            && Self.isOnPowerAdapter
    }

    private static var isOnPowerAdapter: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return true }
        return type != kIOPSBatteryPowerValue
    }

    private func updateLoad(_ helper: pid_t?) {
        var load = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &load) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        var usage = rusage()
        guard result == KERN_SUCCESS, getrusage(RUSAGE_SELF, &usage) == 0 else { return }
        let hz = Double(sysconf(_SC_CLK_TCK))
        let ticks = load.cpu_ticks // user, system, idle, nice
        let busy = (Double(ticks.0) + Double(ticks.1) + Double(ticks.3)) / hz
        let total = busy + Double(ticks.2) / hz
        var own = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
        if let helper { own += Self.cpuTime(of: helper) }
        // When a helper starts or ends, the two samples can't be compared.
        if let last, last.helper == helper, total > last.total {
            otherLoad = max(0, (busy - last.busy) - (own - last.own)) / (total - last.total)
        }
        last = (busy, total, own, helper)
    }

    private static func cpuTime(of pid: pid_t) -> Double {
        var info = rusage_info_v2()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
        }
        var timebase = mach_timebase_info()
        guard result == 0, mach_timebase_info(&timebase) == KERN_SUCCESS else { return 0 }
        return Double(info.ri_user_time + info.ri_system_time) * Double(timebase.numer) / Double(timebase.denom) / 1e9
    }
}
