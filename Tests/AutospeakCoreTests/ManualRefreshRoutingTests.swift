import CoreGraphics
import XCTest
@testable import AutospeakCore

@MainActor private final class ManualRefreshProvider: SuggestionBackend {
    let reply: String
    var requests: [SuggestionRequest] = []
    var fails = false
    var returnsEmpty = false

    init(_ reply: String) { self.reply = reply }

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        if fails { throw AutospeakError.invalidModelResponse("Local refresh failed") }
        if returnsEmpty { return .init(suggestions: []) }
        let text = request.draftPrefix.map { $0 + " " + reply } ?? reply
        return .init(suggestions: [.init(text: text, tone: "")])
    }
}

@MainActor private final class ManualRefreshChat: WindowContextCapturing, TextInserting {
    let cli = ManualRefreshProvider("cli reply")
    let local = ManualRefreshProvider("local reply")
    var messages = [ChatMessage("Which album should we listen to?", author: .other, id: "1")]
    var failCapture = false
    var inserted: [String] = []
    var current = FocusedComposerSnapshot(
        focusToken: UUID(), bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Friend",
        windowID: 42, windowFrameAX: CGRect(x: 0, y: 0, width: 600, height: 400),
        inputFrameAX: CGRect(x: 90, y: 340, width: 480, height: 30),
        caretFrameAX: CGRect(x: 195, y: 345, width: 0, height: 20), axRole: "AXTextField",
        isSecureField: false, isEmpty: true, placeholderValue: "iMessage", processID: 1234
    )

    func setDraft(_ text: String) {
        let field = current
        current = .init(
            focusToken: field.focusToken, bundleIdentifier: field.bundleIdentifier, appName: field.appName,
            windowTitle: field.windowTitle, windowID: field.windowID, windowFrameAX: field.windowFrameAX,
            inputFrameAX: field.inputFrameAX, caretFrameAX: field.caretFrameAX, axRole: field.axRole,
            isSecureField: false, isEmpty: false, draft: text,
            placeholderValue: field.placeholderValue, processID: field.processID
        )
    }

    func coordinator(automatic: Bool = true, hasLocalBackend: Bool = true) -> AutospeakCoordinator {
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = false
        config.refreshesOnDevice = true
        config.temporaryLocalReplies = false
        config.conversation.automaticSuggestions = automatic
        config.conversation.instantSuggestions = false
        config.conversation.prepareRecentReplies = false
        config.conversation.continueWhileTyping = true
        let coordinator = AutospeakCoordinator(
            config: config, backend: cli, localBackend: hasLocalBackend ? local : nil,
            capturer: self, inserter: self, clock: { Date(timeIntervalSince1970: 1_000) }
        )
        coordinator.focusRevalidator = { [weak self] in self?.current }
        return coordinator
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        if failCapture { throw AutospeakError.captureUnavailable("Missing chat") }
        return .init(transcript: "", page: .init(messages: messages))
    }

    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        try await captureContext(for: snapshot, includePNGData: false)
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        inserted.append(text)
        return true
    }
}

