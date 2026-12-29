import AppKit
import AutospeakCore
import XCTest
@testable import AutospeakApp

final class OverlayGeometryTests: XCTestCase {
    @MainActor private final class Editor: SuggestionBackend, WindowContextCapturing, TextInserting {
        let patch: CGImage
        let page: ConversationPage
        var captures = 0
        var rechecks = 0
        var requests = 0
        var insertions = 0

        init(patch: CGImage, now: Date) {
            self.patch = patch
            page = .init(messages: [.init("The diagram has three circles.", author: .other,
                                           sentAt: now, id: "incoming")])
        }

        func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
            requests += 1
            return .init(suggestions: [.init(text: "maybe tomorrow", tone: "")])
        }

        func captureContext(for snapshot: FocusedComposerSnapshot,
                            includePNGData: Bool) async throws -> CapturedWindowContext {
            captures += 1
            XCTAssertFalse(includePNGData)
            return .init(transcript: "", page: page, composerBackgroundPatch: patch)
        }

        func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
            rechecks += 1
            return .init(transcript: "", page: page)
        }

        func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
            insertions += 1
            XCTFail("Drawing an overlay must not edit the draft")
            return false
        }
    }

    @MainActor func testCachedPatchSurvivesZoomChangesWithoutStableImageSwaps() async throws {
        for scale: CGFloat in [1, 2] {
            try await checkChanges(app: .discord, scale: scale, initialHeight: 56, initialCaretHeight: 22,
                                   changedHeight: 70, changedCaretHeight: 27.5, finalLineCenterFromBottom: 35)
            try await checkChanges(app: .instagram, scale: scale, initialHeight: 19, initialCaretHeight: 17,
                                   changedHeight: 24, changedCaretHeight: 21, finalLineCenterFromBottom: 12)
            try await checkChanges(app: .discord, scale: scale, initialHeight: 84, initialCaretHeight: 33,
                                   changedHeight: 112, changedCaretHeight: 44, finalLineCenterFromBottom: 56)
            try await checkChanges(app: .instagram, scale: scale, initialHeight: 28.5, initialCaretHeight: 25.5,
                                   changedHeight: 38, changedCaretHeight: 34, finalLineCenterFromBottom: 19)
        }
    }

    @MainActor func testCachedPatchSurvivesWrappingWithoutStableImageSwaps() async throws {
        for scale: CGFloat in [1, 2] {
            try await checkChanges(app: .messages, scale: scale, initialHeight: 31, initialCaretHeight: 15,
                                   changedHeight: 53, changedCaretHeight: 15, finalLineCenterFromBottom: 15.5)
        }
    }

    @MainActor func testVisibleDraftCaretMovesPreservePanelAndTabIdentity() async throws {
        // Reuse the offscreen fixture with generated pixels; never inspect displays or AX.
        let application = NSApplication.shared
        let display = DisplayDescriptor(id: 1,
            appKitFrame: CGRect(x: 1_000_000, y: 0, width: 2_000, height: 1_100),
            scaleFactor: 2, isPrimary: true)
        let box = CGRect(x: display.appKitFrame.minX + 200, y: 794, width: 640, height: 56)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1_280, height: 112,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 34 / 255, green: 35 / 255, blue: 39 / 255, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let patch = try XCTUnwrap(context.makeImage())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let editor = Editor(patch: patch, now: now)
        var config = AutospeakConfig(personaStyle: .custom, debounceSeconds: 0,
                                     minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = false
        config.temporaryLocalReplies = false
        config.conversation.automaticSuggestions = true
        config.conversation.instantSuggestions = true
        config.conversation.continueWhileTyping = true
        config.conversation.prepareRecentReplies = false
        let coordinator = AutospeakCoordinator(config: config, backend: editor, capturer: editor,
                                               inserter: editor, clock: { now })
        defer { coordinator.clearMemory() }
        let focus = UUID()
        func snapshot(x: CGFloat, centerFromBottom: CGFloat = 28, draft: String? = "maybe",
                      focusToken: UUID? = nil) -> FocusedComposerSnapshot {
            .init(focusToken: focusToken ?? focus, bundleIdentifier: "com.apple.MobileSMS",
                appName: "Messages", windowTitle: "Caret fixture", windowID: 21,
                windowFrameAX: CGRect(x: display.appKitFrame.minX + 100, y: 100, width: 1_200, height: 900),
                inputFrameAX: box,
                caretFrameAX: CGRect(x: box.minX + x, y: box.maxY - centerFromBottom - 11, width: 0, height: 22),
                axRole: "AXTextField", isSecureField: false, isEmpty: draft == nil,
                draft: draft, placeholderValue: "Message", processID: 42)
        }
        let existingWindows = Set(application.windows.map { ObjectIdentifier($0) })
        let panel = GhostTextOverlayPanel()
        defer { panel.hide() }
        await coordinator.handleFocusUpdate(snapshot(x: 5, draft: nil))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
        let window = try XCTUnwrap(application.windows.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0 is NSPanel
        })
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView?.subviews.first as? NSImageView)
        await coordinator.handleFocusUpdate(snapshot(x: 100))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
        let token = try XCTUnwrap(coordinator.activeDisplayedToken)
        XCTAssertEqual(token.text, " tomorrow")
        let rechecks = editor.rechecks
        let engine = PlaceholderMaskEngine()
        for moved in [snapshot(x: 128), snapshot(x: 160, centerFromBottom: 40), snapshot(x: 100)] {
            let image = try XCTUnwrap(view.image)
            let attempts = panel.renderAttempts, replacements = panel.imageReplacements
            XCTAssertFalse(coordinator.isBusy)
            XCTAssertTrue(coordinator.moveVisibleDraftCaret(to: moved))
            XCTAssertFalse(coordinator.isBusy)
            XCTAssertEqual(coordinator.activeSnapshot, moved)
            XCTAssertEqual(coordinator.activeGhostText, " tomorrow")
            XCTAssertEqual(coordinator.activeDisplayedToken, token)
            XCTAssertEqual(coordinator.currentDisplayedTokens, [token])
            XCTAssertEqual(coordinator.keyAction(for: .tab(modifiers: [])),
                           .consumeAndAcceptSuggestion(index: 0, text: " tomorrow"))
            XCTAssertTrue(coordinator.latestComposerPatch === patch)
            XCTAssertTrue(panel.isPresented)
            XCTAssertTrue(window.contentView?.subviews.first === view)
            XCTAssertTrue(view.image === image)
            XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
            XCTAssertTrue(panel.isPresented)
            XCTAssertTrue(window.contentView?.subviews.first === view)
            XCTAssertFalse(view.image === image)
            XCTAssertEqual(panel.renderAttempts, attempts + 1)
            XCTAssertEqual(panel.imageReplacements, replacements + 1)
            let plan = try engine.buildRenderPlan(snapshot: moved, app: .messages,
                profile: overlayProfile(for: .messages), displays: [display], composerPatchImage: patch)
            let expected = try engine.renderOverlayImageDetailed(plan: plan, ghostText: " tomorrow",
                                                                 composerPatchImage: patch)
            let bitmap = try XCTUnwrap(view.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(window.frame, plan.overlayFrameAppKit.integral)
            XCTAssertTrue(CFEqual(try XCTUnwrap(bitmap.dataProvider?.data),
                                  try XCTUnwrap(expected.image.dataProvider?.data)))
            let rendered = try XCTUnwrap(view.image)
            for rejected in [moved, snapshot(x: 180, draft: "mayb"), snapshot(x: 180, focusToken: UUID())] {
                XCTAssertFalse(coordinator.moveVisibleDraftCaret(to: rejected))
                XCTAssertEqual(coordinator.activeSnapshot, moved)
                XCTAssertEqual(coordinator.activeDisplayedToken, token)
                XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
                XCTAssertTrue(view.image === rendered)
                XCTAssertEqual(panel.renderAttempts, attempts + 1)
                XCTAssertEqual(panel.imageReplacements, replacements + 1)
            }
        }
        XCTAssertEqual(editor.captures, 1)
        XCTAssertEqual(editor.rechecks, rechecks)
        XCTAssertEqual(editor.requests, 1)
        XCTAssertEqual(editor.insertions, 0)
    }

    @MainActor func testPreviewLimitAndDisplayChangesRefreshPixelsAndTokens() async throws {
        for app in [SupportedChatApp.discord, .messages] {
            // Fictional coordinates and generated pixels only; never inspect displays or AX.
            let application = NSApplication.shared
            let display = DisplayDescriptor(id: 1,
                appKitFrame: CGRect(x: 1_000_000, y: 0, width: 2_000, height: 1_100),
                scaleFactor: 2, isPrimary: true)
            let context = try XCTUnwrap(CGContext(data: nil, width: 1_280, height: 112,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(srgbRed: 34 / 255, green: 35 / 255, blue: 39 / 255, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
            let patch = try XCTUnwrap(context.makeImage())
            let now = Date(timeIntervalSince1970: 1_800_000_000)
            let editor = Editor(patch: patch, now: now)
            var config = AutospeakConfig(personaStyle: .custom, debounceSeconds: 0,
                                         minimumRequestIntervalSeconds: 0)
            config.usesLocalModel = false
            config.temporaryLocalReplies = false
            config.conversation.automaticSuggestions = true
            config.conversation.instantSuggestions = true
            config.conversation.prepareRecentReplies = false
            let coordinator = AutospeakCoordinator(config: config, backend: editor, capturer: editor,
                                                   inserter: editor, clock: { now })
            defer { coordinator.clearMemory() }
            let box = CGRect(x: display.appKitFrame.minX + 200, y: 794, width: 640, height: 56)
            let snapshot = FocusedComposerSnapshot(focusToken: UUID(),
                bundleIdentifier: app == .discord ? "com.hnc.Discord" : "com.apple.MobileSMS",
                appName: app.displayName, windowTitle: "Limit fixture",
                browserURL: app == .discord ? "https://discord.com/channels/@me/123" : nil, windowID: 21,
                windowFrameAX: CGRect(x: display.appKitFrame.minX + 100, y: 100, width: 1_200, height: 900),
                inputFrameAX: box,
                caretFrameAX: CGRect(x: box.minX + 5, y: box.midY - 11, width: 0, height: 22),
                axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false,
                isEmpty: true, draft: nil, placeholderValue: "Message", processID: 42)
            let existingWindows = Set(application.windows.map { ObjectIdentifier($0) })
            let panel = GhostTextOverlayPanel()
            var window: NSWindow?
            defer { panel.hide(); window?.close() }
            var previousImage: NSImage?
            for limit in [140, 5, 140] {
                coordinator.config.maxGhostTextCharacters = limit
                await coordinator.handleFocusUpdate(snapshot)
                await coordinator.pollCaptureIfNeeded()
                XCTAssertEqual(coordinator.activeGhostText, "maybe tomorrow")
                XCTAssertTrue(coordinator.latestComposerPatch === patch)
                let token = try XCTUnwrap(coordinator.activeDisplayedToken)
                let attempts = panel.renderAttempts
                let replacements = panel.imageReplacements
                let result = GhostRenderResult.rendered(wasTruncated: limit == 5)
                XCTAssertEqual(panel.show(coordinator, displays: [display]), result)
                XCTAssertEqual(panel.renderAttempts, attempts + 1)
                XCTAssertEqual(panel.imageReplacements, replacements + 1)
                window = try XCTUnwrap(application.windows.first {
                    !existingWindows.contains(ObjectIdentifier($0)) && $0 is NSPanel
                })
                let view = try XCTUnwrap(window?.contentView?.subviews.first as? NSImageView)
                let image = try XCTUnwrap(view.image)
                if let previousImage { XCTAssertFalse(image === previousImage) }
                let engine = PlaceholderMaskEngine()
                let plan = try engine.buildRenderPlan(snapshot: snapshot, app: app,
                    profile: overlayProfile(for: app), displays: [display], composerPatchImage: patch)
                let input = try engine.prepareOverlay(plan: plan, composerPatchImage: patch)
                let expected = try engine.renderOverlayImageDetailed(input, ghostText: "maybe tomorrow",
                                                                     maxCharacters: limit)
                let bitmap = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
                XCTAssertTrue(CFEqual(try XCTUnwrap(bitmap.dataProvider?.data),
                                      try XCTUnwrap(expected.image.dataProvider?.data)))
                for _ in 0..<3 {
                    XCTAssertEqual(panel.show(coordinator, displays: [display]), result)
                    XCTAssertTrue(view.image === image)
                    XCTAssertEqual(panel.renderAttempts, attempts + 1)
                    XCTAssertEqual(panel.imageReplacements, replacements + 1)
                    XCTAssertEqual(coordinator.activeGhostText, "maybe tomorrow")
                    XCTAssertEqual(coordinator.activeDisplayedToken, token)
                }
                previousImage = image
            }
            XCTAssertEqual(editor.insertions, 0)
            try await checkDisplayChange(coordinator, editor: editor, panel: panel, window: XCTUnwrap(window),
                                         display: display, snapshot: snapshot)
        }
    }

    @MainActor private func checkDisplayChange(_ coordinator: AutospeakCoordinator, editor: Editor,
                                               panel: GhostTextOverlayPanel, window: NSWindow,
                                               display: DisplayDescriptor, snapshot: FocusedComposerSnapshot) async throws {
        let old = try XCTUnwrap(coordinator.activeDisplayedToken)
        let original = window.frame
        let captures = editor.captures, requests = editor.requests
        let screen = NotificationCenter()
        var layout = display
        let watch = AccessibilityTracker.DesktopWatch(system: screen, workspace: NotificationCenter(),
            displays: { [layout] }, changed: {
                panel.hide()
                coordinator.interruptVisibleEditor()
            })
        watch.start()
        defer { watch.stop() }
        var frame = display.appKitFrame
        frame.size.height += 100
        layout = DisplayDescriptor(id: display.id, appKitFrame: frame, scaleFactor: 1, isPrimary: true)
        screen.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertFalse(panel.isPresented)
        XCTAssertNil(coordinator.activeDisplayedToken)
        XCTAssertNil(coordinator.latestComposerPatch)

        await coordinator.handleFocusUpdate(snapshot)
        XCTAssertNil(coordinator.activeDisplayedToken)
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(editor.captures, captures + 1)
        XCTAssertEqual(editor.requests, requests)
        let current = try XCTUnwrap(coordinator.activeDisplayedToken)
        XCTAssertNotEqual(old, current)
        XCTAssertEqual(current.text, old.text)
        XCTAssertEqual(panel.show(coordinator, displays: [layout]), .rendered(wasTruncated: false))
        XCTAssertEqual(window.frame, original.offsetBy(dx: 0, dy: 100))
        let view = try XCTUnwrap(window.contentView?.subviews.first as? NSImageView)
        let bitmap = try XCTUnwrap(view.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(bitmap.width, Int(snapshot.inputFrameAX.width))
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertEqual(editor.insertions, 0)
        XCTAssertEqual(coordinator.activeDisplayedToken, current)
    }

    @MainActor private func checkChanges(app: SupportedChatApp, scale: CGFloat,
                                         initialHeight: CGFloat, initialCaretHeight: CGFloat,
                                         changedHeight: CGFloat, changedCaretHeight: CGFloat,
                                         finalLineCenterFromBottom: CGFloat) async throws {
        // Fictional coordinates and generated pixels only; never inspect displays or AX.
        let application = NSApplication.shared
        let display = DisplayDescriptor(id: 1,
            appKitFrame: CGRect(x: 1_000_000, y: 0, width: 2_000, height: 1_100),
            scaleFactor: scale, isPrimary: true)
        let width: CGFloat = 640
        let context = try XCTUnwrap(CGContext(data: nil, width: Int(width * scale),
            height: Int(initialHeight * scale), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 34 / 255, green: 35 / 255, blue: 39 / 255, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        let patch = try XCTUnwrap(context.makeImage())
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let editor = Editor(patch: patch, now: now)
        var config = AutospeakConfig(personaStyle: .custom, debounceSeconds: 0,
                                     minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = false
        config.temporaryLocalReplies = false
        config.conversation.automaticSuggestions = true
        config.conversation.instantSuggestions = true
        config.conversation.continueWhileTyping = true
        config.conversation.prepareRecentReplies = false
        let coordinator = AutospeakCoordinator(config: config, backend: editor, capturer: editor,
                                               inserter: editor, clock: { now })
        defer { coordinator.clearMemory() }
        let focus = UUID()
        func snapshot(height: CGFloat, caretHeight: CGFloat, centerFromBottom: CGFloat,
                      draft: String?) -> FocusedComposerSnapshot {
            let offset: CGFloat = app == .instagram && initialHeight == 28.5 ? 0.5 : 0
            let box = CGRect(x: display.appKitFrame.minX + 200 + offset, y: 850 - height - offset,
                             width: width, height: height)
            return .init(focusToken: focus,
                bundleIdentifier: app == .discord ? "com.hnc.Discord" :
                    (app == .messages ? "com.apple.MobileSMS" : "com.google.Chrome"),
                appName: app.displayName, windowTitle: "Geometry fixture",
                browserURL: app == .instagram ? "https://www.instagram.com/direct/t/123/" : nil, windowID: 21,
                windowFrameAX: CGRect(x: display.appKitFrame.minX + 100, y: 100, width: 1_200, height: 900),
                inputFrameAX: box,
                caretFrameAX: CGRect(x: box.minX + (draft == nil ? 5 : 100),
                    y: box.maxY - centerFromBottom - caretHeight / 2, width: 0, height: caretHeight),
                axRole: app == .messages ? "AXTextField" : "AXTextArea", isSecureField: false,
                isEmpty: draft == nil, draft: draft, placeholderValue: app == .instagram ? "Message..." : "Message",
                processID: 42)
        }

        let existingWindows = Set(application.windows.map { ObjectIdentifier($0) })
        let panel = GhostTextOverlayPanel()
        defer { panel.hide() }
        let empty = snapshot(height: initialHeight, caretHeight: initialCaretHeight,
                             centerFromBottom: initialHeight / 2, draft: nil)
        await coordinator.handleFocusUpdate(empty)
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(coordinator.activeGhostText, "maybe tomorrow")
        XCTAssertTrue(coordinator.latestComposerPatch === patch)
        XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
        let window = try XCTUnwrap(application.windows.first {
            !existingWindows.contains(ObjectIdentifier($0)) && $0 is NSPanel
        })
        defer { window.close() }
        let view = try XCTUnwrap(window.contentView?.subviews.first as? NSImageView)
        let engine = PlaceholderMaskEngine()
        let states = [
            snapshot(height: initialHeight, caretHeight: initialCaretHeight,
                     centerFromBottom: initialHeight / 2, draft: "maybe"),
            snapshot(height: changedHeight, caretHeight: changedCaretHeight,
                     centerFromBottom: finalLineCenterFromBottom, draft: "maybe"),
            snapshot(height: initialHeight, caretHeight: initialCaretHeight,
                     centerFromBottom: initialHeight / 2, draft: "maybe")
        ]
        for state in states {
            let previousImage = try XCTUnwrap(view.image)
            let attempts = panel.renderAttempts
            let replacements = panel.imageReplacements
            await coordinator.handleFocusUpdate(state)
            await coordinator.pollCaptureIfNeeded()
            XCTAssertEqual(coordinator.activeGhostText, " tomorrow")
            XCTAssertEqual(coordinator.activeSnapshot?.draft, "maybe")
            XCTAssertTrue(coordinator.latestComposerPatch === patch)
            XCTAssertTrue(panel.isPresented)
            XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
            XCTAssertEqual(panel.renderAttempts, attempts + 1)
            XCTAssertEqual(panel.imageReplacements, replacements + 1)
            XCTAssertFalse(view.image === previousImage)

            let plan = try engine.buildRenderPlan(snapshot: state, app: app,
                profile: overlayProfile(for: app), displays: [display], composerPatchImage: patch)
            let expected = try engine.renderOverlayImageDetailed(plan: plan, ghostText: " tomorrow",
                                                                 composerPatchImage: patch)
            let image = try XCTUnwrap(view.image)
            let bitmap = try XCTUnwrap(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(window.frame, plan.overlayFrameAppKit.integral)
            XCTAssertEqual(view.frame.offsetBy(dx: window.frame.minX, dy: window.frame.minY),
                           plan.overlayFrameAppKit)
            XCTAssertTrue(window.ignoresMouseEvents)
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertEqual(bitmap.width, expected.image.width)
            XCTAssertEqual(bitmap.height, expected.image.height)
            XCTAssertTrue(CFEqual(try XCTUnwrap(bitmap.dataProvider?.data),
                                  try XCTUnwrap(expected.image.dataProvider?.data)),
                          "The cached panel must match the current geometry")
            let pixels = try XCTUnwrap(bitmap.dataProvider?.data) as Data
            let caret = try XCTUnwrap(state.caretFrameAX)
            let draftBytes = Int(floor((caret.maxX - state.inputFrameAX.minX) * scale)) * 4
            XCTAssertTrue((0..<bitmap.height).allSatisfy { row in
                let start = row * bitmap.bytesPerRow
                return pixels[start..<(start + draftBytes)].allSatisfy { $0 == 0 }
            }, "The overlay must leave the draft transparent")

            let token = try XCTUnwrap(coordinator.activeDisplayedToken)
            let repairs = panel.frameRepairs
            for _ in 0..<3 {
                await coordinator.handleFocusUpdate(state)
                await coordinator.pollCaptureIfNeeded()
                XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
                XCTAssertTrue(view.image === image)
                XCTAssertEqual(panel.renderAttempts, attempts + 1)
                XCTAssertEqual(panel.imageReplacements, replacements + 1)
                XCTAssertEqual(panel.frameRepairs, repairs)
                XCTAssertEqual(coordinator.activeDisplayedToken, token)
                XCTAssertTrue(panel.isPresented)
                XCTAssertFalse(window.isKeyWindow)
            }
            // A real window move still needs exactly one repair.
            window.setFrame(window.frame.offsetBy(dx: 1, dy: -1), display: false)
            XCTAssertEqual(panel.show(coordinator, displays: [display]), .rendered(wasTruncated: false))
            XCTAssertEqual(panel.frameRepairs, repairs + 1)
            XCTAssertEqual(window.frame, plan.overlayFrameAppKit.integral)
            XCTAssertTrue(view.image === image)
        }
        XCTAssertEqual(editor.captures, 1)
        XCTAssertEqual(editor.requests, 1)
        XCTAssertEqual(editor.insertions, 0)
    }
}
