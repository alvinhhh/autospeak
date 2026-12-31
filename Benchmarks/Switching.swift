import AutospeakCore
import Combine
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
    var reads = 0, patches = 0, calls = 0, bytes = 0, insertions = 0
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
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        insertions += 1
        return false
    }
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

// These backends only consume the fictional Chat pages. A primary stays open
// through several departures; the local delay models a small inference cost.
@MainActor private final class RejoinGate {
    private var waiting: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var released = false
    private(set) var timeouts = 0

    func wait() async throws {
        try Task.checkCancellation()
        if released { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                waiting[id] = continuation
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
                    guard let self, let pending = self.waiting.removeValue(forKey: id) else { return }
                    self.timeouts += 1
                    pending.resume(throwing: NSError(domain: "rejoin primary gate timed out", code: 6))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.waiting.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    func release() {
        released = true
        let pending = Array(waiting.values)
        waiting.removeAll()
        for continuation in pending { continuation.resume() }
    }
}

@MainActor private final class RejoinBackend: SuggestionBackend {
    static let previewDelayMS = 3.0
    let chat: Chat
    let gate: RejoinGate?
    let worker: LocalSuggestionBackend?
    let choices: Int
    private(set) var calls = 0, bytes = 0, completions = 0

    init(chat: Chat, gate: RejoinGate? = nil, worker: LocalSuggestionBackend? = nil, choices: Int = 1) {
        self.chat = chat
        self.gate = gate
        self.worker = worker
        self.choices = choices
    }

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        precondition(request.ocrTranscript.contains(chat.samples[chat.index].2))
        let text = gate == nil ? "preview \(chat.index)-\(chat.revision)" : chat.expected
        calls += 1
        if let worker {
            let result = try await worker.generateSuggestions(for: request)
            try Task.checkCancellation()
            completions += 1
            return result
        }
        bytes += PromptSanitizer.buildPrompt(for: request, customStylePrompt: "").utf8.count
        if let gate {
            try await gate.wait()
        } else {
            // Simulated work, never a signal that another task has finished.
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewDelayMS / 1_000) {
                    continuation.resume()
                }
            }
        }
        try Task.checkCancellation()
        completions += 1
        return .init(suggestions: (0..<choices).map {
            .init(text: $0 == 0 ? text : "\(text) alternative \($0)", tone: "casual")
        })
    }
}

// Observe after the coordinator's published changes have finished. The timeout
// also bounds missing-state regressions without polling or scheduler sleeps.
@MainActor private final class RejoinObservation {
    private let ready: @MainActor () -> Bool
    private var continuation: CheckedContinuation<Bool, Never>?
    private var observation: AnyCancellable?

    init(ready: @escaping @MainActor () -> Bool) { self.ready = ready }

    func wait(on coordinator: AutospeakCoordinator) async -> Bool {
        if ready() { return true }
        defer { observation?.cancel() }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            observation = coordinator.objectWillChange.sink { [weak self] in
                Task { @MainActor [weak self] in self?.check() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in self?.finish(false) }
            check()
        }
    }

    private func check() { if ready() { finish(true) } }
    private func finish(_ value: Bool) {
        let pending = continuation
        continuation = nil
        observation?.cancel()
        observation = nil
        pending?.resume(returning: value)
    }
}

