import XCTest
import Combine
import CoreGraphics
import os
@testable import AutospeakCore

@MainActor private final class TestProvider: SuggestionBackend {
    let name: String
    private var waits = [Int: CheckedContinuation<Void, Never>]()
    var wait: CheckedContinuation<Void, Never>? { waits.values.first }
    var replies = [Int: String]()
    var onHold: ((Int) -> Void)?
    var onReturn: ((Int) -> Void)?
    var held = false
    var fails = false
    var empty = false
    var calls = 0
    var cancelled = false
    init(_ name: String) { self.name = name }
    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        calls += 1
        let call = calls
        if held {
            await withCheckedContinuation {
                waits[call] = $0
                onHold?(call)
            }
        }
        defer { onReturn?(call) }
        cancelled = Task.isCancelled
        if fails { throw URLError(.notConnectedToInternet) }
        if empty { return .init(suggestions: []) }
        let reply = replies[call] ?? name
        return .init(suggestions: [reply, "\(reply) 2"].map {
            .init(text: (request.draftPrefix ?? "") + $0, tone: "")
        })
    }
    func finish(request: Int) { waits.removeValue(forKey: request)?.resume() }
    func finish() {
        held = false
        let pending = waits
        waits.removeAll()
        for continuation in pending.values { continuation.resume() }
    }
}

@MainActor final class ActiveChat: WindowContextCapturing, TextInserting {
    fileprivate let primary = TestProvider("primary")
    fileprivate let local = TestProvider("preview")
    var messages = [ChatMessage("Which album is worth hearing?", author: .other, id: "1")]
    var inserted = [String]()
    var checkedEditors = [FocusedComposerSnapshot]()
    var checks: Int { checkedEditors.count }
    var reads = 0
    let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 300))
    var slot: CheckedContinuation<Void, Never>?
    var delay: Duration?
    var current = composerFixture()
    func editor(focused: Bool) -> FocusedComposerSnapshot {
        FocusedComposerSnapshot(focusToken: current.focusToken, bundleIdentifier: "com.apple.MobileSMS",
            appName: "Messages", windowTitle: "Friends",
            windowFrameAX: CGRect(x: 0, y: 0, width: 800, height: 600),
            inputFrameAX: CGRect(x: 200, y: 520, width: 580, height: 48),
            axRole: "AXTextArea", isSecureField: false, isEmpty: true,
            hasKeyboardFocus: focused, placeholderValue: "iMessage", processID: 42)
    }
    func typing(_ text: String) -> FocusedComposerSnapshot {
        let field = current
        return .init(focusToken: field.focusToken, bundleIdentifier: field.bundleIdentifier, appName: field.appName,
              windowTitle: field.windowTitle, windowID: field.windowID, windowFrameAX: field.windowFrameAX,
              inputFrameAX: field.inputFrameAX, caretFrameAX: CGRect(x: 220, y: 530, width: 1, height: 12),
              axRole: field.axRole, isSecureField: false, isEmpty: false, draft: text,
              placeholderValue: field.placeholderValue, processID: field.processID)
    }
    var recheck: CheckedContinuation<Void, Never>?
    var holdRecheck = false
    var onRecheckHeld: (() -> Void)?
    var heldRead: CheckedContinuation<Void, Never>?
    var holdReadAt: Int?
    enum ReadGap { case missingPage, empty, unavailable, denied, sent, page([ChatMessage]) }
    var gaps = [ReadGap]()
    var captureGaps = [ReadGap]()
    let patch = CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        reads += 1
        await holdReadIfNeeded()
        if !captureGaps.isEmpty { return try context(for: captureGaps.removeFirst()) }
        return .init(transcript: "", page: .init(messages: messages), composerBackgroundPatch: patch)
    }
    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        checkedEditors.append(snapshot)
        await holdReadIfNeeded()
        if holdRecheck {
            holdRecheck = false
            await withCheckedContinuation {
                recheck = $0
                onRecheckHeld?()
            }
        }
        if !gaps.isEmpty { return try context(for: gaps.removeFirst()) }
        return .init(transcript: "", page: .init(messages: messages))
    }
    private func holdReadIfNeeded() async {
        guard holdReadAt == reads + checks else { return }
        holdReadAt = nil
        await withCheckedContinuation { heldRead = $0 }
    }
    private func context(for gap: ReadGap) throws -> CapturedWindowContext {
        switch gap {
        case .missingPage: return .init(transcript: "", page: nil)
        case .empty: return .init(transcript: "", page: .init(messages: []))
        case .unavailable: throw AutospeakError.captureUnavailable("Transcript still loading")
        case .denied: throw AutospeakError.privacyBlocked("Permission denied")
        case .sent: return .init(transcript: "", page: .init(messages: messages + [.init("Done", author: .me, id: "sent")]))
        case .page(let rows): return .init(transcript: "", page: .init(messages: rows))
        }
    }
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        inserted.append(text)
        return true
    }
    func coordinator(enabled: Bool = true, preparation: Bool = false) -> AutospeakCoordinator {
        var cfg = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        cfg.conversation.instantSuggestions = false
        cfg.conversation.prepareRecentReplies = preparation
        cfg.conversation.continueWhileTyping = true
        cfg.temporaryLocalReplies = enabled
        let c = AutospeakCoordinator(config: cfg, backend: primary, localBackend: local, capturer: self, inserter: self,
                                     clock: { [clock] in clock.withLock { $0 } })
        c.focusRevalidator = { [weak self] in self?.current }
        c.allowsLocalPreparation = { true }
        return c
    }
    func followUp(enabled: Bool = true, preparation: Bool = false, pause: Double = 0) async -> AutospeakCoordinator {
        let c = coordinator(enabled: enabled, preparation: preparation)
        c.config.minimumRequestIntervalSeconds = 10
        c.config.debounceSeconds = pause
        c.waitForProviderSlot = { [weak self] duration in
            guard let self else { return }
            self.delay = duration
            let timeout = Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, self.slot != nil {
                    XCTFail("The provider wait did not finish")
                    self.releaseSlot(after: 0)
                }
            }
            defer { timeout.cancel() }
            await withCheckedContinuation { self.slot = $0 }
        }
        await c.handleFocusUpdate(current)
        await c.pollCaptureIfNeeded()
        if pause > 0 {
            clock.withLock { $0.addTimeInterval(pause) }
            await c.pollCaptureIfNeeded()
        }
        XCTAssertEqual(primary.calls, 1)
        XCTAssertEqual(c.activeGhostText, "primary")
        messages.append(.init("Actually do you have any jazz recommendations?", author: .other, id: "2"))
        return c
    }
    func releaseSlot(after seconds: Double = 10) {
        clock.withLock { $0.addTimeInterval(seconds) }
        slot?.resume()
        slot = nil
    }
    func start(_ c: AutospeakCoordinator, force: Bool = false) async -> Task<Void, Never> {
        primary.held = true
        await c.handleFocusUpdate(current)
        return Task {
            if force { await c.handleKeyEvent(.keyR(modifiers: .option)) }
            else { await c.pollCaptureIfNeeded() }
        }
    }
    func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(condition(), file: file, line: line)
    }
}

final class TemporaryReplyTests: XCTestCase {
    @MainActor func testCycleAndTruncatedTabVerifyIdlePageBeforeFreezingReply() async throws {
        for temporary in [false, true] {
            for cycle in [false, true] {
                for changed in [false, true] {
                    let chat = ActiveChat()
                    let c = chat.coordinator(enabled: temporary)
                    let primaryHeld = expectation(description: "Primary request held")
                    chat.primary.onHold = { _ in primaryHeld.fulfill() }
                    let visible = expectation(description: "Reply visible")
                    let observation = c.$isGhostVisible.first(where: { $0 }).sink { _ in visible.fulfill() }
                    defer { observation.cancel(); chat.primary.finish() }
                    let request = await chat.start(c)
                    try await waitForEvents([primaryHeld])
                    if !temporary {
                        chat.primary.finish()
                        await request.value
                    }
                    try await waitForEvents([visible])
                    let token = try XCTUnwrap(c.displayedToken(forSuggestionAt: cycle ? 1 : 0))
                    XCTAssertEqual(c.showingTemporaryReply, temporary)
                    XCTAssertFalse(c.isCheckingPage)
                    let checks = chat.checks
                    let reads = chat.reads
                    if changed {
                        // The composer is unchanged and no notification or poll
                        // has begun since the new incoming message arrived.
                        chat.messages.append(.init("Never mind, I already picked one.", author: .other, id: "2"))
                    }
                    let action = await c.handleKeyEvent(.tab(modifiers: cycle ? .option : []),
                                                        expectedToken: token, isGhostTruncated: true)
                    XCTAssertEqual(chat.checks, checks + 1)
                    XCTAssertEqual(chat.reads, reads)
                    if changed {
                        XCTAssertEqual(action, .passThrough)
                        XCTAssertNil(c.currentBundle)
                    } else if cycle {
                        XCTAssertEqual(action, .consumeAndCycleSuggestion(newIndex: 1, text: token.text))
                    } else {
                        XCTAssertEqual(action, .consumeAndPreviewTruncated(index: 0, text: token.text))
                    }
                    chat.primary.finish()
                    await request.value
                    XCTAssertEqual(c.activeGhostText, !changed && cycle ? token.text : nil)
                    XCTAssertEqual(c.previewedTruncatedSuggestion?.text, !changed && !cycle ? token.text : nil)
                    XCTAssertEqual(c.isDetailsOpen, !changed && !cycle)
                    XCTAssertFalse(c.showingTemporaryReply)
                    XCTAssertFalse(c.isBusy)
                    XCTAssertTrue(chat.inserted.isEmpty)
                    XCTAssertEqual(chat.primary.calls, 1)
                    if changed {
                        chat.primary.replies[2] = "nice, which one?"
                        await c.pollCaptureIfNeeded(incomingHint: true)
                        XCTAssertEqual(chat.primary.calls, 2)
                        XCTAssertEqual(c.activeGhostText, "nice, which one?")
                        XCTAssertNotEqual(c.activeDisplayedToken, token)
                    }
                }
            }
        }
    }

