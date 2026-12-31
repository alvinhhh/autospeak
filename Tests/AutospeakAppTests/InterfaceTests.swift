import AppKit
@testable import AutospeakCore
import SwiftUI
import XCTest
@testable import AutospeakApp

private struct InterfaceFixture: WindowContextCapturing, TextInserting {
    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        .init(transcript: "", page: .init(messages: [.init("ramen for dinner?", author: .other, id: "1")]))
    }
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool { false }
}

final class InterfaceTests: XCTestCase {
    @MainActor func testSetupModelFieldPreservesDefaultsAndPerModelSpeeds() async {
        var config = AutospeakConfig()
        config.codexModel = "one"
        config.inlineSpeed = .fast
        let session = SettingsSession(config: config, page: .setup,
            access: .init(accessibility: true, recording: true), local: .missing, models: [])
        let guide = SetupGuide(config: config, session: session, purpose: .edit, skipWelcome: true,
            resolve: { tool, _ in URL(filePath: "/test/" + tool.command) })
        await guide.detectProviders()
        XCTAssertTrue(guide.cli.custom)
        var changed = config
        changed.inlineSpeed = .standard
        session.models = [.init(id: "one", name: "One", speeds: [.standard, .fast, .ultrafast]),
                          .init(id: "two", name: "Two", speeds: [.standard])]
        XCTAssertEqual(guide.applying(to: changed), changed)
        guide.selectModel("one")
        XCTAssertEqual(guide.proposal, config)
        XCTAssertEqual(guide.applying(to: changed), changed)
        guide.selectModel("")
        XCTAssertTrue(guide.canContinue)
        XCTAssertNil(guide.proposal.providerModel)
        XCTAssertEqual(guide.proposal.inlineSpeed, .standard)
        guide.selectModel("two")
        XCTAssertEqual(guide.proposal.providerModel, "two")
        XCTAssertEqual(guide.proposal.inlineSpeed, .standard)
        var faster = config
        faster.inlineSpeed = .ultrafast
        XCTAssertEqual(guide.applying(to: faster).inlineSpeed, .standard)
        guide.selectModel(" one ")
        XCTAssertEqual(guide.applying(to: faster).inlineSpeed, .ultrafast)
        XCTAssertEqual(guide.proposal.inlineSpeed, .fast)
        XCTAssertEqual(guide.applying(to: changed).inlineSpeed, .standard)
        guide.selectProvider(.claude)
        guide.selectModel("sonnet")
        XCTAssertEqual(guide.proposal.providerModel, "sonnet")
        guide.selectModel("")
        XCTAssertTrue(guide.canContinue)
        XCTAssertNil(guide.proposal.providerModel)
        guide.selectProvider(.ollama)
        XCTAssertFalse(guide.canContinue)
        guide.selectModel("local:3b")
        XCTAssertTrue(guide.canContinue)
        for invalid in ["", "not a name", "--version"] {
            guide.selectModel(invalid)
            XCTAssertFalse(guide.canContinue)
        }
    }

    @MainActor func testPreviewKeepsAllRemainingRowsAndTheirKeyPositions() {
        let replies = (1...8).map { ReplySuggestion(text: "Reply \($0)", tone: "") }
        let bundle = SuggestionBundle(suggestions: replies)
        for selected in replies.indices {
            let rows = DetailsPopoverPanel.replyRows(bundle, excluding: replies[selected])
            let remaining = replies.indices.filter { $0 != selected }
            XCTAssertEqual(rows.map(\.offset), remaining)
            XCTAssertEqual(rows.map(\.element), remaining.map { replies[$0] })
        }
        XCTAssertEqual(DetailsPopoverPanel.replyRows(bundle, excluding: nil).map(\.element), replies)
    }

