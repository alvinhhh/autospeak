import os
import XCTest
@testable import AutospeakCore

@MainActor private final class ChatFixture: SuggestionBackend, WindowContextCapturing, TextInserting {
    var requests: [SuggestionRequest] = []
    var inserts: [String] = []
    var captures: [Bool] = []
    var transcriptToReturn = "OTP: 123456"
    var shouldFailNextCapture = false
    var shouldFailNextInsert = false
    var onRequest: (() -> Void)?
    var onCapture: (() -> Void)?
    var onInsert: (() -> Void)?
    var holdCapture = false
    var captureContinuation: CheckedContinuation<Void, Never>?
    var suspended: CheckedContinuation<Void, Never>?

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        if let onRequest {
            await withCheckedContinuation { suspended = $0; onRequest() }
        }
        return .init(suggestions: [.init(text: "hi", tone: ""), .init(text: "hey", tone: "")])
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        captures.append(includePNGData)
        onCapture?()
        if holdCapture { await withCheckedContinuation { captureContinuation = $0 } }
        if shouldFailNextCapture {
            shouldFailNextCapture = false
            throw AutospeakError.captureUnavailable("Simulated capture failure")
        }
        return .init(transcript: transcriptToReturn, screenshotPNGData: Data([1]))
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        onInsert?()
        if shouldFailNextInsert {
            shouldFailNextInsert = false
            return false
        }
        inserts.append(text)
        return true
    }
}

final class ChangeDetectorAndCoordinatorTests: XCTestCase {
    @MainActor func testStableTimestampedCaptureKeepsDisplayedReply() async {
        let chat = ChatFixture()
        chat.transcriptToReturn = "Dinner tonight?\n12:34"
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        await coordinator.pollCaptureIfNeeded()
        let token = coordinator.activeDisplayedToken
        XCTAssertNotNil(token)
        chat.transcriptToReturn = "Dinner tonight?\n12:35\nTyping..."
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(coordinator.activeDisplayedToken, token)
        XCTAssertEqual(chat.requests.count, 1)
    }

    @MainActor func testSingleCharacterChangeAfterDispatchCanGenerateFreshReply() async {
        let chat = ChatFixture()
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        chat.transcriptToReturn = "Are you free at 5?"
        await coordinator.pollCaptureIfNeeded()
        chat.transcriptToReturn = "Are you free at 6?"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertNotNil(coordinator.activeDisplayedToken)
    }

    @MainActor func testFailedInsertionAfterFocusLossDoesNotExposeCopyPanel() async {
        let chat = ChatFixture()
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        var live: FocusedComposerSnapshot? = composerFixture()
        coordinator.focusRevalidator = { live }
        await coordinator.handleFocusUpdate(live)
        await coordinator.pollCaptureIfNeeded()
        chat.shouldFailNextInsert = true
        chat.onInsert = { live = nil }
        await coordinator.acceptSuggestion(at: 0)
        XCTAssertNil(coordinator.pendingManualCopyReply)
        XCTAssertFalse(coordinator.isDetailsOpen)
    }

    func testEditorReflowOnlyRelaxesReadbackForSameConversation() {
        let token = UUID()
        let initial = composerFixture(focusToken: token)
        let resized = composerFixture(focusToken: token, empty: false, inputFrameAX: CGRect(x: 200, y: 520, width: 609, height: 48))
        XCTAssertFalse(initial.matchesFocusTarget(resized))
        XCTAssertTrue(initial.matchesFocusTarget(resized, allowInputReflow: true))
        XCTAssertFalse(initial.matchesFocusTarget(composerFixture(), allowInputReflow: true))
        XCTAssertFalse(initial.matchesFocusTarget(composerFixture(focusToken: token, title: "Another Chat"), allowInputReflow: true))
    }