    @MainActor func testCycleAndTruncatedTabRecheckTemporaryReplyWhenTakingOverARead() async throws {
        enum Read: CaseIterable { case notification, provider, slot }
        enum Page: CaseIterable { case unchanged, answered, denied }
        for read in Read.allCases {
            for cycle in [false, true] {
                for page in Page.allCases {
                    let chat = ActiveChat()
                    let c = read == .slot ? await chat.followUp() : chat.coordinator()
                    let request = await chat.start(c)
                    defer { chat.primary.finish(); chat.releaseSlot() }
                    try await chat.waitFor {
                        c.showingTemporaryReply && (read == .slot ? chat.slot != nil : chat.primary.wait != nil)
                    }
                    let token = try XCTUnwrap(c.displayedToken(forSuggestionAt: cycle ? 1 : 0))
                    chat.holdRecheck = true
                    var notification: Task<Void, Never>?
                    switch read {
                    case .notification: notification = Task { await c.checkIncomingWhileGenerating() }
                    case .provider: chat.primary.finish()
                    case .slot: chat.releaseSlot()
                    }
                    try await chat.waitFor { chat.recheck != nil }
                    XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
                    switch page {
                    case .unchanged: break
                    case .answered: chat.messages.append(.init("Already sent", author: .me, id: "3"))
                    case .denied: chat.gaps = [.denied]
                    }
                    let action = await c.handleKeyEvent(.tab(modifiers: cycle ? .option : []),
                                                        expectedToken: token, isGhostTruncated: true)
                    if page != .unchanged {
                        XCTAssertEqual(action, .passThrough)
                        XCTAssertNil(c.activeDisplayedToken)
                        XCTAssertFalse(c.isDetailsOpen)
                    }
                    chat.recheck?.resume()
                    chat.primary.finish()
                    await notification?.value
                    await request.value
                    XCTAssertEqual(c.activeGhostText, page == .unchanged && cycle ? "preview 2" : nil)
                    XCTAssertEqual(c.previewedTruncatedSuggestion?.text, page == .unchanged && !cycle ? "preview" : nil)
                    XCTAssertEqual(c.isDetailsOpen, page == .unchanged && !cycle)
                    XCTAssertFalse(c.isBusy)
                    XCTAssertTrue(chat.inserted.isEmpty)
                    XCTAssertEqual(chat.primary.calls, 1)
                }
            }
        }
    }

