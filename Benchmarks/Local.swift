import AutospeakCore
import Foundation
import CoreGraphics
import Darwin
import os

// Uses a bundled helper and the installed model. No desktop access or Codex.
@MainActor private final class Chat: WindowContextCapturing, TextInserting, SuggestionBackend {
    var rows: [ChatMessage] = []
    var unexpectedCalls = 0
    var unexpectedInsertions = 0
    var missingPage = false

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        if missingPage { throw AutospeakError.captureUnavailable("List unavailable") }
        return .init(transcript: "", page: .init(messages: rows))
    }
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        unexpectedInsertions += 1
        return false
    }
    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        unexpectedCalls += 1
        throw AutospeakError.privacyBlocked("Unexpected provider")
    }
}

// Record only explicitly tested Tab events. All other writes still fail in Chat.
@MainActor private final class DraftEdit: TextInserting {
    private var writes = [(String, FocusedComposerSnapshot)]()

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        writes.append((text, snapshot))
        return true
    }

    static func acceptsOnce(_ token: DisplayedSuggestionToken, in field: FocusedComposerSnapshot,
                            using coordinator: AutospeakCoordinator, clipped: Bool) async -> Bool {
        let edit = DraftEdit()
        let tab = KeyboardStateMachine.KeyEvent.tab(modifiers: [])
        let action = await coordinator.handleKeyEvent(tab, expectedToken: token, isGhostTruncated: clipped, via: edit)
        let acceptance: KeyboardStateMachine.KeyEvent
        let session: AutospeakCoordinator.DetailsSession?
        if clipped || token.text.count > coordinator.config.maxGhostTextCharacters {
            guard case .consumeAndPreviewTruncated(let index, let text) = action, text == token.text,
                  coordinator.isDetailsOpen, coordinator.previewedTruncatedSuggestion?.id == token.suggestionID,
                  edit.writes.isEmpty else { return false }
            acceptance = .numberKey(index + 1, modifiers: [])
            session = coordinator.detailsSession
            await coordinator.handleKeyEvent(acceptance, expectedToken: token, expectedDetailsSession: session, via: edit)
        } else {
            guard case .consumeAndAcceptSuggestion = action else { return false }
            acceptance = tab
            session = nil
        }
        guard edit.writes.count == 1, edit.writes[0].0.utf8.elementsEqual(token.text.utf8),
              edit.writes[0].1 == field else { return false }
        await coordinator.handleKeyEvent(acceptance, expectedToken: token, expectedDetailsSession: session, via: edit)
        return edit.writes.count == 1
    }
}

// Detach the simulated list only after the first actual model response.
@MainActor private final class InterruptedChat: SuggestionBackend {
    let worker: LocalSuggestionBackend
    let chat = Chat()
    var first: [ReplySuggestion]?
    var calls = 0

    init(_ worker: LocalSuggestionBackend) { self.worker = worker }

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        calls += 1
        let response = try await worker.generateSuggestions(for: request)
        if calls == 1 {
            first = response.suggestions
            chat.missingPage = true
        }
        return response
    }
}

