import AutospeakCore
import Foundation
import CoreGraphics
import Darwin

// Uses a bundled helper and the installed model. No desktop access or Codex.
@MainActor private final class Chat: WindowContextCapturing, TextInserting, SuggestionBackend {
    var rows: [ChatMessage] = []
    var unexpectedCalls = 0

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        .init(transcript: "", page: .init(messages: rows))
    }
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool { false }
    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        unexpectedCalls += 1
        throw AutospeakError.privacyBlocked("Unexpected provider")
    }
}

@main private struct LocalBenchmark {
    static func field(_ id: UUID, app: SupportedChatApp, draft: String? = nil) -> FocusedComposerSnapshot {
        let bundle = app == .messages ? "com.apple.MobileSMS" : (app == .discord ? "com.hnc.Discord" : "com.google.Chrome")
        return .init(focusToken: id, bundleIdentifier: bundle, appName: app.displayName, windowTitle: "Example",
                     browserURL: app == .instagram ? "https://www.instagram.com/direct/t/1/" : nil,
                     windowID: 1, windowFrameAX: CGRect(x: 0, y: 0, width: 1200, height: 750),
                     inputFrameAX: CGRect(x: 300, y: 700, width: 720, height: 34),
                     caretFrameAX: CGRect(x: 305, y: 710, width: 0, height: 15),
                     axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false,
                     isEmpty: draft == nil, draft: draft, placeholderValue: "Message", processID: 42)
    }

