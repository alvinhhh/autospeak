import AutospeakCore
import Combine
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import os

// Fictional text only. This executable has no window reader, keyboard tap or editor access.
private struct Counts {
    var cpu: Double
    var childCPU: Double
    var footprint: UInt64
    var logicalWrites: UInt64
    var peak: UInt64
    var wakeups: UInt64

    init() {
        var r = rusage_info_v4()
        let code = withUnsafeMutablePointer(to: &r) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(code == 0)
        var scale = mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        let factor = Double(scale.numer) / Double(scale.denom) / 1_000_000
        cpu = Double(r.ri_user_time + r.ri_system_time) * factor
        childCPU = Double(r.ri_child_user_time + r.ri_child_system_time) * factor
        footprint = r.ri_phys_footprint
        peak = r.ri_lifetime_max_phys_footprint
        logicalWrites = r.ri_logical_writes
        wakeups = r.ri_interrupt_wkups
    }
}

@MainActor private final class Replay: WindowContextCapturing, TextInserting, SuggestionBackend {
    let backend: CodexBackend?
    let anchor = Date()
    var rows: [ChatMessage] = []
    var reads = 0, patches = 0, calls = 0, promptBytes = 0, replies = 0
    var inputs = [String]()
    let verified: Bool
    let patch: CGImage
    var onVerify: @Sendable () -> Bool = { true }
    var onRequest: ((SuggestionRequest, String) -> Void)?
    var fixedResponse: SuggestionBundle?

    init(count: Int, verified: Bool, model: CodexBackend?) {
        self.verified = verified
        backend = model
        let bitmap = CGContext(data: nil, width: 1440, height: 68, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.setFillColor(gray: 0.14, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 1440, height: 68))
        patch = bitmap.makeImage()!
        let sample = ["did you catch the train?", "yeah, just got here", "still up for a walk?",
                      "hmm what time were you thinking?", "the view from here is great", "lol how was it?",
                      "got a second to talk?", "hey what's up?"]
        for index in 0..<(count - 1) {
            let sender: ChatMessage.Author = index % 2 == 1 ? .me : .other
            let time = anchor.addingTimeInterval(-Double(count - index) * 15)
            rows.append(ChatMessage(sample[index % sample.count], author: sender, sentAt: time,
                                    id: String(index), visible: index >= count - 6))
        }
        change("want to grab dinner tomorrow?")
    }

    func change(_ message: String) {
        rows.append(ChatMessage(message, author: .other, sentAt: anchor, id: "r\(rows.count)"))
    }

    func page() -> ConversationPage {
        if verified {
            let onVerify = self.onVerify
            return ConversationPage(messages: rows, verifyUnchanged: onVerify)
        }
        return ConversationPage(messages: rows)
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        precondition(!includePNGData)
        patches += 1
        return CapturedWindowContext(transcript: "", page: page(), composerBackgroundPatch: patch)
    }

    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        reads += 1
        return CapturedWindowContext(transcript: "", page: page())
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        inputs.append(text)
        return true
    }

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        let prompt = PromptSanitizer.buildPrompt(for: request, customStylePrompt: "")
        onRequest?(request, prompt)
        calls += 1
        promptBytes += prompt.utf8.count
        if let backend {
            let result = try await backend.generateSuggestions(for: request)
            replies += result.suggestions.count
            return result
        }
        if let fixedResponse { return fixedResponse }
        let text = request.draftPrefix.map { $0 + " instead?" } ?? "what time were you thinking?"
        return .init(suggestions: [.init(text: text, tone: "casual"), .init(text: "where were you thinking?", tone: "curious")])
    }
}

