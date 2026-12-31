import Combine
import CoreGraphics
import os
import XCTest
@testable import AutospeakCore

@MainActor private final class ReturnChat: SuggestionBackend, WindowContextCapturing, TextInserting {
    var page: ConversationPage? = .init(messages: [.init("Which film should we watch?", author: .other, id: "one")])
    var requests: [SuggestionRequest] = []
    var captures = 0, rechecks = 0, cancelled = 0
    var replyPrefix = "choice"
    var inserted: [String] = []
    var waiting: CheckedContinuation<Void, Never>?
    var hold = false
    var failuresRemaining = 0
    var failure: Error = URLError(.timedOut)
    var didBeginRequest: (() -> Void)?
    var willCapture: (() -> Void)?
    var beforeReply: (@MainActor () -> Void)?
    let patch = CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        let reply = "\(replyPrefix) \(requests.count)"
        if hold {
            hold = false
            await withCheckedContinuation {
                waiting = $0
                didBeginRequest?()
            }
        } else {
            didBeginRequest?()
        }
        beforeReply?()
        if Task.isCancelled { cancelled += 1 }
        if failuresRemaining > 0 {
            failuresRemaining -= 1
            throw failure
        }
        return .init(suggestions: [.init(text: (request.draftPrefix ?? "") + reply, tone: "casual")],
                     topicSummary: "summary stays in the foreground")
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        captures += 1
        willCapture?()
        return .init(transcript: "Screen text only", page: page, composerBackgroundPatch: patch)
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        inserted.append(text)
        return true
    }

    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        rechecks += 1
        return .init(transcript: "Screen text only", page: page)
    }

    func coordinator(local: Bool = false, localPreview: (any SuggestionBackend)? = nil,
                     clock: @escaping @Sendable () -> Date = { Date() }) -> AutospeakCoordinator {
        var cfg = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        cfg.usesLocalModel = local
        cfg.conversation.instantSuggestions = false
        cfg.conversation.continueWhileTyping = true
        cfg.conversation.localTypingDelay = 0
        cfg.conversation.prepareRecentReplies = true
        return AutospeakCoordinator(config: cfg, backend: self, localBackend: local ? self : localPreview,
                                    capturer: self, inserter: self, clock: clock)
    }

    func startSlowRequest(_ c: AutospeakCoordinator) async throws -> Task<Void, Never> {
        hold = true
        await c.handleFocusUpdate(composerFixture())
        let task = Task { await c.pollCaptureIfNeeded() }
        for _ in 0..<500 where waiting == nil { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertNotNil(waiting)
        return task
    }

    func release() {
        hold = false
        waiting?.resume()
        waiting = nil
    }
}

@MainActor private final class ReturnChatCapture {
    let finished: XCTestExpectation
    let task: Task<Void, Never>

    init(_ coordinator: AutospeakCoordinator, name: String) {
        let finished = XCTestExpectation(description: name)
        self.finished = finished
        task = Task {
            await coordinator.pollCaptureIfNeeded()
            finished.fulfill()
        }
    }
}

final class PreparedRepliesTests: XCTestCase {
    private static var request: SuggestionRequest {
        .init(generationID: 1, app: .messages, windowTitle: "", ocrTranscript: "Question?", mode: .ambientGhost)
    }

    @MainActor private func waitFor(_ description: String, until condition: @escaping @MainActor () -> Bool) async -> Bool {
        let reached = XCTestExpectation(description: description)
        let observer = Task { @MainActor in
            while !Task.isCancelled {
                if condition() { reached.fulfill(); return }
                do { try await Task.sleep(for: .milliseconds(2)) } catch { return }
            }
        }
        defer { observer.cancel() }
        let result = await XCTWaiter.fulfillment(of: [reached], timeout: 2)
        XCTAssertEqual(result, .completed, description)
        return result == .completed
    }

    @MainActor func testSupersededRevisionCannotReturnThroughForegroundCacheWithEitherPreparationSetting() async {
        for preparation in [false, true] {
            let chat = ReturnChat(), c = chat.coordinator()
            c.config.conversation.prepareRecentReplies = preparation
            defer { c.clearMemory() }
            let a = composerFixture(), b = composerFixture(title: "Another conversation")
            let film = chat.page
            await c.handleFocusUpdate(a)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 1")

            // An unchanged return may reuse the foreground reply with either setting.
            var reads = chat.captures + chat.rechecks
            await c.handleFocusUpdate(b)
            XCTAssertEqual(chat.captures + chat.rechecks, reads, "Focusing B must not capture it")
            await c.handleFocusUpdate(a)
            await c.pollCaptureIfNeeded()
            XCTAssertGreaterThan(chat.captures + chat.rechecks, reads)
            XCTAssertEqual(c.activeGhostText, "choice 1")
            XCTAssertEqual(c.currentBundle?.topicSummary, "", "preparation: \(preparation)")
            XCTAssertEqual(chat.requests.count, 1, "preparation: \(preparation)")

            chat.page = .init(messages: [.init("Which restaurant should we try?", author: .other, id: "one")])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertEqual(chat.requests.count, 2)

            reads = chat.captures + chat.rechecks
            await c.handleFocusUpdate(b)
            XCTAssertEqual(chat.captures + chat.rechecks, reads, "Focusing B must not capture it")
            chat.page = film
            await c.handleFocusUpdate(a)
            await c.pollCaptureIfNeeded()
            XCTAssertGreaterThan(chat.captures + chat.rechecks, reads)
            XCTAssertEqual(chat.requests.count, 3, "A superseded revision needs a fresh reply; preparation: \(preparation)")
            XCTAssertEqual(c.activeGhostText, "choice 3")
        }
    }

    @MainActor func testCompletedInAppReturnRestoresSuggestionsWithoutAmbientMetadata() async {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
        defer { c.clearMemory() }
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        chat.beforeReply = { now.withLock { $0 = Date(timeIntervalSince1970: 240) } }
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        chat.beforeReply = nil
        XCTAssertEqual(c.activeGhostText, "choice 1")

        let reads = chat.captures + chat.rechecks
        await c.handleFocusUpdate(b)
        XCTAssertEqual(chat.captures + chat.rechecks, reads)
        XCTAssertNil(c.currentBundle)
        now.withLock { $0 = Date(timeIntervalSince1970: 241) }
        await c.handleFocusUpdate(a)
        XCTAssertNil(c.activeDisplayedToken)
        await c.pollCaptureIfNeeded()
        XCTAssertGreaterThan(chat.captures + chat.rechecks, reads)
        XCTAssertEqual(c.activeGhostText, "choice 1")
        XCTAssertEqual(c.activeDisplayedToken?.focusToken, a.focusToken)
        XCTAssertEqual(c.currentBundle?.topicSummary, "")
        XCTAssertEqual(chat.requests.count, 1)
    }

    @MainActor func testCompletedInAppReturnUsesOriginalTicketDeadlineRatherThanCompletionTime() async {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
        defer { c.clearMemory() }
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        chat.beforeReply = { now.withLock { $0 = Date(timeIntervalSince1970: 240) } }
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        chat.beforeReply = nil
        XCTAssertEqual(c.activeGhostText, "choice 1")
        XCTAssertEqual(chat.requests.count, 1)

        let reads = chat.captures + chat.rechecks
        await c.handleFocusUpdate(b)
        XCTAssertEqual(chat.captures + chat.rechecks, reads)
        now.withLock { $0 = Date(timeIntervalSince1970: 301) }
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        XCTAssertGreaterThan(chat.captures + chat.rechecks, reads)
        XCTAssertEqual(chat.requests.count, 2, "The ticket started at 0 and expired at 300, despite finishing at 240")
        XCTAssertEqual(c.activeGhostText, "choice 2")
        XCTAssertEqual(c.preparedReplyCount, 0)
    }

