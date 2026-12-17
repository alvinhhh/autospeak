import AppKit
import Combine
import AutospeakCore

// Use the actual nonactivating panel with a fictional editor outside every
// display. No accessibility, event taps, screen capture or account access.
@MainActor private final class Editor: WindowContextCapturing, TextInserting {
    let patch: CGImage
    let page: ConversationPage
    var prepare: (() -> Void)?
    var inserted: [String] = []
    var captures = 0
    var recheckPatch: CGImage?

    init(_ app: SupportedChatApp, label: String, target: String = "want to grab lunch?") throws {
        patch = try VisualSimulationHarness.scene(app, placeholder: label)
        let now = Date()
        var rows: [ChatMessage] = []
        for i in 0..<23 {
            let outgoing = !i.isMultiple(of: 2)
            rows.append(.init(outgoing ? "what time?" : "want to go out for dinner?",
                              author: outgoing ? .me : .other, sentAt: now.addingTimeInterval(Double(i) - 24),
                              id: String(i)))
        }
        rows.append(.init(target, author: .other, sentAt: now, id: "end"))
        page = .init(messages: rows)
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        captures += 1
        if let prepare { DispatchQueue.main.async { prepare() } }
        try await Task.sleep(for: .milliseconds(50))
        return .init(transcript: "", page: page, composerBackgroundPatch: patch)
    }

    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        .init(transcript: "", page: page, composerBackgroundPatch: recheckPatch)
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        inserted.append(text)
        return true
    }
}

