import AutospeakCore
import CoreGraphics
import Darwin
import Foundation

// Each visit gets a new focus token and an authoritative read. There is no
// desktop reader or network backend. Optional inference runs the actual helper.
@MainActor private final class Chat: WindowContextCapturing, TextInserting, SuggestionBackend {
    let patch = CGContext(data: nil, width: 1200, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    let samples: [(String, String, String)] = [
        ("com.hnc.Discord", "https://discord.com/channels/1/10", "What kind of music would go well with a sunset?"),
        ("com.apple.MobileSMS", "", "What should I add to a grilled cheese sandwich?"),
        ("com.google.Chrome", "https://www.instagram.com/direct/t/31/", "I'm learning to make pottery. What should I try making next?")
    ]
    let pages: [[ChatMessage]]
    var index = 0
    var reads = 0, patches = 0, calls = 0, bytes = 0
    var answered = false
    var revision = 0
    var expected: String { "reply \(index)-\(revision)" }

    init() {
        let now = Date()
        pages = samples.enumerated().map { index, sample in
            var rows: [ChatMessage] = []
            for i in 1...[8, 24, 56][index] {
                rows.append(.init(i.isMultiple(of: 3) ? "yeah for sure" : "i took photo \(i) at the park",
                                  author: i.isMultiple(of: 3) ? .me : .other, sentAt: now.addingTimeInterval(Double(i - 100)), id: "r\(i)"))
            }
            rows.append(.init(sample.2, author: .other, sentAt: now, id: "turn-\(index)"))
            return rows
        }
    }

    func snapshot() -> FocusedComposerSnapshot {
        let sample = samples[index]
        return .init(bundleIdentifier: sample.0, appName: "Chat", windowTitle: "Conversation \(index)",
                     browserURL: sample.1.isEmpty ? nil : sample.1, windowID: UInt32(100 + index),
                     windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 700),
                     inputFrameAX: CGRect(x: 60, y: 600, width: 620, height: 34), caretFrameAX: nil,
                     axRole: index == 1 ? "AXTextField" : "AXTextArea", isSecureField: false, isEmpty: true,
                     placeholderValue: "Message", processID: Int32(100 + index))
    }
    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        precondition(!includePNGData)
        patches += 1
        return read(patch)
    }
    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        read(nil)
    }
    func read(_ image: CGImage?) -> CapturedWindowContext {
        reads += 1
        var rows = pages[index]
        if revision > 0 {
            // The wording repeats but the host identifies an entirely new post.
            rows[rows.count - 1] = .init(samples[index].2, author: .other, sentAt: rows.last?.sentAt,
                                         id: "again-\(index)-\(revision)")
        }
        if answered { rows.append(.init("my answer", author: .me, sentAt: Date(), id: "answer")) }
        return .init(transcript: "", page: .init(messages: rows), composerBackgroundPatch: image)
    }
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool { false }
    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        precondition(request.ocrTranscript.contains(samples[index].2))
        calls += 1
        bytes += PromptSanitizer.buildPrompt(for: request, customStylePrompt: "").utf8.count
        return .init(suggestions: [.init(text: expected, tone: "casual")])
    }
}

private struct Usage {
    var cpu: Double
    var footprint: UInt64
    var writes: UInt64
    var wakeups: UInt64
    init() {
        var r = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &r) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        precondition(result == 0)
        cpu = WorkerUsage.cpuMS(r)
        footprint = r.ri_phys_footprint
        writes = r.ri_logical_writes
        wakeups = r.ri_interrupt_wkups
    }
}

