import Combine
import XCTest
@testable import AutospeakCore

@MainActor private final class IncomingSupersessionFixture: SuggestionBackend, WindowContextCapturing, TextInserting {
    var page = ConversationPage(messages: [])
    var readError: AutospeakError?
    var reads = 0
    var requests: [SuggestionRequest] = []
    var inserts: [String] = []
    var reply = "stale reply to A"
    var onRequest: (() -> Void)?
    var suspended: CheckedContinuation<Void, Never>?

    func beginRequest(_ coordinator: AutospeakCoordinator) async -> Task<Void, Never>? {
        let started = XCTestExpectation(description: "First message reached the model")
        onRequest = { started.fulfill() }
        let task = Task { await coordinator.pollCaptureIfNeeded() }
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 2)
        onRequest = nil
        guard result == .completed else {
            task.cancel()
            suspended?.resume()
            suspended = nil
            XCTFail("First request did not begin")
            return nil
        }
        return task
    }

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        let response = reply
        if let onRequest {
            await withCheckedContinuation { suspended = $0; onRequest() }
        }
        // Deliberately return even after cancellation to exercise the stale-result guard.
        return .init(suggestions: [.init(text: response, tone: "")])
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        reads += 1
        if let readError { throw readError }
        return .init(transcript: "", page: page)
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        inserts.append(text)
        return true
    }
}

final class IncomingSupersessionTests: XCTestCase {
    private enum LatestRead: CaseIterable { case incoming, outgoing, unavailable, privacyBlocked }

    @MainActor private func setLatestRead(_ latest: LatestRead, on chat: IncomingSupersessionFixture) {
        switch latest {
        case .incoming:
            chat.page = .init(messages: [.init("where should we meet tomorrow?", author: .other, id: "c")])
        case .outgoing:
            chat.page = .init(messages: [.init("good night", author: .other, id: "b"),
                                        .init("sleep well", author: .me, id: "sent")])
        case .unavailable:
            chat.readError = .captureUnavailable("List unavailable")
        case .privacyBlocked:
            chat.readError = .privacyBlocked("Simulated private conversation")
        }
    }

    @MainActor private func restoreAccessIfNeeded(_ latest: LatestRead, coordinator: AutospeakCoordinator,
                                                  field: FocusedComposerSnapshot) async {
        guard latest == .privacyBlocked else {
            XCTAssertEqual(coordinator.activeSnapshot, field)
            return
        }
        // Once access is denied the next poll must wait for the tracker's
        // fresh focus check, even if the very same editor is still open.
        XCTAssertNil(coordinator.activeSnapshot)
        XCTAssertNil(coordinator.contextSummary)
        XCTAssertNil(coordinator.currentBundle)
        XCTAssertFalse(coordinator.awaitingReplyVerification)
        await coordinator.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNil(coordinator.activeDisplayedToken)
        await coordinator.handleFocusUpdate(field)
    }

    @MainActor func testHintedPollRechecksIncomingThatSupersededAnOutstandingModelCall() async {
        for latest in LatestRead.allCases {
            let chat = IncomingSupersessionFixture()
            chat.page = .init(messages: [.init("what do you think of the new story?", author: .other, id: "a")])
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                         backend: chat, capturer: chat, inserter: chat)
            let field = composerFixture()
            var visibleTexts: [String] = []
            let visibility = c.$isGhostVisible.sink { visible in
                if visible, let text = c.currentBundle?.suggestions.first?.text { visibleTexts.append(text) }
            }
            defer { visibility.cancel() }
            await c.handleFocusUpdate(field)
            guard let pendingA = await chat.beginRequest(c) else { return }

            chat.page = .init(messages: [.init("good night", author: .other, id: "b")])
            await c.checkIncomingWhileGenerating()
            XCTAssertFalse(c.isGenerating, "\(latest)")
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.activeDisplayedToken)