@main private struct Benchmark {
    // Replay the sender and clock labels that Messages exposes, including
    // bursts in one minute and attachments with no accessible text.
    private static func measureMessageTimes(soak: Bool) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let start = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 8))!
        let count = 511, passes = soak ? 40 : 8
        var descriptions: [String] = []
        var expected: [ChatMessage] = []
        for i in 0..<count {
            let sent = i.isMultiple(of: 3)
            let author = sent ? "Your iMessage" : "Robin"
            let text = i.isMultiple(of: 21) ? "" : "Let's meet at the station, gate \(i)"
            let minute = i / 2
            let clock = String(format: "%02d:%02d", 8 + minute / 60, minute % 60)
            descriptions.append([author, text, clock].filter { !$0.isEmpty }.joined(separator: ", "))
            expected.append(ChatMessage(text, author: sent ? .me : .participant("robin"),
                                        sentAt: start.addingTimeInterval(Double(minute * 60)), visible: i >= count - 10))
        }
        func read() throws -> [ChatMessage] {
            let parser = MessageTimestamps(now: start.addingTimeInterval(6 * 3600), calendar: calendar)
            let day = parser.messageDay(after: "Today", inheriting: .unspecified)
            var rows: [MessageTimestamps.Row] = []
            rows.reserveCapacity(count)
            for (i, description) in descriptions.enumerated() {
                guard let bubble = parser.bubble(description) else {
                    throw NSError(domain: "Messages dropped row \(i)", code: 15)
                }
                rows.append((bubble, day, i >= count - 10))
            }
            return parser.messages(from: rows)
        }
        guard try read() == expected else { throw NSError(domain: "Messages timestamp or sender regression", code: 15) }
        var times: [Double] = []
        let before = Counts()
        for _ in 0..<passes {
            let began = DispatchTime.now().uptimeNanoseconds
            let messages = try read()
            times.append(Double(DispatchTime.now().uptimeNanoseconds - began) / 1e6)
            guard messages == expected else { throw NSError(domain: "Messages replay changed", code: 15) }
        }
        let cpu = Counts().cpu - before.cpu
        times.sort()
        let stats: [String: Any] = [
            "scenario": "history/messages/clocks", "n": passes, "rows": count, "cpuMS": cpu,
            "ms50": (times[passes / 2 - 1] + times[passes / 2]) / 2, "ms95": times[(passes * 95 - 1) / 100]
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
    }

    @MainActor private static func measureHistory(check: Bool, soak: Bool, multilingual: Bool) async throws {
        let rowBytes = multilingual ? 1_536 : 8_192, edits = 6
        let codes = (0..<512).map { String(610_000 + $0) }
        let editedCodes = (0..<edits).map { String(710_000 + $0) }
        let email = "history-private@example.invalid"
        let unit = "fictional   telescope\tplans "
        let padding = String(repeating: unit, count: rowBytes / unit.utf8.count + 1)
        func longRow(_ prefix: String, _ suffix: String) -> String {
            let available = rowBytes - prefix.utf8.count - suffix.utf8.count
            if multilingual {
                let note = "今晚去看星星？ Meet us at the café 💫 ¿Traes el telescopio? 明日でもいいよ。 "
                let count = available / note.utf8.count
                let remainder = available % note.utf8.count
                return prefix + String(repeating: note, count: count) + String(padding.prefix(remainder)) + suffix
            }
            return prefix + String(padding.prefix(available - 1)) + suffix + "\u{1}"
        }
        func require(_ condition: Bool, _ detail: String) throws {
            if !condition { throw NSError(domain: "history regression, \(detail)", code: 14) }
        }
        let data = Replay(count: 2, verified: false, model: nil)
        func row(_ index: Int, _ text: String, _ author: ChatMessage.Author) -> ChatMessage {
            ChatMessage(text, author: author, sentAt: data.anchor.addingTimeInterval(Double(min(index - 512, 0))),
                        id: "history-row-\(index)", visible: index >= 506)
        }
        data.rows = (0..<508).map { index in
            let mine = index.isMultiple(of: 3)
            return row(index, longRow(mine ? "own-post-only \(index) " : "incoming row \(index) ",
                                      " login code: \(codes[index])"),
                       mine ? .me : .participant("Synthetic Incoming \(index % 3)"))
        }
        var target = "How would you compare the telescope routes?"
        data.rows += [
            row(508, longRow("incoming label ", " login   \tcode:"), .participant("Synthetic Incoming 1")),
            row(509, "  \(codes[509])\t\u{1}", .participant("Synthetic Incoming 1")),
            row(510, "own-post-only recent note   \t\u{1}", .me),
            row(511, "How   would\tyou compare the telescope routes?\u{1}", .participant("Synthetic Incoming 2"))
        ]
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.contextCharacters = 500
        let c = AutospeakCoordinator(config: config, backend: data, capturer: data, inserter: data)
        defer { c.clearMemory() }
        var inspected = 0, maxContext = 0
        // Checking hundreds of fictional codes costs more than a short
        // edit. Record each generated prompt and its target, then validate
        // them outside the timed phase. No chat contents go into the report.
        var pending: [(SuggestionRequest, String, String)] = []
        data.onRequest = { request, prompt in pending.append((request, prompt, target)) }
        func inspectRequests() throws {
            for (request, prompt, target) in pending {
                // Delimiter UUIDs can coincidentally contain a synthetic six-digit code.
                let payload = prompt.split(separator: "\n").filter { !$0.hasPrefix("<") }.joined(separator: "\n")
                try require(request.contextCharacterLimit == 500 && request.ocrTranscript.count <= 500,
                            "overbudget context")
                try require(request.hasSpeakerLabels && request.screenshotPNGData == nil && request.draftPrefix == nil,
                            "unexpected request shape")
                try require(request.ocrTranscript.hasSuffix(target) && prompt.contains(target), "wrong reply target")
                try require(request.ocrTranscript.contains("[REDACTED]"), "missing redaction")
                if inspected == 0 {
                    try require(request.ocrTranscript.contains("[Speaker 2] [REDACTED]"), "missing split-row redaction")
                } else {
                    try require(request.ocrTranscript.count == 500, "long target did not fill context budget")
                }
                for forbidden in codes + editedCodes + [email, "own-post-only", "Synthetic Incoming", "history-row-"] {
                    try require(!request.ocrTranscript.contains(forbidden) && !payload.contains(forbidden),
                                "private text, sender metadata or own post reached backend")
                }
                try require(!request.ocrTranscript.contains("  ") && !request.ocrTranscript.contains("\t") &&
                            !request.ocrTranscript.contains("\u{1}"), "unsanitized context")
                inspected += 1
                maxContext = max(maxContext, request.ocrTranscript.count)
            }
            pending.removeAll(keepingCapacity: true)
        }
        func sample(_ name: String, times: Int, calls: Int, reads: Int, patches: Int,
                    _ action: (Int) async throws -> Void) async throws {
            let before = Counts(), priorCalls = data.calls, priorReads = data.reads, priorPatches = data.patches
            let bytes = data.promptBytes, priorInspected = inspected
            var latencies = [Double]()
            latencies.reserveCapacity(times)
            for index in 0..<times {
                let start = DispatchTime.now().uptimeNanoseconds
                try await action(index)
                latencies.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                try require(c.activeDisplayedToken != nil, "missing displayed reply")
            }
            let after = Counts()
            try inspectRequests()
            latencies.sort()
            let stats: [String: Any] = [
                "scenario": (multilingual ? "history/multilingual/" : "history/") + name, "n": times, "rows": data.rows.count,
                "sourceBytes": data.rows.reduce(0) { $0 + $1.text.utf8.count },
                "rowBytes": rowBytes, "contextLimit": 500, "maxContextCharacters": maxContext,
                "requests": data.calls - priorCalls, "inspectedRequests": inspected - priorInspected,
                "reads": data.reads - priorReads, "patches": data.patches - priorPatches,
                "promptBytes": data.promptBytes - bytes, "cpuMS": after.cpu - before.cpu,
                "childCPUMS": after.childCPU - before.childCPU,
                "ms50": latencies[(times - 1) / 2], "ms95": latencies[Int(ceil(Double(times) * 0.95)) - 1],
                "msMean": latencies.reduce(0, +) / Double(times),
                "memBytes": after.footprint, "peakBytes": after.peak,
                "writes": after.logicalWrites - before.logicalWrites, "wakeups": after.wakeups - before.wakeups
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            fflush(stdout)
            if check {
                try require(data.calls - priorCalls == calls && inspected - priorInspected == calls, "wrong backend call count")
                try require(data.reads - priorReads == reads && data.patches - priorPatches == patches, "wrong capture count")
                if calls == 0 { try require(data.promptBytes == bytes, "prompt traffic for unchanged history") }
            }
        }
        let id = UUID(), polls = 20 * (soak ? 50 : 1)
        try await sample("open", times: 1, calls: 1, reads: 1, patches: 1) { _ in
            await c.handleFocusUpdate(snapshot(id))
            await c.pollCaptureIfNeeded()
        }
        guard let original = c.activeDisplayedToken else { throw NSError(domain: "history has no reply", code: 14) }
        try await sample("unchanged", times: polls, calls: 0, reads: polls, patches: 0) { _ in
            await c.pollCaptureIfNeeded()
            try require(c.activeDisplayedToken == original, "unchanged history replaced the reply")
        }
        try await sample("edit", times: edits, calls: edits, reads: edits * 2, patches: 0) { index in
            target = "How would you revise the telescope schedule for revision \(index)?"
            data.rows[511] = row(511, longRow("incoming edited row ", " contact \(email) login code: \(editedCodes[index]) \(target)"),
                                 .participant("Synthetic Incoming 2"))
            let previous = c.activeDisplayedToken
            await c.pollCaptureIfNeeded()
            try require(c.activeDisplayedToken != previous, "edited target reused a stale reply")
        }
        if multilingual {
            try await sample("arrival", times: edits, calls: edits, reads: edits * 2, patches: 0) { index in
                target = "¿A qué hora llegamos? 今晩はどう？ 💫 \(index)"
                let message = longRow("another incoming post ", " contact \(email) login code: \(editedCodes[index]) \(target)")
                data.rows.removeFirst()
                data.rows.append(row(512 + index, message, .participant("Synthetic Incoming 1")))
                let previous = c.activeDisplayedToken
                await c.pollCaptureIfNeeded()
                try require(c.activeDisplayedToken != previous, "new message reused a stale reply")
            }
        }
        guard let edited = c.activeDisplayedToken else { throw NSError(domain: "history lost edited reply", code: 14) }
        try await sample("edited-unchanged", times: polls, calls: 0, reads: polls, patches: 0) { _ in
            await c.pollCaptureIfNeeded()
            try require(c.activeDisplayedToken == edited, "unchanged edited history replaced the reply")
        }
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: original)
        try require(data.inputs.isEmpty, "accepted an obsolete reply")
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: edited)
        try require(data.inputs == [edited.text], "incorrect insertion")
        try require(pending.isEmpty, "unexpected model call during insertion")
    }

    static func measureRendering(check: Bool) throws {
        let engine = PlaceholderMaskEngine()
        let displays = [DisplayDescriptor(id: 1, appKitFrame: CGRect(x: 0, y: 0, width: 1728, height: 1117),
                                          scaleFactor: 2, isPrimary: true)]
        let n = 120
        for kind in ["flat", "glass", "typing"] {
            let field = snapshot(UUID(), kind == "typing" ? "we could" : nil)
            let patch = CGContext(data: nil, width: 1440, height: 68, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            for y in 0..<68 {
                let gray = kind == "glass" ? 0.15 + Double(y) * 0.002 : 0.15
                patch.setFillColor(gray: gray, alpha: 1)
                patch.fill(CGRect(x: 0, y: y, width: 1440, height: 1))
            }
            patch.setFillColor(gray: 0.48, alpha: 1)
            for x in stride(from: 12, through: 177, by: 11) {
                patch.fill(CGRect(x: x, y: 22, width: 6, height: 24))
            }
            let image = patch.makeImage()!
            func render() throws -> CGImage {
                let plan = try engine.buildRenderPlan(snapshot: field, app: kind == "glass" ? .messages : .discord,
                                                       displays: displays, composerPatchImage: image)
                let result = try engine.renderOverlayImageDetailed(plan: plan, ghostText: " go a little later?",
                                                                    composerPatchImage: image)
                guard result.didDrawText, !result.wasTruncated else { throw NSError(domain: "missing overlay", code: 7) }
                return result.image
            }
            let reference = try render()
            let checksum = Data(SHA256.hash(data: reference.dataProvider!.data! as Data)).base64EncodedString()
            let before = Counts()
            var times = [Double]()
            for _ in 0..<n {
                let start = DispatchTime.now().uptimeNanoseconds
                try autoreleasepool { _ = try render() }
                times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            let after = Counts()
            times.sort()
            let stats: [String: Any] = [
                "scenario": "render/" + kind, "n": n, "ms50": times[n / 2], "ms95": times[n * 95 / 100],
                "msMean": times.reduce(0,+) / Double(n), "cpuMS": after.cpu - before.cpu,
                "memBytes": after.footprint, "peakBytes": after.peak, "pixelDigest": checksum,
                "requests": 0, "promptBytes": 0, "reads": 0, "patches": 0
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            if check && times[n * 95 / 100] > 16.7 { throw NSError(domain: "slow \(kind) rendering", code: 8) }
        }
    }

    // A fixed mix of brief exchanges and open questions. Run with the mock
    // backend, never the network, so the request counts are reproducible.
    private static let mixed: [(String, String?)] = [
        ("hey, can we talk about yesterday?", nil), ("hey", nil),
        ("have you decided what you want to do?", nil), ("thanks for the help!", nil),
        ("good night!", nil), ("what did you think of the new ending?", nil),
        ("got a sec?", nil), ("how should we split the grocery bill?", nil),
        ("want to go for a walk?", nil), ("are you free this weekend?", nil),
        ("we could also go somewhere else", "let me know"), ("does the blue one look better?", nil),
        ("are you still working on it?", "i was thinking of making it"),
        ("let's grab coffee", "What time"), ("what does that mean?", nil),
        ("we won!", nil), ("can i call you?", nil), ("the game is on tonight", "how did"),
        ("want to meet around 5?", nil), ("good luck on the test", nil),
        ("did you find the book you lost?", nil), ("tell me what you think", "Thanks for"),
        ("i need a little more time", nil), ("thanks for nothing", nil),
        ("can you take the first shift?", nil), ("¿Qué tal la entrevista?", nil),
        ("i got the job!", nil), ("are you here yet?", "i'm almost"),
        ("guess what happened", nil), ("is there room for one more?", nil)
    ]

    private static let editors: [(name: String, bundle: String, app: String, title: String, url: String?, role: String,
                                  label: String?, placeholder: String?)] = [
        ("discord", "com.hnc.Discord", "Discord", "#weekend-plans | Example Server - Discord",
         "https://discord.com/channels/100000000000000001/100000000000000002", "AXTextArea",
         "Message #weekend-plans", "Message #weekend-plans"),
        ("messages", "com.apple.MobileSMS", "Messages", "Sample Friend", nil, "AXTextField", "Message", "iMessage"),
        ("instagram", "com.google.Chrome", "Google Chrome", "Instagram • Messages",
         "https://www.instagram.com/direct/t/100000000000003/", "AXTextArea", "Message", "Message...")
    ]

    /// Repeat the notification and page check for an untouched composer. The
    /// live field is rebuilt for each query like an Accessibility read. This
    /// excludes the cost of actual Accessibility calls in either version.
    @MainActor private static func measureEditors(check: Bool, soak: Bool) async throws {
        @MainActor final class Tally { var focus = 0 }
        let n = soak ? 20_000 : 2_000
        for editor in editors {
            let page = OSAllocatedUnfairLock(initialState: 0)
            let id = UUID()
            func field(_ draft: String? = nil) -> FocusedComposerSnapshot {
                // Do not let shared string storage make equality look free.
                func fresh(_ text: String) -> String { String(decoding: Array(text.utf8), as: UTF8.self) }
                return FocusedComposerSnapshot(
                    focusToken: id, bundleIdentifier: fresh(editor.bundle), appName: fresh(editor.app),
                    windowTitle: fresh(editor.title), browserURL: editor.url.map(fresh), windowID: 10,
                    windowFrameAX: CGRect(x: 0, y: 0, width: 1200, height: 750),
                    inputFrameAX: CGRect(x: 300, y: 700, width: 720, height: 34),
                    contentFrameAX: CGRect(x: 260, y: 40, width: 940, height: 710),
                    caretFrameAX: CGRect(x: 305, y: 710, width: 0, height: 15), axRole: fresh(editor.role),
                    axDescription: editor.label.map(fresh), isSecureField: false, isEmpty: draft == nil,
                    draft: draft.map(fresh),
                    placeholderValue: editor.placeholder.map(fresh), processID: 42)
            }
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.continueWhileTyping = true
            let data = Replay(count: 56, verified: true, model: nil)
            data.onVerify = { page.withLock { $0 += 1 }; return true }
            let tally = Tally()
            let c = AutospeakCoordinator(config: config, backend: data, capturer: data, inserter: data)
            c.focusRevalidator = { tally.focus += 1; return field() }
            var publications = 0
            let observer = c.objectWillChange.sink { publications += 1 }
            defer { observer.cancel() }
            await c.handleFocusUpdate(field())
            await c.pollCaptureIfNeeded()
            guard let token = c.activeDisplayedToken else {
                throw NSError(domain: "editor/\(editor.name) has no reply", code: 12)
            }
            for _ in 0..<100 {
                await c.handleFocusUpdate(field())
                await c.pollCaptureIfNeeded()
            }
            let reads = data.reads, patches = data.patches, calls = data.calls, bytes = data.promptBytes
            let focus = tally.focus, pages = page.withLock { $0 }, published = publications
            var latencies = [Double]()
            latencies.reserveCapacity(n)
            let before = Counts()
            for i in 1...n {
                let start = DispatchTime.now().uptimeNanoseconds
                await c.handleFocusUpdate(field())
                await c.pollCaptureIfNeeded()
                latencies.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                guard c.activeDisplayedToken == token else {
                    throw NSError(domain: "editor/\(editor.name) lost its Tab reply", code: 13)
                }
                if check, tally.focus - focus != 2 * i || page.withLock({ $0 }) - pages != i {
                    throw NSError(domain: "editor/\(editor.name) missed a focus or page check", code: 6)
                }
            }
            let after = Counts()
            latencies.sort()
            let stats: [String: Any] = [
                "scenario": "editor/" + editor.name, "n": n, "rows": 56, "cpuMS": after.cpu - before.cpu,
                "cpuUSPerCheck": (after.cpu - before.cpu) * 1000 / Double(n),
                "ms50": latencies[(n - 1) / 2], "ms95": latencies[Int(ceil(Double(n) * 0.95)) - 1],
                "msMean": latencies.reduce(0, +) / Double(n), "memBytes": after.footprint, "peakBytes": after.peak,
                "writes": after.logicalWrites - before.logicalWrites, "wakeups": after.wakeups - before.wakeups,
                "focusReads": tally.focus - focus, "pageChecks": page.withLock { $0 } - pages,
                "reads": data.reads - reads, "patches": data.patches - patches, "requests": data.calls - calls,
                "promptBytes": data.promptBytes - bytes, "publications": publications - published
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            fflush(stdout)
            if check {
                func require(_ condition: Bool, _ detail: String) throws {
                    if !condition { throw NSError(domain: "editor/\(editor.name) regression, \(detail)", code: 6) }
                }
                try require(data.reads == reads && data.patches == patches, "reread an unchanged page")
                try require(data.calls == calls && data.promptBytes == bytes, "unexpected model traffic")
                try require(publications == published, "published unchanged display state")
                try require(latencies[Int(ceil(Double(n) * 0.95)) - 1] < 2, "slow p95")
                try require(after.footprint < before.footprint + 16_777_216, "growing memory")
            }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            guard data.inputs == [token.text] else { throw NSError(domain: "unexpected insertion", code: 3) }
            c.clearMemory()
            try await measureTypingCandidates(name: editor.name, field: { field($0) }, check: check, soak: soak)
            try await measureTypingCandidates(name: editor.name + "/draft", field: { field($0) }, check: check,
                                              soak: soak, startingDraft: "After the café ☕️, ")
        }
    }

    /// Replay growing drafts against the original three verified replies.
    /// Only the last reply matches, so candidate reuse must visit all three.
    @MainActor private static func measureTypingCandidates(
        name: String, field: @escaping (String?) -> FocusedComposerSnapshot, check: Bool, soak: Bool,
        startingDraft: String? = nil
    ) async throws {
        func require(_ condition: Bool, _ detail: String) throws {
            if !condition { throw NSError(domain: "editor/typing-candidates/\(name), \(detail)", code: 6) }
        }
        let completion = "ready 👩‍💻 café 今日も一緒に行こう 👍🏽 " +
            String(repeating: "we can walk by the river and find somewhere for lunch. ", count: 4) +
            "see you there ❤️"
        let response = SuggestionBundle(suggestions: [
            .init(text: "maybe we could try the new place tomorrow instead?", tone: "first"),
            .init(text: "perhaps we should wait until the weekend to decide.", tone: "second"),
            .init(text: completion, tone: "last")
        ])
        let beginning = startingDraft ?? ""
        let characters = Array(completion)
        let prefixes = (1..<characters.count).map {
            (draft: beginning + String(characters.prefix($0)), suffix: String(characters.dropFirst($0)))
        }
        // Expected endings come from grapheme boundaries, not the function being measured.
        for sample in prefixes {
            try require(DraftCompletion.canComplete(sample.draft), "ineligible fixture prefix")
            for (index, reply) in response.suggestions.enumerated() {
                try require(DraftCompletion.suffix(of: beginning + reply.text, after: sample.draft) ==
                            (index == 2 ? sample.suffix : nil), "incorrect fixture suffix")
            }
        }
        var config = AutospeakConfig(minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        config.maxGhostTextCharacters = ReplySuggestion.maximumInsertionUTF16Count
        let data = Replay(count: 56, verified: true, model: nil)
        data.fixedResponse = .init(suggestions: response.suggestions.map {
            ReplySuggestion(text: beginning + $0.text, tone: $0.tone)
        })
        let page = OSAllocatedUnfairLock(initialState: (checks: 0, unchanged: true))
        data.onVerify = { page.withLock { $0.checks += 1; return $0.unchanged } }
        // Let the initial request observe the typing pause. Matching edits
        // must be ready immediately, with no further advance of this clock.
        let now = OSAllocatedUnfairLock(initialState: data.anchor)
        let c = AutospeakCoordinator(config: config, backend: data, capturer: data, inserter: data,
                                    clock: { now.withLock { $0 } })
        defer { c.clearMemory() }
        var liveDraft = startingDraft, focusReads = 0
        c.focusRevalidator = { focusReads += 1; return field(liveDraft) }
        var publications = 0
        let observer = c.objectWillChange.sink { publications += 1 }
        defer { observer.cancel() }
        await c.handleFocusUpdate(field(liveDraft))
        await c.pollCaptureIfNeeded()
        now.withLock { $0.addTimeInterval(1) }
        await c.pollCaptureIfNeeded()
        try require(data.calls == 1 && c.currentBundle?.suggestions.map(\.text) == response.suggestions.map(\.text) &&
                    c.currentBundle?.suggestions.map(\.tone) == response.suggestions.map(\.tone),
                    "did not seed three verified candidates")
        guard let stale = c.activeDisplayedToken else {
            throw NSError(domain: "editor/typing-candidates/\(name) has no seed reply", code: 12)
        }
        func edit(_ draft: String) async {
            liveDraft = draft
            await c.handleFocusUpdate(field(draft))
            await c.pollCaptureIfNeeded()
        }
        func verifySuffix(_ expected: String) throws {
            try require(c.activeDisplayedToken?.text.utf8.elementsEqual(expected.utf8) == true &&
                        c.activeGhostText?.utf8.elementsEqual(expected.utf8) == true &&
                        c.currentBundle?.suggestions.count == 1 && c.currentBundle?.suggestions.first?.tone == "last",
                        "lost the matching suffix")
        }
        for sample in prefixes {
            await edit(sample.draft)
            try require(c.canReuseTypingCandidates, "prefix is no longer reusable")
            try verifySuffix(sample.suffix)
        }
        try require(data.calls == 1, "warmup did not reuse the original candidates")
        let n = soak ? 20_000 : 2_000
        let reads = data.reads, patches = data.patches, calls = data.calls, bytes = data.promptBytes
        let focus = focusReads, pages = page.withLock { $0.checks }, published = publications
        var latencies = [Double]()
        latencies.reserveCapacity(n)
        let before = Counts()
        for i in 0..<n {
            let sample = prefixes[i % prefixes.count]
            let start = DispatchTime.now().uptimeNanoseconds
            await edit(sample.draft)
            latencies.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            try verifySuffix(sample.suffix)
        }
        let after = Counts()
        latencies.sort()
        if check {
            try require(data.reads == reads && data.patches == patches, "reread a stable page during editing")
            try require(data.calls == calls && data.promptBytes == bytes, "requested another reply during editing")
            try require(focusReads - focus == 2 * n && page.withLock({ $0.checks }) - pages == n,
                        "missed a live focus or page check")
            try require(publications - published <= 15 * n, "redundant UI notifications")
            try require(after.cpu - before.cpu < 2 * Double(n), "slow candidate reuse")
            try require(after.footprint < before.footprint + 16_777_216, "growing memory")
        }
        var stats: [String: Any] = [
            "scenario": "editor/typing-candidates/" + name, "n": n, "rows": 56,
            "debounceSeconds": config.debounceSeconds,
            "candidates": 3, "matchingCandidate": 3, "prefixes": prefixes.count, "suffixChecks": n,
            "maxDraftUTF16": prefixes.last!.draft.utf16.count,
            "cpuMS": after.cpu - before.cpu, "cpuUSPerEdit": (after.cpu - before.cpu) * 1000 / Double(n),
            "ms50": latencies[(n - 1) / 2], "ms95": latencies[Int(ceil(Double(n) * 0.95)) - 1],
            "msMean": latencies.reduce(0, +) / Double(n), "memBytes": after.footprint, "peakBytes": after.peak,
            "writes": after.logicalWrites - before.logicalWrites, "wakeups": after.wakeups - before.wakeups,
            "focusReads": focusReads - focus, "pageChecks": page.withLock { $0.checks } - pages,
            "reads": data.reads - reads, "patches": data.patches - patches, "requests": data.calls - calls,
            "promptBytes": data.promptBytes - bytes, "publications": publications - published
        ]
        guard let token = c.activeDisplayedToken else {
            throw NSError(domain: "editor/typing-candidates/\(name) lost its Tab reply", code: 13)
        }
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: stale)
        try require(data.inputs.isEmpty, "accepted a stale Tab token")
        let validateFocus = c.focusRevalidator
        c.focusRevalidator = { nil }
        let focusAccepted = await c.acceptDisplayedSuggestion(token)
        try require(!focusAccepted && data.inputs.isEmpty, "accepted a suffix without live focus")
        try require(data.reads == reads && data.calls == calls, "read or requested after focus rejection")
        c.focusRevalidator = validateFocus
        data.change("Actually, let's change our plans.")
        page.withLock { $0.unchanged = false }
        let pageAccepted = await c.acceptDisplayedSuggestion(token)
        try require(!pageAccepted && data.inputs.isEmpty && !c.canReuseTypingCandidates,
                    "accepted a suffix for an obsolete page")
        try require(data.reads == reads + 1 && data.calls == calls && data.promptBytes == bytes,
                    "page rejection did not use exactly one fresh read without a request")
        stats["staleTokenRejected"] = true
        stats["focusRejected"] = true
        stats["changedPageRejected"] = true
        print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        fflush(stdout)
    }

    static func snapshot(_ id: UUID, _ draft: String? = nil) -> FocusedComposerSnapshot {
        .init(focusToken: id, bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Example",
              windowID: 10, windowFrameAX: CGRect(x: 0, y: 0, width: 1200, height: 750),
              inputFrameAX: CGRect(x: 300, y: 700, width: 720, height: 34),
              caretFrameAX: CGRect(x: draft == nil ? 305 : 395, y: 710, width: 0, height: 15),
              axRole: "AXTextField", isSecureField: false, isEmpty: draft == nil, draft: draft,
              placeholderValue: "iMessage", processID: 42)
    }

    @MainActor static func main() async {
        do {
            try await run()
        } catch {
            let failure = error as NSError
            FileHandle.standardError.write(Data("Benchmark failed (\(failure.code)) \(failure.domain)\n".utf8))
            exit(1)
        }
    }

    @MainActor static func run() async throws {
        let args = CommandLine.arguments.dropFirst()
        let known: Set<String> = ["--codex", "--novel", "--focused", "--mixed", "--check", "--soak", "--render", "--burst", "--editor", "--history"]
        guard args.allSatisfy(known.contains),
              args.filter({ ["--novel", "--mixed", "--render", "--burst", "--editor", "--history"].contains($0) }).count <= 1 else {
            throw NSError(domain: "Choose one workload and use only supported flags", code: 10)
        }
        let live = args.contains("--codex")
        let novel = args.contains("--novel")
        let focused = args.contains("--focused")
        let mixedOnly = args.contains("--mixed")
        let burst = args.contains("--burst")
        let check = args.contains("--check")
        let soak = args.contains("--soak")
        guard !live || !(check || soak || burst || mixedOnly || args.contains("--render") || args.contains("--editor") || args.contains("--history")) else {
            throw NSError(domain: "Only the default and novel replays support live requests", code: 5)
        }
        if args.contains("--history") {
            guard !focused else { throw NSError(domain: "--focused is for the default replay", code: 10) }
            try measureMessageTimes(soak: soak)
            try await measureHistory(check: check, soak: soak, multilingual: false)
            try await measureHistory(check: check, soak: soak, multilingual: true)
            return
        }
        if args.contains("--render") {
            try measureRendering(check: check)
            return
        }
        if args.contains("--editor") {
            guard !focused else { throw NSError(domain: "--focused is for the default replay", code: 10) }
            try await measureEditors(check: check, soak: soak)
            return
        }
        let cases = live ? [("model", 24, false)] : (focused || mixedOnly) ? [("stable", 24, false)] :
            [("small", 8, false), ("stable", 24, false), ("long", 512, false), ("verified", 56, true)]
        for (kind, size, verified) in cases {
            var config = AutospeakConfig(debounceSeconds: burst ? 1.2 : 0, minimumRequestIntervalSeconds: 0)
            config.conversation.continueWhileTyping = true
            config.conversation.contextCharacters = 16_000
            let data = Replay(count: size, verified: verified, model: live ? CodexBackend(config: config) : nil)
            if novel { data.change("Do you think the express route is worth trying or should we stick with the old one?") }
            let c = AutospeakCoordinator(config: config, backend: data, capturer: data, inserter: data)
            // The menu observes objectWillChange. Count invalidations separately
            // from actual image replacements, which the panel replay measures.
            var publications = 0
            let observer = c.objectWillChange.sink { publications += 1 }
            defer { observer.cancel() }
            let id = UUID()
            let n = live ? 1 : (size >= 500 ? 20 : 100) * (soak ? 50 : 1)
            func sample(_ name: String, times: Int, _ action: (Int) async -> Void) async throws {
                let previousPublications = publications
                let before = Counts(), calls = data.calls, bytes = data.promptBytes, reads = data.reads, patches = data.patches
                var latencies = [Double]()
                for i in 0..<times {
                    let t0 = DispatchTime.now().uptimeNanoseconds
                    await action(i)
                    guard (c.activeGhostText == nil) == burst else {
                        throw NSError(domain: "\(kind).\(name) unexpected reply state", code: 1)
                    }
                    latencies.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
                }
                let after = Counts()
                latencies.sort()
                let stats: [String: Any] = [
                    "scenario": kind + "/" + name, "n": times, "rows": size, "requests": data.calls - calls,
                    "ms50": latencies[(times-1)/2], "ms95": latencies[min(times-1,Int(ceil(Double(times)*0.95))-1)],
                    "msMean": latencies.reduce(0,+) / Double(times), "cpuMS": after.cpu - before.cpu,
                    "childCPUMS": after.childCPU - before.childCPU, "memBytes": after.footprint, "peakBytes": after.peak,
                    "wakeups": after.wakeups - before.wakeups, "promptBytes": data.promptBytes - bytes,
                    "publications": publications - previousPublications,
                    "writes": after.logicalWrites - before.logicalWrites, "reads": data.reads - reads, "patches": data.patches - patches
                ]
                print(String(decoding: try JSONSerialization.data(withJSONObject: stats, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
                fflush(stdout)
                if check {
                    let count = data.calls - calls
                    let p95 = latencies[Int(ceil(Double(times) * 0.95)) - 1]
                    func require(_ condition: Bool, _ detail: String) throws {
                        if !condition { throw NSError(domain: "\(kind)/\(name) regression, \(detail)", code: 6) }
                    }
                    if name == "poll" {
                        try require(publications == previousPublications, "published unchanged display state")
                    } else if name == "type" || name == "revisit" {
                        let limit = live ? 22 : (name == "type" ? 16 : 18)
                        try require(publications - previousPublications <= limit * times, "redundant editor updates")
                    }
                    if name == "burst" {
                        try require(count == 0 && data.promptBytes == bytes, "model call during typing")
                        try require(data.reads - reads + data.patches - patches == 1, "redundant reads during typing")
                    } else if name == "novel" {
                        try require(count == 1, "missing model fallback")
                        try require(data.patches - patches == 1, "unexpected composer capture count")
                        try require(data.reads - reads == (verified ? 0 : 1), "unexpected transcript reads after generation")
                    } else if name == "mixed" {
                        try require(count == 15, "unexpected model routing")
                        try require(data.promptBytes - bytes <= 36_000, "prompt volume grew")
                        try require(data.patches - patches == 1, "captured the same empty field repeatedly")
                    } else {
                        try require(count == 0 && data.promptBytes == bytes, "unexpected model traffic")
                        try require(data.patches - patches <= (name == "open" ? 1 : 0), "redundant capture")
                        if name != "open" {
                            try require(data.reads - reads == (verified ? 0 : times),
                                        "unexpected transcript reads for an unchanged chat")
                        }
                    }
                    if times >= 20 {
                        // Generous relative to a warm laptop. The deterministic
                        // routing and read counts also catch regressions on fast hosts.
                        try require(p95 < (name == "mixed" ? 20 : 2), "slow p95")
                        try require(after.footprint < before.footprint + 16_777_216, "growing memory")
                    }
                }
            }
            if burst {
                let draft = "i need to check with someone before getting back to you"
                try await sample("burst", times: draft.count) { index in
                    await c.handleKeyEvent(.otherPrintableOrEditingKey)
                    await c.handleFocusUpdate(snapshot(id, String(draft.prefix(index + 1))))
                    await c.pollCaptureIfNeeded()
                }
                c.clearMemory()
                continue
            }
            if mixedOnly {
                try await sample("mixed", times: mixed.count) { index in
                    let (incoming, draft) = mixed[index]
                    data.change(incoming)
                    await c.handleFocusUpdate(snapshot(id, draft))
                    await c.pollCaptureIfNeeded()
                }
                c.clearMemory()
                continue
            }
            try await sample(novel ? "novel" : "open", times: 1) { _ in
                await c.handleFocusUpdate(snapshot(id))
                await c.pollCaptureIfNeeded()
            }
            if novel {
                guard data.calls == 1, !live || data.replies > 0 else {
                    throw NSError(domain: "Novel input needs a model response", code: 9)
                }
                continue
            }
            guard let original = c.activeGhostText, original.count > 1 else {
                throw NSError(domain: "Initial reply too short for typing replay", code: 11)
            }
            try await sample("poll", times: live ? 6 : n) { _ in await c.pollCaptureIfNeeded() }
            let text = String(original.prefix(max(1, min(8, original.count - 1))))
            try await sample("type", times: live ? 1 : n) { i in
                let prefix = String(text.prefix(1 + i % text.count))
                await c.handleKeyEvent(.otherPrintableOrEditingKey)
                await c.handleFocusUpdate(snapshot(id, prefix))
                await c.pollCaptureIfNeeded()
            }
            try await sample("revisit", times: live ? 1 : n) { _ in
                await c.handleFocusUpdate(snapshot(id, "anyway"))
                await c.handleFocusUpdate(snapshot(id))
                await c.pollCaptureIfNeeded()
            }
            try await sample("redirect", times: live ? 1 : 12) { i in
                let draft = i.isMultiple(of: 2) ? "actually how about going to the farmers market" : "could we do"
                await c.handleFocusUpdate(snapshot(id, draft))
                await c.pollCaptureIfNeeded()
            }
            if live {
                try await sample("force", times: 1) { _ in
                    await c.handleFocusUpdate(snapshot(id))
                    await c.handleKeyEvent(.keyR(modifiers: .option))
                }
            }
            guard let token = c.activeDisplayedToken else { throw NSError(domain: "missing token", code: 2) }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            guard data.inputs == [token.text] else { throw NSError(domain: "unexpected insertion", code: 3) }
            c.clearMemory()
        }
    }
}