    @MainActor func testRepeatedInAppReturnRejoinsPrimaryWithVerifiedPreviewWithoutRenewingLifetime() async {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let chat = ReturnChat(), local = ReturnChat()
        local.replyPrefix = "preview"
        let c = chat.coordinator(localPreview: local, clock: { now.withLock { $0 } })
        c.config.temporaryLocalReplies = true
        c.allowsLocalPreparation = { true }
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        var operations: [ReturnChatCapture] = []
        defer {
            c.clearMemory()
            chat.release()
            local.release()
            operations.forEach { $0.task.cancel() }
        }
        chat.hold = true
        await c.handleFocusUpdate(a)
        operations.append(ReturnChatCapture(c, name: "Original primary request finished"))
        let started = await waitFor("Primary request held with its local preview displayed") {
            chat.waiting != nil && c.showingTemporaryReply
        }
        if started {
            XCTAssertEqual(c.activeGhostText, "preview 1")
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(local.requests.count, 1)
            XCTAssertEqual(c.activeDisplayedToken?.focusToken, a.focusToken)

            for second in [60, 299] {
                let reads = chat.captures + chat.rechecks
                await c.handleFocusUpdate(b)
                XCTAssertEqual(chat.captures + chat.rechecks, reads, "Focusing B must not capture it")
                XCTAssertNil(c.currentBundle)
                XCTAssertNil(c.activeDisplayedToken)
                now.withLock { $0 = Date(timeIntervalSince1970: TimeInterval(second)) }
                await c.handleFocusUpdate(a)
                XCTAssertNil(c.activeDisplayedToken, "Returning needs a fresh page check")
                operations.append(ReturnChatCapture(c, name: "Return at \(second) finished"))
                _ = await waitFor("Return at \(second) verified the preview while the primary was pending") {
                    chat.captures + chat.rechecks > reads && c.showingTemporaryReply
                }
                XCTAssertTrue(c.isGenerating)
                XCTAssertTrue(c.showingTemporaryReply)
                XCTAssertEqual(c.activeGhostText, "preview 1")
                XCTAssertEqual(c.activeDisplayedToken?.focusToken, a.focusToken)
                XCTAssertTrue(c.latestComposerPatch === chat.patch)
                XCTAssertEqual(c.currentBundle?.topicSummary, "")
                XCTAssertNotNil(chat.waiting)
                XCTAssertEqual(chat.requests.count, 1, "Returning must rejoin the same primary")
                XCTAssertEqual(local.requests.count, 1, "Returning must reuse the verified preview")
                XCTAssertEqual(c.requestCount, 1)
                XCTAssertEqual(c.localModelRequestCount, 1)
            }
        }

        now.withLock { $0 = Date(timeIntervalSince1970: 301) }
        chat.release()
        let finished = await XCTWaiter.fulfillment(of: operations.map(\.finished), timeout: 2)
        XCTAssertEqual(finished, .completed, "All original and rejoined operations must finish after the primary is released")
        XCTAssertNil(chat.waiting)
        XCTAssertNil(c.activeGhostText, "Repeated returns must not extend the original 300-second deadline")
        XCTAssertNil(c.currentBundle)
        XCTAssertFalse(c.isBusy)
        XCTAssertFalse(c.showingTemporaryReply)
        XCTAssertNil(c.lastErrorMessage)

        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(c.activeGhostText, "choice 2")
    }