            setLatestRead(latest, on: chat)
            chat.reply = "reply to C"
            let readsBeforePoll = chat.reads
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertGreaterThan(chat.reads, readsBeforePoll, "The hint must re-read the unchanged composer: \(latest)")
            if latest == .incoming {
                XCTAssertEqual(chat.requests.map(\.ocrTranscript),
                               ["[Other] what do you think of the new story?", "[Other] where should we meet tomorrow?"])
                XCTAssertEqual(c.activeGhostText, "reply to C")
                XCTAssertNotNil(c.activeDisplayedToken)
            } else {
                XCTAssertEqual(chat.requests.count, 1, "B must never reach the model: \(latest)")
                XCTAssertNil(c.activeGhostText)
                XCTAssertNil(c.activeDisplayedToken)
                XCTAssertTrue(visibleTexts.isEmpty, "\(latest)")
            }
            let tokenBeforeLateA = c.activeDisplayedToken
            chat.suspended?.resume()
            chat.suspended = nil
            await pendingA.value
            XCTAssertEqual(c.activeDisplayedToken, tokenBeforeLateA, "\(latest)")
            XCTAssertTrue(visibleTexts.allSatisfy { $0 == "reply to C" }, "\(visibleTexts), \(latest)")
            if latest != .incoming {
                let action = await c.handleKeyEvent(.tab(modifiers: []))
                XCTAssertEqual(action, .passThrough)
            }
            XCTAssertTrue(chat.inserts.isEmpty, "\(latest)")

            if latest != .incoming {
                chat.readError = nil
                setLatestRead(.incoming, on: chat)
                await restoreAccessIfNeeded(latest, coordinator: c, field: field)
                await c.pollCaptureIfNeeded(incomingHint: true)
            }
            XCTAssertEqual(chat.requests.map(\.ocrTranscript),
                           ["[Other] what do you think of the new story?", "[Other] where should we meet tomorrow?"], "\(latest)")
            XCTAssertEqual(c.activeGhostText, "reply to C", "\(latest)")
            XCTAssertEqual(c.activeSnapshot, field, "The composer must stay identical")
            XCTAssertTrue(visibleTexts.allSatisfy { $0 == "reply to C" }, "\(visibleTexts), \(latest)")
            XCTAssertTrue(chat.inserts.isEmpty)
        }
    }

    @MainActor func testValidIncomingCheckDoesNotReplaceFinalModelVerification() async {
        for latest in LatestRead.allCases {
            let chat = IncomingSupersessionFixture()
            chat.page = .init(messages: [.init("what do you think of the new story?", author: .other, id: "a")])
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                         backend: chat, capturer: chat, inserter: chat)
            let field = composerFixture()
            var visibleTexts: [String] = []
            let visibility = c.$isGhostVisible.sink { visible in
                if visible, let text = c.currentBundle?.suggestions.first?.text { visibleTexts.append(text) }
            }
            defer { visibility.cancel() }
            await c.handleFocusUpdate(field)
            guard let pendingA = await chat.beginRequest(c) else { return }

            let readsBeforeCheck = chat.reads
            await c.checkIncomingWhileGenerating()
            XCTAssertGreaterThan(chat.reads, readsBeforeCheck)
            XCTAssertTrue(c.isGenerating, "The first incoming check is valid")
            let readsBeforeFinish = chat.reads
            setLatestRead(latest, on: chat)
            chat.suspended?.resume()
            chat.suspended = nil
            await pendingA.value
            XCTAssertGreaterThan(chat.reads, readsBeforeFinish, "Completion needs an independent read: \(latest)")
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertNil(c.activeGhostText, "\(latest)")
            XCTAssertNil(c.activeDisplayedToken, "\(latest)")
            XCTAssertTrue(visibleTexts.isEmpty, "A must never flash: \(visibleTexts), \(latest)")
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: nil)
            XCTAssertTrue(chat.inserts.isEmpty)

            chat.readError = nil
            chat.reply = "reply to C"
            setLatestRead(.incoming, on: chat)
            await restoreAccessIfNeeded(latest, coordinator: c, field: field)
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(chat.requests.map(\.ocrTranscript),
                           ["[Other] what do you think of the new story?", "[Other] where should we meet tomorrow?"], "\(latest)")
            XCTAssertEqual(c.activeGhostText, "reply to C", "\(latest)")
            XCTAssertEqual(c.activeSnapshot, field)
            XCTAssertEqual(visibleTexts, ["reply to C"], "\(latest)")
            XCTAssertTrue(chat.inserts.isEmpty)
        }
    }
}
