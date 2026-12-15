import Darwin
import Foundation

// Read process counters only. No focus, window, screen or conversation access.
func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

let args = CommandLine.arguments
guard args.count == 2, let pid = Int32(args[1]), pid > 0 else {
    fail("Start exactly one copy of Autospeak and run the idle check again.")
}

func readUsage() -> rusage_info_v4 {
    var path = [CChar](repeating: 0, count: 4096)
    var counts = rusage_info_v4()
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
          path.withUnsafeBufferPointer({ String(cString: $0.baseAddress!) }).hasSuffix("/Autospeak.app/Contents/MacOS/AutospeakApp"),
          withUnsafeMutablePointer(to: &counts, { pointer in
              pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                  proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
              }
          }) == 0 else { fail("The Autospeak app is unavailable.") }
    return counts
}

let before = readUsage()
let start = DispatchTime.now().uptimeNanoseconds
Thread.sleep(forTimeInterval: 90)
let after = readUsage()
let end = DispatchTime.now().uptimeNanoseconds
guard before.ri_proc_start_abstime == after.ri_proc_start_abstime else {
    fail("Autospeak restarted during sampling.")
}
var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
let cpu = after.ri_user_time + after.ri_system_time - before.ri_user_time - before.ri_system_time
let result: [String: Any] = [
    "scenario": "installed/idle",
    "seconds": Double(end - start) / 1e9,
    "cpuMS": Double(cpu) * Double(timebase.numer) / Double(timebase.denom) / 1e6,
    "wakeups": after.ri_interrupt_wkups - before.ri_interrupt_wkups,
    "footprintBytes": after.ri_phys_footprint,
    "residentBytes": after.ri_resident_size,
    "readBytes": after.ri_diskio_bytesread - before.ri_diskio_bytesread,
    "writtenBytes": after.ri_diskio_byteswritten - before.ri_diskio_byteswritten,
    "logicalWriteBytes": after.ri_logical_writes - before.ri_logical_writes
]
print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
