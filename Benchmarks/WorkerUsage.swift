import Darwin
import Foundation

enum WorkerUsage {
    static func cpuMS(_ r: rusage_info_v4) -> Double {
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return Double(r.ri_user_time + r.ri_system_time) * Double(scale.numer) / Double(scale.denom) / 1e6
    }

    // Measure only this test's child. File-backed weights contribute to RSS
    // while the footprint also catches extra heap copies of the model.
    static func memory(in app: Bundle) -> rusage_info_v4? {
        process(in: app)?.info
    }

    static func process(in app: Bundle) -> (pid: pid_t, info: rusage_info_v4)? {
        guard let expected = app.url(forAuxiliaryExecutable: "AutospeakInference")?.resolvingSymlinksInPath() else { return nil }
        var pids = [pid_t](repeating: 0, count: 8)
        let n = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        guard n > 0 else { return nil }
        for pid in pids where pid > 0 {
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let executable = path.withUnsafeBufferPointer { URL(fileURLWithPath: String(cString: $0.baseAddress!)) }
            guard executable.resolvingSymlinksInPath() == expected else { continue }
            var info = rusage_info_v4()
            let status = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
            }
            if status == 0 { return (pid, info) }
        }
        return nil
    }
}
