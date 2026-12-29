import AutospeakCore
import Darwin
import Foundation

/// Signal only the benchmark's worker. The Mac's memory pressure is unchanged.
@main private struct PressureBenchmark {
    @MainActor static func main() async {
        guard CommandLine.arguments.count == 2, let app = Bundle(path: CommandLine.arguments[1]),
              LocalModel.installed else {
            FileHandle.standardError.write(Data("Build the app and install the local model first.\n".utf8))
            exit(2)
        }
        var config = AutospeakConfig()
        config.usesLocalModel = true
        let worker = LocalSuggestionBackend(config: config, application: app)
        do {
            let current = try await measure(worker, app: app, signal: true)
            let next = try await measure(worker, app: app, signal: false)
            let result: [String: Any] = [
                "scenario": "local/pressure", "foregroundReplies": 2,
                "releaseMs": current.ms, "subsequentIdleMs": next.ms,
                "peakObservedFootprintBytes": max(current.peak, next.peak)
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        } catch {
            worker.unload()
            FileHandle.standardError.write(Data("Local memory pressure check failed (\(error)).\n".utf8))
            exit(1)
        }
    }

    private enum Failure: Error {
        case missingWorker, missedRequest, noReply, restarted, helperStillRunning, missingTypingGrace
    }

    @MainActor private static func measure(_ worker: LocalSuggestionBackend, app: Bundle,
                                           signal: Bool) async throws -> (ms: Double, peak: UInt64) {
        let request = SuggestionRequest(generationID: signal ? 1 : 2, app: .discord, windowTitle: "Sample",
            ocrTranscript: "[Other] What should I add to a grilled cheese sandwich?",
            mode: .ambientGhost, hasSpeakerLabels: true)
        var finished: UInt64?
        let job = Task { @MainActor in
            defer { finished = DispatchTime.now().uptimeNanoseconds }
            return try await worker.generateSuggestions(for: request)
        }
        defer { job.cancel() }
        let deadline = ContinuousClock.now + .seconds(15)
        var pid: pid_t?
        var peak: UInt64 = 0
        while finished == nil {
            if let child = WorkerUsage.process(in: app) {
                if let pid, pid != child.pid { throw Failure.restarted }
                if pid == nil {
                    pid = child.pid
                    if signal { worker.setMemoryPressure(true) }
                }
                peak = max(peak, child.info.ri_phys_footprint)
            } else if pid == nil && ContinuousClock.now >= deadline {
                throw Failure.missingWorker
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard !(try await job.value).suggestions.isEmpty else { throw Failure.noReply }
        guard let pid, let start = finished else { throw Failure.missedRequest }
        // A missing rusage sample alone cannot certify that a worker exited.
        while kill(pid, 0) == 0 || errno != ESRCH {
            guard DispatchTime.now().uptimeNanoseconds - start < 6_000_000_000 else {
                throw Failure.helperStillRunning
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard WorkerUsage.process(in: app) == nil else { throw Failure.restarted }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        if !signal && elapsed < 1_000 { throw Failure.missingTypingGrace }
        return (elapsed, peak)
    }
}
