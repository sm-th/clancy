import Darwin
import Foundation
import IOKit.ps

struct Diagnostics {
    var samples = 0
    var skipped = 0
    var ocrRuns = 0
    var ocrFailures = 0
    var recorded = 0
    var ocrSeconds: TimeInterval = 0
    var cpu: Double?
    var memoryBytes: Int64?
    var batteryPercent: Int?
    var lowPower = false
    var storageBytes: Int64 = 0
    var ocrPerMinute: Int?
    var since = Date()

    var averageOCR: TimeInterval? { ocrRuns == 0 ? nil : ocrSeconds / Double(ocrRuns) }
}

struct LoadMeter {
    private var previousCPU: (wall: TimeInterval, cpu: Double)?
    private var counts: [(time: TimeInterval, total: Int)] = []

    mutating func sample(into result: inout Diagnostics) {
        let now = ProcessInfo.processInfo.systemUptime
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let time = Self.seconds(usage.ru_stime) + Self.seconds(usage.ru_utime)
            if let previousCPU, now > previousCPU.wall {
                result.cpu = max(0, (time - previousCPU.cpu) / (now - previousCPU.wall) * 100)
            }
            previousCPU = (now, time)
        }
        result.memoryBytes = Self.residentMemory()
        result.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        result.batteryPercent = Self.battery()
        counts.append((now, result.ocrRuns))
        while counts.count > 2 && counts[1].time <= now - 60 { counts.removeFirst() }
        if let first = counts.first, now > first.time {
            result.ocrPerMinute = Int((Double(result.ocrRuns - first.total) * 60 / (now - first.time)).rounded())
        }
    }

    private static func seconds(_ time: timeval) -> Double {
        Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000
    }

    private static func residentMemory() -> Int64? {
        var info = mach_task_basic_info()
        var size = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let capacity = Int(size)
        let status = withUnsafeMutablePointer(to: &info) { value in
            value.withMemoryRebound(to: integer_t.self, capacity: capacity) { pointer in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), pointer, &size)
            }
        }
        return status == KERN_SUCCESS ? Int64(info.resident_size) : nil
    }

    private static func battery() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let capacity = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            return min(100, max(0, Int((Double(capacity) / Double(maximum) * 100).rounded())))
        }
        return nil
    }
}