    @MainActor func testEditedTurnWithSameIDCannotRestoreHeldTemporaryPreviewOrToken() async {
        let chat = ReturnChat(), local = ReturnChat()
        local.replyPrefix = "preview"
        let c = chat.coordinator(localPreview: local)
        c.config.temporaryLocalReplies = true
        c.allowsLocalPreparation = { true }
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        var operations: [ReturnChatCapture] = []
        defer {
            c.clearMemory()
            chat.release()
            local.release()
            operations.forEach { $0.task.cancel() }
        }
        chat.hold = true
        await c.handleFocusUpdate(a)
        operations.append(ReturnChatCapture(c, name: "Original edited-turn request finished"))
        let started = await waitFor("Original primary held with a verified temporary preview") {
            chat.waiting != nil && c.showingTemporaryReply && c.activeDisplayedToken != nil
        }
        if started {
            XCTAssertEqual(c.activeGhostText, "preview 1")
            let oldToken = c.activeDisplayedToken
            XCTAssertEqual(oldToken?.focusToken, a.focusToken)
            let reads = chat.captures + chat.rechecks
            await c.handleFocusUpdate(b)
            XCTAssertEqual(chat.captures + chat.rechecks, reads)
            XCTAssertNil(c.currentBundle)
            XCTAssertNil(c.activeDisplayedToken)

            var returnedTexts: [String] = []
            let subscription = c.$currentBundle.sink { bundle in
                returnedTexts += bundle?.suggestions.map(\.text) ?? []
            }
            defer { subscription.cancel() }
            chat.page = .init(messages: [.init("Which restaurant should we try?", author: .other, id: "one")])
            await c.handleFocusUpdate(a)
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.activeDisplayedToken)
            operations.append(ReturnChatCapture(c, name: "Edited turn's fresh request finished"))
            _ = await waitFor("Edited turn received a new primary reply before the old request was released") {
                chat.requests.count == 2 && c.activeGhostText == "choice 2" && !c.isBusy
            }
            XCTAssertGreaterThan(chat.captures + chat.rechecks, reads)
            XCTAssertEqual(chat.requests.count, 2)
            XCTAssertTrue(chat.requests.last?.ocrTranscript.contains("Which restaurant should we try?") == true)
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertEqual(c.activeDisplayedToken?.focusToken, a.focusToken)
            XCTAssertNotEqual(c.activeDisplayedToken, oldToken)
            XCTAssertEqual(c.preparedReplyCount, 0)

            chat.release()
            let finished = await XCTWaiter.fulfillment(of: operations.map(\.finished), timeout: 2)
            XCTAssertEqual(finished, .completed)
            XCTAssertEqual(chat.cancelled, 1)
            XCTAssertFalse(returnedTexts.contains("preview 1"), "The edited turn must never flash the old preview")
            XCTAssertFalse(returnedTexts.contains("choice 1"))
            XCTAssertEqual(c.activeGhostText, "choice 2", "The cancelled primary must not overwrite the new reply")
            XCTAssertNotEqual(c.activeDisplayedToken, oldToken)
        } else {
            chat.release()
            let finished = await XCTWaiter.fulfillment(of: operations.map(\.finished), timeout: 2)
            XCTAssertEqual(finished, .completed)
        }
    }

    @MainActor func testClearingOrDisablingPreparationWhileAwayDiscardsPendingAndCompletedReplies() async {
        for disable in [false, true] {
            for completeWhileAway in [false, true] {
                let chat = ReturnChat(), local = ReturnChat()
                local.replyPrefix = "preview"
                let c = chat.coordinator(localPreview: local)
                c.config.temporaryLocalReplies = true
                c.allowsLocalPreparation = { true }
                let a = composerFixture()
                var operations: [ReturnChatCapture] = []
                defer {
                    c.clearMemory()
                    chat.release()
                    local.release()
                    operations.forEach { $0.task.cancel() }
                }
                chat.hold = true
                await c.handleFocusUpdate(a)
                let original = ReturnChatCapture(c, name: "Original cleared request finished")
                operations.append(original)
                let started = await waitFor("Primary held with a verified temporary preview before leaving") {
                    chat.waiting != nil && c.showingTemporaryReply && c.activeDisplayedToken != nil
                }
                guard started else {
                    chat.release()
                    let finished = await XCTWaiter.fulfillment(of: [original.finished], timeout: 2)
                    XCTAssertEqual(finished, .completed)
                    continue
                }
                let oldToken = c.activeDisplayedToken
                let reads = chat.captures + chat.rechecks
                c.leaveForAnotherApp()
                XCTAssertEqual(chat.captures + chat.rechecks, reads)
                XCTAssertNil(c.currentBundle)
                XCTAssertNil(c.activeDisplayedToken)
                if completeWhileAway {
                    chat.release()
                    let finished = await XCTWaiter.fulfillment(of: [original.finished], timeout: 2)
                    XCTAssertEqual(finished, .completed)
                }
                if disable {
                    c.config.conversation.prepareRecentReplies = false
                } else {
                    c.clearMemory()
                }
                if !completeWhileAway {
                    chat.release()
                    let finished = await XCTWaiter.fulfillment(of: [original.finished], timeout: 2)
                    XCTAssertEqual(finished, .completed)
                }
                XCTAssertEqual(chat.cancelled, completeWhileAway ? 0 : 1)
                XCTAssertEqual(chat.captures + chat.rechecks, reads, "Clearing while away must not read a chat")
                XCTAssertNil(c.activeSnapshot)
                XCTAssertNil(c.currentBundle)
                XCTAssertNil(c.activeDisplayedToken)

                var returnedTexts: [String] = []
                let subscription = c.$currentBundle.sink { bundle in
                    returnedTexts += bundle?.suggestions.map(\.text) ?? []
                }
                defer { subscription.cancel() }
                await c.handleFocusUpdate(a)
                XCTAssertNil(c.activeDisplayedToken)
                let returning = ReturnChatCapture(c, name: "Fresh request after clearing finished")
                operations.append(returning)
                let finished = await XCTWaiter.fulfillment(of: [returning.finished], timeout: 2)
                XCTAssertEqual(finished, .completed)
                XCTAssertGreaterThan(chat.captures + chat.rechecks, reads)
                XCTAssertEqual(chat.requests.count, 2, "disable: \(disable), completed: \(completeWhileAway)")
                XCTAssertEqual(c.activeGhostText, "choice 2", "Ordinary foreground requests must remain available")
                XCTAssertEqual(c.activeDisplayedToken?.focusToken, a.focusToken)
                XCTAssertNotEqual(c.activeDisplayedToken, oldToken)
                XCTAssertFalse(returnedTexts.contains("preview 1"))
                XCTAssertFalse(returnedTexts.contains("choice 1"))
                XCTAssertEqual(c.preparedReplyCount, 0)
                XCTAssertNil(c.lastErrorMessage)
            }
        }
    }

    @MainActor func testCompletedReplyRestoredNearExpiryCannotRenewDeadlineThroughMatchingDraftSuffix() async {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
        defer { c.clearMemory() }
        let a = composerFixture()
        XCTAssertTrue(c.config.conversation.continueWhileTyping)
        chat.beforeReply = { now.withLock { $0 = Date(timeIntervalSince1970: 240) } }
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        chat.beforeReply = nil
        XCTAssertEqual(c.activeGhostText, "choice 1")
        let firstReads = chat.captures + chat.rechecks
        c.leaveForAnotherApp()
        XCTAssertEqual(chat.captures + chat.rechecks, firstReads)
        now.withLock { $0 = Date(timeIntervalSince1970: 299) }
        await c.handleFocusUpdate(a)
        XCTAssertNil(c.activeDisplayedToken)
        await c.pollCaptureIfNeeded()
        XCTAssertGreaterThan(chat.captures + chat.rechecks, firstReads)
        XCTAssertEqual(c.activeGhostText, "choice 1")
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertEqual(c.preparedReplyCount, 1)

        let prefix = "choi"
        XCTAssertTrue(c.currentBundle?.suggestions.first?.text.hasPrefix(prefix) == true)
        let draft = FocusedComposerSnapshot(
            focusToken: a.focusToken, bundleIdentifier: a.bundleIdentifier, appName: a.appName,
            windowTitle: a.windowTitle, windowID: a.windowID, windowFrameAX: a.windowFrameAX,
            inputFrameAX: a.inputFrameAX, contentFrameAX: a.contentFrameAX,
            caretFrameAX: CGRect(x: 220, y: 530, width: 1, height: 12), axRole: a.axRole,
            isSecureField: false, isEmpty: false, draft: prefix, placeholderValue: a.placeholderValue,
            processID: a.processID)
        let returnReads = chat.captures + chat.rechecks
        now.withLock { $0 = Date(timeIntervalSince1970: 301) }
        await c.handleFocusUpdate(draft)
        XCTAssertFalse(c.canReuseTypingCandidates, "Restoring at 299 must not extend the original deadline at 300")
        XCTAssertNil(c.activeDisplayedToken)
        await c.pollCaptureIfNeeded()
        XCTAssertGreaterThan(chat.captures + chat.rechecks, returnReads, "The matching draft still requires a fresh page read")
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(chat.requests.last?.draftPrefix, prefix)
        XCTAssertEqual(c.activeGhostText, "choice 2")
        XCTAssertEqual(c.preparedReplyCount, 1, "An expired prepared reply must not be restored again")
    }

    @MainActor func testInterruptedStartNeverReachesProvider() async {
        for path in ["departure", "permission", "notification"] {
            let chat = ReturnChat()
            let now = Date()
            let replies = PreparedReplies(clock: { now })
            let ticket = PreparedReplies.Ticket(chat: "a", revision: "1", expires: now.addingTimeInterval(30))
            let task = replies.start(ticket, provider: chat, request: Self.request,
                                     localDelay: path == "departure" ? nil : .zero,
                                     permitsBackgroundStart: {
                if path == "permission" { replies.clear() }
                return true
            }, didStart: {
                if path == "notification" { replies.markAnswered(chat: "a", incoming: "1") }
            })
            if path == "departure" { replies.leave() }
            do {
                _ = try await task.value
                XCTFail("Interrupted start returned a reply: \(path)")
            } catch {
                XCTAssertTrue(error is CancellationError)
            }
            XCTAssertTrue(chat.requests.isEmpty, path)
            XCTAssertFalse(replies.mayRestore(chat: "a"))
        }
    }

    @MainActor func testOnlyUncancelledAwayProviderFailuresAreReported() async {
        for path in ["foreground", "departure", "delayed", "cancelled", "providerCancellation"] {
            let chat = ReturnChat()
            chat.failuresRemaining = 1
            if path == "providerCancellation" { chat.failure = CancellationError() }
            let now = Date(timeIntervalSince1970: 0)
            let replies = PreparedReplies(clock: { now })
            defer { replies.clear() }
            let ticket = PreparedReplies.Ticket(chat: "a", revision: "1", expires: now.addingTimeInterval(30))
            var failures: [Error] = []
            chat.beforeReply = {
                if path == "departure" || path == "cancelled" { replies.leave() }
                if path == "cancelled" { replies.cancelPending() }
            }
            let task = replies.start(ticket, provider: chat, request: Self.request,
                                     localDelay: path == "delayed" || path == "providerCancellation" ? .zero : nil,
                                     permitsBackgroundStart: { true },
                                     onAwayFailure: { failures.append($0) })
            do {
                _ = try await task.value
                XCTFail("The failing provider returned a reply: \(path)")
            } catch {
                if path == "providerCancellation" {
                    XCTAssertTrue(error is CancellationError)
                } else {
                    XCTAssertEqual((error as? URLError)?.code, .timedOut, path)
                }
            }
            XCTAssertEqual(chat.requests.count, 1, path)
            XCTAssertEqual(failures.count, path == "departure" || path == "delayed" ? 1 : 0, path)
            if let failure = failures.first { XCTAssertEqual((failure as? URLError)?.code, .timedOut, path) }
            XCTAssertFalse(replies.mayRestore(chat: "a"), path)
        }
    }

    @MainActor func testTwoForegroundFailuresWhileAwayStopAutomaticReturnsForTheSameTurn() async {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
        chat.failuresRemaining = 2
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        var operations: [ReturnChatCapture] = []
        defer {
            c.clearMemory()
            chat.release()
            operations.forEach { $0.task.cancel() }
        }
        for attempt in 1...2 {
            let started = XCTestExpectation(description: "Foreground attempt \(attempt) started")
            chat.didBeginRequest = { started.fulfill() }
            chat.hold = true
            await c.handleFocusUpdate(a)
            let capture = ReturnChatCapture(c, name: "Detached foreground attempt \(attempt) finished")
            operations.append(capture)
            let began = await XCTWaiter.fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(began, .completed)
            guard began == .completed else { return }
            XCTAssertEqual(chat.requests.count, attempt)
            let reads = chat.captures + chat.rechecks
            await c.handleFocusUpdate(b)
            XCTAssertEqual(chat.captures + chat.rechecks, reads)
            XCTAssertEqual(c.activeSnapshot?.focusToken, b.focusToken)
            chat.release()
            let finished = await XCTWaiter.fulfillment(of: [capture.finished], timeout: 2)
            XCTAssertEqual(finished, .completed)
            guard finished == .completed else { return }
            XCTAssertEqual(chat.cancelled, 0, "Preparation must let A's foreground request finish while B is active")
            XCTAssertNil(c.lastErrorMessage, "A's failure must not appear in B")
            XCTAssertNil(c.currentBundle)
            XCTAssertFalse(c.isBusy)
            now.withLock { $0.addTimeInterval(10) }
        }
        chat.didBeginRequest = nil
        for _ in 0..<3 {
            await c.handleFocusUpdate(a)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2, "An unchanged return must respect the exhausted retry limit")
            XCTAssertNil(c.activeGhostText)
            c.leaveForAnotherApp()
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2, "Departure must not restart the exhausted turn")
            now.withLock { $0.addTimeInterval(10) }
        }
        chat.page = .init(messages: [.init("Which film should we watch?", author: .other, id: "two")])
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 3, "A genuinely new incoming message gets a fresh retry limit")
        XCTAssertEqual(c.activeGhostText, "choice 3")
        XCTAssertNil(c.lastErrorMessage)
    }

    @MainActor func testTwoDelayedLocalPreparationFailuresStopAutomaticReturnsAndDeparture() async {
        let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
        let chat = ReturnChat(), c = chat.coordinator(local: true, clock: { now.withLock { $0 } })
        chat.failuresRemaining = 2
        c.allowsLocalPreparation = { true }
        c.config.conversation.localEmptyDelay = 0.5
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        var operations: [ReturnChatCapture] = []
        defer {
            c.clearMemory()
            chat.release()
            operations.forEach { $0.task.cancel() }
        }
        for attempt in 1...2 {
            await c.handleFocusUpdate(a)
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(c.awaitingDebounce)
            XCTAssertEqual(chat.requests.count, attempt - 1, "The local request must begin only after departure")
            let reads = chat.captures + chat.rechecks
            now.withLock { $0.addTimeInterval(0.6) }
            let started = XCTestExpectation(description: "Delayed local attempt \(attempt) started")
            chat.didBeginRequest = { started.fulfill() }
            chat.hold = true
            c.leaveForAnotherApp()
            let began = await XCTWaiter.fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(began, .completed)
            guard began == .completed else { return }
            XCTAssertNil(c.activeSnapshot)
            XCTAssertEqual(chat.captures + chat.rechecks, reads, "Preparation must use the already verified page")
            XCTAssertEqual(chat.requests.count, attempt)

            await c.handleFocusUpdate(a)
            let capture = ReturnChatCapture(c, name: "Rejoined local attempt \(attempt) finished")
            operations.append(capture)
            let rejoined = await waitFor("The return rejoined local attempt \(attempt)") {
                c.isGenerating && chat.captures + chat.rechecks > reads
            }
            guard rejoined else { return }
            XCTAssertEqual(chat.requests.count, attempt, "Returning must rejoin the delayed local request")
            await c.handleFocusUpdate(b)
            chat.release()
            let finished = await XCTWaiter.fulfillment(of: [capture.finished], timeout: 2)
            XCTAssertEqual(finished, .completed)
            guard finished == .completed else { return }
            XCTAssertEqual(c.activeSnapshot?.focusToken, b.focusToken)
            XCTAssertNil(c.lastErrorMessage, "A's local preparation failure must not appear in B")
            XCTAssertNil(c.currentBundle)
            XCTAssertFalse(c.isBusy)
            XCTAssertEqual(chat.cancelled, 0)
            now.withLock { $0.addTimeInterval(10) }
        }
        chat.didBeginRequest = nil
        for _ in 0..<3 {
            await c.handleFocusUpdate(a)
            await c.pollCaptureIfNeeded()
            XCTAssertFalse(c.awaitingDebounce, "An exhausted turn must not schedule another local request")
            now.withLock { $0.addTimeInterval(0.6) }
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2)
            c.leaveForAnotherApp()
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2, "Departure must not prepare the exhausted turn again")
            now.withLock { $0.addTimeInterval(10) }
        }
        chat.page = .init(messages: [.init("Which film should we watch?", author: .other, id: "two")])
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        XCTAssertTrue(c.awaitingDebounce, "A genuinely new message may schedule local generation")
        now.withLock { $0.addTimeInterval(0.6) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 3)
        XCTAssertEqual(c.activeGhostText, "choice 3")
        XCTAssertNil(c.lastErrorMessage)
    }

    @MainActor func testRejoiningKeepsOriginalExpiryThroughCompletionAndStorage() async throws {
        for expireDuringRequest in [false, true] {
            let now = OSAllocatedUnfairLock(initialState: Date())
            let chat = ReturnChat()
            let replies = PreparedReplies(clock: { now.withLock { $0 } })
            let end = now.withLock { $0.addingTimeInterval(10) }
            let original = PreparedReplies.Ticket(chat: "a", revision: "1", expires: end)
            var lookup: PreparedReplies.Ticket? = .init(chat: "a", revision: "1", expires: end.addingTimeInterval(20))
            chat.beforeReply = {
                replies.leave()
                XCTAssertNotNil(replies.rejoin(&lookup))
                if expireDuringRequest { now.withLock { $0 = end } }
            }
            let task = replies.start(original, provider: chat, request: Self.request)
            do {
                let result = try await task.value
                XCTAssertFalse(expireDuringRequest)
                let ticket = try XCTUnwrap(lookup)
                XCTAssertEqual(ticket.expires, end)
                replies.store(result, for: ticket)
                XCTAssertNotNil(replies.ready(for: ticket))
                now.withLock { $0 = end }
                XCTAssertNil(replies.ready(for: ticket))
            } catch is CancellationError {
                XCTAssertTrue(expireDuringRequest)
            }
            XCTAssertFalse(replies.mayRestore(chat: "a"))
            XCTAssertEqual(chat.requests.count, 1)
        }
    }

    @MainActor func testCancelledReturnCannotOverwriteReplacementForNextTurn() async throws {
        let now = Date()
        let replies = PreparedReplies(clock: { now })
        let old = ReturnChat(), next = ReturnChat()
        let first = PreparedReplies.Ticket(chat: "a", revision: "1", expires: now.addingTimeInterval(30))
        let second = PreparedReplies.Ticket(chat: "a", revision: "2", expires: first.expires)
        var replacement: Task<SuggestionBundle, Error>?
        old.beforeReply = {
            replies.leave()
            replies.markAnswered(chat: "a", incoming: "1")
            replacement = replies.start(second, provider: next, request: Self.request, localDelay: .zero,
                                        permitsBackgroundStart: { true })
        }
        let task = replies.start(first, provider: old, request: Self.request)
        do {
            _ = try await task.value
            XCTFail("The cancelled backend returned a stale reply")
        } catch is CancellationError {}
        let current = try XCTUnwrap(replacement)
        _ = try await current.value
        XCTAssertEqual(old.cancelled, 1)
        XCTAssertEqual(next.requests.count, 1)
        XCTAssertTrue(replies.isAnswered(chat: "a", incoming: "1"))
        XCTAssertFalse(replies.isAnswered(chat: "a", incoming: "2"))
        XCTAssertNil(replies.ready(for: first))
        XCTAssertNotNil(replies.ready(for: second))
    }

    @MainActor func testExpiredEntriesDoNotDisplaceLiveRepliesOrAnswersBeforeTimerFires() {
        let now = OSAllocatedUnfairLock(initialState: Date())
        let replies = PreparedReplies(clock: { now.withLock { $0 } })
        let first = now.withLock { $0 }
        let bundle = SuggestionBundle(suggestions: [.init(text: "yes", tone: "casual")])
        for i in 0...PreparedReplies.capacity {
            if i == PreparedReplies.capacity { now.withLock { $0.addTimeInterval(3) } }
            let end = first.addingTimeInterval(i == 1 ? 3 : 30)
            replies.store(bundle, for: .init(chat: "chat \(i)", revision: "r", expires: end))
            replies.markAnswered(chat: "answered", incoming: "\(i)", confirmBy: i == 1 ? end : nil)
        }
        XCTAssertTrue(replies.mayRestore(chat: "chat 0"))
        XCTAssertFalse(replies.mayRestore(chat: "chat 1"))
        XCTAssertTrue(replies.isAnswered(chat: "answered", incoming: "0"))
        XCTAssertFalse(replies.isAnswered(chat: "answered", incoming: "1"))
        replies.markAnswered(chat: "answered", incoming: "new")
        XCTAssertFalse(replies.isAnswered(chat: "answered", incoming: "0"))
        XCTAssertTrue(replies.isAnswered(chat: "answered", incoming: "2"))
    }

    @MainActor func testEarlierAnsweredTurnStaysQuietWhenChatRollsBack() async throws {
        let chat = ReturnChat(), c = chat.coordinator()
        let first = try XCTUnwrap(chat.page)
        let sent = ChatMessage("done", author: .me, id: "mine")
        for post in [first.messages, [ChatMessage("Second question?", author: .other, id: "two")]] {
            chat.page = .init(messages: post + [sent])
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            c.leaveForAnotherApp()
        }
        chat.page = first
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertTrue(chat.requests.isEmpty)
    }

    @MainActor func testInitialModelLoadRequiresAutomaticLocalRepliesAndReadsNoChat() {
        let chat = ReturnChat(), c = chat.coordinator(local: true)
        c.config.conversation.prepareRecentReplies = false
        c.allowsLocalPreparation = { true }
        XCTAssertTrue(c.shouldLoadLocalModelAfterSetup)
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        c.config.isEnabled = false
        XCTAssertFalse(c.shouldLoadLocalModelAfterSetup)
        c.config.isEnabled = true
        c.config.conversation.automaticSuggestions = false
        XCTAssertFalse(c.shouldLoadLocalModelAfterSetup)
        c.config.conversation.automaticSuggestions = true
        c.allowsLocalPreparation = { false }
        XCTAssertFalse(c.shouldLoadLocalModelAfterSetup)
        c.allowsLocalPreparation = { true }
        c.config.usesLocalModel = false
        c.config.temporaryLocalReplies = true
        XCTAssertFalse(c.shouldLoadLocalModelAfterSetup)
        c.config.usesLocalModel = true
        c.config.enabledApps = []
        XCTAssertFalse(c.shouldLoadLocalModelAfterSetup)
        XCTAssertEqual(chat.captures, 0)
        XCTAssertTrue(chat.requests.isEmpty)
    }

    @MainActor func testWorkerStartupOnlyOverlapsAProbableRequest() async {
        let chat = ReturnChat(), c = chat.coordinator(local: true)
        c.allowsLocalPreparation = { true }
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        c.config.conversation.instantSuggestions = true
        chat.page = .init(messages: [.init("hi", author: .other)])
        await c.handleFocusUpdate(composerFixture())
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        XCTAssertTrue(chat.requests.isEmpty)
        c.config.conversation.localEmptyDelay = 0.5
        chat.page = .init(messages: [.init("What would you change about your commute?", author: .other)])
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        XCTAssertTrue(c.awaitingDebounce)
        XCTAssertTrue(c.shouldPrewarmLocalModel)
        c.config.conversation.instantSuggestions = false
        c.config.conversation.localEmptyDelay = 0
        await c.handleFocusUpdate(composerFixture())
        XCTAssertTrue(c.shouldPrewarmLocalModel)
        c.allowsLocalPreparation = { false }
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1, "Manual and foreground inference stay available")
        c.leaveForAnotherApp()
        c.allowsLocalPreparation = { true }
        await c.handleFocusUpdate(composerFixture())
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.preparedReplyCount, 1)
        XCTAssertEqual(chat.requests.count, 1)
    }

    @MainActor func testMemoryPressureSuspendsSetupAndForegroundPrewarmingUntilRelief() async {
        let chat = ReturnChat(), c = chat.coordinator(local: true)
        c.allowsLocalPreparation = { true }
        defer { c.clearMemory() }
        let config = c.config
        XCTAssertTrue(c.shouldLoadLocalModelAfterSetup)
        await c.handleFocusUpdate(composerFixture())
        XCTAssertTrue(c.shouldPrewarmLocalModel)

        c.setMemoryPressure(true)
        c.setMemoryPressure(true)
        XCTAssertFalse(c.shouldLoadLocalModelAfterSetup)
        XCTAssertFalse(c.shouldPrewarmLocalModel)
        c.setMemoryPressure(false)
        XCTAssertTrue(c.shouldLoadLocalModelAfterSetup)
        XCTAssertTrue(c.shouldPrewarmLocalModel)
        XCTAssertEqual(c.config, config)
        XCTAssertEqual(chat.captures, 0)
        XCTAssertTrue(chat.requests.isEmpty)
    }

    @MainActor func testReleaseDuringModelCallFinishesSilentlyAndRebindsTabOnlyAfterCheckingPage() async throws {
        for local in [true, false] {
            let chat = ReturnChat(), c = chat.coordinator(local: local)
            let task = try await chat.startSlowRequest(c)
            let reads = chat.captures
            c.leaveForAnotherApp()
            XCTAssertNil(c.activeSnapshot)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertNil(c.latestComposerPatch)
            XCTAssertNil(c.contextSummary)
            chat.release()
            await task.value
            XCTAssertEqual(chat.captures, reads)
            XCTAssertEqual(chat.cancelled, 0)
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.currentBundle)
            let next = composerFixture()
            await c.handleFocusUpdate(next)
            XCTAssertNil(c.activeDisplayedToken)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.captures, reads + 1)
            XCTAssertEqual(c.activeGhostText, "choice 1")
            XCTAssertTrue(c.latestComposerPatch === chat.patch)
            XCTAssertEqual(c.activeDisplayedToken?.focusToken, next.focusToken)
            XCTAssertTrue(c.currentBundle?.topicSummary.isEmpty == true)
            XCTAssertEqual(c.preparedReplyCount, 1)
            XCTAssertEqual(c.localModelRequestCount, local ? 1 : 0)
            XCTAssertEqual(c.requestCount, local ? 0 : 1)
            let token = try XCTUnwrap(c.activeDisplayedToken)
            chat.page = .init(messages: [.init("Which film should we watch?", author: .other, id: "two")])
            let accepted = await c.acceptDisplayedSuggestion(token)
            XCTAssertFalse(accepted)
            XCTAssertTrue(chat.inserted.isEmpty)
        }
    }

    @MainActor func testReturningWhilePendingJoinsOnlyOneRequestAndRepeatsFinalCheck() async throws {
        for changed in [false, true] {
            let chat = ReturnChat(), c = chat.coordinator()
            c.config.minimumRequestIntervalSeconds = 60
            let old = try await chat.startSlowRequest(c)
            c.leaveForAnotherApp()
            await c.handleFocusUpdate(composerFixture())
            let next = Task { await c.pollCaptureIfNeeded() }
            for _ in 0..<500 where !c.isGenerating { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(c.isGenerating)
            XCTAssertNil(c.activeGhostText)
            if changed { chat.page = .init(messages: [.init("other plans?", author: .other, id: "two")]) }
            chat.release()
            await old.value
            await next.value
            XCTAssertEqual(c.activeGhostText, changed ? nil : "choice 1")
            XCTAssertEqual(c.requestCount, 1)
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.preparedReplyCount, changed ? 0 : 1)
        }
    }

    @MainActor func testReturningCannotRenewAnInFlightReplyOrDelayTheNextRequest() async throws {
        for expiresDuringGeneration in [false, true] {
            let start = Date()
            let now = OSAllocatedUnfairLock(initialState: start)
            let end = start.addingTimeInterval(PreparedReplies.lifetime)
            let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
            let original = try await chat.startSlowRequest(c)
            c.leaveForAnotherApp()
            now.withLock { $0 = end.addingTimeInterval(-2) }
            await c.handleFocusUpdate(composerFixture())
            let returning = Task { await c.pollCaptureIfNeeded() }
            for _ in 0..<500 where !c.isGenerating { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertTrue(c.isGenerating)
            if expiresDuringGeneration { now.withLock { $0 = end } }
            chat.release()
            await original.value
            await returning.value
            XCTAssertEqual(c.activeGhostText, expiresDuringGeneration ? nil : "choice 1")
            XCTAssertNil(c.lastErrorMessage)
            XCTAssertFalse(c.isBusy)
            XCTAssertEqual(chat.requests.count, 1)
            c.leaveForAnotherApp()
            now.withLock { $0 = end }
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertEqual(chat.requests.count, 2)
        }
    }

    @MainActor func testEditingAndPrivacyChangesCancelWorkEvenWhenBackendIgnoresCancellation() async throws {
        for path in 0...7 {
            let chat = ReturnChat(), c = chat.coordinator()
            let request = try await chat.startSlowRequest(c)
            if path != 0 { c.leaveForAnotherApp() }
            switch path {
            case 0:
                let token = try XCTUnwrap(c.activeSnapshot?.focusToken)
                await c.handleFocusUpdate(composerFixture(focusToken: token, empty: false))
            case 1: c.clearMemory()
            case 2: c.pause(); c.resume()
            case 3: await c.handleFocusUpdate(composerFixture(secure: true))
            case 4: c.setPermissionsRequired(accessibility: false, screenRecording: true)
            case 5: c.config.conversation.matchMyStyle.toggle()
            case 6: c.discardPreparedReplies()
            default: await c.handleFocusUpdate(composerFixture(privateWindow: true))
            }
            chat.release()
            await request.value
            XCTAssertEqual(chat.cancelled, 1)
            XCTAssertNil(c.currentBundle)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertEqual(c.preparedReplyCount, 0)
        }
    }

    @MainActor func testChangingDiscordServerNamesDropsLateRepliesAndPersistsOnlyTheNewScope() async throws {
        let names = ["123456789012345678": ["Sky"]]
        for remove in [false, true] {
            let chat = ReturnChat(), c = chat.coordinator()
            if remove { c.config.conversation.discordServerNames = names }
            let pending = try await chat.startSlowRequest(c)
            c.leaveForAnotherApp()
            let updated = remove ? [:] : names
            c.config.conversation.discordServerNames = updated
            chat.release()
            await pending.value
            XCTAssertEqual(chat.cancelled, 1)
            XCTAssertNil(c.activeSnapshot)
            XCTAssertNil(c.activeGhostText)
            XCTAssertEqual(c.preparedReplyCount, 0)
            let saved = try JSONEncoder().encode(c.config)
            let reloaded = try JSONDecoder().decode(AutospeakConfig.self, from: saved)
            XCTAssertEqual(reloaded.conversation.discordServerNames, updated)
            let next = AutospeakCoordinator(config: reloaded, backend: chat, capturer: chat, inserter: chat)
            XCTAssertNil(next.activeSnapshot)
            XCTAssertEqual(next.preparedReplyCount, 0)
            await next.handleFocusUpdate(composerFixture())
            await next.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2)
            XCTAssertEqual(next.activeGhostText, "choice 2")
        }
    }

    @MainActor func testTypingDuringReturnOnlyReusesAnExactPrefixAfterFreshRead() async throws {
        for path in 0...4 {
            let chat = ReturnChat(), c = chat.coordinator()
            let field = composerFixture()
            await c.handleFocusUpdate(field)
            await c.pollCaptureIfNeeded()
            c.leaveForAnotherApp()
            if path == 2 { chat.page = .init(messages: [.init("Another question", author: .other)]) }
            if path == 3 { chat.page = .init(messages: chat.page!.messages + [.init("done", author: .me)]) }
            if path == 4 { c.config.conversation.continueWhileTyping = false }
            let draft = path == 1 ? "otherwise " : "choi"
            let next = FocusedComposerSnapshot(
                bundleIdentifier: field.bundleIdentifier, appName: field.appName, windowTitle: field.windowTitle,
                windowID: field.windowID, windowFrameAX: field.windowFrameAX, inputFrameAX: field.inputFrameAX,
                caretFrameAX: CGRect(x: 220, y: 530, width: 1, height: 12), axRole: field.axRole,
                isSecureField: false, isEmpty: false, draft: draft, placeholderValue: "iMessage", processID: field.processID)
            await c.handleFocusUpdate(next)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.preparedReplyCount, path == 0 ? 1 : 0)
            if path == 0 {
                XCTAssertEqual(c.activeGhostText, "ce 1")
                XCTAssertEqual(chat.requests.count, 1)
                XCTAssertEqual(chat.captures, 2)
            } else if path == 4 {
                XCTAssertNil(c.activeGhostText)
                XCTAssertEqual(chat.requests.count, 1)
            } else {
                XCTAssertEqual(chat.requests.count, 2)
                XCTAssertEqual(chat.requests.last?.draftPrefix, draft)
            }
        }
    }

    @MainActor func testNoReusingDraftScreenTextSensitiveTurnAmbiguousRouteOrExpiredEntry() async throws {
        for path in 0...8 {
            let now = OSAllocatedUnfairLock(initialState: Date())
            let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
            var snapshot = composerFixture()
            switch path {
            case 0: c.config.conversation.prepareRecentReplies = false
            case 1: chat.page = nil
            case 2: chat.page = .init(messages: [.init("verification code 123456", author: .other)])
            case 3: snapshot = composerFixture(title: "Messages")
            case 4: snapshot = composerFixture("com.google.Chrome", url: "https://www.instagram.com/direct/inbox/")
            case 5: snapshot = composerFixture("com.hnc.Discord", url: nil)
            case 6:
                snapshot = .init(bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Friends", windowID: 42,
                                 windowFrameAX: snapshot.windowFrameAX, inputFrameAX: snapshot.inputFrameAX,
                                 caretFrameAX: CGRect(x: 220,y: 530,width: 1,height: 12), axRole: "AXTextField", isSecureField: false,
                                 isEmpty: false, draft: "yes ", placeholderValue: "iMessage", processID: 1234)
            default: break
            }
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1, "path \(path)")
            c.leaveForAnotherApp()
            if path == 7 { now.withLock { $0.addTimeInterval(301) } }
            if path == 8 { c.config.conversation.historyMinutes = 15 }
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2, "path \(path)")
            XCTAssertEqual(c.preparedReplyCount, 0)
        }
    }

    @MainActor func testNoReuseAfterSendChangedTargetEditOrDifferentChat() async {
        for path in 0...4 {
            let chat = ReturnChat(), c = chat.coordinator()
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            c.leaveForAnotherApp()
            if path == 0 { chat.page = .init(messages: [.init("Which film should we watch?", author: .other, id: "two")]) }
            if path == 1 { chat.page = .init(messages: [.init("Which play should we watch?", author: .other, id: "one")]) }
            if path == 2 { chat.page = .init(messages: chat.page!.messages + [.init("already answered", author: .me)]) }
            if path == 3 { chat.page = .init(messages: []) }
            await c.handleFocusUpdate(composerFixture(title: path == 4 ? "Another conversation" : "Friends"))
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, path == 2 || path == 3 ? nil : "choice 2")
            XCTAssertEqual(c.preparedReplyCount, 0)
        }
    }

    @MainActor func testPreparationIsBoundedAndManualRefreshBypassesIt() async {
        let chat = ReturnChat(), c = chat.coordinator()
        for i in 0...8 {
            await c.handleFocusUpdate(composerFixture(title: "chat \(i)"))
            await c.pollCaptureIfNeeded()
            c.leaveForAnotherApp()
        }
        await c.handleFocusUpdate(composerFixture(title: "chat 0"))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "choice 10")
        c.leaveForAnotherApp()
        await c.handleFocusUpdate(composerFixture(title: "chat 8"))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "choice 9")
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "choice 11")
        c.leaveForAnotherApp()
        await c.handleFocusUpdate(composerFixture(title: "chat 8"))
        await c.pollCaptureIfNeeded()
        XCTAssertNotEqual(c.activeGhostText, "choice 9")
    }

    @MainActor func testRecentUseAffectsEvictionButNeverExtendsRetention() async {
        let now = OSAllocatedUnfairLock(initialState: Date())
        let chat = ReturnChat(), c = chat.coordinator(clock: { now.withLock { $0 } })
        func visit(_ i: Int) async -> String? {
            c.leaveForAnotherApp()
            await c.handleFocusUpdate(composerFixture(title: "chat \(i)"))
            await c.pollCaptureIfNeeded()
            return c.activeGhostText
        }
        for i in 0..<8 { _ = await visit(i) }
        now.withLock { $0.addTimeInterval(240) }
        let first = await visit(0)
        _ = await visit(8)
        let frequent = await visit(0)
        let evicted = await visit(1)
        XCTAssertEqual(first, "choice 1")
        XCTAssertEqual(frequent, first)
        XCTAssertEqual(evicted, "choice 10")
        now.withLock { $0.addTimeInterval(61) }
        let expired = await visit(0)
        XCTAssertEqual(expired, "choice 11")
    }

    @MainActor func testCorrectedSpeakerAndUnidentifiedTailInvalidatePreparedWork() async {
        for sameName in [true, false] {
            let chat = ReturnChat(), c = chat.coordinator()
            let post = ChatMessage("how about tomorrow?", author: .participant("one"), id: "post")
            chat.page = .init(messages: [post])
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            c.leaveForAnotherApp()
            if sameName {
                chat.page = .init(messages: [post, .init("unidentified", author: .unknown)])
            } else {
                chat.page = .init(messages: [.init(post.text, author: .participant("two"), id: post.id)])
            }
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.preparedReplyCount, 0)
            XCTAssertNotEqual(c.activeGhostText, "choice 1")
        }
    }

    @MainActor func testAnsweredTurnStaysQuietAcrossAppSwitchAndVanishingOutgoingBubble() async throws {
        let chat = ReturnChat(), c = chat.coordinator()
        let original = try XCTUnwrap(chat.page)
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        chat.page = .init(messages: original.messages + [.init("already replied", author: .me, id: "mine")])
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNil(c.activeGhostText)
        c.leaveForAnotherApp()
        chat.page = original
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertEqual(chat.requests.count, 1)
        chat.page = .init(messages: [.init("Which film should we watch?", author: .other, id: "another")])
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertEqual(c.activeGhostText, "choice 2")
    }

    @MainActor func testQuickGlanceCanPrepareLocallyButNeverStartsCodexAfterDeparture() async throws {
        for mode in ["local", "remote", "power", "clear", "lowPowerAfterLeaving"] {
            let chat = ReturnChat(), c = chat.coordinator(local: mode != "remote")
            c.allowsLocalPreparation = { mode != "power" }
            c.config.debounceSeconds = 0.04
            c.config.conversation.localEmptyDelay = 0.04
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(c.awaitingDebounce)
            XCTAssertEqual(chat.requests.count, 0)
            let reads = chat.captures
            c.leaveForAnotherApp()
            if mode == "clear" { c.clearMemory() }
            if mode == "lowPowerAfterLeaving" { c.allowsLocalPreparation = { false } }
            // The background task can start its own delay after this test
            // suspends. Wait for the request rather than racing its timer.
            if mode == "local" {
                let until = ContinuousClock.now + .seconds(3)
                while chat.requests.isEmpty && ContinuousClock.now < until {
                    try await Task.sleep(for: .milliseconds(10))
                }
            } else {
                try await Task.sleep(for: .milliseconds(120))
            }
            XCTAssertNil(c.activeSnapshot)
            XCTAssertNil(c.currentBundle)
            XCTAssertEqual(c.requestCount, 0)
            XCTAssertEqual(chat.captures, reads)
            XCTAssertEqual(chat.requests.count, mode == "local" ? 1 : 0)
            if mode == "local" {
                let request = try XCTUnwrap(chat.requests.first)
                XCTAssertNil(request.screenshotPNGData)
                XCTAssertNil(request.draftPrefix)
                XCTAssertEqual(request.windowTitle, "")
                XCTAssertEqual(c.localModelRequestCount, 1)
                await c.handleFocusUpdate(composerFixture())
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeGhostText, "choice 1")
                XCTAssertEqual(c.preparedReplyCount, 1)
                XCTAssertEqual(chat.requests.count, 1)
            }
        }
    }

    @MainActor func testSteadyPageDoesNotWakeObserversButChangedTurnStillDoes() async throws {
        let chat = ReturnChat(), c = chat.coordinator()
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        var changes = 0
        let subscription = c.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        for _ in 0..<50 { await c.pollCaptureIfNeeded() }
        XCTAssertEqual(changes, 0)
        XCTAssertEqual(c.activeDisplayedToken, token)
        chat.page = .init(messages: [.init("something new", author: .other)])
        await c.pollCaptureIfNeeded()
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(c.activeGhostText, "choice 2")
    }

    @MainActor func testMemoryPressureKeepsVisibleReplyButDropsInactiveResults() async {
        let chat = ReturnChat(), c = chat.coordinator()
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        c.releaseUnusedMemory()
        XCTAssertEqual(c.activeGhostText, "choice 1")
        c.leaveForAnotherApp()
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "choice 2")
    }

    @MainActor func testElevatedMemoryPressureKeepsDisplayedReplyUsableAndDropsInactiveResults() async throws {
        let chat = ReturnChat(), c = chat.coordinator()
        c.allowsLocalPreparation = { true }
        defer { c.clearMemory() }
        let a = composerFixture(), b = composerFixture(title: "Another conversation")
        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        await c.handleFocusUpdate(b)
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        let bundle = c.currentBundle, epoch = c.memoryClearEpoch

        c.setMemoryPressure(true)
        XCTAssertEqual(c.activeGhostText, "choice 2")
        XCTAssertEqual(c.activeDisplayedToken, token)
        XCTAssertEqual(c.currentBundle, bundle)
        XCTAssertEqual(c.activeSnapshot, b)
        XCTAssertTrue(c.latestComposerPatch === chat.patch)
        XCTAssertEqual(c.memoryClearEpoch, epoch)
        let accepted = await c.acceptDisplayedSuggestion(token)
        XCTAssertTrue(accepted)
        XCTAssertEqual(chat.inserted, ["choice 2"])

        await c.handleFocusUpdate(a)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "choice 3")
        XCTAssertEqual(chat.requests.count, 3)
    }

    @MainActor func testElevatedMemoryPressurePreservesForegroundRequestsAndManualRefresh() async throws {
        for local in [false, true] {
            let chat = ReturnChat(), c = chat.coordinator(local: local)
            c.allowsLocalPreparation = { true }
            defer { c.clearMemory(); chat.release() }
            let request = try await chat.startSlowRequest(c)
            let epoch = c.memoryClearEpoch
            c.setMemoryPressure(true)
            XCTAssertTrue(c.isGenerating)
            XCTAssertEqual(c.memoryClearEpoch, epoch)
            chat.release()
            await request.value
            XCTAssertEqual(chat.cancelled, 0)
            XCTAssertEqual(c.activeGhostText, "choice 1")
            XCTAssertNil(c.lastErrorMessage)

            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(chat.requests.count, 2)
            XCTAssertEqual(chat.requests.map(\.isLocalPreview), [false, false])
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertEqual(chat.cancelled, 0)
        }
    }

    @MainActor func testMemoryPressurePreservesAnsweredTurnSuppressionThroughRelief() async throws {
        for pressureBeforeAnswer in [false, true] {
            let chat = ReturnChat(), c = chat.coordinator()
            c.allowsLocalPreparation = { true }
            defer { c.clearMemory() }
            let original = try XCTUnwrap(chat.page)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            if pressureBeforeAnswer { c.setMemoryPressure(true) }
            chat.page = .init(messages: original.messages + [.init("already replied", author: .me, id: "mine")])
            await c.pollCaptureIfNeeded(incomingHint: true)
            if !pressureBeforeAnswer { c.setMemoryPressure(true) }
            chat.page = original
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNil(c.activeGhostText)
            XCTAssertEqual(chat.requests.count, 1)

            for elevated in [true, false] {
                c.setMemoryPressure(elevated)
                c.leaveForAnotherApp()
                await c.handleFocusUpdate(composerFixture())
                await c.pollCaptureIfNeeded()
                XCTAssertNil(c.activeGhostText)
                XCTAssertEqual(chat.requests.count, 1)
            }
            chat.page = .init(messages: [.init("Which film should we watch?", author: .other, id: "two")])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(c.activeGhostText, "choice 2")
        }
    }

    @MainActor func testMemoryPressureBlocksDeparturePreparationAndAllowsItAgainAfterRelief() async throws {
        for pressureBeforeDeparture in [false, true] {
            let now = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 0))
            let chat = ReturnChat(), c = chat.coordinator(local: true, clock: { now.withLock { $0 } })
            c.allowsLocalPreparation = { true }
            c.config.conversation.localEmptyDelay = 0.5
            defer { c.clearMemory() }
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(c.awaitingDebounce)
            now.withLock { $0.addTimeInterval(0.6) }
            let blocked = XCTestExpectation(description: "Pressure prevents optional local preparation")
            blocked.isInverted = true
            chat.didBeginRequest = { blocked.fulfill() }
            if pressureBeforeDeparture { c.setMemoryPressure(true) }
            c.leaveForAnotherApp()
            if !pressureBeforeDeparture { c.setMemoryPressure(true) }
            let reads = chat.captures + chat.rechecks
            let quiet = await XCTWaiter.fulfillment(of: [blocked], timeout: 0.1)
            XCTAssertEqual(quiet, .completed)
            XCTAssertTrue(chat.requests.isEmpty)
            XCTAssertEqual(c.localModelRequestCount, 0)
            XCTAssertEqual(chat.captures + chat.rechecks, reads)

            chat.didBeginRequest = nil
            c.setMemoryPressure(false)
            XCTAssertTrue(c.config.conversation.prepareRecentReplies)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(c.awaitingDebounce)
            now.withLock { $0.addTimeInterval(0.6) }
            c.leaveForAnotherApp()
            let prepared = await waitFor("Local preparation resumes after pressure relief") { chat.requests.count == 1 }
            guard prepared else { return }
            XCTAssertNil(c.activeSnapshot)
            XCTAssertNil(c.currentBundle)
            XCTAssertEqual(c.localModelRequestCount, 1)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 1")
            XCTAssertEqual(c.preparedReplyCount, 1)
            XCTAssertEqual(chat.requests.count, 1)
        }
    }

    @MainActor func testMemoryPressureBlocksOptionalPreviewButPreservesItOnceDisplayed() async throws {
        let chat = ReturnChat(), local = ReturnChat()
        local.replyPrefix = "preview"
        let c = chat.coordinator(localPreview: local)
        c.config.temporaryLocalReplies = true
        c.allowsLocalPreparation = { true }
        defer { c.clearMemory(); chat.release(); local.release() }
        c.setMemoryPressure(true)
        let blocked = XCTestExpectation(description: "Pressure prevents optional preview generation")
        blocked.isInverted = true
        local.didBeginRequest = { blocked.fulfill() }
        let first = try await chat.startSlowRequest(c)
        let quiet = await XCTWaiter.fulfillment(of: [blocked], timeout: 0.1)
        XCTAssertEqual(quiet, .completed)
        XCTAssertTrue(local.requests.isEmpty)
        XCTAssertFalse(c.showingTemporaryReply)
        chat.release()
        await first.value
        XCTAssertEqual(c.activeGhostText, "choice 1")

        local.didBeginRequest = nil
        c.setMemoryPressure(false)
        chat.page = .init(messages: [.init("Which restaurant should we try?", author: .other, id: "two")])
        let next = try await chat.startSlowRequest(c)
        let previewed = await waitFor("Optional preview resumes after pressure relief") { c.showingTemporaryReply }
        if previewed {
            let token = try XCTUnwrap(c.activeDisplayedToken)
            XCTAssertEqual(c.activeGhostText, "preview 1")
            c.setMemoryPressure(true)
            XCTAssertTrue(c.showingTemporaryReply)
            XCTAssertEqual(c.activeGhostText, "preview 1")
            XCTAssertEqual(c.activeDisplayedToken, token)
            XCTAssertTrue(c.isGenerating)
        }
        chat.release()
        await next.value
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(local.requests.count, 1)
        XCTAssertEqual(local.requests.first?.isLocalPreview, true)
        XCTAssertEqual(chat.cancelled, 0)
        XCTAssertEqual(c.activeGhostText, "choice 2")
    }

    @MainActor func testAnsweredChatStaysQuietUntilTheNextIncomingMessage() async throws {
        let chat = ReturnChat(), c = chat.coordinator()
        let first = try XCTUnwrap(chat.page?.messages)
        let sent = first + [.init("done", author: .me)]
        chat.page = .init(messages: sent)
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        var changes = 0
        let subscription = c.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }
        for _ in 0..<50 { await c.pollCaptureIfNeeded() }
        XCTAssertEqual(changes, 0)
        XCTAssertNil(c.activeGhostText)
        XCTAssertEqual(chat.requests.count, 0)
        chat.page = .init(messages: sent + [.init("Which film should we watch?", author: .other, id: "two")])
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "choice 1")
        XCTAssertGreaterThan(changes, 0)
        XCTAssertEqual(chat.requests.count, 1)
    }
}