    @MainActor static func main() async {
        let fresh = CommandLine.arguments.contains("--fresh-install")
        if fresh {
            guard ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
                  ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                  CommandLine.arguments.dropFirst() == ["/Applications/Autospeak.app", "--fresh-install"],
                  !LocalModel.installed else { exit(2) }
            do {
                try await LocalModel.download()
                try await LocalModel.checkInstallation()
                print("Downloaded and verified the optional model.")
            } catch {
                let cause = error as NSError
                FileHandle.standardError.write(Data("Model installation failed (\(cause.domain) \(cause.code)).\n".utf8))
                exit(1)
            }
        }
        guard CommandLine.arguments.count >= 2, let app = Bundle(path: CommandLine.arguments[1]), LocalModel.installed else {
            FileHandle.standardError.write(Data("Build the app and install the on-device model in Settings first.\n".utf8))
            exit(2)
        }
        let samples = [
            "Did you like the old train station more or the view from the bridge?",
            "i bought a telescope. should i take it camping or use it here?",
            "I'm learning to make pottery. What should I try making next?",
            "What kind of music would go well with a sunset?",
            "i just adopted a kitten and she keeps knocking over my coffee",
            "What should I add to a grilled cheese sandwich?",
            "i missed my flight. i have six hours to wait for the next one"
        ]
        var cfg = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 60)
        cfg.usesLocalModel = true
        cfg.conversation.instantSuggestions = false
        cfg.conversation.continueWhileTyping = true
        cfg.conversation.localTypingDelay = 0
        let growth = CommandLine.arguments.contains("--growth")
        if growth { cfg.fullLocalHistory = true }
        let worker = LocalSuggestionBackend(config: cfg, application: app)
        defer { worker.unload() }
        if growth {
            // Exercise resizing both ways using the real model. A short
            // question at the end of a long history remains the target.
            var pidStart: UInt64?
            var initial: [Int: UInt64] = [:], peak: UInt64?
            let check = CommandLine.arguments.contains("--check")
            for (step, count) in [1, 45, 110, 275, 45, 1].enumerated() {
                let earlier = String(repeating: "[Other] can you bring the blue blanket for the picnic at the lake?\n", count: count)
                let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "Sample",
                    ocrTranscript: earlier + "[Other] " + samples[5], contextCharacterLimit: 64_000,
                    mode: .ambientGhost, hasSpeakerLabels: true)
                let start = DispatchTime.now().uptimeNanoseconds
                do {
                    let bundle = try await worker.generateSuggestions(for: request)
                    guard !bundle.suggestions.isEmpty, let usage = WorkerUsage.memory(in: app) else { exit(1) }
                    if let pidStart, usage.ri_proc_start_abstime != pidStart { exit(1) }
                    pidStart = usage.ri_proc_start_abstime
                    let footprint = usage.ri_phys_footprint
                    let stats: [String: Any] = [
                        "scenario": "local/growth", "priorMessages": count, "step": step + 1,
                        "ms": Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6,
                        "footprintBytes": footprint, "replies": bundle.suggestions.count
                    ]
                    print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]), as: UTF8.self))
                    if let peak, check {
                        guard let before = initial[count], footprint < peak,
                              footprint <= before + 32 * 1_048_576 else {
                            FileHandle.standardError.write(Data("Local context did not shrink after 275 messages.\n".utf8))
                            exit(1)
                        }
                    } else {
                        initial[count] = footprint
                    }
                    if count == 275 {
                        peak = footprint
                        // Break off a second long read, then require the original
                        // worker to answer both shorter requests on this pipe.
                        let interrupted = SuggestionRequest(generationID: 2, app: .discord, windowTitle: "Sample",
                            ocrTranscript: earlier + "[Other] " + samples[2], contextCharacterLimit: 64_000,
                            mode: .ambientGhost, hasSpeakerLabels: true)
                        let task = Task { try await worker.generateSuggestions(for: interrupted) }
                        try await Task.sleep(for: .milliseconds(125))
                        let cancelled = DispatchTime.now().uptimeNanoseconds
                        task.cancel()
                        guard case .failure(let error) = await task.result, error is CancellationError else {
                            FileHandle.standardError.write(Data("Expected cancellation during the long history read.\n".utf8))
                            exit(1)
                        }
                        let wait = Double(DispatchTime.now().uptimeNanoseconds - cancelled) / 1e6
                        let result: [String: Any] = ["scenario": "local/cancel", "priorMessages": count, "ms": wait]
                        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
                    }
                } catch {
                    FileHandle.standardError.write(Data("Local context resize failed.\n".utf8))
                    exit(1)
                }
            }
            return
        }
        let chat = Chat()
        let coordinator = AutospeakCoordinator(config: cfg, backend: chat, localBackend: worker, capturer: chat, inserter: chat)
        func millis(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        var model = [Double](), cache = [Double](), drafts = [Double]()
        var shown = 0, answered = 0, hits = 0, completed = 0, words = 0
        for client in [SupportedChatApp.discord, .messages, .instagram] {
            let focus = UUID()
            let empty = field(focus, app: client)
            for (i, prompt) in samples.enumerated() {
                let n = [2, 8, 24, 64, 128, 256, 512][i]
                let places = ["the museum", "the cafe", "the market", "the station", "the river", "the theater", "the park", "the library"]
                chat.rows = (1..<n).map { index in
                    let place = places[index % places.count]
                    let line: String
                    switch index % 5 {
                    case 0: line = "i could meet up by \(place) around noon"
                    case 1: line = "how far is it from \(place) to the bus stop?"
                    case 2: line = "do you still have the photos from \(place)?"
                    case 3: line = "oh i went past \(place) on my way home"
                    default: line = "they changed all the hours for \(place) yesterday"
                    }
                    return ChatMessage(line, author: index.isMultiple(of: 3) ? .me : .other, id: String(index))
                }
                chat.rows.append(.init(prompt, author: .other, id: "\(client.rawValue)-\(i)"))
                let start = DispatchTime.now().uptimeNanoseconds
                await coordinator.handleFocusUpdate(empty)
                await coordinator.pollCaptureIfNeeded(incomingHint: true)
                model.append(millis(start))
                if fresh {
                    print("\(client.displayName) • \(n) messages • \(Int(millis(start))) ms")
                }
                let original = coordinator.activeGhostText
                if coordinator.activeDisplayedToken != nil { shown += 1 }
                if let error = coordinator.lastErrorMessage {
                    FileHandle.standardError.write(Data((error + "\n").utf8))
                    exit(2)
                }
                await coordinator.handleFocusUpdate(field(focus, app: client, draft: "different text"))
                let retry = DispatchTime.now().uptimeNanoseconds
                await coordinator.handleFocusUpdate(empty)
                await coordinator.pollCaptureIfNeeded()
                cache.append(millis(retry))
                if original != nil && coordinator.activeGhostText == original { hits += 1 }
                chat.rows.append(.init("my response", author: .me, id: "outgoing"))
                await coordinator.pollCaptureIfNeeded(incomingHint: true)
                if coordinator.activeGhostText == nil { answered += 1 }
            }
            // Even after sending, an unrelated draft can take a new direction.
            let start = DispatchTime.now().uptimeNanoseconds
            await coordinator.handleFocusUpdate(field(focus, app: client, draft: "can you send me the "))
            await coordinator.pollCaptureIfNeeded()
            drafts.append(millis(start))
            if let text = coordinator.activeGhostText, !text.hasPrefix(" "), text.count > 1 { completed += 1 }
            chat.rows = [.init("can we meet tomorrow?", author: .other, id: "other")]
            let partial = "yeah tomorr"
            await coordinator.handleFocusUpdate(field(focus, app: client, draft: partial))
            await coordinator.pollCaptureIfNeeded()
            if let text = coordinator.activeGhostText, (partial + text).hasPrefix("yeah tomorrow") { words += 1 }
        }
        let cold = model.removeFirst()
        model.sort()
        cache.sort()
        let median = model[model.count / 2], p95 = model[(model.count * 95 - 1) / 100]
        guard let usage = WorkerUsage.memory(in: app) else {
            FileHandle.standardError.write(Data("Could not read inference process counters.\n".utf8))
            exit(2)
        }
        let stats: [String: Any] = [
            "coldMs": cold, "warmMedianMs": median, "warmP95Ms": p95,
            "cacheMedianMs": cache[cache.count / 2], "cacheHits": hits, "shown": shown, "quietAfterSend": answered,
            "drafts": completed, "draftMedianMs": drafts.sorted()[drafts.count / 2], "partialWords": words,
            "workerCPUms": WorkerUsage.cpuMS(usage), "logicalWrites": usage.ri_logical_writes,
            "footprintBytes": usage.ri_phys_footprint, "residentBytes": usage.ri_resident_size,
            "peakFootprintBytes": usage.ri_lifetime_max_phys_footprint,
            "onDeviceRequests": coordinator.localModelRequestCount, "networkRequests": chat.unexpectedCalls
        ]
        if let bytes = try? JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]) {
            print(String(decoding: bytes, as: UTF8.self))
        }
        let count = samples.count * 3
        if shown != count || answered != count || hits != count || completed != 3 || words != 3 ||
            coordinator.localModelRequestCount != count + 6 || chat.unexpectedCalls != 0 {
            exit(1)
        }
        if CommandLine.arguments.contains("--check") &&
            (median >= 1000 || p95 >= 1500 || usage.ri_lifetime_max_phys_footprint >= 512 * 1_048_576) { exit(1) }
    }
}