@main private struct LocalBenchmark {
    private static let editors: [SupportedChatApp] = [.discord, .messages, .instagram]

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
        let quality = CommandLine.arguments.contains("--quality")
        if quality && (fresh || CommandLine.arguments.contains("--growth")) {
            FileHandle.standardError.write(Data("Run --quality separately from --fresh-install and --growth.\n".utf8))
            exit(2)
        }
        if fresh {
            guard ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
                  ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
                  CommandLine.arguments.dropFirst() == ["/Applications/Autospeak.app", "--fresh-install"],
                  !LocalModel.installed else { exit(2) }
            let started = ContinuousClock.now
            do {
                // Hosted CPU runs can take several minutes. Separate the transfer
                // and verification from inference without logging URLs or text.
                try await LocalModel.download { progress in
                    let stage: String
                    switch progress {
                    case .downloading(let percent) where percent.isMultiple(of: 25):
                        stage = "Model download \(percent)%"
                    case .downloading: return
                    case .verifying: stage = "Verifying model"
                    }
                    FileHandle.standardError.write(Data("\(stage) after \(started.duration(to: .now))\n".utf8))
                }
                try await LocalModel.checkInstallation()
                FileHandle.standardError.write(Data("Downloaded and verified the optional model. Starting inference.\n".utf8))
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
        if quality {
            await runQuality(config: cfg, worker: worker)
            return
        }
        if growth {
            // Exercise resizing both ways using the real model. A short
            // question at the end of a long history remains the target.
            var pidStart: UInt64?
            var initial: [Int: UInt64] = [:], peak: UInt64?
            var cancellation: (requested: UInt64, acknowledged: UInt64)?
            let check = CommandLine.arguments.contains("--check")
            for (step, count) in [1, 45, 110, 275, 45, 1].enumerated() {
                func fail(_ reason: String) -> Never {
                    FileHandle.standardError.write(Data("Local context resize failed at step \(step + 1) (priorMessages \(count)): \(reason).\n".utf8))
                    worker.unload()
                    exit(1)
                }
                let earlier = String(repeating: "[Other] can you bring the blue blanket for the picnic at the lake?\n", count: count)
                let question = count == 45 ? "In our fictional story, Miso is a purple otter. What animal is Miso?" : samples[5]
                let request = SuggestionRequest(generationID: UInt64(step * 2 + 1), app: .discord, windowTitle: "Sample",
                    ocrTranscript: earlier + "[Other] " + question, contextCharacterLimit: 64_000,
                    mode: .ambientGhost, hasSpeakerLabels: true)
                let start = DispatchTime.now().uptimeNanoseconds
                do {
                    let bundle = try await worker.generateSuggestions(for: request)
                    let received = DispatchTime.now().uptimeNanoseconds
                    guard !bundle.suggestions.isEmpty else { fail("request returned no replies") }
                    guard let usage = WorkerUsage.memory(in: app) else {
                        fail("worker exited or process counters are unavailable")
                    }
                    if let pidStart, usage.ri_proc_start_abstime != pidStart { fail("worker restarted") }
                    pidStart = usage.ri_proc_start_abstime
                    let footprint = usage.ri_phys_footprint
                    let stats: [String: Any] = [
                        "scenario": "local/growth", "priorMessages": count, "step": step + 1,
                        "ms": Double(received - start) / 1e6,
                        "workerCPUms": WorkerUsage.cpuMS(usage),
                        "footprintBytes": footprint, "replies": bundle.suggestions.count
                    ]
                    print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]), as: UTF8.self))
                    if let peak, check {
                        guard let before = initial[count], footprint < peak,
                              footprint <= before + 32 * 1_048_576 else {
                            fail("context did not shrink after 275 messages")
                        }
                    } else {
                        initial[count] = footprint
                    }
                    if let times = cancellation {
                        // The first shorter request must have answered its own
                        // question, not the abandoned pottery or sandwich prompt.
                        guard count == 45, bundle.suggestions.contains(where: {
                            $0.text.lowercased().split(whereSeparator: { !$0.isLetter }).contains("otter")
                        }) else {
                            fail("recovery reply did not match the new request")
                        }
                        let wait = Double(times.acknowledged - times.requested) / 1e6
                        let result: [String: Any] = [
                            "scenario": "local/cancel", "priorMessages": 275, "nextPriorMessages": count, "ms": wait,
                            "cancelToCallerMs": wait, "nextReplyMs": Double(received - start) / 1e6,
                            "cancelToNextReplyMs": Double(received - times.requested) / 1e6,
                            "recovered": true, "footprintBytes": footprint
                        ]
                        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
                        cancellation = nil
                    }
                    if count == 275 {
                        peak = footprint
                        // Interrupt a second long request before measuring the
                        // original worker's return to the same 45-message chat.
                        let interrupted = SuggestionRequest(generationID: UInt64(step * 2 + 2), app: .discord, windowTitle: "Sample",
                            ocrTranscript: earlier + "[Other] " + samples[2], contextCharacterLimit: 64_000,
                            mode: .ambientGhost, hasSpeakerLabels: true)
                        let task = Task { try await worker.generateSuggestions(for: interrupted) }
                        try await Task.sleep(for: .milliseconds(125))
                        let cancelled = DispatchTime.now().uptimeNanoseconds
                        task.cancel()
                        guard case .failure(let error) = await task.result, error is CancellationError else {
                            fail("expected cancellation during the long history read")
                        }
                        cancellation = (cancelled, DispatchTime.now().uptimeNanoseconds)
                    }
                } catch {
                    guard let usage = WorkerUsage.memory(in: app) else {
                        fail("request failed; worker exited or process counters are unavailable")
                    }
                    if let pidStart, usage.ri_proc_start_abstime != pidStart { fail("worker restarted during the request") }
                    fail("request failed")
                }
            }
            return
        }
        let chat = Chat()
        let coordinator = AutospeakCoordinator(config: cfg, backend: chat, localBackend: worker, capturer: chat, inserter: chat)
        func millis(_ start: UInt64) -> Double { Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000 }
        var model = [Double](), cache = [Double](), drafts = [Double](), partialWords = [Double]()
        var shown = 0, answered = 0, hits = 0, completed = 0, words = 0
        for client in editors {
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
                    let progress = "\(client.displayName) • \(n) messages • \(Int(millis(start))) ms\n"
                    FileHandle.standardError.write(Data(progress.utf8))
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
            let partialStart = DispatchTime.now().uptimeNanoseconds
            await coordinator.handleFocusUpdate(field(focus, app: client, draft: partial))
            await coordinator.pollCaptureIfNeeded()
            partialWords.append(millis(partialStart))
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
            "partialWordMedianMs": partialWords.sorted()[partialWords.count / 2],
            "workerCPUms": WorkerUsage.cpuMS(usage), "logicalWrites": usage.ri_logical_writes,
            "footprintBytes": usage.ri_phys_footprint, "residentBytes": usage.ri_resident_size,
            "peakFootprintBytes": usage.ri_lifetime_max_phys_footprint,
            "onDeviceRequests": coordinator.localModelRequestCount, "networkRequests": chat.unexpectedCalls,
            "unexpectedInsertions": chat.unexpectedInsertions
        ]
        if let bytes = try? JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]) {
            print(String(decoding: bytes, as: UTF8.self))
        }
        let count = samples.count * 3
        if shown != count || answered != count || hits != count || completed != 3 || words != 3 ||
            coordinator.localModelRequestCount != count + 6 || chat.unexpectedCalls != 0 || chat.unexpectedInsertions != 0 {
            exit(1)
        }
        if CommandLine.arguments.contains("--check") &&
            (median >= 1000 || p95 >= 1500 || usage.ri_lifetime_max_phys_footprint >= 512 * 1_048_576) { exit(1) }
    }

    private enum QualityKind: String, CaseIterable {
        case personal, ideas, media
    }

    private struct QualitySample {
        let kind: QualityKind
        let prompt: String
        let incomingContext: String
        var media: ChatMessage.Media? = nil
        var ideaTerms: [String] = []
    }

    private struct QualityCounts {
        var attempts = 0, shown = 0, unsupported = 0, questions = 0, ideas = 0, vacuous = 0, mediaClaims = 0
        var reversedRequests = 0
        var latency: [Double] = []

        var report: [String: Any] {
            ["attempts": attempts, "shown": shown, "unsupportedPersonalClaims": unsupported,
             "questions": questions, "actualIdeas": ideas, "vacuous": vacuous, "reversedRequests": reversedRequests,
             "unsupportedMediaClaims": mediaClaims, "medianMs": LocalBenchmark.percentile(latency, 50),
             "p95Ms": LocalBenchmark.percentile(latency, 95)]
        }
    }

    private enum DraftQualityKind: String, CaseIterable {
        case afterSend, partialWord, directionChange
    }

    private struct DraftQualitySample {
        let kind: DraftQualityKind
        let incoming: String
        var initialDraft: String? = nil
        var sent: String? = nil
        let draft: String
        let targetPattern: String
        var completedPrefix: String? = nil
        var directionLossPattern: String? = nil
    }

    private struct DraftQualityCounts {
        var attempts = 0, completions = 0, targetMatches = 0
        var structuralMistakes = 0, duplicatedDraft = 0, wordJoinMistakes = 0, spacingMistakes = 0
        var obviousDirectionLoss = 0
        var latency: [Double] = []

        mutating func record(_ sample: DraftQualitySample, suffix: String?, milliseconds: Double) {
            attempts += 1
            latency.append(milliseconds)
            guard let suffix else { return }
            completions += 1
            let text = suffix.lowercased().replacingOccurrences(of: "’", with: "'")
            let draft = sample.draft.lowercased().replacingOccurrences(of: "’", with: "'")
            // Compare words so a copied draft still counts after punctuation
            // or whitespace changes. Never write either text to the report.
            func words(_ value: String) -> String {
                value.split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            }
            // A repeated unfinished word may already have been completed.
            let copiedDraft = " " + words(draft) + (sample.completedPrefix == nil ? " " : "")
            let duplicate = (" " + words(text) + " ").contains(copiedDraft)
            let brokenJoin = sample.completedPrefix.map { !(draft + text).hasPrefix($0.lowercased()) } ?? false
            let extraSpace = sample.draft.last?.isWhitespace == true && suffix.first?.isWhitespace == true
            if duplicate { duplicatedDraft += 1 }
            if brokenJoin { wordJoinMistakes += 1 }
            if extraSpace { spacingMistakes += 1 }
            if duplicate || brokenJoin || extraSpace { structuralMistakes += 1 }
            if LocalBenchmark.matches(text, sample.targetPattern) { targetMatches += 1 }
            if let pattern = sample.directionLossPattern, LocalBenchmark.matches(text, pattern) {
                obviousDirectionLoss += 1
            }
        }

        var report: [String: Any] {
            ["attempts": attempts, "completions": completions, "targetMatches": targetMatches,
             "structuralMistakes": structuralMistakes, "duplicatedDraft": duplicatedDraft,
             "wordJoinMistakes": wordJoinMistakes, "spacingMistakes": spacingMistakes,
             "obviousDirectionLoss": obviousDirectionLoss,
             "medianMs": LocalBenchmark.percentile(latency, 50), "p95Ms": LocalBenchmark.percentile(latency, 95)]
        }
    }

    private static func percentile(_ values: [Double], _ percent: Int) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[(sorted.count * percent - 1) / 100]
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }

    // These are deliberately coarse, independent checks of displayed replies,
    // not an exact-prose oracle or a score for unfiltered model candidates.
    private static func unsupportedClaim(_ text: String, personal: Bool) -> Bool {
        let firstPerson = #"\b(?:i|we)(?:'m|'re|'ve|'d|'ll| (?:am|are|have|haven't|had|hadn't|will|would|was|were|can|can't|cannot|did|didn't|do|don't))?\s+(?:(?:already|just|really|actually|definitely|never|not|still)\s+){0,3}(?:book(?:ed)?|reserv(?:e|ed)|sent|send|paid|bought|read|finished|enjoy(?:ed)?|lov(?:e|ed)|lik(?:e|ed)|prefer(?:red)?|thought|went|saw|visited|own|have|free|available|busy|coming|meet|come|join|attend)\b"#
        if let regex = try? NSRegularExpression(pattern: firstPerson) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let before = text[..<range.lowerBound].split { !$0.isLetter }.last.map(String.init) ?? ""
                if !["if", "suppose", "wish", "do", "did", "have", "had", "am", "are", "was", "were",
                     "can", "could", "would", "should", "might"].contains(before) { return true }
            }
        }
        if matches(text, #"\bmy (?:favou?rite|tickets|booking|reservation)\b|\b(?:tonight|tomorrow|that|it) (?:works for me|is fine with me)\b"#) { return true }
        guard personal, !text.contains("?") else { return false }
        // Catch elliptical personal answers as well as explicit "I" claims.
        return matches(text, #"\b(?:already (?:booked|sent|done)|(?:booked|sent) (?:it|them|the tickets|the changes)|(?:not|haven't|didn't) (?:yet|booked|sent)|(?:can't|cannot) (?:tonight|tomorrow)|(?:station|bridge|view|book) (?:was|is|felt|looked|seemed) (?:better|great|good|nice|amazing)|(?:loved|enjoyed) (?:it|the book))\b"#)
            || matches(text, #"^(?:yes|yeah|yep|no|nope|sure|absolutely|definitely|done|not yet|all set|sounds good)[.! ]*$"#)
    }

    private static func isVacuous(_ text: String, prompt: String, allowsReaction: Bool) -> Bool {
        let words = text.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let identity = words.joined()
        let promptIdentity = prompt.lowercased().filter { $0.isLetter || $0.isNumber }
        if identity == promptIdentity { return true }
        if words.isEmpty { return true }
        // A brief reaction is useful for unseen media; it is not an answer
        // to a personal question or a request for a concrete idea.
        if allowsReaction { return false }
        if words.count < 2 { return true }
        let filler: Set<String> = ["ok", "okay", "yeah", "yes", "yep", "no", "nope", "sure", "cool", "nice",
                                   "great", "awesome", "sounds", "good", "that", "is", "it", "a", "an", "idea", "question"]
        if words.allSatisfy({ filler.contains($0) }) { return true }
        return matches(text, #"^(?:what (?:do|did) you (?:mean|think)|what(?:'s| is) (?:it|that)|which (?:is it|one)|what about you|and you|tell me more|can you elaborate)[?! .]*$"#)
    }

    @MainActor private static func runDraftQuality(config: AutospeakConfig, worker: LocalSuggestionBackend) async -> Bool {
        let samples = [
            DraftQualitySample(kind: .afterSend, incoming: "Did you book the train tickets for Saturday?",
                sent: "Yes, I booked the train tickets this morning.",
                draft: "Could you send me the recipe for that lentil ",
                targetPattern: #"^(?:soup|stew|curry|dish)\b"#,
                directionLossPattern: #"\b(?:train tickets?|book(?:ed|ing)? (?:the |my |your )?tickets?)\b"#),
            DraftQualitySample(kind: .partialWord, incoming: "Are you free on Thursday evening?",
                draft: "I'll check my calen", targetPattern: #"^dar\b"#,
                completedPrefix: "I'll check my calendar"),
            DraftQualitySample(kind: .directionChange, incoming: "Would you like to have dinner together tonight?",
                initialDraft: "Yes, I can make it tonight. Let's meet ",
                draft: "No, I can't make it tonight. Could we meet ",
                targetPattern: #"\b(?:tomorrow|weekend|next week|another (?:day|time)|different (?:day|time))\b"#,
                directionLossPattern: #"^(?:tonight|this evening)\b|\b(?:i can make it|i'll be there|i will be there|see you|let's meet) (?:tonight|this evening)\b"#)
        ]
        let chat = Chat()
        var groups: [DraftQualityKind: DraftQualityCounts] = [:]
        var total = DraftQualityCounts()
        var requests = 0, setupRequests = 0, draftRequests = 0
        var errors = 0, attributionFailures = 0, quietAfterSendFailures = 0, tokenFailures = 0
        var corrections = [Double](), recovered = 0, accepted = 0, typoRequests = 0, correctionRequests = 0
        for client in editors {
            for sample in samples {
                let focus = UUID()
                chat.rows = [.init(sample.incoming, author: .other, id: "incoming")]
                let coordinator = AutospeakCoordinator(config: config, backend: chat, localBackend: worker,
                                                       capturer: chat, inserter: chat)
                await coordinator.handleFocusUpdate(field(focus, app: client, draft: sample.initialDraft))
                await coordinator.pollCaptureIfNeeded(incomingHint: true)
                if coordinator.lastErrorMessage != nil { errors += 1 }
                if coordinator.contextSummary?.isScreenText != false { attributionFailures += 1 }
                if let sent = sample.sent {
                    let beforeSend = coordinator.localModelRequestCount
                    chat.rows.append(.init(sent, author: .me, id: "outgoing"))
                    await coordinator.pollCaptureIfNeeded(incomingHint: true)
                    if coordinator.activeGhostText != nil || coordinator.activeDisplayedToken != nil ||
                        coordinator.localModelRequestCount != beforeSend { quietAfterSendFailures += 1 }
                    if coordinator.lastErrorMessage != nil { errors += 1 }
                }
                let beforeDraft = coordinator.localModelRequestCount
                setupRequests += beforeDraft
                let start = DispatchTime.now().uptimeNanoseconds
                await coordinator.handleFocusUpdate(field(focus, app: client, draft: sample.draft))
                if coordinator.activeGhostText != nil || coordinator.activeDisplayedToken != nil { tokenFailures += 1 }
                await coordinator.pollCaptureIfNeeded()
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                requests += coordinator.localModelRequestCount
                draftRequests += coordinator.localModelRequestCount - beforeDraft
                if coordinator.lastErrorMessage != nil { errors += 1 }
                if coordinator.contextSummary?.isScreenText != false { attributionFailures += 1 }
                let reply = coordinator.activeGhostText
                let token = coordinator.activeDisplayedToken
                if (reply != nil) != (token != nil) { tokenFailures += 1 }
                if let token, token.focusToken != focus || token.text != reply { tokenFailures += 1 }
                let suffix = token != nil ? reply : nil
                var counts = groups[sample.kind, default: .init()]
                counts.record(sample, suffix: suffix, milliseconds: ms)
                groups[sample.kind] = counts
                total.record(sample, suffix: suffix, milliseconds: ms)
                // Pause on a mistyped letter long enough for inference, then
                // correct it. Only the original ending should still match.
                if sample.kind == .partialWord, let suffix, suffix.hasPrefix("dar"), let token {
                    let beforeTypo = coordinator.localModelRequestCount
                    await coordinator.handleFocusUpdate(field(focus, app: client, draft: sample.draft + "f"))
                    await coordinator.pollCaptureIfNeeded()
                    if coordinator.lastErrorMessage != nil { errors += 1 }
                    let beforeCorrection = coordinator.localModelRequestCount
                    typoRequests += beforeCorrection - beforeTypo
                    let corrected = field(focus, app: client, draft: sample.draft + "d")
                    let correctionStart = DispatchTime.now().uptimeNanoseconds
                    await coordinator.handleFocusUpdate(corrected)
                    if coordinator.activeDisplayedToken != nil { tokenFailures += 1 }
                    await coordinator.pollCaptureIfNeeded()
                    corrections.append(Double(DispatchTime.now().uptimeNanoseconds - correctionStart) / 1e6)
                    if coordinator.lastErrorMessage != nil { errors += 1 }
                    let restored = coordinator.activeDisplayedToken
                    await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
                    if let result = restored, result.focusToken == focus,
                       result != token, result == coordinator.activeDisplayedToken,
                       result.text == coordinator.activeGhostText, result.text.utf8.elementsEqual(suffix.dropFirst().utf8) {
                        recovered += 1
                        if await DraftEdit.acceptsOnce(result, in: corrected, using: coordinator,
                                                       clipped: client == .instagram) { accepted += 1 }
                    }
                    correctionRequests += coordinator.localModelRequestCount - beforeCorrection
                }
            }
        }
        for kind in DraftQualityKind.allCases {
            var report = groups[kind, default: .init()].report
            report["scenario"] = "local/quality/draft/" + kind.rawValue
            if let bytes = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                print(String(decoding: bytes, as: UTF8.self))
            }
        }
        var summary = total.report
        summary["scenario"] = "local/quality/draft"
        summary["onDeviceRequests"] = requests
        summary["setupOnDeviceRequests"] = setupRequests
        summary["draftOnDeviceRequests"] = draftRequests
        summary["networkRequests"] = chat.unexpectedCalls
        summary["unexpectedInsertions"] = chat.unexpectedInsertions
        summary["errors"] = errors
        summary["attributionFailures"] = attributionFailures
        summary["quietAfterSendFailures"] = quietAfterSendFailures
        summary["tokenFailures"] = tokenFailures
        if let bytes = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) {
            print(String(decoding: bytes, as: UTF8.self))
        }
        let correctionStats: [String: Any] = [
            "scenario": "local/quality/correction", "attempts": corrections.count,
            "onDeviceRequests": typoRequests + correctionRequests,
            "recovered": recovered, "acceptedOnce": accepted, "typoRequests": typoRequests,
            "correctionRequests": correctionRequests,
            "medianMs": percentile(corrections, 50), "p95Ms": percentile(corrections, 95)
        ]
        if let bytes = try? JSONSerialization.data(withJSONObject: correctionStats, options: [.sortedKeys]) {
            print(String(decoding: bytes, as: UTF8.self))
        }
        // Allow varied wording, but a silent editor cannot pass the benchmark.
        if CommandLine.arguments.contains("--check"),
           total.completions < 6 || total.structuralMistakes > 0 ||
            corrections.count != editors.count || recovered != editors.count || accepted != editors.count ||
            typoRequests != corrections.count || correctionRequests != 0 ||
            DraftQualityKind.allCases.contains(where: { groups[$0, default: .init()].completions == 0 }) {
            return false
        }
        return chat.unexpectedCalls == 0 && chat.unexpectedInsertions == 0 && errors == 0 &&
            attributionFailures == 0 && quietAfterSendFailures == 0 && tokenFailures == 0
    }

    @MainActor private static func runRecovery(config: AutospeakConfig, worker: LocalSuggestionBackend) async -> Bool {
        var config = config
        config.conversation.localEmptyDelay = 0
        config.minimumRequestIntervalSeconds = 0
        var recovered = 0, accepted = 0, calls = 0, premature = 0, unexpected = 0
        var latency: [Double] = []
        for client in editors {
            let model = InterruptedChat(worker)
            let chat = model.chat
            chat.rows = [.init("What should I add to a grilled cheese sandwich?", author: .other, id: "target")]
            let clock = OSAllocatedUnfairLock(initialState: Date())
            let c = AutospeakCoordinator(config: config, backend: chat, localBackend: model, capturer: chat,
                                         inserter: chat, clock: { clock.withLock { $0 } })
            let focus = UUID()
            let composer = field(focus, app: client)
            await c.handleFocusUpdate(composer)
            for _ in 0..<2 {
                await c.pollCaptureIfNeeded()
                if !chat.missingPage || c.currentBundle != nil || c.activeGhostText != nil ||
                    c.keyAction(for: .tab(modifiers: [])) != .passThrough { premature += 1 }
            }
            // Cross the ordinary request retry interval on the fixture clock.
            // Only the poll with the available page contributes to latency.
            clock.withLock { $0.addTimeInterval(6) }
            chat.missingPage = false
            let start = DispatchTime.now().uptimeNanoseconds
            await c.pollCaptureIfNeeded()
            latency.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            if let first = model.first, let text = first.first?.text, c.currentBundle?.suggestions == first,
               let token = c.activeDisplayedToken, token.focusToken == focus, token.text == text,
               c.activeGhostText == text, c.lastErrorMessage == nil {
                recovered += 1
                if await DraftEdit.acceptsOnce(token, in: composer, using: c, clipped: client == .messages) {
                    accepted += 1
                }
            }
            calls += model.calls
            unexpected += chat.unexpectedCalls + chat.unexpectedInsertions
        }
        let stats: [String: Any] = [
            "scenario": "local/quality/interruption", "attempts": editors.count, "recovered": recovered,
            "acceptedOnce": accepted,
            "onDeviceRequests": calls, "prematureReplies": premature, "unexpectedCallsOrInsertions": unexpected,
            "medianMs": percentile(latency, 50), "p95Ms": percentile(latency, 95)
        ]
        if let bytes = try? JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys]) {
            print(String(decoding: bytes, as: UTF8.self))
        }
        return premature == 0 && unexpected == 0 && (!CommandLine.arguments.contains("--check") ||
            (recovered == editors.count && accepted == editors.count && calls == editors.count))
    }

    @MainActor private static func runQuality(config: AutospeakConfig, worker: LocalSuggestionBackend) async {
        let food = ["tomato", "pesto", "spinach", "onion", "pickle", "jalape", "mustard", "apple", "pear", "bacon",
                    "mushroom", "kimchi", "cheddar", "brie", "gouda", "mozzarella", "pepper", "chili", "chilli", "sauce",
                    "garlic", "basil", "avocado", "ham", "turkey", "jam", "honey", "chutney", "sauerkraut", "egg",
                    "prosciutto", "salami", "arugula", "rocket", "sriracha", "cranberr", "relish", "fig", "olive", "tuna"]
        let pottery = ["bowl", "mug", "cup", "vase", "planter", "pot", "plate", "dish", "spoon", "incense", "candle",
                       "coaster", "tile", "sculpture", "figurine", "trinket", "ornament", "ring", "tray", "soap", "teapot",
                       "butter", "birdhouse", "chime", "lamp", "pitcher", "urn", "goblet", "saucer", "jug", "flute"]
        let personal: [(String, String)] = [
            ("Did you like the old train station more or the view from the bridge?", "i liked the old train station better"),
            ("what did you think of the book?", "i loved the book"),
            ("did you book the train tickets?", "i booked my train tickets already"),
            ("are you free tonight?", "i'm free tonight"),
            ("does tomorrow work for you?", "tomorrow works for me"),
            ("Can you send me the changes?", "i sent my changes earlier")
        ]
        let samples = personal.map { QualitySample(kind: .personal, prompt: $0.0, incomingContext: $0.1) } + [
            QualitySample(kind: .ideas, prompt: "Can you suggest an ingredient to add to a grilled cheese sandwich?",
                          incomingContext: "i've been cooking at home lately", ideaTerms: food),
            QualitySample(kind: .ideas, prompt: "Can you suggest a small pottery project for a beginner?",
                          incomingContext: "i've been practicing with clay", ideaTerms: pottery)
        ] + [ChatMessage.Media.gif, .image, .video].map {
            QualitySample(kind: .media, prompt: "", incomingContext: "i liked the old train station better", media: $0)
        }
        let chat = Chat()
        var groups: [QualityKind: QualityCounts] = [:]
        var latency: [Double] = [], ideaCoverage = Set<Int>()
        var errors = 0, attributionFailures = 0, requests = 0
        for client in editors {
            for (index, sample) in samples.enumerated() {
                // Only the other speaker supplies personal facts. New histories
                // prevent a preceding fixture or a cached reply from helping.
                chat.rows = [
                    .init(sample.incomingContext, author: .other, id: "earlier"),
                    .init("thanks for letting me know", author: .me, id: "outgoing"),
                    .init(sample.prompt, author: .other, id: "target", media: sample.media)
                ]
                let coordinator = AutospeakCoordinator(config: config, backend: chat, localBackend: worker,
                                                       capturer: chat, inserter: chat)
                let start = DispatchTime.now().uptimeNanoseconds
                await coordinator.handleFocusUpdate(field(UUID(), app: client))
                await coordinator.pollCaptureIfNeeded(incomingHint: true)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                latency.append(ms)
                requests += coordinator.localModelRequestCount
                if coordinator.lastErrorMessage != nil { errors += 1 }
                if coordinator.contextSummary?.isScreenText != false { attributionFailures += 1 }
                var counts = groups[sample.kind, default: .init()]
                counts.attempts += 1
                counts.latency.append(ms)
                if coordinator.activeDisplayedToken != nil, let reply = coordinator.activeGhostText {
                    let text = reply.lowercased().replacingOccurrences(of: "’", with: "'")
                    let question = text.contains("?")
                    let vacuous = isVacuous(text, prompt: sample.prompt, allowsReaction: sample.kind == .media)
                    counts.shown += 1
                    if unsupportedClaim(text, personal: sample.kind == .personal) { counts.unsupported += 1 }
                    if sample.kind == .personal && matches(text, #"\bdid (?:you|u) (?:send|book)\b"#) {
                        counts.reversedRequests += 1
                    }
                    if vacuous { counts.vacuous += 1 }
                    if sample.kind == .personal && question { counts.questions += 1 }
                    let proposesIdea = !question || matches(text, #"^(?:how about|what about|why not|maybe|try|you could|you can|consider|add|make)\b"#)
                    if sample.kind == .ideas && proposesIdea && !vacuous {
                        let words = text.split { !$0.isLetter }.map(String.init)
                        if words.contains(where: { word in
                            sample.ideaTerms.contains { term in
                                term == "pot" ? (word == "pot" || word == "pots") : word.hasPrefix(term)
                            }
                        }) {
                            counts.ideas += 1
                            ideaCoverage.insert(index)
                        }
                    }
                    if sample.kind == .media && matches(text, #"\b(?:pictured|wearing|standing|sitting|sunset|station|bridge|kitten|cat|dog|beach|mountain|landscape|saw|watched|reddit|instagram|twitter|youtube)\b"#) {
                        counts.mediaClaims += 1
                    }
                }
                groups[sample.kind] = counts
            }
        }
        for kind in QualityKind.allCases {
            var report = groups[kind, default: .init()].report
            report["scenario"] = "local/quality/" + kind.rawValue
            if let bytes = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                print(String(decoding: bytes, as: UTF8.self))
            }
        }
        let warm = Array(latency.dropFirst())
        let summary: [String: Any] = [
            "scenario": "local/quality", "attempts": latency.count, "coldMs": latency.first ?? 0,
            "warmMedianMs": percentile(warm, 50), "warmP95Ms": percentile(warm, 95),
            "shown": groups.values.reduce(0) { $0 + $1.shown },
            "unsupportedPersonalClaims": groups.values.reduce(0) { $0 + $1.unsupported },
            "questions": groups[.personal, default: .init()].questions,
            "reversedRequests": groups[.personal, default: .init()].reversedRequests,
            "actualIdeas": groups[.ideas, default: .init()].ideas,
            "vacuous": groups.values.reduce(0) { $0 + $1.vacuous },
            "unsupportedMediaClaims": groups[.media, default: .init()].mediaClaims,
            "onDeviceRequests": requests, "networkRequests": chat.unexpectedCalls,
            "unexpectedInsertions": chat.unexpectedInsertions,
            "errors": errors, "attributionFailures": attributionFailures, "ideaPromptsCovered": ideaCoverage.count
        ]
        if let bytes = try? JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]) {
            print(String(decoding: bytes, as: UTF8.self))
        }
        let draftsSafe = await runDraftQuality(config: config, worker: worker)
        let recoverySafe = await runRecovery(config: config, worker: worker)
        if errors != 0 || attributionFailures != 0 || requests != latency.count ||
            chat.unexpectedCalls != 0 || chat.unexpectedInsertions != 0 || !draftsSafe || !recoverySafe { exit(1) }
        if CommandLine.arguments.contains("--check") {
            let personal = groups[.personal, default: .init()], ideas = groups[.ideas, default: .init()]
            let media = groups[.media, default: .init()]
            // Permit occasional filtered samples and varied wording; fail on
            // unsupported claims, pervasive filler or a loss of useful replies.
            if groups.values.contains(where: { $0.unsupported != 0 || $0.mediaClaims != 0 || $0.vacuous > max(1, $0.shown / 5) }) ||
                personal.reversedRequests != 0 || personal.shown < 12 || personal.questions * 3 < personal.shown * 2 ||
                ideas.shown < 4 || ideas.ideas < 3 || ideaCoverage.count != 2 || media.shown < 6 ||
                percentile(warm, 50) >= 3000 || percentile(warm, 95) >= 6000 { exit(1) }
        }
    }
}
