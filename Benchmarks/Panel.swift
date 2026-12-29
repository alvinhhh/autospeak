import AppKit
import Combine
import AutospeakCore

// Use the actual nonactivating panel with a fictional editor outside every
// display. No accessibility, event taps, screen capture or account access.
@MainActor private final class Editor: WindowContextCapturing, TextInserting {
    let patch: CGImage
    var page: ConversationPage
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

@MainActor private final class SimulatedCLI: SuggestionBackend {
    let intervalTest: Bool
    var starts: [UInt64] = []
    init(intervalTest: Bool) { self.intervalTest = intervalTest }
    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        starts.append(DispatchTime.now().uptimeNanoseconds)
        if intervalTest && starts.count == 1 {
            return .init(suggestions: [.init(text: "what’s in the fridge?", tone: "")])
        }
        try await Task.sleep(for: .seconds(3))
        return .init(suggestions: [.init(text: "i’d add some pickles", tone: "")])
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
        let intervalTest = CommandLine.arguments.contains("--interval")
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
            let cli = SimulatedCLI(intervalTest: intervalTest)
            let backend: any SuggestionBackend = temporary ? cli : MockSuggestionBackend()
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
            var recheckRenderAttempts = 0
            var changedRowRenderAttempts = 0
            var changedRowReplacements = 0
            var frameRepairs = 0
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
                    try await checkPreview(c, editor: fixture, app: app, display: display, opened: start, cli: cli)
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
                    let attemptsBefore = panel.renderAttempts
                    let replacementsBefore = panel.imageReplacements
                    for step in 0..<rechecks {
                        let prior = view.image
                        // Every recheck supplies a fresh object, including when
                        // only the caret differs from the previous capture.
                        let fresh = try VisualSimulationHarness.scene(app, placeholder: label,
                                                                      caret: !step.isMultiple(of: 2))
                        guard fresh !== c.latestComposerPatch else {
                            throw AutospeakError.invalidGeometry("Recheck reused a capture object")
                        }
                        fixture.recheckPatch = fresh
                        await c.pollCaptureIfNeeded(incomingHint: true)
                        let expectedFrame = window.frame
                        let repairsBefore = panel.frameRepairs
                        if step == 0 {
                            window.setFrame(expectedFrame.offsetBy(dx: 17, dy: 9), display: false)
                        } else if step == 1 {
                            var resized = expectedFrame
                            resized.size.width += 11
                            resized.size.height += 7
                            window.setFrame(resized, display: false)
                        }
                        guard c.latestComposerPatch === fresh, window.isVisible, c.activeDisplayedToken == token,
                              panel.show(c, displays: [display]) == .rendered(wasTruncated: false),
                              window.isVisible, !window.isKeyWindow, view.image != nil,
                              window.frame == expectedFrame,
                              panel.frameRepairs - repairsBefore == (step < 2 ? 1 : 0) else {
                            throw AutospeakError.invalidGeometry("An unchanged editor lost its preview")
                        }
                        frameRepairs += panel.frameRepairs - repairsBefore
                        if view.image !== prior { replacements += 1 }
                    }
                    recheckRenderAttempts = panel.renderAttempts - attemptsBefore
                    guard replacements == 0, panel.imageReplacements == replacementsBefore,
                          recheckRenderAttempts == 0, frameRepairs == 2 else {
                        throw AutospeakError.invalidGeometry("Repeated inline render or missed frame repair")
                    }
                    if app == .messages {
                        let engine = PlaceholderMaskEngine()
                        let plan = try engine.buildRenderPlan(snapshot: snapshot, app: app,
                            profile: overlayProfile(for: app), displays: [display], composerPatchImage: fixture.patch)
                        guard plan.strategy == .verticalGradientClone, !plan.maskRectLocal.isEmpty else {
                            throw AutospeakError.invalidGeometry("Missing glass fixture")
                        }
                        let changed = try changingGlassRow(fixture.patch, plan: plan)
                        let changedPlan = try engine.buildRenderPlan(snapshot: snapshot, app: app,
                            profile: overlayProfile(for: app), displays: [display], composerPatchImage: changed)
                        guard plan == changedPlan else {
                            throw AutospeakError.invalidGeometry("Glass row test changed the render plan")
                        }
                        let original = try engine.renderOverlayImageDetailed(plan: plan, ghostText: token.text,
                                                                           composerPatchImage: fixture.patch)
                        let updated = try engine.renderOverlayImageDetailed(plan: plan, ghostText: token.text,
                                                                          composerPatchImage: changed)
                        guard let before = original.image.dataProvider?.data, let after = updated.image.dataProvider?.data,
                              !CFEqual(before, after) else {
                            throw AutospeakError.invalidGeometry("Glass row test did not change output pixels")
                        }
                        let attemptsBefore = panel.renderAttempts
                        let replacementsBefore = panel.imageReplacements
                        for patch in [changed, fixture.patch] {
                            let prior = view.image
                            fixture.recheckPatch = patch
                            await c.pollCaptureIfNeeded(incomingHint: true)
                            guard c.latestComposerPatch === patch, c.activeDisplayedToken == token,
                                  panel.show(c, displays: [display]) == .rendered(wasTruncated: false),
                                  view.image !== prior, window.frame == plan.overlayFrameAppKit else {
                                throw AutospeakError.invalidGeometry("Changed glass rows kept a stale image")
                            }
                        }
                        changedRowRenderAttempts = panel.renderAttempts - attemptsBefore
                        changedRowReplacements = panel.imageReplacements - replacementsBefore
                        guard changedRowRenderAttempts == 2, changedRowReplacements == 2 else {
                            throw AutospeakError.invalidGeometry("Changed glass rows missed invalidation")
                        }
                    }
                    fixture.recheckPatch = nil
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
                "recheckRenderAttempts": recheckRenderAttempts,
                "changedRowRenderAttempts": changedRowRenderAttempts, "changedRowReplacements": changedRowReplacements,
                "frameRepairs": frameRepairs, "renderAttempts": panel?.renderAttempts ?? 0,
                "imageReplacements": panel?.imageReplacements ?? 0,
                "editMS95": edits[Int(ceil(Double(edits.count) * 0.95)) - 1],
                "captures": fixture.captures, "insertions": fixture.inserted.count
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
            c.clearMemory()
        }
    }

    // Darken one sampled background row beyond the placeholder's right edge.
    // This leaves the plan's distant background sample and ink bounds intact.
    static func changingGlassRow(_ image: CGImage, plan: GhostOverlayRenderPlan) throws -> CGImage {
        guard let context = CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { throw AutospeakError.invalidGeometry("Glass fixture allocation") }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let size = plan.overlayFrameAppKit.size
        let rect = plan.textRectLocal.intersection(CGRect(origin: .zero, size: size))
        let ratio = CGFloat(image.width) / size.width
        let stop = min(image.width, max(1, Int(floor(rect.maxX * ratio))))
        let start = max(0, min(Int(ceil(plan.maskRectLocal.maxX * ratio)), stop - min(stop, 20)))
        let end = min(stop, start + 20)
        let h = Int(ceil(size.height * plan.scaleFactor))
        let y = max(0, min(h - 1, Int((size.height - plan.maskRectLocal.midY) / size.height * CGFloat(h))))
        let srcY = max(0, min(image.height - 1, Int((CGFloat(y) + 0.5) / CGFloat(h) * CGFloat(image.height))))
        let row = data.assumingMemoryBound(to: UInt8.self) + srcY * context.bytesPerRow
        for x in start..<end {
            for channel in 0..<3 { row[x * 4 + channel] = row[x * 4 + channel] > 3 ? row[x * 4 + channel] - 3 : 0 }
        }
        guard let changed = context.makeImage() else { throw AutospeakError.invalidGeometry("Glass fixture image") }
        return changed
    }

    static func checkPreview(_ c: AutospeakCoordinator, editor: Editor, app: SupportedChatApp,
                             display: DisplayDescriptor, opened: UInt64, cli: SimulatedCLI) async throws {
        let panel = GhostTextOverlayPanel()
        defer { panel.hide() }
        if cli.intervalTest {
            await c.pollCaptureIfNeeded()
            guard cli.starts.count == 1, c.activeDisplayedToken != nil else {
                throw AutospeakError.invalidGeometry("Could not set up the previous turn")
            }
            editor.page = .init(messages: editor.page.messages + [
                .init("i have pickles or onions. which one would you choose?", author: .other, sentAt: Date(), id: "new")
            ])
        }
        let start = cli.intervalTest ? DispatchTime.now().uptimeNanoseconds : opened
        let originalCalls = c.requestCount, originalLocal = c.localModelRequestCount
        let (events, continuation) = AsyncStream<Void>.makeStream()
        let subscription = c.$isGhostVisible.dropFirst().sink { if $0 { continuation.yield(()) } }
        defer { subscription.cancel() }
        let request = Task {
            await c.pollCaptureIfNeeded(incomingHint: true)
            if c.awaitingDebounce {
                let delay = max(0, c.nextRequestDate.timeIntervalSinceNow)
                if delay <= 3 {
                    try? await Task.sleep(for: .seconds(delay))
                    if !Task.isCancelled { await c.pollCaptureIfNeeded() }
                }
            }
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
              final != initial, final.text == "i’d add some pickles", c.requestCount == originalCalls + 1,
              c.localModelRequestCount == originalLocal + 1, c.preparedReplyCount == 0,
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
        var result: [String: Any] = [
            "scenario": (cli.intervalTest ? "interval/" : "preview/") + app.rawValue,
            "simulatedReadMS": cli.intervalTest ? 0 : 50, "simulatedCLIMS": 3000,
            "previewMS": preview, "finalMS": elapsed, "actualCLICalls": 0, "insertions": editor.inserted.count
        ]
        if cli.intervalTest {
            guard cli.starts.count == 2 else { throw AutospeakError.invalidGeometry("Unexpected provider calls") }
            let gap = Double(cli.starts[1] - cli.starts[0]) / 1e6
            let dispatch = Double(cli.starts[1] - start) / 1e6
            result["minimumIntervalMS"] = 2000
            result["providerGapMS"] = gap
            result["dispatchMS"] = dispatch
            // Allow a small offset between the request counter and mock backend entry.
            guard gap >= 1995, !CommandLine.arguments.contains("--check") || preview < dispatch else {
                throw AutospeakError.invalidGeometry("Provider interval or preview timing regressed")
            }
        }
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self))
        if CommandLine.arguments.contains("--check"), preview >= (app == .discord ? 2800 : 1500) {
            throw AutospeakError.invalidGeometry("Slow temporary reply")
        }
    }
}