    @MainActor func testIconBitmapAtWindowAndPackageSizes() throws {
        XCTAssertNil(AutospeakIcon.artwork(pixels: 0))
        for size in [16, 192, 1024] {
            let image = try XCTUnwrap(AutospeakIcon.artwork(pixels: size))
            XCTAssertEqual(image.width, size)
            XCTAssertEqual(image.height, size)
            let pixels = NSBitmapImageRep(cgImage: image)
            let corner = try XCTUnwrap(pixels.colorAt(x: 0, y: 0))
            XCTAssertLessThan(corner.alphaComponent, 0.1)
            let center = try XCTUnwrap(pixels.colorAt(x: size / 2, y: size / 2))
            XCTAssertGreaterThan(center.alphaComponent, 0.99)
            let tile = try XCTUnwrap(pixels.colorAt(x: size / 2, y: size / 8)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(tile.blueComponent, tile.redComponent)
        }
    }

    @MainActor func testDetailsUsesAvailableSpaceOnEitherSideOfTheChat() {
        for origin in [CGPoint.zero, CGPoint(x: -1920, y: -350)] {
            let screen = CGRect(origin: origin, size: CGSize(width: 1920, height: 1000))
            let size = CGSize(width: 448, height: 568)
            for x in [0, 600, 900, 1300] {
                let chat = CGRect(x: origin.x + CGFloat(x), y: origin.y + 80, width: 850, height: 640)
                let panel = DetailsPopoverPanel.placement(beside: chat, visible: screen, size: size)
                XCTAssertTrue(screen.contains(panel))
                XCTAssertFalse(panel.intersects(chat))
                XCTAssertEqual(panel.maxY, chat.maxY)
            }
            XCTAssertTrue(screen.contains(DetailsPopoverPanel.placement(beside: screen, visible: screen, size: size)))
        }
    }

    func testProviderEditsAreStagedAndSpeedsStayWithTheirOriginalCodexModel() {
        var cfg = AutospeakConfig()
        cfg.codexModel = "one"
        cfg.inlineSpeed = .fast
        cfg.temporaryLocalReplies = true
        var draft = CLISelection(cfg, models: [])
        draft.changeModel("two", config: cfg)
        XCTAssertEqual(draft.speed, .standard)
        draft.changeModel("one", config: cfg)
        XCTAssertEqual(draft.speed, .fast)
        draft.provider = .ollama
        draft.custom = false
        draft.model = ""
        XCTAssertFalse(draft.valid)
        draft.changeModel("model:3b", config: cfg)
        draft.path = "/usr/bin/true"
        XCTAssertTrue(draft.valid)
        XCTAssertEqual(cfg.provider, .codex)
        XCTAssertNil(cfg.codexExecutablePath)
        let result = draft.applying(to: cfg)
        XCTAssertEqual(result.provider, .ollama)
        XCTAssertEqual(result.providerModel, "model:3b")
        XCTAssertEqual(result.providerExecutable, "/usr/bin/true")
        XCTAssertTrue(result.temporaryLocalReplies)
        XCTAssertFalse(result.conversation.prepareRecentReplies)
        XCTAssertEqual(result.codexModel, "one")
        XCTAssertEqual(result.inlineSpeed, .fast)
    }

    func testNormalizedModelEditsKeepTheStagedSpeedAndRejectUnsupportedTiers() {
        var cfg = AutospeakConfig()
        cfg.codexModel = "one"
        cfg.inlineSpeed = .fast
        let catalog = [CodexModel(id: "one", name: "One", speeds: [.standard]),
                       CodexModel(id: "two", name: "Two", speeds: [.standard, .fast, .ultrafast])]
        var selection = CLISelection(cfg, models: catalog)
        selection.path = "/test/tool"
        XCTAssertFalse(selection.canApply(in: catalog, for: cfg))
        selection.speed = .standard
        selection.changeModel("  one \n", config: cfg)
        XCTAssertTrue(selection.canApply(in: catalog, for: cfg))
        XCTAssertEqual(selection.applying(to: cfg).inlineSpeed, .standard)
        XCTAssertEqual(cfg.inlineSpeed, .fast)
        selection.changeModel("two", config: cfg)
        selection.speed = .ultrafast
        XCTAssertTrue(selection.canApply(in: catalog, for: cfg))
        XCTAssertFalse(selection.canApply(in: [], for: cfg))
        selection.provider = .claude
        XCTAssertTrue(selection.canApply(in: [], for: cfg))
    }

    func testCodexSpeedFollowsInlineRoutingAndPreservesInactivePreferences() {
        var config = AutospeakConfig()
        config.codexModel = "one"
        config.inlineSpeed = .fast
        let catalog = [CodexModel(id: "one", name: "One", speeds: [.standard])]
        var selection = CLISelection(config, models: catalog)
        XCTAssertEqual(selection.speedLabel(for: config), "Codex reply speed")
        var manualLocal = config
        manualLocal.refreshesOnDevice = true
        XCTAssertEqual(selection.speedLabel(for: manualLocal), "Codex reply speed")
        XCTAssertFalse(selection.canApply(in: catalog, for: manualLocal))
        manualLocal.conversation.automaticSuggestions = false
        XCTAssertNil(selection.speedLabel(for: manualLocal))
        XCTAssertTrue(selection.canApply(in: catalog, for: manualLocal))
        XCTAssertEqual(selection.applying(to: manualLocal).inlineSpeed, .fast)
        config.conversation.automaticSuggestions = false
        XCTAssertEqual(selection.speedLabel(for: config), "Refresh speed (⌥R)")
        config.conversation.automaticSuggestions = true
        config.usesLocalModel = true
        XCTAssertNil(selection.speedLabel(for: config))
        selection.path = "/test/tool"
        XCTAssertTrue(selection.canApply(in: catalog, for: config))
        selection.speed = .ultrafast
        config = selection.applying(to: config)
        XCTAssertEqual(config.codexExecutablePath, "/test/tool")
        XCTAssertEqual(config.inlineSpeed, .fast)
        selection = CLISelection(config, models: catalog)
        selection.changeModel("--invalid", config: config)
        XCTAssertFalse(selection.canApply(in: catalog, for: config))
        selection.changeModel("one", config: config)
        config.refreshWithCodex = true
        XCTAssertEqual(selection.speedLabel(for: config), "Refresh speed (⌥R)")
        XCTAssertFalse(selection.canApply(in: catalog, for: config))
        selection.speed = .standard
        XCTAssertTrue(selection.canApply(in: catalog, for: config))
        XCTAssertEqual(selection.applying(to: config).inlineSpeed, .standard)
        selection.provider = .claude
        XCTAssertNil(selection.speedLabel(for: config))
    }

    @MainActor func testSetupAndPrivacyValues() {
        for ax in [true, false] {
            for recording in [true, false] {
                let access = SystemAccess(accessibility: ax, recording: recording)
                XCTAssertEqual(access.ready, ax && recording)
                var requests = 0
                let session = SettingsSession(config: .init(), page: .setup, access: access, local: .missing,
                                              models: [], requestAccessibility: { requests += 1 })
                session.selection.model = "unfinished"
                for page in SettingsPage.allCases { session.page = page }
                XCTAssertEqual(requests, 0)
                XCTAssertEqual(session.selection.model, "unfinished")
                XCTAssertNil(session.downloadTask)
                XCTAssertNil(session.loginTask)
            }
        }
        XCTAssertEqual(PrivacySettings.commaList("one, , two , three, "), ["one", "two", "three"])
    }

    /// Render actual AppKit windows entirely outside all screens. The fixture
    /// has no tracker, clipboard access, real input, model runner or login check.
    @MainActor func testNativeWindows() async throws {
        guard let path = ProcessInfo.processInfo.environment["AUTOSPEAK_INTERFACE_PREVIEWS"] else { return }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let farEdge = (NSScreen.screens.map(\.frame.maxX).max() ?? 0) + 3_000
        func render(_ window: NSWindow, _ name: String, appearance: NSAppearance.Name = .aqua) async throws {
            if window.isVisible { window.orderOut(nil) }
            window.appearance = NSAppearance(named: appearance)
            window.setFrameOrigin(CGPoint(x: farEdge, y: 0))
            guard !NSScreen.screens.contains(where: { $0.frame.intersects(window.frame) }) else {
                XCTFail("Could not place \(name) offscreen")
                throw CocoaError(.featureUnsupported)
            }
            window.orderFrontRegardless()
            defer { window.orderOut(nil) }
            let view = try XCTUnwrap(window.contentView)
            try await Task.sleep(for: .milliseconds(215))
            window.displayIfNeeded()
            view.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.isKeyWindow)
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width),
                pixelsHigh: Int(view.bounds.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            view.cacheDisplay(in: view.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 5000, name)
            try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)

        }