    @MainActor func testTabDuringCaptureIsBoundToThePreviouslyDisplayedReply() async throws {
        for changes in [false, true] {
            let chat = ChatFixture()
            let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            await coordinator.handleFocusUpdate(composerFixture())
            await coordinator.pollCaptureIfNeeded()
            let token = try XCTUnwrap(coordinator.activeDisplayedToken)
            chat.holdCapture = true
            let verification = Task { await coordinator.pollCaptureIfNeeded() }
            while chat.captureContinuation == nil { await Task.yield() }
            let accept = Task { await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token) }
            await Task.yield()
            XCTAssertTrue(chat.inserts.isEmpty)
            if changes { chat.transcriptToReturn = "A different conversation update" }
            chat.captureContinuation?.resume()
            await verification.value
            _ = await accept.value
            XCTAssertEqual(chat.inserts, changes ? [] : [token.text])
        }
    }

    func testTimingJitterRetryAndBoundedHistory() {
        var detector = ChangeDetector()
        let config = AutospeakConfig(debounceSeconds: 1, minimumRequestIntervalSeconds: 5)
        func evaluate(_ text: String, _ t: Double, key: String = "chat") -> ChangeDecision {
            detector.evaluateCapture(conversationKey: key, rawTranscript: text, now: Date(timeIntervalSince1970: t), config: config)
        }
        XCTAssertEqual(evaluate("Hello everybody!", 0), .waiting)
        guard case .trigger(let hash) = evaluate("Hallo everybody!\n12:34\nTyping...", 1) else { return XCTFail("Debounce restarted") }
        detector.markRequestFailed(now: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(evaluate("Hello everybody!", 3), .waiting)
        guard case .trigger(let retryHash) = evaluate("Hello everybody!", 6) else { return XCTFail("Retry after failure suppressed") }
        XCTAssertEqual(retryHash, hash)
        detector.markRequestDispatched(transcriptHash: retryHash, now: Date(timeIntervalSince1970: 6))
        XCTAssertEqual(evaluate("Hello everybody!", 12), .unchanged)
        XCTAssertEqual(evaluate("Are you around?", 13), .waiting)
        guard case .trigger = evaluate("Are you around?", 14) else { return XCTFail("Debounce failed") }

        for i in 0..<(ChangeDetector.maxTrackedConversations + 10) {
            detector.onConversationChanged("conv-\(i)")
            detector.markRequestDispatched(transcriptHash: "h-\(i)", now: Date(timeIntervalSince1970: Double(100 + i)))
        }
    }

    @MainActor func testConversationNumberedDetailsTruncatedPreviewAndCloseStatus() async {
        let chat = ChatFixture()
        let defaultCfg = AutospeakConfig(debounceSeconds: 0)
        XCTAssertFalse(defaultCfg.attachScreenshotForDetails)

        let coordinator = AutospeakCoordinator(config: defaultCfg, backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        await coordinator.pollCaptureIfNeeded()
        XCTAssertTrue(coordinator.isGhostVisible)
        let firstToken = try? XCTUnwrap(coordinator.activeDisplayedToken)
        XCTAssertNotNil(firstToken)

        // Pressing Tab on truncated ghost text opens Details preserving the exact full reply without replacing bundle
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: firstToken, isGhostTruncated: true)
        XCTAssertTrue(coordinator.isDetailsOpen)
        XCTAssertEqual(coordinator.previewedTruncatedSuggestion?.text, "hi")
        XCTAssertEqual(chat.requests.count, 1)

        // Pressing number key 2 with mismatched token for row 1 must NOT insert row 1!
        let row2Token = coordinator.displayedToken(forSuggestionAt: 1)
        XCTAssertEqual(row2Token?.text, "hey")
        if let wrongToken = firstToken {
            await coordinator.handleKeyEvent(.numberKey(2, modifiers: []), expectedToken: wrongToken)
            XCTAssertTrue(chat.inserts.isEmpty)
        }
        await coordinator.handleKeyEvent(.numberKey(2, modifiers: []), expectedToken: row2Token)
        XCTAssertEqual(chat.inserts, ["hey"])

        // Closing Details after loading it must NEVER leave status == .showingGhost ("Ready") with nil activeGhostText!
        await coordinator.handleKeyEvent(.keyD(modifiers: .option))
        XCTAssertTrue(coordinator.isDetailsOpen)
        await coordinator.handleKeyEvent(.keyD(modifiers: .option))
        XCTAssertFalse(coordinator.isDetailsOpen)
        XCTAssertNil(coordinator.activeGhostText)
        XCTAssertEqual(coordinator.status, .watching(.messages))

        // Failed element-bound insertion preserves the reply in Details for explicit Copy instead of dropping it!
        await coordinator.handleKeyEvent(.keyR(modifiers: .option))
        chat.shouldFailNextInsert = true
        await coordinator.handleKeyEvent(.tab(modifiers: []))
        XCTAssertEqual(coordinator.pendingManualCopyReply, "hi")
        XCTAssertTrue(coordinator.isDetailsOpen)

        // Refresh while Details is open on a NON-EMPTY composer still refreshes `.moreDetails`!
        await coordinator.handleFocusUpdate(composerFixture(empty: false))
        await coordinator.handleKeyEvent(.keyD(modifiers: .option))
        let beforeRefresh = chat.requests.count
        await coordinator.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(chat.requests.count, beforeRefresh + 1)
        XCTAssertEqual(chat.requests.last?.mode, .moreDetails)

        await coordinator.handleFocusUpdate(composerFixture(secure: true))
        XCTAssertNil(coordinator.currentBundle)
        XCTAssertNil(coordinator.activeSnapshot)
        XCTAssertFalse(coordinator.isGhostVisible)
    }

    @MainActor func testStaleReplyRevokedOnTranscriptChangeAndCaptureFailureCooldown() async {
        let chat = ChatFixture()
        let nowBox = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 100))
        let coordinator = AutospeakCoordinator(
            config: .init(debounceSeconds: 1, minimumRequestIntervalSeconds: 5),
            backend: chat, capturer: chat, inserter: chat,
            clock: { nowBox.withLock { $0 } }
        )
        await coordinator.handleFocusUpdate(composerFixture())
        chat.transcriptToReturn = "First conversation message"
        await coordinator.pollCaptureIfNeeded()
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 102) }
        await coordinator.pollCaptureIfNeeded()
        XCTAssertTrue(coordinator.isGhostVisible)
        XCTAssertNotNil(coordinator.activeDisplayedToken)

        // Transcript changes to new message still in debounce (.waiting) -> OLD ghost MUST be revoked immediately!
        chat.transcriptToReturn = "Brand new incoming message"
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 103) }
        await coordinator.pollCaptureIfNeeded()
        XCTAssertFalse(coordinator.isGhostVisible)
        XCTAssertNil(coordinator.currentBundle)

        // Capture failure sets retry cooldown so repeated ticks don't hammer ScreenCaptureKit every 1.5s
        chat.shouldFailNextCapture = true
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 110) }
        await coordinator.pollCaptureIfNeeded()
        let capturesAfterFail = chat.captures.count
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 112) }
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.captures.count, capturesAfterFail)
        nowBox.withLock { $0 = Date(timeIntervalSince1970: 116) }
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.captures.count, capturesAfterFail + 1)
    }

    @MainActor func testGeometryChangePostCaptureAndFocusFailureClearsGenerating() async {
        let chat = ChatFixture()
        let token = UUID()
        let snap1 = composerFixture(focusToken: token, title: "Chat A", inputFrameAX: CGRect(x: 200, y: 520, width: 580, height: 48))
        let resized = composerFixture(focusToken: token, title: "Chat A", inputFrameAX: CGRect(x: 200, y: 490, width: 580, height: 78))
        var liveFocus: FocusedComposerSnapshot? = snap1

        let coordinator = AutospeakCoordinator(
            config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0, attachScreenshotForDetails: true),
            backend: chat, capturer: chat, inserter: chat
        )
        coordinator.focusRevalidator = { liveFocus }
        await coordinator.handleFocusUpdate(snap1)

        chat.onCapture = { liveFocus = resized }
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 0)
        XCTAssertNil(coordinator.activeSnapshot)
        XCTAssertFalse(coordinator.isGenerating)

        chat.onCapture = nil
        liveFocus = snap1
        await coordinator.handleFocusUpdate(snap1)
        let stream = AsyncStream<Void>.makeStream()
        chat.onRequest = { stream.continuation.yield(()) }
        let pending = Task { await coordinator.pollCaptureIfNeeded() }
        for await _ in stream.stream { break }
        liveFocus = nil
        chat.suspended?.resume()
        await pending.value
        XCTAssertFalse(coordinator.isGenerating)
        XCTAssertNil(coordinator.activeSnapshot)
    }

    @MainActor func testLateResultAfterWindowSwitch() async {
        let chat = ChatFixture()
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        let stream = AsyncStream<Void>.makeStream()
        chat.onRequest = { stream.continuation.yield(()) }
        let pending = Task { await coordinator.pollCaptureIfNeeded() }
        for await _ in stream.stream { break }
        await coordinator.handleFocusUpdate(composerFixture(title: "Other chat"))
        chat.suspended?.resume()
        await pending.value
        XCTAssertNil(coordinator.currentBundle)
        XCTAssertFalse(coordinator.isGenerating)
    }

    @MainActor func testReturningToUnansweredChatRestoresGhostAndSecureFocusWipesCache() async {
        let chat = ChatFixture()
        let snapA = composerFixture(title: "Chat A")
        let snapB = composerFixture(title: "Chat B")
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0), backend: chat, capturer: chat, inserter: chat)

        await coordinator.handleFocusUpdate(snapA)
        chat.transcriptToReturn = "Still waiting on your answer"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertTrue(coordinator.isGhostVisible)
        XCTAssertEqual(chat.requests.count, 1)

        // Switch to Chat B (dismisses Chat A's live overlay), then return to Chat A with same unread transcript.
        await coordinator.handleFocusUpdate(snapB)
        XCTAssertFalse(coordinator.isGhostVisible)
        await coordinator.handleFocusUpdate(snapA)
        await coordinator.pollCaptureIfNeeded()
        // Restores immediately from in-memory cache with 0 extra backend calls instead of staying silent forever!
        XCTAssertTrue(coordinator.isGhostVisible)
        XCTAssertEqual(coordinator.activeGhostText, "hi")
        XCTAssertEqual(chat.requests.count, 1)

        // Focusing a secure/excluded field wipes the in-memory cache; returning afterward regenerates cleanly.
        await coordinator.handleFocusUpdate(composerFixture(secure: true))
        await coordinator.handleFocusUpdate(snapA)
        await coordinator.pollCaptureIfNeeded()
        XCTAssertTrue(coordinator.isGhostVisible)
        XCTAssertEqual(chat.requests.count, 2)
    }
}