@main private struct Switching {
    @MainActor static func main() async throws {
        let local = CommandLine.arguments.contains("--local")
        let changing = CommandLine.arguments.contains("--changing")
        let count = changing ? (local ? 18 : 270) : (local ? 12 : 300)
        let chat = Chat()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.instantSuggestions = false
        config.conversation.continueWhileTyping = true
        config.usesLocalModel = local
        config.conversation.prepareRecentReplies = true
        let app = local ? Bundle(path: CommandLine.arguments[1]) : nil
        let worker = app.map { LocalSuggestionBackend(config: config, application: $0) }
        defer { worker?.unload() }
        let c = AutospeakCoordinator(config: config, backend: chat, localBackend: worker, capturer: chat, inserter: chat)
        func visit(_ index: Int) async throws -> String? {
            c.leaveForAnotherApp()
            precondition(c.activeSnapshot == nil && c.activeGhostText == nil && c.currentDisplayedTokens.isEmpty)
            chat.index = index
            await c.handleFocusUpdate(chat.snapshot())
            await c.pollCaptureIfNeeded()
            if let error = c.lastErrorMessage { throw NSError(domain: error, code: 1) }
            if c.activeGhostText != nil && c.latestComposerPatch !== chat.patch { throw NSError(domain: "missing composer patch", code: 4) }
            return c.activeGhostText
        }
        for i in chat.samples.indices {
            guard try await visit(i) != nil else { throw NSError(domain: "missing first reply", code: 2) }
        }
        let calls = chat.calls, bytes = chat.bytes, reads = chat.reads, patches = chat.patches, inferences = c.localModelRequestCount
        var times: [Double] = []
        let workerStart = app.flatMap(WorkerUsage.memory)
        let start = Usage()
        for n in 0..<count {
            let i = n % chat.samples.count
            if changing {
                // Each cycle includes three new turns, three returns, and
                // three answered chats. All three apps take every path.
                chat.revision = n / 9 + 1
                chat.answered = n % 9 >= 6
            }
            let stamp = DispatchTime.now().uptimeNanoseconds
            let result = try await visit(i)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - stamp) / 1e6)
            guard chat.answered ? result == nil : (result != nil && (local || result == chat.expected)) else {
                throw NSError(domain: "wrong return", code: 3)
            }
        }
        let end = Usage()
        let workerEnd = app.flatMap(WorkerUsage.memory)
        if local && (workerStart == nil || workerStart?.ri_proc_start_abstime != workerEnd?.ri_proc_start_abstime) { exit(2) }
        let inferenceCPU = (workerEnd.map(WorkerUsage.cpuMS) ?? 0) - (workerStart.map(WorkerUsage.cpuMS) ?? 0)
        let totalCPU = end.cpu - start.cpu + inferenceCPU
        times.sort()
        let stats: [String: Any] = [
            "scenario": (changing ? "changing/" : "return/") + (local ? "local" : "replay"), "visits": count,
            "ms50": (times[(count - 1) / 2] + times[count / 2]) / 2,
            "ms95": times[(count * 95 - 1) / 100], "cpuMS": end.cpu - start.cpu,
            "workerCPUms": inferenceCPU, "totalCPUms": totalCPU,
            "wakeups": end.wakeups - start.wakeups,
            "workerWakeups": (workerEnd?.ri_interrupt_wkups ?? 0) - (workerStart?.ri_interrupt_wkups ?? 0),
            "workerFootprintBytes": workerEnd?.ri_phys_footprint ?? 0,
            "workerResidentBytes": workerEnd?.ri_resident_size ?? 0,
            "footprintBytes": end.footprint, "logicalWrites": end.writes - start.writes, "reads": chat.reads - reads,
            "captures": chat.patches - patches,
            "simulatedCalls": chat.calls - calls, "promptBytes": chat.bytes - bytes, "helperCalls": c.localModelRequestCount - inferences
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        if CommandLine.arguments.contains("--check") {
            let fresh = changing ? count / 3 : 0
            guard chat.reads - reads == count + fresh, chat.patches - patches == count,
                  chat.calls - calls == (local ? 0 : fresh), chat.bytes - bytes == (local ? 0 : bytes * fresh / chat.samples.count),
                  c.localModelRequestCount - inferences == (local ? fresh : 0),
                  calls + inferences == chat.samples.count, !local || calls == 0 else { exit(1) }
            // Measure the whole run so a single delayed scheduler tick
            // doesn't cost an entire visit's CPU budget.
            if !changing {
                guard times[(count * 95 - 1) / 100] < 10, totalCPU < 2 * Double(count) else {
                    throw NSError(domain: "Slow return or excess CPU on an unchanged chat", code: 5)
                }
            }
        }
        chat.answered = true
        for i in chat.samples.indices {
            let reply = try await visit(i)
            guard reply == nil else { exit(1) }
        }
    }
}