        let initial = AutospeakConfig(isEnabled: false)
        let permissions = SettingsSession(config: initial, page: .setup,
            access: .init(accessibility: false, recording: false), local: .missing, models: [])
        let guide = SetupGuide(config: initial, session: permissions, purpose: .firstRun,
            appURL: URL(filePath: "/Applications/Autospeak.app"),
            resolve: { provider, _ in [.codex, .claude].contains(provider) ? URL(filePath: "/fixture/" + provider.command) : nil },
            openURL: { _ in false }, relaunch: { _ in XCTFail("Unexpected relaunch"); return false },
            resetPermission: { _ in XCTFail("Unexpected permission reset"); return false })
        let assistant = SetupWindow.make(guide)
        defer { assistant.close() }
        try await render(assistant, "setup-welcome")
        guide.example.accept()
        try await render(assistant, "setup-practice", appearance: .darkAqua)
        guide.advance()
        try await render(assistant, "setup-screen")
        guide.advance()
        guide.recheck()
        try await render(assistant, "setup-recovery", appearance: .darkAqua)
        assistant.setContentSize(SetupWindow.minimum)
        try await render(assistant, "setup-recovery-small")
        assistant.setContentSize(SetupWindow.size)
        guide.updateAccess(.init(accessibility: false, recording: true))
        try await render(assistant, "setup-accessibility", appearance: .darkAqua)
        let display = CGRect(x: farEdge, y: 0, width: 1440, height: 900)
        let settings = CGRect(x: farEdge + 400, y: 45, width: 740, height: 750)
        let layout = try XCTUnwrap(PermissionPlacement(settings: settings, visible: display))
        let tile = PermissionDragGuide.panel(interactive: true)
        tile.setFrame(layout.tile, display: false)
        tile.host(DragTile(app: try XCTUnwrap(guide.appURL), dragging: { _ in }, close: {}), minimum: .zero)
        try await render(tile, "setup-drag-tile", appearance: .darkAqua)
        tile.close()
        let arrow = PermissionDragGuide.panel(interactive: false)
        arrow.setFrame(layout.arrow, display: false)
        arrow.host(DragArrow(curve: layout.curve, large: true), minimum: .zero)
        try await render(arrow, "setup-drag-arrow", appearance: .darkAqua)
        arrow.close()
        guide.updateAccess(.init(accessibility: true, recording: true))
        try await render(assistant, "setup-model")
        permissions.downloadProgress = .downloading(64)
        permissions.downloadTask = Task { }
        try await render(assistant, "setup-download", appearance: .darkAqua)
        permissions.downloadProgress = nil
        permissions.downloadTask = nil
        permissions.downloadIssue = "Download failed. Check your connection and try again."
        try await render(assistant, "setup-retry")
        permissions.downloadIssue = nil
        guide.local = false
        try await render(assistant, "setup-cli", appearance: .darkAqua)
        permissions.models = [.init(id: "one", name: "One", speeds: [.standard])]
        assistant.setContentSize(SetupWindow.minimum)
        try await render(assistant, "setup-cli-small")
        guide.selectProvider(.claude)
        guide.selectModel("sonnet")
        try await render(assistant, "setup-claude-small", appearance: .darkAqua)
        assistant.setContentSize(SetupWindow.size)
        guide.selectProvider(.llm)
        try await render(assistant, "setup-missing")
        guide.local = true
        permissions.local = .ready
        guide.advance()
        XCTAssertEqual(guide.stage, .apps)
        try await render(assistant, "setup-apps")
        assistant.setContentSize(SetupWindow.minimum)
        guide.automatic = false
        try await render(assistant, "setup-compact", appearance: .darkAqua)
        XCTAssertEqual(assistant.contentMinSize, SetupWindow.minimum)
        XCTAssertEqual(guide.original, initial)
        XCTAssertNil(permissions.loginTask)
        XCTAssertNil(permissions.downloadTask)
        let tip = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 278, height: 162),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        tip.isReleasedWhenClosed = false
        tip.host(FirstRunTip(automatic: true, close: {}, settings: {})
            .frame(maxWidth: .infinity, maxHeight: .infinity).background(Color(nsColor: .windowBackgroundColor)), minimum: .zero)
        try await render(tip, "setup-complete")
        tip.close()
        let fixture = InterfaceFixture()
        var config = AutospeakConfig()
        config.temporaryLocalReplies = true
        config.conversation.continueWhileTyping = true
        config.inlineSpeed = .fast
        let c = AutospeakCoordinator(config: config, backend: MockSuggestionBackend(), capturer: fixture, inserter: fixture)
        let state = SettingsSession(config: config, page: .suggestions, access: .init(accessibility: true, recording: true),
                                    local: .ready, models: [])
        let window = SettingsWindow.make(c, session: state, restoreFrame: false)
        defer { window.close() }
        for dark in [false, true] {
            window.setContentSize(dark ? SettingsView.minimum : SettingsView.size)
            for page in SettingsPage.allCases {
                state.page = page
                try await render(window, "\(page)" + (dark ? "-small" : ""), appearance: dark ? .darkAqua : .aqua)
                XCTAssertEqual(c.config, config)
                XCTAssertEqual(c.requestCount + c.localModelRequestCount, 0)
            }
        }
        state.page = .privacy
        var aliases = config
        aliases.conversation.discordDisplayNames = ["Parker, Robin", "Sky 🌙", "The Stargazer at the Far End of the Blue Observatory on the Hill"]
        aliases.conversation.discordServerNames = ["123456789012345678": ["Cedar"]]
        c.config = aliases
        try await render(window, "discord-nicknames-small", appearance: .darkAqua)
        window.setContentSize(SettingsView.size)
        try await render(window, "discord-nicknames")
        XCTAssertEqual(c.config, aliases)
        c.config = config
        state.page = .models
        for provider in ReplyProvider.allCases where provider != .codex {
            var selected = config
            selected.provider = provider
            state.selection = CLISelection(selected, models: [])
            try await render(window, provider.rawValue)
            XCTAssertEqual(c.config, config)
        }
        state.local = .missing
        state.page = .setup
        state.access = SystemAccess(accessibility: false, recording: false)
        c.config = AutospeakConfig(isEnabled: false)
        try await render(window, "first-run")
        state.page = .models
        state.selection = CLISelection(c.config, models: [])
        try await render(window, "install")
        window.setContentSize(SettingsView.minimum)
        state.downloadProgress = .downloading(37)
        state.downloadTask = Task { }
        try await render(window, "models-download", appearance: .darkAqua)
        state.downloadProgress = nil
        state.downloadTask = nil
        state.downloadIssue = "Download failed. Check your connection and try again."
        c.config.refreshesOnDevice = true
        try await render(window, "models-download-retry")
        state.downloadIssue = nil
        state.local = .ready
        c.config = config
        c.config.refreshesOnDevice = true
        try await render(window, "models-local-refresh", appearance: .darkAqua)
        XCTAssertTrue(c.config.refreshesOnDevice)
        XCTAssertFalse(c.config.usesLocalModel)
        window.setContentSize(SettingsView.size)
        c.config = config
        c.config.usesLocalModel = true
        state.access = .init(accessibility: true, recording: true)
        state.selection = CLISelection(c.config, models: [])
        try await render(window, "local-details-only")
        c.config.refreshWithCodex = true
        try await render(window, "local-remote-refresh")
        c.config.refreshWithCodex = false
        c.config.provider = .claude
        state.selection = CLISelection(c.config, models: [])
        try await render(window, "local-and-claude")
        c.config.personaStyle = .custom
        c.config.customStylePrompt = "Short replies without punctuation"
        state.page = .suggestions
        try await render(window, "custom")
        c.config = config
        let field = FocusedComposerSnapshot(bundleIdentifier: "com.hnc.Discord", appName: "Discord",
            windowTitle: "Friends", browserURL: "https://discord.com/channels/@me/123", windowID: 42,
            windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 650),
            inputFrameAX: CGRect(x: 100, y: 400, width: 620, height: 40),
            caretFrameAX: CGRect(x: 150, y: 410, width: 1, height: 17),
            axRole: "AXTextArea", isSecureField: false, isEmpty: true, placeholderValue: "Message #general", processID: 42)
        // Install a harmless file while the Models screen is open. Only
        // discovery runs here, never the file or a sign-in command.
        let toolDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: toolDirectory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: toolDirectory) }
        let executable = toolDirectory.appendingPathComponent("claude")
        var missing = AutospeakConfig(debounceSeconds: 0)
        missing.provider = .claude
        missing.providerExecutable = executable.path
        missing.conversation.instantSuggestions = false
        let unavailable = MockSuggestionBackend { _ in throw CLIError.unavailable(.claude) }
        let offline = AutospeakCoordinator(config: missing, backend: unavailable, capturer: fixture, inserter: fixture)
        await offline.handleFocusUpdate(field)
        await offline.pollCaptureIfNeeded()
        XCTAssertNotNil(offline.lastErrorMessage)
        let repairState = SettingsSession(config: missing, page: .models, access: state.access, local: .unsupported, models: [])
        let repair = SettingsWindow.make(offline, session: repairState, restoreFrame: false)
        defer { repair.close() }
        repair.setContentSize(SettingsView.minimum)
        try await render(repair, "models-missing", appearance: .darkAqua)
        let retry = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: 1, windowNumber: repair.windowNumber, context: nil, characters: "r",
            charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
        try Data().write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        repair.orderFrontRegardless()
        XCTAssertTrue(repair.performKeyEquivalent(with: retry))
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while offline.lastErrorMessage != nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(offline.lastErrorMessage)
        XCTAssertNil(repairState.loginTask)
        XCTAssertFalse(repair.isKeyWindow)
        XCTAssertEqual(offline.requestCount, 1)
        repair.orderOut(nil)
        repair.setContentSize(SettingsView.size)
        repairState.check = .unavailable
        try await render(repair, "models-sign-in")
        XCTAssertEqual(offline.config, missing)
        await c.handleFocusUpdate(field)
        await c.handleKeyEvent(.keyD(modifiers: .option))
        XCTAssertTrue(c.isDetailsOpen)
        XCTAssertEqual(c.currentBundle?.suggestions.count, 5)
        XCTAssertEqual(c.requestCount, 1)
        let details = DetailsPopoverPanel(c)
        try await render(details.panel, "details")
        await c.submitSteeringPrompt("Can you decline?")
        try await render(details.panel, "follow-up", appearance: .darkAqua)
        let size = NSSize(width: 368, height: 350)
        XCTAssertEqual(details.panel.contentMinSize, size)
        XCTAssertEqual(window.contentMinSize, SettingsView.minimum)
        details.panel.setContentSize(size)
        try await render(details.panel, "details-small")
        if let first = c.displayedToken(forSuggestionAt: 0) {
            await c.handleKeyEvent(.numberKey(1, modifiers: []), expectedToken: first)
            XCTAssertNotNil(c.pendingManualCopyReply)
            try await render(details.panel, "manual-copy")
            c.clearPendingManualCopy()
            XCTAssertNil(c.lastErrorMessage)
        }
        details.panel.close()
        let long = MockSuggestionBackend { _ in
            .init(suggestions: [.init(text: "I could make it by seven if you want to try the new ramen place across from the library. Should I save us a table?", tone: "friendly"),
                                .init(text: "wait which place?", tone: "curious")], topicSummary: "The group is choosing a restaurant.",
                  terms: [.init(term: "shoyu", explanation: "A style of ramen seasoned with soy sauce.")])
        }
        let alternate = AutospeakCoordinator(config: config, backend: long, capturer: fixture, inserter: fixture)
        await alternate.handleFocusUpdate(field)
        await alternate.handleKeyEvent(.keyD(modifiers: .option))
        let other = DetailsPopoverPanel(alternate)
        try await render(other.panel, "long")
        other.panel.close()
        let draft = "I can"
        let writing = FocusedComposerSnapshot(bundleIdentifier: field.bundleIdentifier, appName: field.appName,
            windowTitle: field.windowTitle, browserURL: field.browserURL, windowID: field.windowID,
            windowFrameAX: field.windowFrameAX, inputFrameAX: field.inputFrameAX, caretFrameAX: field.caretFrameAX,
            axRole: field.axRole, isSecureField: false, isEmpty: false, draft: draft,
            placeholderValue: field.placeholderValue, processID: field.processID)
        var previewConfig = config
        previewConfig.maxGhostTextCharacters = 5
        previewConfig.usesLocalModel = false
        previewConfig.temporaryLocalReplies = false
        previewConfig.conversation.instantSuggestions = false
        let choices = MockSuggestionBackend { _ in
            .init(suggestions: [.init(text: "I can check the menu", tone: "casual"),
                                .init(text: "I cannot make it tonight, but how about tomorrow?", tone: "friendly"),
                                .init(text: "I can ask the others", tone: "casual")])
        }
        let preview = AutospeakCoordinator(config: previewConfig, backend: choices, capturer: fixture, inserter: fixture)
        await preview.handleFocusUpdate(writing)
        await preview.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(preview.currentBundle?.suggestions.count, 3)
        await preview.handleKeyEvent(.tab(modifiers: .option))
        await preview.handleKeyEvent(.tab(modifiers: []))
        XCTAssertEqual(preview.previewedTruncatedSuggestion?.text, "not make it tonight, but how about tomorrow?")
        let previewPanel = DetailsPopoverPanel(preview)
        try await render(previewPanel.panel, "preview-draft")
        previewPanel.panel.setContentSize(size)
        try await render(previewPanel.panel, "preview-draft-small", appearance: .darkAqua)
        previewPanel.panel.close()
        let failure = MockSuggestionBackend { _ in throw URLError(.notConnectedToInternet) }
        let failed = AutospeakCoordinator(config: config, backend: failure, capturer: fixture, inserter: fixture)
        await failed.handleFocusUpdate(field)
        await failed.handleKeyEvent(.keyD(modifiers: .option))
        XCTAssertEqual(failed.lastErrorMessage, "No internet connection. Reconnect and refresh.")
        let error = DetailsPopoverPanel(failed)
        try await render(error.panel, "offline")
        error.panel.close()
    }
}
