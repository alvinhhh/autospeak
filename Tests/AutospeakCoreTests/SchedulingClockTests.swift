import CoreGraphics
import os
import XCTest
@testable import AutospeakCore

private struct SchedulingTestClocks: Sendable {
    static let wallStart = Date(timeIntervalSince1970: 1_000_000)
    static let elapsedStart = Date(timeIntervalSince1970: 10_000)
    let wall = OSAllocatedUnfairLock(initialState: SchedulingTestClocks.wallStart)
    let elapsed = OSAllocatedUnfairLock(initialState: SchedulingTestClocks.elapsedStart)

    func setWallOffset(_ seconds: TimeInterval) {
        wall.withLock { $0 = Self.wallStart.addingTimeInterval(seconds) }
    }

    func setElapsed(_ seconds: TimeInterval) {
        elapsed.withLock { $0 = Self.elapsedStart.addingTimeInterval(seconds) }
    }
}

@MainActor private final class SchedulingChat: SuggestionBackend, WindowContextCapturing, TextInserting {
    var page = ConversationPage(messages: [.init("Which film should we watch?", author: .other, id: "one")])
    var requests: [SuggestionRequest] = []
    var reads = 0
    var failNextRequest = false
    var failNextRead = false
    let patch = CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                          space: CGColorSpaceCreateDeviceRGB(),
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        if failNextRequest {
            failNextRequest = false
            throw AutospeakError.codexTimedOut
        }
        let reply = request.draftPrefix.map { $0 + " later" } ?? "choice \(requests.count)"
        return .init(suggestions: [.init(text: reply, tone: "")])
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        try read()
    }

    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        try read()
    }

    private func read() throws -> CapturedWindowContext {
        reads += 1
        if failNextRead {
            failNextRead = false
            throw AutospeakError.captureUnavailable("Test capture failure")
        }
        return .init(transcript: "Screen text", page: page, composerBackgroundPatch: patch)
    }

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool { true }
}

final class SchedulingClockTests: XCTestCase {
    private func configuration(debounce: TimeInterval = 0, minimum: TimeInterval = 0) -> AutospeakConfig {
        var config = AutospeakConfig(debounceSeconds: debounce, minimumRequestIntervalSeconds: minimum)
        config.conversation.instantSuggestions = false
        return config
    }