@main @MainActor private struct PanelBenchmark {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await run(overlap: !CommandLine.arguments.contains("--panel-serial"))
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("Panel check failed. \(error)\n".utf8))
                exit(1)
            }
        }
        app.run()
    }

    static func run(overlap: Bool) async throws {
        guard let right = NSScreen.screens.map(\.frame.maxX).max() else {
            throw AutospeakError.invalidGeometry("No desktop available")
        }
        let origin = right + 4_000
        let display = DisplayDescriptor(id: 1, appKitFrame: CGRect(x: origin, y: 0, width: 2000, height: 1100),
                                        scaleFactor: 2, isPrimary: true)
        let box = CGRect(x: origin + 270, y: 820, width: 640, height: 52)
        let temporary = CommandLine.arguments.contains("--preview")
        let modelTest = CommandLine.arguments.contains("--local") || temporary
        var config = AutospeakConfig()
        config.conversation.continueWhileTyping = true
        var local: LocalSuggestionBackend?
        if modelTest {
            guard let path = CommandLine.arguments.last, let bundle = Bundle(path: path), LocalModel.installed else {
                throw AutospeakError.invalidGeometry("Build the app and install the on-device model first")
            }
            config.usesLocalModel = !temporary
            config.temporaryLocalReplies = temporary
            config.conversation.instantSuggestions = false
            config.conversation.prepareRecentReplies = !temporary
            if temporary { config.debounceSeconds = 0 }
            local = LocalSuggestionBackend(config: config, application: bundle)
        }
        defer { local?.unload() }
        for (app, id, label) in [(SupportedChatApp.discord, "com.hnc.Discord", "Message #general"),
                                 (.messages, "com.apple.MobileSMS", "iMessage"),
                                 (.instagram, "com.google.Chrome", "Message...")] {
            let fixture = try Editor(app, label: label, target: modelTest
                ? "What should I add to a grilled cheese sandwich?" : "want to grab lunch?")
            let backend = temporary ? MockSuggestionBackend(simulatedDelayNanoseconds: 3_000_000_000) { _ in
                .init(suggestions: [.init(text: "i’d add some pickles", tone: "")])
            } : MockSuggestionBackend()
            let c = AutospeakCoordinator(config: config, backend: backend, localBackend: local,
                                         capturer: fixture, inserter: fixture)
            let focus = UUID()
            var panel: GhostTextOverlayPanel?
            if overlap {
                fixture.prepare = { [weak c] in
                    if c?.isCapturing == true && panel == nil { panel = GhostTextOverlayPanel() }
                }
            }
            var elapsed: [Double] = []
            let rechecks = 24
            var replacements = 0
            for i in 0..<(modelTest ? 5 : 34) {
                if modelTest && i > 0 { c.leaveForAnotherApp() }
                let draft = i == 0 || modelTest ? nil : (i.isMultiple(of: 2) ? "what" : "I saw it! How did")
                let expected = i == 0 ? "what time?" : (i.isMultiple(of: 2) ? " time?" : " it go?")
                let snapshot = FocusedComposerSnapshot(
                    focusToken: modelTest ? UUID() : focus, bundleIdentifier: id, appName: app.displayName, windowTitle: "Test",
                    browserURL: app == .instagram ? "https://www.instagram.com/direct/t/123/" :
                        (app == .discord && modelTest ? "https://discord.com/channels/@me/123" : nil), windowID: 21,
                    windowFrameAX: CGRect(x: origin + 60, y: 160, width: 1200, height: 780), inputFrameAX: box,
                    caretFrameAX: CGRect(x: box.minX + (draft == nil ? 40 : 170), y: box.minY + 15, width: 1, height: 22),
                    axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false, isEmpty: draft == nil,
                    draft: draft, placeholderValue: label, processID: 42)
                let start = DispatchTime.now().uptimeNanoseconds
                await c.handleFocusUpdate(snapshot)
                if temporary {
                    if c.shouldPrewarmLocalModel { local?.prewarm() }
                    try await checkPreview(c, editor: fixture, app: app, display: display, start: start)
                    break
                }
                await c.pollCaptureIfNeeded()
                guard modelTest ? c.activeGhostText != nil : c.activeGhostText == expected,
                      c.requestCount == 0, fixture.captures == (modelTest ? i + 1 : 1) else {
                    throw AutospeakError.invalidGeometry("Unexpected reply or repeated capture")
                }
                if i == 0 && overlap && panel == nil { throw AutospeakError.invalidGeometry("Panel preparation missed") }
                if panel == nil { panel = GhostTextOverlayPanel() }
                guard let panel, panel.show(c, displays: [display]) == .rendered(wasTruncated: false) else {
                    throw AutospeakError.invalidGeometry("No full inline reply")
                }
                guard let window = NSApp.windows.first(where: { $0.isVisible && $0 is NSPanel && $0.ignoresMouseEvents }),
                      !window.isKeyWindow, !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
                    panel.hide()
                    throw AutospeakError.invalidGeometry("Panel placement or keyboard focus changed")
                }
                window.displayIfNeeded()
                elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
                if i == 0 && !modelTest {
                    guard let view = window.contentView as? NSImageView, let token = c.activeDisplayedToken else {
                        throw AutospeakError.invalidGeometry("Missing initial preview")
                    }
                    let unlit = try VisualSimulationHarness.scene(app, placeholder: label, caret: false)
                    for step in 0..<rechecks {
                        let prior = view.image
                        fixture.recheckPatch = step.isMultiple(of: 2) ? unlit : fixture.patch
                        await c.pollCaptureIfNeeded(incomingHint: true)
                        guard window.isVisible, c.activeDisplayedToken == token,
                              panel.show(c, displays: [display]) == .rendered(wasTruncated: false),
                              window.isVisible, !window.isKeyWindow, view.image != nil else {
                            throw AutospeakError.invalidGeometry("An unchanged editor lost its preview")
                        }
                        if view.image !== prior { replacements += 1 }
                    }
                    fixture.recheckPatch = nil
                    guard replacements == 0 else { throw AutospeakError.invalidGeometry("Repeated inline redraw") }
                    // The window server may hide a panel without publishing a model change.
                    window.orderOut(nil)
                    await c.pollCaptureIfNeeded()
                    guard !panel.isPresented, c.activeDisplayedToken == token,
                          panel.show(c, displays: [display]) == .rendered(wasTruncated: false),
                          panel.isPresented, !window.isKeyWindow, c.activeDisplayedToken == token else {
                        throw AutospeakError.invalidGeometry("Unable to restore an externally hidden panel")
                    }
                    view.image = nil
                    guard !panel.isPresented, panel.show(c, displays: [display]) == .rendered(wasTruncated: false),
                          panel.isPresented, c.activeDisplayedToken == token else {
                        throw AutospeakError.invalidGeometry("Unable to redraw a lost overlay image")
                    }
                }
                panel.hide()
                guard !window.isVisible else { throw AutospeakError.invalidGeometry("Panel stayed visible") }
            }
            if temporary { c.clearMemory(); continue }
            guard let token = c.activeDisplayedToken else { throw AutospeakError.invalidGeometry("Missing reply") }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            guard fixture.inserted == [token.text] else { throw AutospeakError.invalidGeometry("Unexpected draft edit") }
            let edits = elapsed.dropFirst().sorted()
            if modelTest {
                let median = (edits[1] + edits[2]) / 2
                let result: [String: Any] = [
                    "scenario": "panel-return/" + app.rawValue, "simulatedReadMS": 50, "visits": edits.count,
                    "ms50": median, "maxMS": edits.last!,
                    "helperCalls": c.localModelRequestCount - 1, "captures": fixture.captures - 1,
                    "insertions": fixture.inserted.count
                ]
                print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
                if CommandLine.arguments.contains("--check") {
                    guard c.localModelRequestCount == 1 else {
                        throw AutospeakError.invalidGeometry("Repeated inference on an unchanged chat")
                    }
                    guard median < 100 else {
                        throw AutospeakError.invalidGeometry("Slow panel presentation on return")
                    }
                }
                c.clearMemory()
                continue
            }
            let result: [String: Any] = [
                "scenario": "panel/" + app.rawValue, "overlap": overlap, "simulatedReadMS": 50,
                "firstMS": elapsed[0], "edits": edits.count, "editMS50": edits[edits.count / 2],
                "rechecks": rechecks, "replacements": replacements,
                "editMS95": edits[Int(ceil(Double(edits.count) * 0.95)) - 1],
                "captures": fixture.captures, "insertions": fixture.inserted.count
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            c.clearMemory()
        }
    }

    static func checkPreview(_ c: AutospeakCoordinator, editor: Editor, app: SupportedChatApp,
                             display: DisplayDescriptor, start: UInt64) async throws {
        let panel = GhostTextOverlayPanel()
        defer { panel.hide() }
        let (events, continuation) = AsyncStream<Void>.makeStream()
        let subscription = c.$isGhostVisible.sink { if $0 { continuation.yield(()) } }
        defer { subscription.cancel() }
        let request = Task {
            await c.pollCaptureIfNeeded()
            continuation.finish()
        }
        defer { request.cancel() }
        var first = events.makeAsyncIterator()
        guard await first.next() != nil, let initial = c.activeDisplayedToken, c.showingTemporaryReply,
              c.isGenerating, case .rendered = panel.show(c, displays: [display]) else {
            throw AutospeakError.invalidGeometry("Expected a local preview before the delayed response. Check power and thermal state.")
        }
        let preview = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        await request.value
        guard panel.isPresented, !c.showingTemporaryReply, !c.isBusy, let final = c.activeDisplayedToken,
              final != initial, final.text == "i’d add some pickles", c.requestCount == 1,
              c.localModelRequestCount == 1, c.preparedReplyCount == 0,
              case .rendered(wasTruncated: false) = panel.show(c, displays: [display]) else {
            throw AutospeakError.invalidGeometry("Expected one replacement and no hidden interval")
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        await c.pollCaptureIfNeeded()
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: initial)
        guard editor.inserted.isEmpty, c.activeDisplayedToken == final else {
            throw AutospeakError.invalidGeometry("A superseded preview was still usable")
        }
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: final)
        guard editor.inserted == [final.text] else { throw AutospeakError.invalidGeometry("Wrong draft after replacement") }
        let result: [String: Any] = [
            "scenario": "preview/" + app.rawValue, "simulatedReadMS": 50, "simulatedCLIMS": 3000,
            "previewMS": preview, "finalMS": elapsed, "actualCLICalls": 0, "insertions": editor.inserted.count
        ]
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        if CommandLine.arguments.contains("--check"), preview >= (app == .discord ? 2800 : 1500) {
            throw AutospeakError.invalidGeometry("Slow temporary reply")
        }
    }
}
