// Measures what a process costs while it runs: once a second, its CPU time,
// how often it woke the processor, and its memory. The numbers come from the
// kernel's own accounting, so a second spent asleep reads 0 and not a decaying
// average as in `ps` or Activity Monitor.
//
// Adds one line for each second to the CSV file:
//   time,label,cpu_percent,wakeups_per_second,memory_mb
// and prints the average CPU use in percent of one core.
//
// Usage: cpuuse <pid> <seconds> <csv file> <label>
import Foundation

let args = CommandLine.arguments
guard args.count == 5, let pid = pid_t(args[1]), let seconds = Int(args[2]), seconds > 0 else {
    FileHandle.standardError.write(Data("usage: cpuuse <pid> <seconds> <csv file> <label>\n".utf8))
    exit(2)
}

struct Reading { let at: UInt64, cpu: UInt64, wakeups: UInt64, memory: UInt64 }

func read() -> Reading {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard result == 0 else {
        FileHandle.standardError.write(Data("process \(pid) is gone\n".utf8))
        exit(1)
    }
    return Reading(at: mach_absolute_time(), cpu: info.ri_user_time + info.ri_system_time,
                   wakeups: info.ri_pkg_idle_wkups + info.ri_interrupt_wkups, memory: info.ri_phys_footprint)
}

// CPU time and the clock are both in Mach ticks, so their ratio needs no units.
func percent(_ from: Reading, _ to: Reading) -> Double { Double(to.cpu - from.cpu) / Double(to.at - from.at) * 100 }

let clock = DateFormatter()
clock.locale = Locale(identifier: "en_US_POSIX")
clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"

if !FileManager.default.fileExists(atPath: args[3]) {
    try! Data("time,label,cpu_percent,wakeups_per_second,memory_mb\n".utf8).write(to: URL(fileURLWithPath: args[3]))
}
let csv = FileHandle(forWritingAtPath: args[3])!
csv.seekToEndOfFile()

let first = read()
var last = first
for _ in 0..<seconds {
    Thread.sleep(forTimeInterval: 1)
    let now = read()
    csv.write(Data(String(format: "%@,%@,%.2f,%llu,%.1f\n", clock.string(from: Date()), args[4],
                          percent(last, now), now.wakeups - last.wakeups, Double(now.memory) / 1_048_576).utf8))
    last = now
}
print(String(format: "%.1f", percent(first, last)))