    @MainActor func testFocusingSameEmptyComposerDuringFinalReadVerifiesFocusedPage() async throws {
        enum Page: CaseIterable { case unchanged, detached, answered, sentThenHidden, denied }
        for page in Page.allCases {
            let chat = ActiveChat()
            chat.current = chat.editor(focused: false)
            let c = chat.coordinator()
            let request = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            let epoch = c.memoryClearEpoch
            chat.holdRecheck = true
            chat.primary.finish()
            try await chat.waitFor { chat.recheck != nil }
            let checks = chat.checks
            chat.current = chat.editor(focused: true)
            XCTAssertTrue(c.canKeepPreview(whenFocusing: chat.current))
            await c.handleFocusUpdate(chat.current)
            XCTAssertTrue(c.isCapturing)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(c.memoryClearEpoch, epoch)
            switch page {
            case .unchanged: break
            case .detached: chat.gaps = [.unavailable]
            case .answered: chat.messages.append(.init("Already sent", author: .me, id: "2"))
            case .sentThenHidden: chat.gaps = [.sent]
            case .denied: chat.gaps = [.denied]
            }
            chat.recheck?.resume()
            await request.value
            XCTAssertEqual(chat.checks - checks, page == .denied ? 0 : 1)
            if page != .denied { XCTAssertEqual(chat.checkedEditors.last, chat.current) }
            XCTAssertEqual(c.activeDisplayedToken?.text, page == .unchanged || page == .detached ? "primary" : nil)
            if page == .sentThenHidden {
                await c.pollCaptureIfNeeded()
                XCTAssertNil(c.activeDisplayedToken)
            }
            XCTAssertFalse(c.isBusy)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testOnlyTheInterceptedTabCanFinishItsCheck() async throws {
        enum Event: CaseIterable { case cycle, cancelled, switched, escape }
        for event in Event.allCases {
            let chat = ActiveChat()
            let c = chat.coordinator()
            let request = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            let first = try XCTUnwrap(c.activeDisplayedToken)
            let next = try XCTUnwrap(c.displayedToken(forSuggestionAt: 1))
            chat.holdRecheck = true
            let notification = Task { await c.checkIncomingWhileGenerating() }
            try await chat.waitFor { chat.recheck != nil }
            let oldRead = try XCTUnwrap(chat.recheck)
            chat.recheck = nil
            let wrongRow = await c.handleKeyEvent(.tab(modifiers: .option), expectedToken: first)
            XCTAssertEqual(wrongRow, .passThrough)
            XCTAssertTrue(c.isGenerating)
            chat.holdRecheck = true
            let tab = Task { await c.handleKeyEvent(.tab(modifiers: .option), expectedToken: next) }
            try await chat.waitFor { chat.recheck != nil }
            chat.holdRecheck = false
            oldRead.resume()
            chat.primary.finish()
            await notification.value
            await request.value
            XCTAssertTrue(c.isCheckingPage)
            XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
            let repeated = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: first)
            XCTAssertEqual(repeated, .passThrough)
            switch event {
            case .cycle: break
            case .cancelled: tab.cancel()
            case .switched:
                chat.current = composerFixture(title: "Another chat")
                await c.handleFocusUpdate(chat.current)
                await c.pollCaptureIfNeeded()
            case .escape: await c.handleKeyEvent(.escape)
            }
            chat.recheck?.resume()
            let action = await tab.value
            if event != .cycle { XCTAssertEqual(action, .passThrough) }
            XCTAssertEqual(c.activeGhostText, event == .cycle ? "preview 2" : event == .switched ? "primary" : nil)
            XCTAssertFalse(c.isBusy)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testTabDuringSlotCheckChecksForANewPostAndStopsTheQueue() async throws {
        for changed in [false, true] {
            let chat = ActiveChat()
            let c = await chat.followUp()
            let task = Task { await c.pollCaptureIfNeeded(incomingHint: true) }
            defer { chat.releaseSlot() }
            try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
            let token = try XCTUnwrap(c.activeDisplayedToken)
            chat.holdRecheck = true
            chat.releaseSlot()
            try await chat.waitFor { chat.recheck != nil }
            let checks = chat.checks
            if changed { chat.messages.append(.init("already decided", author: .other, id: "3")) }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            XCTAssertEqual(chat.checks, checks + 1)
            chat.recheck?.resume()
            await task.value
            XCTAssertEqual(chat.inserted, changed ? [] : ["preview"])
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertFalse(c.isBusy)
        }
    }

    @MainActor func testDraftPauseAndBackspaceCancelAQueuedCompletion() async throws {
        let chat = ActiveChat()
        let c = await chat.followUp(pause: 0.5)
        chat.current = chat.typing("I like ")
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertEqual(c.nextRequestDate.timeIntervalSince(chat.clock.withLock { $0 }), 0.5)
        chat.clock.withLock { $0.addTimeInterval(0.5) }
        await c.pollCaptureIfNeeded()
        // The new incoming message changes the draft's context and restarts its pause.
        XCTAssertTrue(c.awaitingDebounce)
        chat.clock.withLock { $0.addTimeInterval(0.5) }
        let task = Task { await c.pollCaptureIfNeeded() }
        defer { chat.releaseSlot() }
        try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
        let token = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(token.text, "preview")
        chat.current = chat.typing("I like")
        await c.handleFocusUpdate(chat.current)
        chat.releaseSlot()
        await task.value
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertTrue(chat.inserted.isEmpty)
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertEqual(chat.primary.calls, 1)
    }

    @MainActor func testPermissionDeniedBeforePreviewCancelsTheSlotAndClearsHistory() async throws {
        let chat = ActiveChat()
        let c = await chat.followUp()
        chat.local.held = true
        let task = Task { await c.pollCaptureIfNeeded(incomingHint: true) }
        defer { chat.releaseSlot(); chat.local.finish() }
        try await chat.waitFor { chat.local.wait != nil && chat.slot != nil }
        chat.gaps = [.denied]
        chat.local.finish()
        try await chat.waitFor { c.activeSnapshot == nil }
        chat.releaseSlot()
        await task.value
        XCTAssertNil(c.contextSummary)
        XCTAssertEqual(chat.primary.calls, 1)
        XCTAssertFalse(c.isBusy)
    }

    @MainActor func testFocusingDuringProviderSlotCheckKeepsTheSameChat() async throws {
        enum Page: CaseIterable { case unchanged, detached, detachedChanged, changed, answered, sentThenHidden, denied, earlyWake }
        for page in Page.allCases {
            let chat = ActiveChat()
            chat.current = chat.editor(focused: false)
            let c = await chat.followUp()
            let task = Task { await c.pollCaptureIfNeeded(incomingHint: true) }
            defer { chat.releaseSlot() }
            try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
            let epoch = c.memoryClearEpoch
            XCTAssertEqual(chat.delay, .seconds(10))
            chat.holdRecheck = true
            chat.releaseSlot(after: page == .earlyWake ? 9 : 10)
            try await chat.waitFor { chat.recheck != nil }
            let oldRead = try XCTUnwrap(chat.recheck)
            chat.recheck = nil
            XCTAssertEqual(chat.checkedEditors.last, chat.current)
            chat.current = chat.editor(focused: true)
            await c.handleFocusUpdate(chat.current)
            XCTAssertNil(c.activeDisplayedToken)
            let oldRows = chat.messages
            switch page {
            case .unchanged, .earlyWake: break
            case .detached: chat.gaps = [.unavailable]
            case .changed, .detachedChanged, .answered:
                chat.gaps = page == .detachedChanged ? [.unavailable] : [.page(oldRows)]
                chat.messages.append(.init("Already decided", author: page == .answered ? .me : .other, id: "3"))
            case .sentThenHidden: chat.gaps = [.sent]
            case .denied: chat.gaps = [.page(oldRows), .denied]
            }
            chat.holdRecheck = true
            oldRead.resume()
            try await chat.waitFor { chat.recheck != nil || !c.isBusy }
            XCTAssertEqual(chat.checkedEditors.last, chat.current)
            XCTAssertTrue(c.isCheckingPage)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(chat.primary.calls, 1)
            chat.recheck?.resume()
            await task.value
            let dispatched = page == .unchanged || page == .detached
            XCTAssertEqual(c.activeDisplayedToken?.text, dispatched ? "primary" : nil)
            XCTAssertEqual(chat.primary.calls, dispatched ? 2 : 1)
            XCTAssertEqual(c.requestCount, chat.primary.calls)
            XCTAssertFalse(c.isBusy)
            if page == .denied { XCTAssertNil(c.activeSnapshot) }
            else { XCTAssertEqual(c.memoryClearEpoch, epoch) }
            if page == .sentThenHidden || page == .answered {
                await c.pollCaptureIfNeeded()
                XCTAssertNil(c.activeDisplayedToken)
                XCTAssertEqual(chat.primary.calls, 1)
            }
        }
    }

    @MainActor func testUnavailableLocalFollowUpResumesPollingWithoutRepeatingTheModel() async throws {
        for event in ["empty", "error", "missing page"] {
            let chat = ActiveChat()
            let c = await chat.followUp()
            let localCalls = chat.local.calls
            chat.local.empty = event == "empty"
            chat.local.fails = event == "error"
            let task = Task { await c.pollCaptureIfNeeded(incomingHint: true) }
            defer { chat.releaseSlot() }
            try await chat.waitFor { chat.slot != nil && chat.local.calls > localCalls }
            if event == "missing page" {
                try await chat.waitFor { c.showingTemporaryReply }
                chat.gaps = [.unavailable, .unavailable]
                await c.checkIncomingWhileGenerating()
            }
            let resumed = !c.isBusy && c.awaitingDebounce
            XCTAssertTrue(resumed, event)
            XCTAssertNil(c.activeDisplayedToken, event)
            chat.releaseSlot(after: 0)
            await task.value
            guard resumed else { continue }
            let checks = chat.checks
            chat.clock.withLock { $0.addTimeInterval(6) }
            if event == "missing page" {
                let retry = Task { await c.pollCaptureIfNeeded() }
                try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
                XCTAssertEqual(c.activeGhostText, "preview")
                await c.handleKeyEvent(.escape)
                chat.releaseSlot(after: 0)
                await retry.value
            } else {
                for _ in 0..<3 { await c.pollCaptureIfNeeded() }
                XCTAssertEqual(chat.local.calls, localCalls + 1, event)
                XCTAssertEqual(c.nextRequestDate.timeIntervalSince(chat.clock.withLock { $0 }), 4, event)
            }
            XCTAssertGreaterThan(chat.checks, checks, event)
            XCTAssertEqual(chat.primary.calls, 1, event)
            chat.messages.append(.init("Never mind", author: .other, id: "3"))
            chat.local.fails = false
            chat.local.empty = false
            let changed = Task { await c.pollCaptureIfNeeded() }
            try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
            XCTAssertEqual(chat.delay, .seconds(4))
            chat.releaseSlot(after: 4)
            await changed.value
            XCTAssertEqual(chat.primary.calls, 2, event)
            XCTAssertEqual(c.activeDisplayedToken?.text, "primary", event)
        }
    }

    @MainActor func testFollowUpShowsLocalReplyAfterPauseAndRechecksBeforeProviderStarts() async throws {
        for preparation in [false, true] {
            let chat = ActiveChat()
            let c = await chat.followUp(preparation: preparation, pause: 0.5)
            let originalLocal = c.localModelRequestCount
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertTrue(c.awaitingDebounce)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(c.nextRequestDate.timeIntervalSince(chat.clock.withLock { $0 }), 0.5)
            XCTAssertEqual(c.localModelRequestCount, originalLocal)
            chat.clock.withLock { $0.addTimeInterval(0.5) }
            let task = Task { await c.pollCaptureIfNeeded() }
            defer { chat.releaseSlot() }
            try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
            let preview = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(preview.text, "preview")
            XCTAssertEqual(chat.delay, .seconds(9.5))
            XCTAssertEqual(c.requestCount, 1)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(c.localModelRequestCount, originalLocal + 1)
            chat.holdRecheck = true
            chat.releaseSlot(after: 9.5)
            try await chat.waitFor { chat.recheck != nil }
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(chat.primary.calls, 1)
            chat.recheck?.resume()
            await task.value
            XCTAssertEqual(c.activeDisplayedToken?.text, "primary")
            XCTAssertEqual(chat.primary.calls, 2)
            XCTAssertEqual(c.requestCount, 2)
            XCTAssertFalse(c.isBusy)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: preview)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testUsingOrCancellingLocalFollowUpNeverStartsQueuedProvider() async throws {
        for event in ["Tab", "cycle", "Escape", "switch", "pause", "turn off previews"] {
            let chat = ActiveChat()
            let c = await chat.followUp(preparation: true)
            let task = Task { await c.pollCaptureIfNeeded(incomingHint: true) }
            defer { chat.releaseSlot() }
            try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
            let token = try XCTUnwrap(c.activeDisplayedToken)
            switch event {
            case "Tab": await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            case "cycle": await c.handleKeyEvent(.tab(modifiers: .option))
            case "Escape": await c.handleKeyEvent(.escape)
            case "switch": c.leaveForAnotherApp()
            case "pause": c.pause()
            default: c.config.temporaryLocalReplies = false
            }
            chat.releaseSlot()
            await task.value
            XCTAssertEqual(chat.inserted, event == "Tab" ? ["preview"] : [], event)
            XCTAssertEqual(c.activeGhostText, event == "cycle" ? "preview 2" : nil, event)
            XCTAssertEqual(chat.primary.calls, 1, event)
            XCTAssertEqual(c.requestCount, 1, event)
            XCTAssertFalse(c.isBusy, event)
        }
    }

    @MainActor func testDelayedProviderRejectsUnverifiedOrSupersededFollowUp() async throws {
        for event in ["edit", "new post", "sent", "private", "lost focus", "denied", "empty", "early wake"] {
            let chat = ActiveChat()
            let c = await chat.followUp()
            let task = Task { await c.pollCaptureIfNeeded(incomingHint: true) }
            defer { chat.releaseSlot() }
            try await chat.waitFor { chat.slot != nil && c.showingTemporaryReply }
            let token = try XCTUnwrap(c.activeDisplayedToken)
            switch event {
            case "edit": chat.messages[1] = .init("edited", author: .other, id: "2")
            case "new post": chat.messages.append(.init("different topic", author: .other, id: "3"))
            case "sent": chat.messages.append(.init("done", author: .me, id: "3"))
            case "private": chat.current = composerFixture(focusToken: chat.current.focusToken, secure: true)
            case "lost focus": chat.holdRecheck = true
            case "denied": chat.gaps = [.denied]
            case "empty": chat.messages = []
            default: break
            }
            chat.releaseSlot(after: event == "early wake" ? 9 : 10)
            if event == "lost focus" {
                try await chat.waitFor { chat.recheck != nil }
                chat.current = composerFixture(title: "Another chat")
                chat.recheck?.resume()
            }
            await task.value
            XCTAssertNil(c.activeDisplayedToken, event)
            XCTAssertFalse(c.isBusy, event)
            XCTAssertEqual(chat.primary.calls, 1, event)
            XCTAssertEqual(c.requestCount, 1, event)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            XCTAssertTrue(chat.inserted.isEmpty, event)
            if event == "private" || event == "denied" { XCTAssertNil(c.activeSnapshot, event) }
            if event == "sent" {
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(chat.primary.calls, 1)
                XCTAssertNil(c.activeDisplayedToken)
            }
        }
    }

    @MainActor func testProviderDeadlineStaysInForceWhenLocalPreviewsAreOffOrPowerIsLow() async {
        for enabled in [false, true] {
            let chat = ActiveChat()
            let c = await chat.followUp(enabled: enabled)
            let local = c.localModelRequestCount
            c.allowsLocalPreparation = { !enabled }
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertTrue(c.awaitingDebounce)
            XCTAssertNil(chat.delay)
            XCTAssertEqual(c.nextRequestDate.timeIntervalSince(chat.clock.withLock { $0 }), 10)
            XCTAssertEqual(chat.primary.calls, 1)
            chat.clock.withLock { $0.addTimeInterval(10) }
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.primary.calls, 2)
            XCTAssertEqual(c.localModelRequestCount, local)
        }
    }

    @MainActor func testFocusingTemporaryReplyChecksTheChatBeforeArmingTab() async throws {
        for changed in [false, true] {
            let chat = ActiveChat()
            chat.current = chat.editor(focused: false)
            let c = chat.coordinator()
            let pending = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(c.activeGhostText, "preview")
            chat.current = chat.editor(focused: true)
            XCTAssertTrue(c.canKeepPreview(whenFocusing: chat.current))
            chat.holdRecheck = true
            var focused = false
            let transition = Task {
                await c.handleFocusUpdate(chat.current)
                focused = true
            }
            try await chat.waitFor { focused || chat.recheck != nil }
            XCTAssertNotNil(chat.recheck)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
            if changed { chat.messages.append(.init("never mind", author: .other, id: "2")) }
            chat.holdRecheck = false
            chat.recheck?.resume()
            await transition.value
            XCTAssertEqual(c.activeDisplayedToken?.text, changed ? nil : "preview")
            chat.primary.finish()
            await pending.value
            XCTAssertEqual(c.activeDisplayedToken?.text, changed ? nil : "primary")
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testModelFinishingDuringFocusCheckKeepsTheRightReply() async throws {
        for fails in [false, true] {
            let chat = ActiveChat()
            chat.current = chat.editor(focused: false)
            chat.primary.fails = fails
            let c = chat.coordinator()
            let pending = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            chat.current = chat.editor(focused: true)
            chat.holdRecheck = true
            let transition = Task { await c.handleFocusUpdate(chat.current) }
            try await chat.waitFor { chat.recheck != nil }
            chat.primary.finish()
            await pending.value
            if fails {
                XCTAssertNil(c.activeDisplayedToken, "The fallback still needs a confirmed page")
            }
            chat.recheck?.resume()
            await transition.value
            XCTAssertFalse(c.isBusy)
            XCTAssertFalse(c.showingTemporaryReply)
            let shown = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(shown.text, fails ? "preview" : "primary")
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: shown)
            XCTAssertEqual(chat.inserted, [shown.text])
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(chat.local.calls, 1)
        }
    }

    @MainActor func testProviderFailureCannotArmAnUnverifiedPreview() async throws {
        enum Interruption: CaseIterable { case newPost, sent, denied, otherField, cancelled }
        for interruption in Interruption.allCases {
            let chat = ActiveChat()
            chat.current = chat.editor(focused: false)
            chat.primary.fails = true
            let c = chat.coordinator()
            let pending = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            chat.current = chat.editor(focused: true)
            chat.holdRecheck = true
            let transition = Task { await c.handleFocusUpdate(chat.current) }
            try await chat.waitFor { chat.recheck != nil }
            chat.primary.finish()
            await pending.value
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
            switch interruption {
            case .newPost: chat.messages.append(.init("Changed my mind", author: .other, id: "2"))
            case .sent: chat.messages.append(.init("Already answered", author: .me, id: "2"))
            case .denied: chat.gaps = [.denied]
            case .otherField: chat.current = composerFixture()
            case .cancelled: transition.cancel()
            }
            chat.recheck?.resume()
            await transition.value
            XCTAssertFalse(c.isBusy)
            XCTAssertNil(c.activeDisplayedToken, "Unexpected Tab after \(interruption)")
            XCTAssertFalse(c.isGhostVisible)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testIncomingCheckOutlivesProviderFailureInFocusedEditor() async throws {
        enum Result: CaseIterable { case unchanged, incoming, sent, denied }
        for result in Result.allCases {
            let chat = ActiveChat()
            chat.primary.fails = true
            let c = chat.coordinator()
            let pending = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.activeDisplayedToken != nil && chat.primary.wait != nil }
            let token = try XCTUnwrap(c.activeDisplayedToken)
            chat.holdRecheck = true
            let notification = Task { await c.checkIncomingWhileGenerating() }
            try await chat.waitFor { chat.recheck != nil }
            chat.primary.finish()
            await pending.value
            XCTAssertNil(c.activeDisplayedToken)
            switch result {
            case .unchanged: break
            case .incoming: chat.messages.append(.init("I found it", author: .other, id: "3"))
            case .sent: chat.messages.append(.init("Found it", author: .me, id: "4"))
            case .denied: chat.gaps = [.denied]
            }
            chat.recheck?.resume()
            await notification.value
            XCTAssertEqual(c.activeDisplayedToken, result == .unchanged ? token : nil)
            XCTAssertEqual(c.isGhostVisible, result == .unchanged)
            XCTAssertFalse(c.isBusy)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testCancelledTabCannotInsertAfterAReadReturns() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator(enabled: false)
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        chat.holdRecheck = true
        let tab = Task { await c.acceptDisplayedSuggestion(token) }
        try await chat.waitFor { chat.recheck != nil }
        tab.cancel()
        chat.recheck?.resume()
        let accepted = await tab.value
        XCTAssertFalse(accepted)
        XCTAssertTrue(chat.inserted.isEmpty)
        XCTAssertEqual(c.activeDisplayedToken, token)
        XCTAssertFalse(c.isBusy)
    }

    @MainActor func testFocusingDismissedPreviewRespectsEscapeUntilNewMessage() async throws {
        let chat = ActiveChat()
        chat.current = chat.editor(focused: false)
        let c = chat.coordinator(enabled: false)
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        await c.handleKeyEvent(.escape)
        XCTAssertNil(c.activeGhostText)
        chat.current = chat.editor(focused: true)
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertEqual(chat.primary.calls, 1)
        chat.messages.append(.init("Any recommendations?", author: .other, id: "2"))
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNotNil(c.activeDisplayedToken)
        XCTAssertEqual(chat.primary.calls, 2)
    }

    @MainActor func testEscapeSurvivesMissingPageAndCacheExpiryUntilTheTurnChanges() async throws {
        for gap in [ActiveChat.ReadGap.missingPage, .empty, .unavailable] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.allowsLocalPreparation = { false }
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            let dismissed = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(dismissed.text, "primary")
            await c.handleKeyEvent(.escape)
            XCTAssertNil(c.activeDisplayedToken)

            let checks = chat.checks
            chat.gaps = [gap]
            await c.pollCaptureIfNeeded()
            XCTAssertGreaterThan(chat.checks, checks, "\(gap)")
            XCTAssertTrue(chat.gaps.isEmpty, "\(gap)")
            XCTAssertNil(c.activeGhostText, "\(gap)")
            XCTAssertNil(c.activeDisplayedToken, "\(gap)")
            XCTAssertEqual(chat.primary.calls, 1, "\(gap)")

            chat.clock.withLock { $0.addTimeInterval(620) }
            for _ in 0..<3 {
                await c.pollCaptureIfNeeded()
                XCTAssertNil(c.activeGhostText, "\(gap)")
                XCTAssertNil(c.activeDisplayedToken, "\(gap)")
                XCTAssertEqual(chat.primary.calls, 1, "\(gap)")
                XCTAssertEqual(c.requestCount, 1, "\(gap)")
            }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: dismissed)
            XCTAssertTrue(chat.inserted.isEmpty, "\(gap)")

            chat.messages.append(.init("What about a jazz album?", author: .other, id: "2"))
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(c.activeGhostText, "primary", "\(gap)")
            XCTAssertNotNil(c.activeDisplayedToken, "\(gap)")
            XCTAssertNotEqual(c.activeDisplayedToken, dismissed, "\(gap)")
            XCTAssertEqual(chat.primary.calls, 2, "\(gap)")
            XCTAssertEqual(c.requestCount, 2, "\(gap)")
            XCTAssertEqual(chat.local.calls, 0, "\(gap)")
            XCTAssertFalse(c.isBusy, "\(gap)")
        }
    }

    @MainActor func testEscapeDuringPageCheckDoesNotReopenTheSameReply() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator(enabled: false)
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        chat.holdRecheck = true
        let checking = Task { await c.pollCaptureIfNeeded() }
        try await chat.waitFor { chat.recheck != nil }
        XCTAssertTrue(c.isCheckingPage)
        await c.handleKeyEvent(.escape)
        chat.recheck?.resume()
        await checking.value
        for _ in 0..<5 {
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeGhostText)
        }
        XCTAssertEqual(chat.primary.calls, 1)
        chat.messages.append(.init("I also like jazz", author: .other, id: "2"))
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNotNil(c.activeGhostText)
        XCTAssertEqual(chat.primary.calls, 2)
        XCTAssertTrue(chat.inserted.isEmpty)
    }

    @MainActor func testEscapeWhileModelIsPendingStaysQuietUntilManualRefreshOrNewMessage() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator(enabled: false)
        let pending = await chat.start(c)
        try await chat.waitFor { chat.primary.wait != nil }
        await c.handleKeyEvent(.escape)
        chat.primary.finish()
        await pending.value
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.primary.calls, 1)
        XCTAssertNil(c.activeGhostText)
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(chat.primary.calls, 2)
        XCTAssertEqual(c.activeGhostText, "primary")
    }

