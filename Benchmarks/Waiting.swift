import AutospeakCore
import Darwin
import Foundation

// Exercise the real process runner without accessing Codex or any account.
// The child deliberately produces no data during a six-second model wait.
@main private struct Waiting {
    static func sample() -> rusage_info_v4 {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(status == 0)
        return usage
    }

    static func main() async throws {
        let runner = FoundationCodexProcessRunner()
        func pause(_ seconds: String) async throws {
            let result = try await runner.run(executable: URL(fileURLWithPath: "/bin/sleep"),
                                              arguments: [seconds], stdin: Data(), directory: FileManager.default.temporaryDirectory,
                                              timeout: 12)
            guard result.status == 0, result.stderr.isEmpty else { exit(2) }
        }
        try await pause("0.01")
        let before = sample()
        let start = DispatchTime.now().uptimeNanoseconds
        try await pause("6")
        let after = sample()
        let wakeups = after.ri_interrupt_wkups - before.ri_interrupt_wkups
        let record: [String: Any] = [
            "scenario": "process/wait", "wakeups": wakeups,
            "ms": Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6,
            "cpuMS": WorkerUsage.cpuMS(after) - WorkerUsage.cpuMS(before)
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        if CommandLine.arguments.contains("--check"), wakeups >= 20 { exit(1) }
    }
}