    @MainActor private func coordinator(_ config: AutospeakConfig, chat: SchedulingChat,
                                         clocks: SchedulingTestClocks) -> AutospeakCoordinator {
        AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                             clock: { clocks.wall.withLock { $0 } },
                             schedulingClock: { clocks.elapsed.withLock { $0 } })
    }

    @MainActor private func assertDelay(_ seconds: TimeInterval, for coordinator: AutospeakCoordinator,
                                        clocks: SchedulingTestClocks,
                                        file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(coordinator.nextRequestDelay, seconds, accuracy: 0.000_001, file: file, line: line)
        let wall = clocks.wall.withLock { $0 }
        XCTAssertEqual(coordinator.nextRequestDate.timeIntervalSince(wall), seconds,
                       accuracy: 0.000_001, file: file, line: line)
    }

    @MainActor func testCloudFailureRetriesAfterFiveElapsedSecondsDespiteWallClockJumps() async {
        for wallJump in [-3_600.0, 3_600.0] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat()
            chat.failNextRequest = true
            let c = coordinator(configuration(), chat: chat, clocks: clocks)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertNotNil(c.lastErrorMessage)
            assertDelay(5, for: c, clocks: clocks)

            clocks.setWallOffset(wallJump)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1)
            assertDelay(5, for: c, clocks: clocks)

            clocks.setElapsed(4)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1)
            assertDelay(1, for: c, clocks: clocks)

            clocks.setElapsed(5)
            assertDelay(0, for: c, clocks: clocks)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2)
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertNil(c.lastErrorMessage)
            clocks.setElapsed(50)
            assertDelay(0, for: c, clocks: clocks)
        }
    }

    @MainActor func testCaptureFailureCooldownUsesElapsedTime() async {
        for wallJump in [-3_600.0, 3_600.0] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat()
            chat.failNextRead = true
            let c = coordinator(configuration(minimum: 3), chat: chat, clocks: clocks)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.reads, 1)
            XCTAssertTrue(chat.requests.isEmpty)
            assertDelay(3, for: c, clocks: clocks)

            clocks.setWallOffset(wallJump)
            clocks.setElapsed(2)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.reads, 1)
            assertDelay(1, for: c, clocks: clocks)

            clocks.setElapsed(3)
            await c.pollCaptureIfNeeded()
            XCTAssertGreaterThan(chat.reads, 1)
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.activeGhostText, "choice 1")
        }
    }

    @MainActor func testDebounceAndDeadlineProjectionUseElapsedTime() async {
        for wallJump in [-3_600.0, 3_600.0] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat()
            let c = coordinator(configuration(debounce: 2), chat: chat, clocks: clocks)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(c.awaitingDebounce)
            assertDelay(2, for: c, clocks: clocks)

            clocks.setWallOffset(wallJump)
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(chat.requests.isEmpty)
            assertDelay(2, for: c, clocks: clocks)

            clocks.setElapsed(1)
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(chat.requests.isEmpty)
            assertDelay(1, for: c, clocks: clocks)

            clocks.setElapsed(2)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.activeGhostText, "choice 1")
            XCTAssertFalse(c.awaitingDebounce)
        }
    }

    @MainActor func testExplicitWallClockAlsoSchedulesWhenNoSchedulingClockIsProvided() async {
        let clocks = SchedulingTestClocks(), chat = SchedulingChat()
        let c = AutospeakCoordinator(config: configuration(debounce: 2), backend: chat,
                                     capturer: chat, inserter: chat,
                                     clock: { clocks.wall.withLock { $0 } })
        await c.handleFocusUpdate(composerFixture())
        await c.pollCaptureIfNeeded()
        assertDelay(2, for: c, clocks: clocks)
        clocks.setWallOffset(1)
        await c.pollCaptureIfNeeded()
        XCTAssertTrue(chat.requests.isEmpty)
        assertDelay(1, for: c, clocks: clocks)
        clocks.setWallOffset(2)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertEqual(c.activeGhostText, "choice 1")
    }

    @MainActor func testDraftReadsCoalesceUntilElapsedCheckInterval() async {
        for wallJump in [-3_600.0, 3_600.0] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat(), focus = UUID()
            var config = configuration(debounce: 2)
            config.conversation.continueWhileTyping = true
            config.conversation.refreshSeconds = 1.5
            let c = coordinator(config, chat: chat, clocks: clocks)
            await c.handleFocusUpdate(draft("i might", focus: focus))
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.reads, 1)
            XCTAssertTrue(chat.requests.isEmpty)

            await c.handleFocusUpdate(draft("i might go", focus: focus))
            clocks.setWallOffset(wallJump)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.reads, 1)
            clocks.setElapsed(1)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.reads, 1)

            clocks.setElapsed(1.5)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.reads, 2)
            XCTAssertTrue(chat.requests.isEmpty)
            clocks.setElapsed(2)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.activeGhostText, " later")
        }
    }

    @MainActor func testReturnConfirmationExpiresAfterElapsedTime() async {
        for wallJump in [-3_600.0, 3_600.0] {
            for elapsed in [2.0, 4.0] {
                let clocks = SchedulingTestClocks(), chat = SchedulingChat(), focus = UUID()
                var config = configuration()
                config.conversation.continueWhileTyping = true
                let c = coordinator(config, chat: chat, clocks: clocks)
                await c.handleFocusUpdate(draft(nil, focus: focus))
                await c.pollCaptureIfNeeded()
                XCTAssertNotNil(c.activeDisplayedToken)
                await c.handleFocusUpdate(draft("my answer", focus: focus))
                await c.handleKeyEvent(.returnOrEnter)

                clocks.setWallOffset(wallJump)
                clocks.setElapsed(elapsed)
                await c.handleFocusUpdate(draft(nil, focus: focus))
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeDisplayedToken != nil, elapsed >= 3,
                               "wall jump \(wallJump), elapsed \(elapsed)")
            }
        }
    }

    @MainActor func testPreparedReplyLifetimeUsesElapsedTime() async {
        for wallJump in [-3_600.0, 3_600.0] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat()
            var config = configuration()
            config.conversation.prepareRecentReplies = true
            let c = coordinator(config, chat: chat, clocks: clocks)
            let snapshot = composerFixture()
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 1")
            c.leaveForAnotherApp()

            clocks.setWallOffset(wallJump)
            clocks.setElapsed(PreparedReplies.lifetime - 1)
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 1")
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.preparedReplyCount, 1)
            c.leaveForAnotherApp()

            clocks.setElapsed(PreparedReplies.lifetime + 1)
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 2")
            XCTAssertEqual(chat.requests.count, 2)
            XCTAssertEqual(c.preparedReplyCount, 1)
            c.clearMemory()
        }
    }

    @MainActor func testPreparedReplyCannotOutliveEitherHistoryDeadline() async {
        for (elapsed, wall, expected) in [(1.0, 1.0, "choice 1" as String?),
                                         (1.0, 3.0, nil), (3.0, -10.0, "choice 2")] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat()
            let sent = SchedulingTestClocks.wallStart.addingTimeInterval(-58)
            chat.page = .init(messages: [.init("still there?", author: .other, sentAt: sent, id: "last")])
            var config = configuration()
            config.conversation.historyMinutes = 1
            config.conversation.prepareRecentReplies = true
            let c = coordinator(config, chat: chat, clocks: clocks)
            let snapshot = composerFixture()
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "choice 1")
            c.leaveForAnotherApp()
            clocks.setElapsed(elapsed)
            clocks.setWallOffset(wall)
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, expected)
            XCTAssertEqual(c.preparedReplyCount, expected == "choice 1" ? 1 : 0)
            XCTAssertEqual(chat.requests.count, expected == "choice 2" ? 2 : 1)
            c.clearMemory()
        }
    }

    @MainActor func testHistoryWindowFiltersMessageTimestampsAgainstWallTime() async throws {
        for elapsedOffset in [0.0, 2_000_000.0] {
            let clocks = SchedulingTestClocks(), chat = SchedulingChat()
            clocks.setElapsed(elapsedOffset)
            let now = SchedulingTestClocks.wallStart
            let old = ChatMessage("old message outside the window", author: .other,
                                  sentAt: now.addingTimeInterval(-61), id: "old")
            let recent = ChatMessage("recent message inside the window", author: .other,
                                     sentAt: now.addingTimeInterval(-30), id: "recent")
            let current = ChatMessage("current message", author: .other, sentAt: now, id: "current")
            chat.page = .init(messages: [old, recent, current])
            var config = configuration()
            config.conversation.historyMinutes = 1
            let c = coordinator(config, chat: chat, clocks: clocks)
            await c.handleFocusUpdate(composerFixture())
            await c.pollCaptureIfNeeded()
            let first = try XCTUnwrap(chat.requests.first)
            XCTAssertFalse(first.ocrTranscript.contains(old.text))
            XCTAssertTrue(first.ocrTranscript.contains(recent.text))
            XCTAssertTrue(first.ocrTranscript.contains(current.text))

            clocks.setWallOffset(61)
            let next = ChatMessage("new message after the wall deadline", author: .other,
                                   sentAt: now.addingTimeInterval(61), id: "next")
            chat.page = .init(messages: [old, recent, current, next])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(chat.requests.count, 2)
            let latest = try XCTUnwrap(chat.requests.last)
            XCTAssertFalse(latest.ocrTranscript.contains(old.text))
            XCTAssertFalse(latest.ocrTranscript.contains(recent.text))
            XCTAssertFalse(latest.ocrTranscript.contains(current.text))
            XCTAssertTrue(latest.ocrTranscript.contains(next.text))
        }
    }

    private func draft(_ text: String?, focus: UUID) -> FocusedComposerSnapshot {
        .init(focusToken: focus, bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Friend",
              windowID: 42, windowFrameAX: CGRect(x: 0, y: 0, width: 600, height: 400),
              inputFrameAX: CGRect(x: 90, y: 340, width: 480, height: 30),
              caretFrameAX: CGRect(x: 195, y: 345, width: 0, height: 20), axRole: "AXTextField",
              isSecureField: false, isEmpty: text == nil, draft: text,
              placeholderValue: "iMessage", processID: 1234)
    }
}