@main private struct Switching {
    private static func report(_ stats: [String: Any]) throws {
        var row = try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes])
        row.append(0x0a)
        try FileHandle.standardOutput.write(contentsOf: row)
    }

    @MainActor static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("Switching benchmark failed. \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor private static func run() async throws {
        if CommandLine.arguments.contains("--rejoin") {
            try await rejoin()
            try await cliRefresh()
            return
        }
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
            guard c.activeSnapshot == nil && c.activeGhostText == nil && c.currentDisplayedTokens.isEmpty else {
                throw NSError(domain: "Reply still active after leaving a chat", code: 6)
            }
            chat.index = index
            await c.handleFocusUpdate(chat.snapshot())
            await c.pollCaptureIfNeeded()
            if let error = c.lastErrorMessage { throw NSError(domain: error, code: 1) }
            if c.activeGhostText != nil && c.latestComposerPatch !== chat.patch { throw NSError(domain: "missing composer patch", code: 4) }
            return c.activeGhostText
        }
        var replies: [String] = []
        for i in chat.samples.indices {
            guard let reply = try await visit(i) else { throw NSError(domain: "missing first reply", code: 2) }
            replies.append(reply)
        }
        let calls = chat.calls, bytes = chat.bytes, reads = chat.reads, patches = chat.patches, inferences = c.localModelRequestCount
        var times: [Double] = []
        let workerStart = app.flatMap(WorkerUsage.memory)
        let start = Usage()
        for n in 0..<count {
            let i = n % chat.samples.count
            let group = n / chat.samples.count
            if changing {
                // Each cycle includes three new turns, three returns, and
                // three answered chats. All three apps take every path.
                chat.revision = group / 3 + 1
                chat.answered = group % 3 == 2
            }
            let stamp = DispatchTime.now().uptimeNanoseconds
            let result = try await visit(i)
            times.append(Double(DispatchTime.now().uptimeNanoseconds - stamp) / 1e6)
            guard chat.answered ? result == nil : (result != nil && (local || result == chat.expected)) else {
                throw NSError(domain: "wrong return", code: 3)
            }
            if let result {
                if changing && group % 3 == 0 {
                    replies[i] = result
                } else if result != replies[i] {
                    throw NSError(domain: "Cached reply changed on return to an unchanged chat", code: 3)
                }
            }
        }
        let end = Usage()
        let workerEnd = app.flatMap(WorkerUsage.memory)
        if local && (workerStart == nil || workerStart?.ri_proc_start_abstime != workerEnd?.ri_proc_start_abstime) { exit(2) }
        let inferenceCPU = (workerEnd.map(WorkerUsage.cpuMS) ?? 0) - (workerStart.map(WorkerUsage.cpuMS) ?? 0)
        let totalCPU = end.cpu - start.cpu + inferenceCPU
        times.sort()
        let scenario = (changing ? "changing/" : "return/") + (local ? "local" : "replay")
        let p95 = times[(count * 95 - 1) / 100]
        let fresh = changing ? count / 3 : 0
        var failures: [String] = []
        if chat.reads - reads != count + fresh { failures.append("reads") }
        if chat.patches - patches != count { failures.append("captures") }
        if chat.calls - calls != (local ? 0 : fresh) { failures.append("simulatedCalls") }
        if chat.bytes - bytes != (local ? 0 : bytes * fresh / chat.samples.count) { failures.append("promptBytes") }
        if c.localModelRequestCount - inferences != (local ? fresh : 0) { failures.append("helperCalls") }
        if calls + inferences != chat.samples.count || (local && calls != 0) { failures.append("warmupCalls") }
        // Use the whole run for the CPU budget so a delayed scheduler tick
        // can't consume one visit's entire allowance.
        if !changing {
            if p95 >= 10 { failures.append("ms95") }
            if totalCPU >= 2 * Double(count) { failures.append("cpuMSPerVisit") }
        }
        var stats: [String: Any] = [
            "scenario": scenario, "visits": count,
            "ms50": (times[(count - 1) / 2] + times[count / 2]) / 2,
            "ms95": p95, "cpuMS": end.cpu - start.cpu, "cpuMSPerVisit": totalCPU / Double(count),
            "workerCPUms": inferenceCPU, "totalCPUms": totalCPU,
            "wakeups": end.wakeups - start.wakeups,
            "workerWakeups": (workerEnd?.ri_interrupt_wkups ?? 0) - (workerStart?.ri_interrupt_wkups ?? 0),
            "workerFootprintBytes": workerEnd?.ri_phys_footprint ?? 0,
            "workerResidentBytes": workerEnd?.ri_resident_size ?? 0,
            "footprintBytes": end.footprint, "logicalWrites": end.writes - start.writes, "reads": chat.reads - reads,
            "captures": chat.patches - patches,
            "simulatedCalls": chat.calls - calls, "promptBytes": chat.bytes - bytes, "helperCalls": c.localModelRequestCount - inferences
        ]
        chat.answered = true
        var quiet = 0
        var answeredVisitErrors: [String] = []
        for i in chat.samples.indices {
            do {
                if try await visit(i) == nil { quiet += 1 }
            } catch {
                answeredVisitErrors.append(chat.samples[i].0)
            }
        }
        if !answeredVisitErrors.isEmpty { failures.append("answeredVisitErrors") }
        if quiet != chat.samples.count { failures.append("quietAfterSend") }
        stats["answeredVisitErrors"] = answeredVisitErrors
        stats["quietAfterSend"] = quiet
        stats["failedChecks"] = failures
        stats["passed"] = failures.isEmpty
        try report(stats)
        if quiet != chat.samples.count || (CommandLine.arguments.contains("--check") && !failures.isEmpty) {
            throw NSError(domain: "\(scenario) failed \(failures.joined(separator: ", "))", code: 5)
        }
    }

    @MainActor private static func rejoin() async throws {
        let chat = Chat()
        let rounds = 4
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = false
        config.temporaryLocalReplies = true
        config.conversation.instantSuggestions = false
        config.conversation.continueWhileTyping = true
        config.conversation.prepareRecentReplies = true
        let local = CommandLine.arguments.contains("--local")
        let app = local ? Bundle(path: CommandLine.arguments[1]) : nil
        if local && app == nil { exit(2) }
        let worker = app.map { LocalSuggestionBackend(config: config, application: $0) }
        defer { worker?.unload() }
        var workerID: UInt64?
        var repeatCPU = 0.0
        var attempts = 0, restored = 0, missing = 0, initialPreviews = 0, finals = 0
        var heldChecks = 0, lostWhileHeld = 0, observationTimeouts = 0, gateTimeouts = 0
        var mainCalls = 0, previewCalls = 0, mainBytes = 0, previewBytes = 0
        var mainRequests = 0, localRequests = 0, unexpectedAwayRequests = 0, leakedReplies = 0
        var mainCompletions = 0, previewCompletions = 0, errors = 0
        var previewTimes: [Double] = [], rejoinTimes: [Double] = [], verifiedTimes: [Double] = [], finalTimes: [Double] = []
        let start = Usage()
        let startedAt = DispatchTime.now().uptimeNanoseconds

        for index in chat.samples.indices {
            chat.index = index
            let gate = RejoinGate()
            let primary = RejoinBackend(chat: chat, gate: gate)
            let preview = RejoinBackend(chat: chat, worker: worker)
            let c = AutospeakCoordinator(config: config, backend: primary, localBackend: preview,
                                         capturer: chat, inserter: chat)
            let expectedFinal = chat.expected
            var operations: [Task<Void, Never>] = []
            func startVisit() async {
                await c.handleFocusUpdate(chat.snapshot())
                operations.append(Task { @MainActor in await c.pollCaptureIfNeeded() })
            }
            func wait(_ ready: @escaping @MainActor () -> Bool) async -> Bool {
                let result = await RejoinObservation(ready: ready).wait(on: c)
                if !result { observationTimeouts += 1 }
                return result
            }
            func checkHeldPreview(_ expectedPreview: String) async {
                await c.checkIncomingWhileGenerating()
                heldChecks += 1
                if c.activeGhostText != expectedPreview || !c.showingTemporaryReply || primary.completions != 0 {
                    lostWhileHeld += 1
                }
            }
            let initialStamp = DispatchTime.now().uptimeNanoseconds
            await startVisit()
            if await wait({ c.activeGhostText != nil && c.showingTemporaryReply && primary.calls == 1 }) {
                initialPreviews += 1
                previewTimes.append(milliseconds(since: initialStamp))
            }
            let expectedPreview = local ? c.activeGhostText ?? "" : "preview \(index)-0"
            await checkHeldPreview(expectedPreview)
            let repeatStart = app.flatMap(WorkerUsage.memory)
            if local {
                guard let start = repeatStart, workerID == nil || workerID == start.ri_proc_start_abstime else { exit(2) }
                workerID = start.ri_proc_start_abstime
            }

            for _ in 0..<rounds {
                // Visit both other apps, but never poll them. Only returning to
                // the original verified conversation may join or start work.
                let awayCalls = primary.calls + preview.calls
                for offset in 1..<chat.samples.count {
                    c.leaveForAnotherApp()
                    if c.activeGhostText != nil || !c.currentDisplayedTokens.isEmpty { leakedReplies += 1 }
                    chat.index = (index + offset) % chat.samples.count
                    await c.handleFocusUpdate(chat.snapshot())
                    if c.activeGhostText != nil || !c.currentDisplayedTokens.isEmpty { leakedReplies += 1 }
                }
                unexpectedAwayRequests += primary.calls + preview.calls - awayCalls
                c.leaveForAnotherApp()
                chat.index = index
                let reads = chat.reads
                let stamp = DispatchTime.now().uptimeNanoseconds
                await startVisit()
                let verified = await wait({ chat.reads > reads && c.isGenerating && !c.isCapturing })
                attempts += 1
                if verified && c.activeGhostText == expectedPreview && c.showingTemporaryReply {
                    restored += 1
                } else {
                    missing += 1
                }
                verifiedTimes.append(milliseconds(since: stamp))
                // Include the cost of any repeated inference, even when the
                // regenerated wording differs from the original choice.
                _ = await wait({ c.activeGhostText != nil && c.showingTemporaryReply })
                rejoinTimes.append(milliseconds(since: stamp))
                await checkHeldPreview(expectedPreview)
            }

            if let repeatStart {
                guard let end = app.flatMap(WorkerUsage.memory), end.ri_proc_start_abstime == workerID else { exit(2) }
                repeatCPU += WorkerUsage.cpuMS(end) - WorkerUsage.cpuMS(repeatStart)
            }
            let finalStamp = DispatchTime.now().uptimeNanoseconds
            gate.release()
            if await wait({ c.activeGhostText == expectedFinal && !c.showingTemporaryReply && !c.isGenerating }) {
                finals += 1
                finalTimes.append(milliseconds(since: finalStamp))
            }
            if c.lastErrorMessage != nil { errors += 1 }
            c.clearMemory()
            for operation in operations { operation.cancel() }
            for operation in operations { await operation.value }
            mainCalls += primary.calls
            previewCalls += preview.calls
            mainBytes += primary.bytes
            previewBytes += preview.bytes
            mainRequests += c.requestCount
            localRequests += c.localModelRequestCount
            mainCompletions += primary.completions
            previewCompletions += preview.completions
            gateTimeouts += gate.timeouts
        }
        let end = Usage()
        let usage = app.flatMap(WorkerUsage.memory)
        if local && usage?.ri_proc_start_abstime != workerID { exit(2) }
        let workerCPU = usage.map(WorkerUsage.cpuMS) ?? 0
        let passed = initialPreviews == chat.samples.count && attempts == chat.samples.count * rounds &&
            restored == attempts && missing == 0 && lostWhileHeld == 0 && finals == chat.samples.count &&
            mainCalls == chat.samples.count && previewCalls == mainCalls &&
            mainRequests == mainCalls && localRequests == previewCalls &&
            mainCompletions == mainCalls && previewCompletions == previewCalls &&
            unexpectedAwayRequests == 0 && leakedReplies == 0 && observationTimeouts == 0 && gateTimeouts == 0 && errors == 0
        let stats: [String: Any] = [
            "scenario": local ? "rejoin/local" : "rejoin/replay", "apps": chat.samples.count, "roundsPerApp": rounds,
            "attempts": attempts, "restored": restored, "missing": missing,
            "initialPreviews": initialPreviews, "finalCount": finals, "missingFinal": chat.samples.count - finals,
            "heldChecks": heldChecks, "lostWhileHeld": lostWhileHeld,
            "mainModelRequests": mainRequests, "localModelRequests": localRequests,
            "simulatedMainCalls": mainCalls, "simulatedPreviewCalls": local ? 0 : previewCalls,
            "helperCalls": local ? previewCalls : 0,
            "mainCompletions": mainCompletions, "previewCompletions": previewCompletions,
            "unexpectedAwayRequests": unexpectedAwayRequests, "leakedReplies": leakedReplies,
            "previewDelayMS": local ? 0 : RejoinBackend.previewDelayMS,
            "simulatedPreviewWorkMS": local ? 0 : Double(previewCalls) * RejoinBackend.previewDelayMS,
            "ms50": percentile(rejoinTimes, 50), "ms95": percentile(rejoinTimes, 95),
            "verifiedMS50": percentile(verifiedTimes, 50), "verifiedMS95": percentile(verifiedTimes, 95),
            "previewMS50": percentile(previewTimes, 50), "previewMS95": percentile(previewTimes, 95),
            "finalMS50": percentile(finalTimes, 50), "finalMS95": percentile(finalTimes, 95),
            "elapsedMS": milliseconds(since: startedAt), "cpuMS": end.cpu - start.cpu,
            "totalCPUms": end.cpu - start.cpu + workerCPU, "wakeups": end.wakeups - start.wakeups,
            "workerCPUms": workerCPU, "workerRejoinCPUms": repeatCPU,
            "workerFootprintBytes": usage?.ri_phys_footprint ?? 0,
            "footprintBytes": end.footprint, "logicalWrites": end.writes - start.writes,
            "reads": chat.reads, "captures": chat.patches,
            "mainPromptBytes": mainBytes, "previewPromptBytes": previewBytes, "promptBytes": mainBytes + previewBytes,
            "networkRequests": 0, "gateTimeouts": gateTimeouts, "observationTimeouts": observationTimeouts,
            "errors": errors, "passed": passed
        ]
        try report(stats)
        if CommandLine.arguments.contains("--check") && !passed { exit(1) }
    }

    @MainActor private static func cliRefresh() async throws {
        let chat = Chat()
        let rounds = 2
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = true
        config.refreshWithCodex = true
        config.temporaryLocalReplies = true
        config.conversation.automaticSuggestions = true
        config.conversation.instantSuggestions = false
        config.conversation.continueWhileTyping = true
        config.conversation.prepareRecentReplies = false
        let local = CommandLine.arguments.contains("--local")
        let app = local ? Bundle(path: CommandLine.arguments[1]) : nil
        if local && app == nil { exit(2) }
        let worker = app.map { LocalSuggestionBackend(config: config, application: $0) }
        defer { worker?.unload() }
        let workerStart = app.flatMap(WorkerUsage.memory)
        var workerID: UInt64?
        var workerRefreshCPU = 0.0
        var initialPreviews = 0, attempts = 0, previews = 0, alternatives = 0, finals = 0
        var warmCalls = 0, newCalls = 0, newRequests = 0, mainCalls = 0, previewCalls = 0, mainRequests = 0, localRequests = 0
        var freshReads = 0, freshReadChecks = 0, heldChecks = 0, lostWhileHeld = 0, earlyFinals = 0
        var staleChecks = 0, staleAccepted = 0, gateTimeouts = 0, finalErrors = 0, errors = 0
        var timeouts: [String] = []
        var times: [Double] = []
        let start = Usage()
        let startedAt = DispatchTime.now().uptimeNanoseconds

        for index in chat.samples.indices {
            chat.index = index
            let snapshot = chat.snapshot()
            let gate = RejoinGate()
            let primary = RejoinBackend(chat: chat, gate: gate)
            let preview = RejoinBackend(chat: chat, worker: worker, choices: rounds + 1)
            let c = AutospeakCoordinator(config: config, backend: primary, localBackend: preview,
                                         capturer: chat, inserter: chat)
            c.focusRevalidator = { snapshot }
            var operations: [Task<Void, Never>] = []
            var stale: [DisplayedSuggestionToken] = []
            var displayed: Set<String> = []
            func wait(_ stage: String, _ ready: @escaping @MainActor () -> Bool) async -> Bool {
                let result = await RejoinObservation(ready: ready).wait(on: c)
                if !result { timeouts.append("\(snapshot.bundleIdentifier)/\(stage)") }
                return result
            }
            func record(_ token: DisplayedSuggestionToken) {
                let tokens = c.currentDisplayedTokens
                if !tokens.contains(token) { errors += 1 }
                displayed.insert(token.text)
                stale += tokens
            }
            func checkReplacedTokens() async {
                for token in stale {
                    staleChecks += 1
                    let stillDisplayed = c.currentDisplayedTokens.contains(token)
                    let accepted = await c.acceptDisplayedSuggestion(token)
                    if stillDisplayed || accepted { staleAccepted += 1 }
                }
            }
            await c.handleFocusUpdate(snapshot)
            let warm = Task { @MainActor in await c.pollCaptureIfNeeded() }
            let warmed = await wait("initial") { preview.calls > 0 && !c.isBusy }
            if !warmed { c.clearMemory(); warm.cancel() }
            await warm.value
            let calls = preview.calls, requests = c.localModelRequestCount
            warmCalls += calls
            let repeatStart = app.flatMap(WorkerUsage.memory)
            if local {
                guard let usage = repeatStart, workerID == nil || workerID == usage.ri_proc_start_abstime else { exit(2) }
                workerID = usage.ri_proc_start_abstime
            }
            if let token = c.activeDisplayedToken, c.activeGhostText == token.text, token.focusToken == snapshot.focusToken {
                initialPreviews += 1
                record(token)
                for round in 1...rounds {
                    let previous = c.activeDisplayedToken
                    let reads = chat.reads, mains = primary.calls
                    let stamp = DispatchTime.now().uptimeNanoseconds
                    operations.append(Task { @MainActor in
                        _ = await c.handleKeyEvent(.keyR(modifiers: .option))
                    })
                    attempts += 1
                    let ready = await wait("refresh-\(round)") {
                        primary.calls > mains && chat.reads > reads && c.showingTemporaryReply && c.isGenerating &&
                        c.activeGhostText != nil && c.activeDisplayedToken != nil && c.activeDisplayedToken != previous
                    }
                    freshReads += chat.reads - reads
                    if chat.reads > reads { freshReadChecks += 1 }
                    guard ready, let token = c.activeDisplayedToken else { break }
                    previews += 1
                    times.append(milliseconds(since: stamp))
                    await checkReplacedTokens()
                    record(token)
                    await c.checkIncomingWhileGenerating()
                    heldChecks += 1
                    if c.activeDisplayedToken != token || c.activeGhostText != token.text ||
                        token.focusToken != snapshot.focusToken || !c.showingTemporaryReply || primary.completions != 0 {
                        lostWhileHeld += 1
                    }
                }
            }
            newCalls += preview.calls - calls
            newRequests += c.localModelRequestCount - requests
            alternatives += max(0, displayed.count - 1)
            if let repeatStart {
                guard let end = app.flatMap(WorkerUsage.memory), end.ri_proc_start_abstime == workerID else { exit(2) }
                workerRefreshCPU += WorkerUsage.cpuMS(end) - WorkerUsage.cpuMS(repeatStart)
            }
            earlyFinals += primary.completions
            gate.release()
            if !operations.isEmpty {
                let expected = chat.expected
                func finalMatches() -> Bool {
                    c.activeGhostText == expected && !c.showingTemporaryReply && !c.isGenerating &&
                        c.activeDisplayedToken?.text == expected && c.activeDisplayedToken?.focusToken == snapshot.focusToken
                }
                let arrived = await wait("final", finalMatches)
                let finalToken = c.activeDisplayedToken
                if !arrived { for operation in operations { operation.cancel() } }
                for operation in operations { await operation.value }
                await checkReplacedTokens()
                if arrived && finalMatches() && c.activeDisplayedToken == finalToken && primary.completions == 1 {
                    finals += 1
                } else {
                    finalErrors += 1
                }
            }
            if c.lastErrorMessage != nil { errors += 1 }
            c.clearMemory()
            mainCalls += primary.calls
            previewCalls += preview.calls
            mainRequests += c.requestCount
            localRequests += c.localModelRequestCount
            gateTimeouts += gate.timeouts
        }
        let end = Usage()
        let usage = app.flatMap(WorkerUsage.memory)
        if local && usage?.ri_proc_start_abstime != workerID { exit(2) }
        let baselineCPU = workerStart?.ri_proc_start_abstime == usage?.ri_proc_start_abstime
            ? workerStart.map(WorkerUsage.cpuMS) ?? 0 : 0
        let workerCPU = (usage.map(WorkerUsage.cpuMS) ?? 0) - baselineCPU
        // The local model may repeat wording or need another call. It still
        // has to exercise both refreshes and the final replacement in every app.
        let apps = chat.samples.count
        let expectedAttempts = apps * rounds
        let passed = initialPreviews == apps && attempts == expectedAttempts && previews == attempts &&
            freshReadChecks == attempts && heldChecks == previews && lostWhileHeld == 0 && earlyFinals == 0 &&
            finals == apps && finalErrors == 0 && staleAccepted == 0 && chat.insertions == 0 &&
            gateTimeouts == 0 && timeouts.isEmpty && errors == 0 && warmCalls == apps &&
            mainCalls == attempts && mainRequests == mainCalls && localRequests == previewCalls &&
            (local || (alternatives == attempts && newCalls == 0 && newRequests == 0))
        let stats: [String: Any] = [
            "scenario": local ? "cli-refresh/local" : "cli-refresh/replay", "apps": apps, "roundsPerApp": rounds,
            "missingInitialPreviews": apps - initialPreviews, "skippedAttempts": expectedAttempts - attempts,
            "initialPreviews": initialPreviews, "attempts": attempts, "tokenizedPreviews": previews,
            "missingPreviews": attempts - previews, "displayedAlternatives": alternatives,
            "warmLocalCalls": warmCalls, "newLocalCalls": newCalls, "newLocalModelRequests": newRequests,
            "mainModelRequests": mainRequests, "localModelRequests": localRequests,
            "simulatedMainCalls": mainCalls, "simulatedPreviewCalls": local ? 0 : previewCalls,
            "helperCalls": local ? previewCalls : 0, "freshReads": freshReads, "freshReadChecks": freshReadChecks,
            "heldChecks": heldChecks, "lostWhileHeld": lostWhileHeld, "earlyFinals": earlyFinals,
            "finalCount": finals, "missingFinal": apps - finals,
            "staleTokenChecks": staleChecks, "staleTokenAccepts": staleAccepted, "insertions": chat.insertions,
            "ms50": percentile(times, 50), "ms95": percentile(times, 95),
            "elapsedMS": milliseconds(since: startedAt), "cpuMS": end.cpu - start.cpu,
            "workerCPUms": workerCPU, "workerRefreshCPUms": workerRefreshCPU, "totalCPUms": end.cpu - start.cpu + workerCPU,
            "wakeups": end.wakeups - start.wakeups, "workerFootprintBytes": usage?.ri_phys_footprint ?? 0,
            "footprintBytes": end.footprint, "logicalWrites": end.writes - start.writes,
            "reads": chat.reads, "captures": chat.patches, "networkRequests": 0,
            "gateTimeouts": gateTimeouts, "observationTimeouts": timeouts.count, "timeoutStages": timeouts,
            "finalErrors": finalErrors, "errors": errors, "passed": passed
        ]
        try report(stats)
        if CommandLine.arguments.contains("--check") && !passed { exit(1) }
    }

    private static func milliseconds(since stamp: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - stamp) / 1e6
    }

    private static func percentile(_ values: [Double], _ percent: Int) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        if percent == 50 { return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2 }
        return sorted[(sorted.count * percent - 1) / 100]
    }
}