    @MainActor func testProvisionalIsInteractiveAndReplacedExactlyOnceOnCurrentPage() async throws {
        for force in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            let task = await chat.start(c, force: force)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.activeGhostText == "preview" && chat.primary.wait != nil }
            let preview = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertTrue(c.showingTemporaryReply)
            XCTAssertTrue(c.isGenerating)
            XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])), .consumeAndAcceptSuggestion(index: 0, text: "preview"))
            XCTAssertNotNil(c.latestComposerPatch)
            await c.pollCaptureIfNeeded()
            chat.primary.finish()
            await task.value
            XCTAssertEqual(c.activeGhostText, "primary")
            XCTAssertFalse(c.showingTemporaryReply)
            XCTAssertFalse(c.isBusy)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertEqual(c.requestCount, 1)
            XCTAssertEqual(c.localModelRequestCount, 1)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: preview)
            XCTAssertTrue(chat.inserted.isEmpty)
            XCTAssertEqual(c.activeGhostText, "primary")
        }
    }

    @MainActor func testTabAndCycleFreezeTheApprovedTextEvenDuringFinalRead() async throws {
        for action in ["accept", "cycle", "expand", "during read"] {
            let chat = ActiveChat()
            let c = chat.coordinator(preparation: true)
            let task = await chat.start(c)
            defer { chat.primary.finish(); chat.recheck?.resume() }
            try await chat.waitFor { c.activeGhostText != nil && chat.primary.wait != nil }
            let token = try XCTUnwrap(c.displayedToken(forSuggestionAt: action == "cycle" ? 1 : 0))
            if action == "during read" {
                chat.holdRecheck = true
                chat.primary.finish()
                try await chat.waitFor { chat.recheck != nil }
            }
            let checks = chat.checks
            await c.handleKeyEvent(.tab(modifiers: action == "cycle" ? .option : []), expectedToken: token,
                                   isGhostTruncated: action == "expand")
            XCTAssertEqual(chat.checks, checks + 1)
            chat.recheck?.resume()
            chat.recheck = nil
            chat.primary.finish()
            await task.value
            XCTAssertFalse(c.isGenerating)
            XCTAssertFalse(c.showingTemporaryReply)
            if action == "cycle" {
                XCTAssertEqual(c.activeGhostText, "preview 2")
            } else if action == "expand" {
                XCTAssertEqual(c.previewedTruncatedSuggestion?.text, "preview")
            } else {
                XCTAssertEqual(chat.inserted, ["preview"])
                XCTAssertNil(c.activeGhostText)
            }
        }
    }

    @MainActor func testDelayedModelCannotReviveDismissedEditedChangedOrInactiveChat() async throws {
        for event in ["escape", "new message", "edit", "switch", "clear", "private", "sender", "pause"] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            let task = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.activeGhostText != nil && chat.primary.wait != nil }
            switch event {
            case "escape": await c.handleKeyEvent(.escape)
            case "new message": chat.messages.append(.init("new topic", author: .other, id: "2"))
            case "sender":
                chat.messages.append(.init("sent", author: .me, id: "3"))
                await c.checkIncomingWhileGenerating()
            case "edit": await c.handleKeyEvent(.otherPrintableOrEditingKey)
            case "switch": c.leaveForAnotherApp()
            case "private": chat.current = composerFixture(privateWindow: true)
            case "pause": c.pause()
            default: c.clearMemory()
            }
            chat.primary.finish()
            await task.value
            XCTAssertNil(c.activeGhostText, event)
            XCTAssertNil(c.activeDisplayedToken, event)
            XCTAssertFalse(c.isBusy, event)
        }
    }

    @MainActor func testDeclinedLocalUnavailableAndFailuresPreservePrimaryRoute() async throws {
        for variant in ["off", "low power", "local fails", "primary fails", "primary wins"] {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: variant != "off")
            c.allowsLocalPreparation = { variant != "low power" }
            chat.local.fails = variant == "local fails"
            chat.primary.fails = variant == "primary fails"
            chat.local.held = variant == "primary wins"
            let task = await chat.start(c)
            defer { chat.primary.finish(); chat.local.finish() }
            try await chat.waitFor { chat.primary.wait != nil }
            if chat.primary.fails { try await chat.waitFor { c.activeGhostText == "preview" } }
            if chat.local.held { try await chat.waitFor { chat.local.wait != nil } }
            chat.primary.finish()
            await task.value
            chat.local.finish()
            if variant == "primary wins" { try await chat.waitFor { chat.local.cancelled } }
            XCTAssertEqual(c.activeGhostText, chat.primary.fails ? "preview" : "primary")
            XCTAssertEqual(chat.local.calls, ["off", "low power"].contains(variant) ? 0 : 1)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertFalse(c.isBusy)
        }
    }

    @MainActor func testVerifiedSuggestionOutlivesTypingAndPreparationCaches() async throws {
        for prep in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: false, preparation: prep)
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            let original = try XCTUnwrap(c.activeDisplayedToken)
            for delta in [1, 30, 60, 90, 150, 300, 1800] {
                chat.clock.withLock { $0.addTimeInterval(Double(delta)) }
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeDisplayedToken, original)
            }
            XCTAssertEqual(chat.primary.calls, 1)
            chat.messages.append(.init("another question", author: .other, id: "4"))
            await c.pollCaptureIfNeeded()
            XCTAssertNotEqual(c.activeDisplayedToken, original)
            XCTAssertEqual(chat.primary.calls, 2)
        }
    }

    @MainActor func testDraftReplacesOnlyTheSuffixAndCannotCrossEdits() async throws {
        for edit in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            chat.current = chat.typing("I like ")
            let task = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.activeGhostText == "preview" && chat.primary.wait != nil }
            if edit {
                chat.current = chat.typing("But I prefer ")
                await c.handleFocusUpdate(chat.current)
            }
            chat.primary.finish()
            await task.value
            XCTAssertEqual(c.activeGhostText, edit ? nil : "primary")
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testSupersededDraftProvidersCannotChangeTheRefreshedDraftPreview() async throws {
        for primaryFirst in [false, true] {
            for replacePreview in [false, true] {
                let chat = ActiveChat()
                let c = chat.coordinator()
                let primaryHeld = holdDraftRequests(chat.primary)
                let localHeld = holdDraftRequests(chat.local)
                defer { chat.primary.finish(); chat.local.finish() }
                chat.current = chat.typing("I like ")
                let oldRequest = await chat.start(c)
                try await waitForEvents([primaryHeld[0], localHeld[0]])
                XCTAssertNil(c.activeDisplayedToken)

                chat.current = chat.typing("But I prefer ")
                await c.handleFocusUpdate(chat.current)
                let refresh = Task { _ = await c.handleKeyEvent(.keyR(modifiers: .option)) }
                try await waitForEvents([primaryHeld[1], localHeld[1]])
                let preview = try await showDraftPreview(c, from: chat.local, request: 2)
                XCTAssertEqual(preview.text, "new preview")
                let oldLocalReturned = expectation(description: "Superseded local draft returned")
                chat.local.onReturn = { if $0 == 1 { oldLocalReturned.fulfill() } }

                for finishPrimary in primaryFirst ? [true, false] : [false, true] {
                    if finishPrimary {
                        chat.primary.finish(request: 1)
                        await oldRequest.value
                    } else {
                        chat.local.finish(request: 1)
                        try await waitForEvents([oldLocalReturned])
                    }
                    XCTAssertEqual(c.activeDisplayedToken, preview)
                    XCTAssertEqual(c.activeGhostText, "new preview")
                    XCTAssertTrue(c.showingTemporaryReply)
                    XCTAssertTrue(c.isGenerating)
                    XCTAssertTrue(chat.inserted.isEmpty)
                }

                try await acceptRefreshedDraft(chat, coordinator: c, preview: preview,
                                              refresh: refresh, replacePreview: replacePreview)
                XCTAssertEqual(chat.primary.calls, 2)
                XCTAssertEqual(chat.local.calls, 2)
            }
        }
    }

    @MainActor func testDraftReplacementDuringTemporaryTabVerificationKeepsTheNewDraft() async throws {
        for replacePreview in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            let primaryHeld = holdDraftRequests(chat.primary)
            let localHeld = holdDraftRequests(chat.local)
            var oldNotificationRead: CheckedContinuation<Void, Never>?
            var oldTabRead: CheckedContinuation<Void, Never>?
            defer {
                oldNotificationRead?.resume()
                oldTabRead?.resume()
                chat.recheck?.resume()
                chat.recheck = nil
                chat.primary.finish()
                chat.local.finish()
            }
            chat.current = chat.typing("I like ")
            let oldRequest = await chat.start(c)
            try await waitForEvents([primaryHeld[0], localHeld[0]])
            let oldPreview = try await showDraftPreview(c, from: chat.local, request: 1)
            XCTAssertEqual(oldPreview.text, "old preview")

            let notificationHeld = expectation(description: "Old draft notification read held")
            chat.onRecheckHeld = { notificationHeld.fulfill() }
            chat.holdRecheck = true
            let notification = Task { await c.checkIncomingWhileGenerating() }
            try await waitForEvents([notificationHeld])
            oldNotificationRead = try XCTUnwrap(chat.recheck)
            chat.recheck = nil
            let tabHeld = expectation(description: "Old draft Tab verification held")
            chat.onRecheckHeld = { tabHeld.fulfill() }
            chat.holdRecheck = true
            let tab = Task { await c.handleKeyEvent(.tab(modifiers: []), expectedToken: oldPreview) }
            try await waitForEvents([tabHeld])
            oldTabRead = try XCTUnwrap(chat.recheck)
            chat.recheck = nil
            chat.onRecheckHeld = nil
            XCTAssertTrue(c.isCheckingPage)
            XCTAssertTrue(c.currentDisplayedTokens.isEmpty)

            chat.current = chat.typing("But I prefer ")
            await c.handleFocusUpdate(chat.current)
            let refresh = Task { _ = await c.handleKeyEvent(.keyR(modifiers: .option)) }
            try await waitForEvents([primaryHeld[1], localHeld[1]])
            let preview = try await showDraftPreview(c, from: chat.local, request: 2)
            XCTAssertEqual(preview.text, "new preview")
            XCTAssertNotEqual(preview, oldPreview)

            oldTabRead?.resume()
            oldTabRead = nil
            let action = await tab.value
            XCTAssertEqual(action, .passThrough)
            XCTAssertEqual(c.activeDisplayedToken, preview)
            oldNotificationRead?.resume()
            oldNotificationRead = nil
            await notification.value
            XCTAssertEqual(c.activeDisplayedToken, preview)
            chat.primary.finish(request: 1)
            await oldRequest.value
            XCTAssertEqual(c.activeDisplayedToken, preview)
            XCTAssertTrue(c.showingTemporaryReply)
            XCTAssertTrue(c.isGenerating)
            XCTAssertTrue(chat.inserted.isEmpty)

            try await acceptRefreshedDraft(chat, coordinator: c, preview: preview,
                                          refresh: refresh, replacePreview: replacePreview)
            XCTAssertEqual(chat.primary.calls, 2)
            XCTAssertEqual(chat.local.calls, 2)
        }
    }

    @MainActor private func holdDraftRequests(_ provider: TestProvider) -> [XCTestExpectation] {
        provider.held = true
        provider.replies = [1: "old \(provider.name)", 2: "new \(provider.name)"]
        let name = provider.name
        let held = (1...2).map { expectation(description: "\(name) draft \($0) held") }
        provider.onHold = { request in
            guard held.indices.contains(request - 1) else {
                XCTFail("Unexpected \(name) request \(request)")
                return
            }
            held[request - 1].fulfill()
        }
        return held
    }

    @MainActor private func waitForEvents(_ events: [XCTestExpectation],
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let result = await XCTWaiter.fulfillment(of: events, timeout: 3)
        guard result == .completed else {
            // Unwind the provider holds before awaiting a request that never started.
            XCTFail("Pending draft events did not complete: \(result)", file: file, line: line)
            throw CancellationError()
        }
    }

    @MainActor private func showDraftPreview(_ c: AutospeakCoordinator, from provider: TestProvider,
                                           request: Int) async throws -> DisplayedSuggestionToken {
        let shown = expectation(description: "Draft preview shown")
        let observation = c.$isGhostVisible.first(where: { $0 }).sink { _ in shown.fulfill() }
        defer { observation.cancel() }
        provider.finish(request: request)
        try await waitForEvents([shown])
        XCTAssertTrue(c.showingTemporaryReply)
        return try XCTUnwrap(c.activeDisplayedToken)
    }

    @MainActor private func acceptRefreshedDraft(_ chat: ActiveChat, coordinator c: AutospeakCoordinator,
                                               preview: DisplayedSuggestionToken, refresh: Task<Void, Never>,
                                               replacePreview: Bool) async throws {
        let accepted: DisplayedSuggestionToken
        if replacePreview {
            chat.primary.finish(request: 2)
            await refresh.value
            accepted = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(accepted.text, "new primary")
            XCTAssertNotEqual(accepted, preview)
            XCTAssertFalse(c.showingTemporaryReply)
            let stale = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: preview)
            XCTAssertEqual(stale, .passThrough)
            XCTAssertEqual(c.activeDisplayedToken, accepted)
            XCTAssertTrue(chat.inserted.isEmpty)
        } else {
            accepted = preview
        }
        let action = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: accepted)
        XCTAssertEqual(action, .consumeAndAcceptSuggestion(index: 0, text: accepted.text))
        XCTAssertEqual(chat.inserted, [replacePreview ? "new primary" : "new preview"])
        if !replacePreview {
            chat.primary.finish(request: 2)
            await refresh.value
        }
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertNil(c.activeGhostText)
        XCTAssertFalse(c.isBusy)
    }

    @MainActor func testNewMessageBeforePreviewOrDuringManualRefreshDiscardsBothReplies() async throws {
        for manual in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.config.conversation.automaticSuggestions = !manual
            chat.local.held = !manual
            let task = await chat.start(c, force: manual)
            defer { chat.local.finish(); chat.primary.finish() }
            try await chat.waitFor { chat.primary.wait != nil && (manual ? c.showingTemporaryReply : chat.local.wait != nil) }
            chat.messages.append(.init("How about another album?", author: .other, id: "2"))
            if manual { await c.checkIncomingWhileGenerating() } else { chat.local.finish() }
            try await chat.waitFor { !c.isGenerating }
            chat.primary.finish()
            await task.value
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.activeGhostText)
        }
    }

    @MainActor func testManualReplyRecoversWithoutTurningAutomaticRequestsOn() async throws {
        for changed in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: false)
            c.config.conversation.automaticSuggestions = false
            await c.handleFocusUpdate(chat.current)
            XCTAssertFalse(c.needsInlineCheck)
            await c.handleKeyEvent(.keyR(modifiers: .option))
            let prior = try XCTUnwrap(c.activeDisplayedToken)
            c.interruptVisibleEditor()
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertTrue(c.needsInlineCheck)
            if changed { chat.messages.append(.init("Something new", author: .other, id: "2")) }
            chat.current = composerFixture()
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, changed ? nil : prior.text)
            XCTAssertNotEqual(c.activeDisplayedToken, prior)
            XCTAssertEqual(c.needsInlineCheck, !changed)
            if !changed { await c.handleKeyEvent(.escape) }
            await c.pollCaptureIfNeeded()
            XCTAssertFalse(c.needsInlineCheck)
            XCTAssertEqual(chat.primary.calls, 1)
        }
    }

    @MainActor func testOneMissingTranscriptReadDoesNotLoseAnExistingManualReply() async throws {
        for field in [composerFixture(),
                      composerFixture("com.hnc.Discord", url: "https://discord.com/channels/@me/123", placeholder: "Message #general"),
                      composerFixture("com.google.Chrome", url: "https://www.instagram.com/direct/t/123/", placeholder: "Message...")] {
            let chat = ActiveChat()
            chat.current = field
            let c = chat.coordinator(enabled: false)
            c.config.conversation.automaticSuggestions = false
            await c.handleFocusUpdate(field)
            await c.handleKeyEvent(.keyR(modifiers: .option))
            await c.handleKeyEvent(.tab(modifiers: .option))
            let chosen = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(chosen.text, "primary 2")
            chat.clock.withLock { $0.addTimeInterval(620) }
            for gap in [ActiveChat.ReadGap.empty, .unavailable] {
                let count = chat.checks
                chat.gaps = [gap]
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeDisplayedToken, chosen, field.bundleIdentifier)
                XCTAssertEqual(chat.checks, count + 2)
                XCTAssertEqual(chat.primary.calls, 1)
            }
            let count = chat.checks
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.checks, count + 1)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: chosen)
            XCTAssertEqual(chat.inserted, ["primary 2"])
        }
    }

    @MainActor func testFirstPrimaryReplyRecoversOneMissingFinalReadWithoutAnotherRequest() async throws {
        for hasPatch in [false, true] {
            for gap in [ActiveChat.ReadGap.empty, .unavailable] {
                let label = "\(hasPatch ? "text" : "capture") / \(gap)"
                let chat = ActiveChat()
                let c = chat.coordinator(enabled: hasPatch)
                c.allowsLocalPreparation = { false }
                let request = await chat.start(c)
                defer { chat.primary.finish() }
                try await chat.waitFor { chat.primary.wait != nil }
                XCTAssertNil(c.currentBundle, label)
                XCTAssertNil(c.activeGhostText, label)
                XCTAssertNil(c.activeDisplayedToken, label)
                XCTAssertFalse(c.showingTemporaryReply, label)
                XCTAssertEqual(c.latestComposerPatch != nil, hasPatch, label)
                let reads = chat.reads
                let checks = chat.checks
                if hasPatch { chat.gaps = [gap] }
                else { chat.captureGaps = [gap] }

                chat.primary.finish()
                await request.value

                XCTAssertEqual(chat.reads - reads, hasPatch ? 0 : 2, label)
                XCTAssertEqual(chat.checks - checks, hasPatch ? 2 : 0, label)
                XCTAssertTrue(chat.gaps.isEmpty && chat.captureGaps.isEmpty, label)
                XCTAssertNotNil(c.latestComposerPatch, label)
                XCTAssertEqual(c.activeGhostText, "primary", label)
                XCTAssertEqual(c.activeDisplayedToken?.text, "primary", label)
                XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])), .consumeAndAcceptSuggestion(index: 0, text: "primary"), label)
                XCTAssertFalse(c.showingTemporaryReply, label)
                XCTAssertFalse(c.isBusy, label)
                XCTAssertEqual(chat.primary.calls, 1, label)
                XCTAssertEqual(c.requestCount, 1, label)
                XCTAssertEqual(chat.local.calls, 0, label)
                XCTAssertTrue(chat.inserted.isEmpty, label)
            }
        }
    }

    @MainActor func testFirstPrimaryReplyRetryCannotCrossEditorGenerationOrTurn() async throws {
        enum Change: CaseIterable { case editor, changedPost, replacedPost, answered, escape }
        for hasPatch in [false, true] {
            for gap in [ActiveChat.ReadGap.empty, .unavailable] {
                for change in Change.allCases {
                    let label = "\(hasPatch ? "text" : "capture") / \(gap) / \(change)"
                    let chat = ActiveChat()
                    let c = chat.coordinator(enabled: hasPatch)
                    c.allowsLocalPreparation = { false }
                    let request = await chat.start(c)
                    defer {
                        chat.primary.finish()
                        chat.heldRead?.resume()
                        chat.heldRead = nil
                    }
                    try await chat.waitFor { chat.primary.wait != nil }
                    let reads = chat.reads
                    let checks = chat.checks
                    chat.holdReadAt = reads + checks + 2
                    if hasPatch { chat.gaps = [gap] }
                    else { chat.captureGaps = [gap] }
                    chat.primary.finish()
                    try await chat.waitFor { chat.heldRead != nil || !c.isBusy }
                    let retry = try XCTUnwrap(chat.heldRead, label)
                    chat.heldRead = nil
                    XCTAssertNil(c.activeGhostText, label)
                    XCTAssertNil(c.activeDisplayedToken, label)
                    XCTAssertTrue(c.currentDisplayedTokens.isEmpty, label)

                    switch change {
                    case .editor: chat.current = composerFixture(title: "Another chat")
                    case .changedPost: chat.messages = [.init("Never mind, a different question", author: .other, id: "1")]
                    case .replacedPost: chat.messages = [.init(chat.messages[0].text, author: .other, id: "2")]
                    case .answered: chat.messages.append(.init("Already answered", author: .me, id: "2"))
                    case .escape: await c.handleKeyEvent(.escape)
                    }
                    retry.resume()
                    await request.value

                    XCTAssertEqual(chat.reads - reads, hasPatch ? 0 : 2, label)
                    XCTAssertEqual(chat.checks - checks, hasPatch ? 2 : 0, label)
                    XCTAssertNil(c.activeGhostText, label)
                    XCTAssertNil(c.activeDisplayedToken, label)
                    XCTAssertTrue(c.currentDisplayedTokens.isEmpty, label)
                    XCTAssertFalse(c.showingTemporaryReply, label)
                    XCTAssertFalse(c.isBusy, label)
                    XCTAssertEqual(chat.primary.calls, 1, label)
                    XCTAssertEqual(c.requestCount, 1, label)
                    XCTAssertEqual(chat.local.calls, 0, label)
                    XCTAssertTrue(chat.inserted.isEmpty, label)
                }
            }
        }
    }

    @MainActor func testFirstPrimaryReplyRetryStopsForRepeatedGapsDenialOrExpiredContext() async throws {
        for hasPatch in [false, true] {
            for event in ["repeated gaps", "denied", "expired context"] {
                let label = "\(hasPatch ? "text" : "capture") / \(event)"
                let chat = ActiveChat()
                let c = chat.coordinator(enabled: hasPatch)
                c.config.conversation.historyMinutes = 10
                c.allowsLocalPreparation = { false }
                let request = await chat.start(c)
                defer { chat.primary.finish() }
                try await chat.waitFor { chat.primary.wait != nil }
                let reads = chat.reads
                let checks = chat.checks
                let gaps: [ActiveChat.ReadGap] = event == "repeated gaps" ? [.empty, .unavailable]
                    : event == "denied" ? [.denied] : [.empty]
                if hasPatch { chat.gaps = gaps }
                else { chat.captureGaps = gaps }
                if event == "expired context" { chat.clock.withLock { $0.addTimeInterval(620) } }

                chat.primary.finish()
                await request.value

                let expected = event == "repeated gaps" ? 2 : 1
                XCTAssertEqual(chat.reads - reads, hasPatch ? 0 : expected, label)
                XCTAssertEqual(chat.checks - checks, hasPatch ? expected : 0, label)
                XCTAssertTrue(chat.gaps.isEmpty && chat.captureGaps.isEmpty, label)
                XCTAssertNil(c.activeGhostText, label)
                XCTAssertNil(c.activeDisplayedToken, label)
                XCTAssertTrue(c.currentDisplayedTokens.isEmpty, label)
                XCTAssertFalse(c.isBusy, label)
                XCTAssertEqual(chat.primary.calls, 1, label)
                XCTAssertEqual(c.requestCount, 1, label)
                XCTAssertEqual(chat.local.calls, 0, label)
                XCTAssertTrue(chat.inserted.isEmpty, label)
            }
        }
    }

    @MainActor func testMissingTranscriptRetryIsBoundedAndCannotReviveAnOldReply() async throws {
        for event in ["empty", "error", "changed", "answered", "denied", "lost focus"] {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: false)
            c.config.conversation.automaticSuggestions = false
            await c.handleFocusUpdate(chat.current)
            await c.handleKeyEvent(.keyR(modifiers: .option))
            let chosen = try XCTUnwrap(c.activeDisplayedToken)
            chat.gaps = [.empty]
            switch event {
            case "empty": chat.messages = []
            case "error": chat.gaps = [.unavailable, .unavailable]
            case "changed": chat.messages = [.init(chat.messages[0].text, author: .other, id: "2")]
            case "answered": chat.messages.append(.init("already answered", author: .me, id: "2"))
            case "denied": chat.gaps = [.denied]
            default: chat.holdRecheck = true
            }
            let count = chat.checks
            let poll = Task { await c.pollCaptureIfNeeded() }
            if event == "lost focus" {
                try await chat.waitFor { chat.recheck != nil }
                chat.current = composerFixture(title: "Different chat")
                chat.recheck?.resume()
                chat.recheck = nil
            }
            await poll.value
            XCTAssertNil(c.activeDisplayedToken, event)
            XCTAssertFalse(c.needsInlineCheck, event)
            XCTAssertEqual(chat.checks - count, ["denied", "lost focus"].contains(event) ? 1 : 2, event)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: chosen)
            XCTAssertTrue(chat.inserted.isEmpty, event)
            XCTAssertEqual(chat.primary.calls, 1)
        }
    }

    @MainActor func testTemporaryReplySurvivesOneMissingReadAndStillTracksMessagesDuringCLIBackoff() async throws {
        for fails in [false, true] {
            let chat = ActiveChat()
            chat.primary.fails = fails
            let c = chat.coordinator()
            let task = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            let preview = try XCTUnwrap(c.activeDisplayedToken)
            chat.gaps = [.empty]
            await c.checkIncomingWhileGenerating()
            XCTAssertEqual(c.activeDisplayedToken, preview)
            XCTAssertTrue(c.isGenerating)
            chat.gaps = fails ? [] : [.unavailable]
            chat.primary.finish()
            await task.value
            XCTAssertEqual(c.activeGhostText, fails ? "preview" : "primary")
            XCTAssertEqual(c.showingLocalFallback, fails)
            if fails {
                let message = try XCTUnwrap(c.lastErrorMessage)
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.status, .error(message))
                XCTAssertTrue(c.showingLocalFallback)
                XCTAssertEqual(c.activeDisplayedToken, preview)
            }
            chat.messages.append(.init("just answered", author: .me, id: "2"))
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.lastErrorMessage)
            XCTAssertFalse(c.showingLocalFallback)
            XCTAssertTrue(chat.inserted.isEmpty)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertEqual(chat.local.calls, 1)
        }
    }

    @MainActor func testUnverifiablePreviewIsDisarmedWhileTheCLIIsPending() async throws {
        for denied in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            let task = await chat.start(c)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            let token = try XCTUnwrap(c.activeDisplayedToken)
            let checks = chat.checks
            chat.gaps = denied ? [.denied] : [.empty, .unavailable]
            await c.checkIncomingWhileGenerating()
            XCTAssertEqual(chat.checks - checks, denied ? 1 : 2)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertFalse(c.showingTemporaryReply)
            XCTAssertEqual(c.isGenerating, !denied)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            XCTAssertTrue(chat.inserted.isEmpty)
            chat.primary.finish()
            await task.value
            XCTAssertEqual(c.activeGhostText, denied ? nil : "primary")
            XCTAssertEqual(chat.primary.calls, 1)
        }
    }

    @MainActor func testCLIRefreshCanShowAPreviewWhenTheDefaultRouteIsLocal() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator()
        c.config.usesLocalModel = true
        c.config.refreshWithCodex = true
        c.config.provider = .claude
        let task = await chat.start(c, force: true)
        defer { chat.primary.finish() }
        try await chat.waitFor { c.activeGhostText == "preview" && chat.primary.wait != nil }
        chat.primary.finish()
        await task.value
        XCTAssertEqual(c.activeGhostText, "primary")
        XCTAssertEqual(chat.primary.calls, 1)
        XCTAssertEqual(chat.local.calls, 1)
        await c.handleKeyEvent(.keyD(modifiers: .option))
        XCTAssertEqual(chat.primary.calls, 2)
        XCTAssertEqual(chat.local.calls, 1)
    }

    @MainActor func testRefreshPrefersAnAlternativeWhileWaitingAndEscapeRejectsLateFailures() async throws {
        for escape in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.config.usesLocalModel = true
            c.config.refreshWithCodex = true
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            let old = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(old.text, "preview")

            chat.primary.fails = true
            let pending = await chat.start(c, force: true)
            defer { chat.primary.finish() }
            try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
            let alternate = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(alternate.text, "preview 2")
            XCTAssertNotEqual(alternate, old)
            if escape { await c.handleKeyEvent(.escape) }
            chat.primary.finish()
            await pending.value
            chat.clock.withLock { $0.addTimeInterval(10) }
            await c.pollCaptureIfNeeded()
            if escape {
                XCTAssertNil(c.activeDisplayedToken)
                XCTAssertNil(c.lastErrorMessage)
                await c.handleKeyEvent(.tab(modifiers: []), expectedToken: alternate)
            } else {
                XCTAssertEqual(c.activeGhostText, "preview 2")
                XCTAssertNotNil(c.lastErrorMessage)
                await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
            }
            XCTAssertTrue(chat.inserted.isEmpty)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertFalse(c.isBusy)
        }
    }

    @MainActor func testCLIRefreshReusesAnUnusedLocalAlternativeOnlyAfterAFreshRead() async throws {
        for replacedPreview in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.config.usesLocalModel = true
            c.config.refreshWithCodex = true
            await c.handleFocusUpdate(chat.current)
            if replacedPreview {
                let initial = await chat.start(c, force: true)
                defer { chat.primary.finish() }
                try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
                chat.primary.finish()
                await initial.value
                XCTAssertEqual(c.activeGhostText, "primary")
            } else {
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeGhostText, "preview")
            }
            XCTAssertEqual(chat.local.calls, 1)
            let old = try XCTUnwrap(c.activeDisplayedToken)
            let primaryCalls = chat.primary.calls
            let reads = chat.reads + chat.checks
            chat.holdReadAt = reads + 1
            chat.primary.held = true
            let refresh = Task { await c.handleKeyEvent(.keyR(modifiers: .option)) }
            defer {
                chat.heldRead?.resume()
                chat.heldRead = nil
                chat.primary.finish()
            }
            try await chat.waitFor { chat.heldRead != nil }
            let capture = try XCTUnwrap(chat.heldRead)
            chat.heldRead = nil
            XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertEqual(chat.primary.calls, primaryCalls)
            let duringCapture = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
            XCTAssertEqual(duringCapture, .passThrough)
            capture.resume()

            try await chat.waitFor { chat.primary.wait != nil && c.showingTemporaryReply }
            let alternative = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(alternative.text, "preview 2")
            XCTAssertNotEqual(alternative, old)
            XCTAssertGreaterThan(chat.reads + chat.checks, reads)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertEqual(chat.primary.calls, primaryCalls + 1)
            XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])),
                           .consumeAndAcceptSuggestion(index: 0, text: "preview 2"))
            let stale = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
            XCTAssertEqual(stale, .passThrough)
            XCTAssertEqual(c.activeDisplayedToken, alternative)

            chat.primary.finish()
            _ = await refresh.value
            XCTAssertEqual(c.activeGhostText, replacedPreview ? "primary 2" : "primary")
            XCTAssertFalse(c.showingTemporaryReply)
            XCTAssertNotEqual(c.activeDisplayedToken, alternative)
            let replaced = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: alternative)
            XCTAssertEqual(replaced, .passThrough)
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertEqual(chat.primary.calls, primaryCalls + 1)
            XCTAssertTrue(chat.inserted.isEmpty)
            XCTAssertFalse(c.isBusy)
        }
    }

    @MainActor func testSecondRefreshDuringAReadKeepsTheSameUnseenChoice() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator()
        c.config.usesLocalModel = true
        c.config.refreshWithCodex = true
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "preview")
        chat.holdReadAt = chat.reads + chat.checks + 1
        chat.primary.held = true
        defer { chat.heldRead?.resume(); chat.primary.finish() }
        let first = Task { await c.handleKeyEvent(.keyR(modifiers: .option)) }
        try await chat.waitFor { chat.heldRead != nil }
        XCTAssertNil(c.activeDisplayedToken)
        let second = Task { await c.handleKeyEvent(.keyR(modifiers: .option)) }
        try await chat.waitFor { c.showingTemporaryReply && chat.primary.wait != nil }
        let token = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(token.text, "preview 2")
        chat.heldRead?.resume()
        chat.heldRead = nil
        _ = await first.value
        XCTAssertEqual(c.activeDisplayedToken, token)
        chat.primary.finish()
        _ = await second.value
        XCTAssertEqual(c.activeGhostText, "primary")
        XCTAssertEqual(chat.local.calls, 1)
        XCTAssertEqual(chat.primary.calls, 1)
    }

    @MainActor func testRegeneratingLocalChoicesCannotMakeSeenAlternativesUnusedAgain() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator()
        c.config.usesLocalModel = true
        c.config.refreshWithCodex = true
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        let next = try XCTUnwrap(c.displayedToken(forSuggestionAt: 1))
        await c.handleKeyEvent(.tab(modifiers: .option), expectedToken: next)
        XCTAssertEqual(c.activeGhostText, "preview 2")
        for call in 1...2 {
            let pending = await chat.start(c, force: true)
            defer { chat.primary.finish() }
            try await chat.waitFor { chat.primary.wait != nil && c.showingTemporaryReply }
            XCTAssertEqual(chat.local.calls, 1 + call)
            chat.primary.finish()
            await pending.value
            XCTAssertEqual(chat.primary.calls, call)
        }
    }

    @MainActor func testCLIRefreshDoesNotReuseLocalAlternativesAcrossChangedInput() async throws {
        for change in ["new ID", "edited", "draft", "focus", "expired", "memory pressure"] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.config.usesLocalModel = true
            c.config.refreshWithCodex = true
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.local.calls, 1, change)
            let old = try XCTUnwrap(c.activeDisplayedToken)
            switch change {
            case "new ID": chat.messages = [.init(chat.messages[0].text, author: .other, id: "2")]
            case "edited": chat.messages = [.init("Which jazz album is worth hearing?", author: .other, id: "1")]
            case "draft": chat.current = chat.typing("I think ")
            case "expired": chat.clock.withLock { $0.addTimeInterval(31) }
            case "memory pressure": c.releaseUnusedMemory()
            default: chat.current = composerFixture(title: "Another chat")
            }
            let refresh = await chat.start(c, force: true)
            defer { chat.primary.finish() }
            try await chat.waitFor { chat.primary.wait != nil && c.showingTemporaryReply }
            XCTAssertEqual(chat.local.calls, 2, change)
            XCTAssertEqual(chat.primary.calls, 1, change)
            let stale = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
            XCTAssertEqual(stale, .passThrough, change)
            chat.primary.finish()
            await refresh.value
            XCTAssertEqual(chat.local.calls, 2, change)
            XCTAssertEqual(chat.primary.calls, 1, change)
            XCTAssertTrue(chat.inserted.isEmpty, change)
            XCTAssertFalse(c.isBusy, change)
        }
    }

    @MainActor func testCLIRefreshDoesNotReuseDismissedOrAlreadyCycledLocalAlternatives() async throws {
        for escape in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.config.usesLocalModel = true
            c.config.refreshWithCodex = true
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            if escape {
                await c.handleKeyEvent(.escape)
            } else {
                let next = try XCTUnwrap(c.displayedToken(forSuggestionAt: 1))
                await c.handleKeyEvent(.tab(modifiers: .option), expectedToken: next)
                XCTAssertEqual(c.activeDisplayedToken, next)
            }
            XCTAssertEqual(chat.local.calls, 1)
            let refresh = await chat.start(c, force: true)
            defer { chat.primary.finish() }
            try await chat.waitFor { chat.primary.wait != nil && c.showingTemporaryReply }
            XCTAssertEqual(chat.local.calls, 2)
            XCTAssertEqual(chat.primary.calls, 1)
            chat.primary.finish()
            await refresh.value
            XCTAssertEqual(chat.local.calls, 2)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertFalse(c.isBusy)
        }
    }

    @MainActor func testDetailsAndSteeringDoNotUseAnInlineLocalAlternative() async throws {
        for steering in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator()
            c.config.usesLocalModel = true
            c.config.refreshWithCodex = true
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            let local = try XCTUnwrap(c.activeDisplayedToken)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: local, isGhostTruncated: true)
            XCTAssertTrue(c.isDetailsOpen)
            chat.primary.held = true
            let refresh = Task {
                if steering { await c.submitSteeringPrompt("Make it shorter") }
                else { await c.refreshDetails() }
            }
            defer { chat.primary.finish() }
            try await chat.waitFor { chat.primary.wait != nil }
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertFalse(c.showingTemporaryReply)
            XCTAssertNil(c.activeGhostText)
            chat.primary.finish()
            await refresh.value
            XCTAssertEqual(c.currentBundle?.suggestions.first?.text, "primary")
            XCTAssertEqual(chat.local.calls, 1)
            XCTAssertEqual(chat.primary.calls, 1)
            XCTAssertFalse(c.isBusy)
        }
    }

    @MainActor func testRepeatedCLIRefreshRotatesOnlyOnTheSameInput() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator(enabled: false)
        await c.handleFocusUpdate(chat.current)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "primary")
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "primary 2")
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "primary")
        chat.messages.append(.init("Another album?", author: .other, id: "2"))
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "primary")
        XCTAssertEqual(chat.primary.calls, 4)
        XCTAssertTrue(chat.inserted.isEmpty)
    }

    @MainActor func testBriefFocusGapNeedsFreshIdenticalVerifiedPageWithNewTabToken() async throws {
        for event in ["same", "edited", "new ID", "switched", "ineligible", "timeout", "different window", "sent"] {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: false)
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            await c.handleKeyEvent(.tab(modifiers: .option))
            let prior = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(prior.text, "primary 2")
            c.interruptVisibleEditor()
            XCTAssertNil(c.activeSnapshot)
            XCTAssertNil(c.currentBundle)
            XCTAssertNil(c.latestComposerPatch)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.contextSummary)
            chat.clock.withLock { $0.addTimeInterval(event == "timeout" ? 1.01 : 0.35) }
            switch event {
            case "edited": chat.messages = [.init("edited", author: .other, id: "1")]
            case "new ID": chat.messages = [.init(chat.messages[0].text, author: .other, id: "2")]
            case "switched": c.leaveForAnotherApp()
            case "ineligible": c.discardInterruptedReply()
            case "sent": chat.messages.append(.init("all set", author: .me, id: "3"))
            default: break
            }
            chat.current = composerFixture(title: event == "different window" ? "Other" : "Friends")
            await c.handleFocusUpdate(chat.current)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.primary.calls, ["same", "sent"].contains(event) ? 1 : 2, event)
            XCTAssertEqual(c.activeGhostText, event == "same" ? prior.text : (event == "sent" ? nil : "primary"), event)
            XCTAssertNotEqual(c.activeDisplayedToken, prior)
            XCTAssertEqual(c.preparedReplyCount, 0)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: prior)
            XCTAssertTrue(chat.inserted.isEmpty)
            if event == "same" {
                chat.clock.withLock { $0.addTimeInterval(2) }
                chat.current = chat.typing("prim")
                await c.handleFocusUpdate(chat.current)
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeGhostText, "ary 2")
                XCTAssertEqual(chat.primary.calls, 1)
            }
        }
    }
}