final class ManualRefreshRoutingTests: XCTestCase {
    @MainActor func testCLIAutomaticRepliesAndLocalRefreshUseIndependentRoutes() async {
        for automatic in [true, false] {
            let chat = ManualRefreshChat()
            let coordinator = chat.coordinator(automatic: automatic)
            let automaticCount = automatic ? 1 : 0
            await coordinator.handleFocusUpdate(chat.current)
            await coordinator.pollCaptureIfNeeded()
            XCTAssertEqual(chat.cli.requests.map(\.mode), automatic ? [.ambientGhost] : [])
            XCTAssertTrue(chat.local.requests.isEmpty)
            XCTAssertEqual(coordinator.activeGhostText, automatic ? "cli reply" : nil)

            let action = await coordinator.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(action, .consumeAndRefresh)
            XCTAssertEqual(coordinator.activeGhostText, "local reply")
            XCTAssertEqual(chat.cli.requests.count, automaticCount)
            XCTAssertEqual(chat.local.requests.map(\.mode), [.ambientGhost])
            XCTAssertEqual(coordinator.requestCount, automaticCount)
            XCTAssertEqual(coordinator.localModelRequestCount, 1)
            XCTAssertFalse(coordinator.config.usesLocalModel)
            XCTAssertTrue(coordinator.config.refreshesOnDevice)
            XCTAssertEqual(coordinator.config.conversation.automaticSuggestions, automatic)

            chat.messages.append(.init("What about a live album instead?", author: .other, id: "2"))
            await coordinator.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(chat.cli.requests.count, automaticCount * 2)
            XCTAssertEqual(chat.local.requests.count, 1)
            XCTAssertEqual(coordinator.requestCount, automaticCount * 2)
            XCTAssertEqual(coordinator.localModelRequestCount, 1)
            XCTAssertEqual(coordinator.activeGhostText, automatic ? "cli reply" : nil)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testLocalDraftRefreshPreservesPrefixAndLeavesAutomaticRouteOnCLI() async {
        for automatic in [true, false] {
            let chat = ManualRefreshChat()
            chat.setDraft("I would choose")
            let coordinator = chat.coordinator(automatic: automatic)
            let automaticCount = automatic ? 1 : 0
            await coordinator.handleFocusUpdate(chat.current)
            await coordinator.pollCaptureIfNeeded()
            XCTAssertEqual(coordinator.activeGhostText, automatic ? " cli reply" : nil)
            XCTAssertEqual(chat.cli.requests.last?.draftPrefix, automatic ? "I would choose" : nil)

            await coordinator.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(coordinator.activeGhostText, " local reply")
            XCTAssertEqual(chat.local.requests.map(\.mode), [.ambientGhost])
            XCTAssertEqual(chat.local.requests.last?.draftPrefix, "I would choose")
            XCTAssertEqual(chat.cli.requests.count, automaticCount)
            XCTAssertEqual(coordinator.requestCount, automaticCount)
            XCTAssertEqual(coordinator.localModelRequestCount, 1)
            XCTAssertFalse(coordinator.isDetailsOpen)
            XCTAssertFalse(coordinator.isBusy)
            XCTAssertNil(coordinator.lastErrorMessage)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testFailedOrMissingLocalRefreshNeverFallsBackToCLI() async {
        for automatic in [true, false] {
            for hasLocalBackend in [true, false] {
                let chat = ManualRefreshChat()
                let coordinator = chat.coordinator(automatic: automatic, hasLocalBackend: hasLocalBackend)
                let automaticCount = automatic ? 1 : 0
                await coordinator.handleFocusUpdate(chat.current)
                await coordinator.pollCaptureIfNeeded()
                XCTAssertEqual(coordinator.activeGhostText, automatic ? "cli reply" : nil)
                XCTAssertEqual(chat.cli.requests.count, automaticCount)

                chat.local.fails = true
                for attempt in 1...2 {
                    await coordinator.handleKeyEvent(.keyR(modifiers: .option))
                    XCTAssertNil(coordinator.activeGhostText)
                    XCTAssertNil(coordinator.activeDisplayedToken)
                    XCTAssertNotNil(coordinator.lastErrorMessage)
                    XCTAssertFalse(coordinator.isBusy)
                    XCTAssertEqual(chat.cli.requests.map(\.mode), automatic ? [.ambientGhost] : [])
                    XCTAssertEqual(chat.local.requests.count, hasLocalBackend ? attempt : 0)
                    XCTAssertEqual(coordinator.requestCount, automaticCount)
                    XCTAssertEqual(coordinator.localModelRequestCount, hasLocalBackend ? attempt : 0)
                    XCTAssertFalse(coordinator.isDetailsOpen)

                    for _ in 0..<3 {
                        await coordinator.pollCaptureIfNeeded()
                        XCTAssertEqual(chat.cli.requests.count, automaticCount)
                        XCTAssertEqual(chat.local.requests.count, hasLocalBackend ? attempt : 0)
                        XCTAssertEqual(coordinator.requestCount, automaticCount)
                        XCTAssertEqual(coordinator.localModelRequestCount, hasLocalBackend ? attempt : 0)
                        XCTAssertNil(coordinator.activeGhostText)
                        XCTAssertFalse(coordinator.isBusy)
                    }
                }

                chat.messages.append(.init("What about a live album instead?", author: .other, id: "2"))
                await coordinator.pollCaptureIfNeeded(incomingHint: true)
                XCTAssertEqual(chat.cli.requests.count, automaticCount * 2)
                XCTAssertEqual(coordinator.requestCount, automaticCount * 2)
                XCTAssertEqual(chat.local.requests.count, hasLocalBackend ? 2 : 0)
                XCTAssertEqual(coordinator.localModelRequestCount, hasLocalBackend ? 2 : 0)
                XCTAssertEqual(coordinator.activeGhostText, automatic ? "cli reply" : nil)
                XCTAssertTrue(chat.inserted.isEmpty)
            }
        }
    }

    @MainActor func testFailedManualRefreshStaysLocalThroughRefocusAndRepair() async {
        for captureFailed in [false, true] {
            let chat = ManualRefreshChat()
            let coordinator = chat.coordinator()
            coordinator.allowsLocalPreparation = { true }
            await coordinator.handleFocusUpdate(chat.current)
            XCTAssertFalse(coordinator.shouldPrewarmLocalModel)
            chat.local.fails = true
            chat.failCapture = captureFailed
            // The first request comes from the shortcut, before an automatic read.
            await coordinator.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertNotNil(coordinator.lastErrorMessage)
            chat.failCapture = false
            if !captureFailed { await coordinator.pollCaptureIfNeeded() }
            XCTAssertTrue(chat.cli.requests.isEmpty)
            coordinator.leaveForAnotherApp()
            coordinator.localModelVerified()
            await coordinator.handleFocusUpdate(chat.current)
            await coordinator.pollCaptureIfNeeded()
            XCTAssertTrue(chat.cli.requests.isEmpty)
            XCTAssertNil(coordinator.activeGhostText)
            chat.local.fails = false
            await coordinator.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(coordinator.activeGhostText, "local reply")
            XCTAssertTrue(chat.cli.requests.isEmpty)
            XCTAssertEqual(chat.local.requests.count, captureFailed ? 1 : 2)
            chat.messages.append(.init("How about jazz?", author: .other, id: "new"))
            await coordinator.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(coordinator.activeGhostText, "cli reply")
            XCTAssertEqual(chat.cli.requests.count, 1)
        }
    }

    @MainActor func testEmptyReadAndEmptyLocalResultDoNotDispatchTheToolOnReturn() async {
        for emptyRead in [true, false] {
            let chat = ManualRefreshChat()
            let coordinator = chat.coordinator()
            let messages = chat.messages
            if emptyRead { chat.messages = [] } else { chat.local.returnsEmpty = true }
            await coordinator.handleFocusUpdate(chat.current)
            await coordinator.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertNil(coordinator.activeGhostText)
            XCTAssertEqual(chat.local.requests.count, emptyRead ? 0 : 1)
            coordinator.leaveForAnotherApp()
            chat.messages = messages
            await coordinator.handleFocusUpdate(chat.current)
            await coordinator.pollCaptureIfNeeded()
            XCTAssertTrue(chat.cli.requests.isEmpty)
            XCTAssertNil(coordinator.activeGhostText)
            chat.messages.append(.init("Have you listened to the new one?", author: .other, id: "next"))
            await coordinator.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(coordinator.activeGhostText, "cli reply")
            XCTAssertEqual(chat.cli.requests.count, 1)
        }
    }

    @MainActor func testLocalRefreshClosesTruncatedPreviewWhileExplicitDetailsStayOnCLI() async throws {
        let chat = ManualRefreshChat()
        let coordinator = chat.coordinator()
        await coordinator.handleFocusUpdate(chat.current)
        await coordinator.pollCaptureIfNeeded()
        let token = try XCTUnwrap(coordinator.activeDisplayedToken)
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token, isGhostTruncated: true)
        XCTAssertTrue(coordinator.isDetailsOpen)
        XCTAssertEqual(coordinator.previewedTruncatedSuggestion?.text, "cli reply")
        XCTAssertEqual(chat.cli.requests.count, 1)

        await coordinator.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertFalse(coordinator.isDetailsOpen)
        XCTAssertNil(coordinator.previewedTruncatedSuggestion)
        XCTAssertEqual(coordinator.activeGhostText, "local reply")
        XCTAssertEqual(chat.cli.requests.count, 1)
        XCTAssertEqual(chat.local.requests.count, 1)

        await coordinator.handleKeyEvent(.keyD(modifiers: .option))
        await coordinator.refreshDetails()
        await coordinator.submitSteeringPrompt("Make it shorter")
        XCTAssertTrue(coordinator.isDetailsOpen)
        XCTAssertEqual(chat.cli.requests.map(\.mode), [.ambientGhost, .moreDetails, .moreDetails, .steerOrAsk])
        XCTAssertEqual(chat.local.requests.count, 1)
        XCTAssertEqual(coordinator.requestCount, 4)
        XCTAssertEqual(coordinator.localModelRequestCount, 1)

        await coordinator.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertFalse(coordinator.isDetailsOpen)
        XCTAssertEqual(coordinator.activeGhostText, "local reply")
        XCTAssertEqual(chat.cli.requests.count, 4)
        XCTAssertEqual(chat.local.requests.map(\.mode), [.ambientGhost, .ambientGhost])
        XCTAssertEqual(coordinator.requestCount, 4)
        XCTAssertEqual(coordinator.localModelRequestCount, 2)
        XCTAssertFalse(coordinator.isBusy)
        XCTAssertTrue(chat.inserted.isEmpty)
    }
}
