import Combine
import os
import XCTest
@testable import AutospeakCore

@MainActor private final class FormattedEditor: TextInserting {
    var edits: [String] = []
    var didEdit: (() async -> Void)?
    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        XCTFail("The same key must never be replayed")
        return false
    }
    func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult {
        edits.append(text)
        await didEdit?()
        return .editorChanged
    }
}

@MainActor private final class ChatFixture: SuggestionBackend, WindowContextCapturing, TextInserting {
    var requests: [SuggestionRequest] = []
    var inserts: [String] = []
    var captures: [Bool] = []
    var transcriptToReturn = "OTP: 123456"
    var page: ConversationPage?
    var isolatedImage = false
    var patch: CGImage?
    var textChecks = 0
    var shouldFailNextCapture = false
    var shouldFailNextRequest = false
    var shouldFailNextInsert = false
    var onRequest: (() -> Void)?
    var onCapture: (() -> Void)?
    var onInsert: (() -> Void)?
    var modelReply: String?
    var alternative = "hey"
    var holdCapture = false
    var captureContinuation: CheckedContinuation<Void, Never>?
    var suspended: CheckedContinuation<Void, Never>?

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        if let onRequest {
            await withCheckedContinuation { suspended = $0; onRequest() }
        }
        if shouldFailNextRequest {
            shouldFailNextRequest = false
            throw AutospeakError.invalidModelResponse("Simulated request failure")
        }
        return .init(suggestions: [.init(text: modelReply ?? "hi", tone: ""), .init(text: alternative, tone: "")])
    }

    func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
        captures.append(includePNGData)
        onCapture?()
        if holdCapture { await withCheckedContinuation { captureContinuation = $0 } }
        if shouldFailNextCapture {
            shouldFailNextCapture = false
            throw AutospeakError.captureUnavailable("Simulated capture failure")
        }
        return .init(transcript: transcriptToReturn, page: page, screenshotPNGData: Data([1]),
                     screenshotIsIncomingOnly: isolatedImage, composerBackgroundPatch: patch)
    }

    func recheckText(for snapshot: FocusedComposerSnapshot) async throws -> CapturedWindowContext {
        if patch == nil { return try await captureContext(for: snapshot, includePNGData: false) }
        textChecks += 1
        return .init(transcript: transcriptToReturn, page: page)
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
    @MainActor func testTypingBeforeAnyReplyCoalescesReadsUntilHintOrPause() async throws {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let chat = ChatFixture()
        let focus = UUID()
        chat.page = .init(messages: [.init("is there room for one more?", author: .other)])
        chat.patch = try XCTUnwrap(CGContext(data: nil, width: 6, height: 6, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        var config = AutospeakConfig(debounceSeconds: 2)
        config.conversation.continueWhileTyping = true
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        for index in 1...24 {
            let draft = String("i need to check with someone".prefix(index))
            await c.handleFocusUpdate(draftSnapshot(draft, id: focus))
            await c.pollCaptureIfNeeded()
        }
        XCTAssertEqual(chat.captures.count, 1)
        XCTAssertEqual(chat.textChecks, 0)
        XCTAssertEqual(chat.requests.count, 0)
        XCTAssertNil(c.activeGhostText)
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertEqual(chat.textChecks, 1)
        XCTAssertTrue(chat.requests.isEmpty)
        time.withLock { $0.addTimeInterval(2) }
        chat.modelReply = "i need to check with someone instead"
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertEqual(chat.textChecks, 3)
        XCTAssertEqual(chat.captures.count, 1)
        time.withLock { $0.addTimeInterval(31) }
        await c.handleFocusUpdate(draftSnapshot("i need to check again", id: focus))
        time.withLock { $0.addTimeInterval(2) }
        chat.modelReply = "i need to check again later"
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.captures.count, 2)
        await c.handleFocusUpdate(draftSnapshot("i need to check again", id: UUID()))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.captures.count, 3)
        XCTAssertEqual(chat.requests.count, 2)
    }

    @MainActor func testEmptyFieldDelayDoesNotBypassTypingPauseOrMinimumInterval() async {
        let now = Date(timeIntervalSince1970: 1_000)
        let time = OSAllocatedUnfairLock(initialState: now)
        let chat = ChatFixture()
        let focus = UUID()
        chat.page = .init(messages: [.init("what did you think about the concert?", author: .other)])
        var config = AutospeakConfig(debounceSeconds: 1.2, minimumRequestIntervalSeconds: 3)
        config.conversation.continueWhileTyping = true
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        await c.handleFocusUpdate(draftSnapshot(nil, id: focus))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(0.15))
        time.withLock { $0 = now.addingTimeInterval(0.15) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        await c.handleFocusUpdate(draftSnapshot("i loved the", id: focus))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(0.15).addingTimeInterval(3))
        time.withLock { $0 = now.addingTimeInterval(4) }
        await c.handleFocusUpdate(draftSnapshot("i loved the last", id: focus))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(4).addingTimeInterval(1.2))
        XCTAssertEqual(chat.requests.count, 1)
        config.conversation.emptyEditorDelay = 0.8
        c.config = config
        await c.handleFocusUpdate(draftSnapshot(nil, id: focus))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(4).addingTimeInterval(0.8))
        config.conversation.instantSuggestions = false
        c.config = config
        await c.handleFocusUpdate(draftSnapshot(nil, id: focus))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(4).addingTimeInterval(1.2))
    }

    @MainActor func testScreenTextJitterCannotRestartDebounceForever() async {
        let start = Date(timeIntervalSince1970: 1_000)
        let time = OSAllocatedUnfairLock(initialState: start)
        let chat = ChatFixture()
        chat.transcriptToReturn = "where are we meeting?"
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 1), backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, start.addingTimeInterval(1))
        chat.transcriptToReturn = "where are we meetlng?\n12:34"
        time.withLock { $0.addTimeInterval(1) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertEqual(c.activeGhostText, "hi")
    }

    @MainActor func testIncomingMessageCanSupersedeAnOutstandingModelCallWithoutFlashingLateText() async {
        let chat = ChatFixture()
        chat.page = .init(messages: [.init("what do you think of the new story?", author: .other, id: "a")])
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 60),
                                     backend: chat, capturer: chat, inserter: chat)
        let stream = AsyncStream<Void>.makeStream()
        chat.onRequest = { stream.continuation.yield(()) }
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        let pending = Task { await c.pollCaptureIfNeeded() }
        for await _ in stream.stream { break }
        await c.checkIncomingWhileGenerating()
        XCTAssertTrue(c.isGenerating)
        XCTAssertEqual(c.requestCount, 1)
        chat.page = .init(messages: [.init("good night", author: .other, id: "b")])
        await c.checkIncomingWhileGenerating()
        XCTAssertFalse(c.isGenerating)
        chat.onRequest = nil
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "goodnight")
        let visible = c.activeDisplayedToken
        chat.suspended?.resume()
        await pending.value
        XCTAssertEqual(c.requestCount, 1)
        XCTAssertEqual(c.activeDisplayedToken, visible)
        XCTAssertTrue(chat.inserts.isEmpty)
    }

    @MainActor func testNewMessageWithSameTextRejectsOlderToken() async throws {
        let chat = ChatFixture()
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        chat.page = .init(messages: [.init("thanks", author: .other, id: "1")])
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        chat.page = .init(messages: [.init("thanks", author: .other, id: "2")])
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertNil(c.activeGhostText)
        XCTAssertTrue(chat.inserts.isEmpty)
        await c.pollCaptureIfNeeded()
        XCTAssertNotEqual(c.activeDisplayedToken, token)
    }

    @MainActor func testOnlyIncomingTextReachesAutomaticManualAndDetailsRequests() async throws {
        for matching in [false, true] {
            let chat = ChatFixture()
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.matchMyStyle = matching
            config.conversation.historyMinutes = 0
            config.attachScreenshotForDetails = true
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
            let field = draftSnapshot(nil, id: UUID())
            let rows: [ChatMessage] = [
                .init("how did the hike go?", author: .participant("guest"), id: "first"),
                .init("private schedule", author: .me, id: "a"),
                .init("another personal detail", author: .me, id: "b"),
                .init("my own follow-up", author: .me, id: "c"),
                .init("", author: .participant("guest"), id: "media", media: .gif),
                .init("uncertain sender", author: .unknown, id: "unconfirmed")
            ]
            config.conversation.instantSuggestions = false
            c.config = config
            chat.page = .init(messages: rows)
            chat.transcriptToReturn = "unfiltered screen"
            await c.handleFocusUpdate(field)
            await c.pollCaptureIfNeeded()
            let token = try XCTUnwrap(c.activeDisplayedToken)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeDisplayedToken, token)
            XCTAssertEqual(chat.requests.count, 1)
            await c.handleKeyEvent(.keyR(modifiers: .option))
            await c.handleKeyEvent(.keyD(modifiers: .option))
            await c.submitSteeringPrompt("shorter")
            XCTAssertEqual(chat.requests.map(\.mode), [.ambientGhost, .ambientGhost, .moreDetails, .steerOrAsk])
            for request in chat.requests {
                XCTAssertTrue(request.hasSpeakerLabels)
                XCTAssertEqual(request.ocrTranscript, "[Speaker 1] how did the hike go?\n[Speaker 1] [Shared a GIF]")
                XCTAssertEqual(request.voice?.sampleCount ?? 0, matching ? 3 : 0)
                XCTAssertNil(request.screenshotPNGData)
                let prompt = PromptSanitizer.buildPrompt(for: request, customStylePrompt: "")
                for row in rows where !row.author.isIncoming { XCTAssertFalse(prompt.contains(row.text)) }
                XCTAssertFalse(prompt.contains(chat.transcriptToReturn))
                XCTAssertFalse(prompt.contains("follow up if the user spoke last"))
            }
            chat.page = .init(messages: [rows[0]])
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(chat.requests.last?.screenshotPNGData, Data([1]))
            chat.page = .init(messages: rows)
            chat.isolatedImage = true
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(chat.requests.last?.screenshotPNGData, Data([1]))
            chat.page = .init(messages: rows, reachedReadLimit: true)
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertNil(chat.requests.last?.screenshotPNGData)
        }
    }

    @MainActor func testTargetMediaDistinguishesVerifiedPostsFromIdenticalTypedLabelsAcrossRequestModes() async throws {
        for media in [ChatMessage.Media.gif, .image, .video] {
            var verifiedRequest: SuggestionRequest?
            for verified in [true, false] {
                let chat = ChatFixture()
                var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
                config.conversation.instantSuggestions = false
                config.conversation.historyMinutes = 0
                chat.page = .init(messages: [
                    .init("sounds good to me", author: .me, id: "a"),
                    .init("i can do that", author: .me, id: "b"),
                    .init("see you there", author: .me, id: "c"),
                    .init(media.label, author: .participant("guest"), id: "target", media: verified ? media : nil)
                ])
                let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
                await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
                await c.pollCaptureIfNeeded()
                await c.handleKeyEvent(.keyR(modifiers: .option))
                await c.handleKeyEvent(.keyD(modifiers: .option))
                await c.refreshDetails()
                await c.submitSteeringPrompt("shorter")
                XCTAssertEqual(chat.requests.map(\.mode), [.ambientGhost, .ambientGhost, .moreDetails, .moreDetails, .steerOrAsk])
                for request in chat.requests {
                    XCTAssertEqual(request.targetMedia, verified ? media : nil)
                    XCTAssertEqual(request.ocrTranscript, "[Speaker 1] " + media.label)
                    XCTAssertTrue(request.hasSpeakerLabels)
                    XCTAssertEqual(request.voice?.sampleCount, 3)
                    XCTAssertEqual(request.personaStyle, config.personaStyle)
                }
                let request = try XCTUnwrap(chat.requests.first)
                if verified {
                    verifiedRequest = request
                } else {
                    let original = try XCTUnwrap(verifiedRequest)
                    XCTAssertEqual(request.ocrTranscript, original.ocrTranscript)
                    XCTAssertEqual(request.voice, original.voice)
                }
            }
        }
    }

    @MainActor func testTargetMediaRequiresTheNewestCompleteKnownIncomingTurn() async throws {
        let media = ChatMessage("", author: .other, id: "media", media: .gif)
        // Only the last included incoming turn is the reply target. A status
        // row, the writer's own post, or a limit on older rows cannot change it.
        let cases: [(page: ConversationPage?, screenText: String, expected: ChatMessage.Media?)] = [
            (.init(messages: [media, .init("what do you think?", author: .other, id: "new")]), "screen", nil),
            (.init(messages: [media, .init("status", author: .unknown)]), "screen", .gif),
            (.init(messages: [media, .init("", author: .unknown, media: .image)]), "screen", .gif),
            (.init(messages: [media, .init("already replied", author: .me)]), "screen", .gif),
            (.init(messages: [media], reachedReadLimit: true), "screen", .gif),
            (.init(messages: [.init(String(repeating: "earlier ", count: 100), author: .other), media]), "screen", .gif),
            (.init(messages: [media, .init(String(repeating: "latest ", count: 100), author: .other)]), "screen", nil),
            (.init(messages: [.init("plain message", author: .other)]), ChatMessage.Media.gif.label, nil),
            (nil, ChatMessage.Media.gif.label, nil),
            (nil, "plain screen text", nil)
        ]
        for (index, scenario) in cases.enumerated() {
            let chat = ChatFixture()
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.instantSuggestions = false
            config.conversation.contextCharacters = 500
            chat.page = .init(messages: [media])
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.first?.targetMedia, .gif)
            chat.page = scenario.page
            chat.transcriptToReturn = scenario.screenText
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(chat.requests.count, 2, "case \(index)")
            XCTAssertEqual(try XCTUnwrap(chat.requests.last).targetMedia, scenario.expected, "case \(index)")
        }
    }

    @MainActor func testTargetMediaDoesNotSurviveExpiredHistory() async throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let time = OSAllocatedUnfairLock(initialState: start)
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.instantSuggestions = false
        config.conversation.historyMinutes = 1
        config.conversation.continueWhileTyping = true
        chat.page = .init(messages: [.init("", author: .other, sentAt: start, id: "media", media: .gif)])
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        let field = UUID()
        await c.handleFocusUpdate(draftSnapshot(nil, id: field))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.first?.targetMedia, .gif)
        time.withLock { $0.addTimeInterval(61) }
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(chat.requests.count, 1)
        await c.handleFocusUpdate(draftSnapshot("I think", id: field))
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(chat.requests.count, 2)
        let request = try XCTUnwrap(chat.requests.last)
        XCTAssertEqual(request.ocrTranscript, "")
        XCTAssertNil(request.targetMedia)
    }

    @MainActor func testPreparedDepartureCarriesOnlyVerifiedTargetMedia() async throws {
        for verified in [true, false] {
            let chat = ChatFixture(), local = ChatFixture()
            let start = Date(timeIntervalSince1970: 10_000)
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.usesLocalModel = true
            config.conversation.instantSuggestions = false
            config.conversation.prepareRecentReplies = true
            config.conversation.localEmptyDelay = 0.01
            chat.page = .init(messages: [
                .init(ChatMessage.Media.gif.label, author: .other, sentAt: start, id: "target", media: verified ? .gif : nil)
            ])
            let c = AutospeakCoordinator(config: config, backend: chat, localBackend: local, capturer: chat, inserter: chat,
                                         clock: { start })
            c.allowsLocalPreparation = { true }
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            await c.pollCaptureIfNeeded()
            XCTAssertTrue(c.awaitingDebounce)
            XCTAssertTrue(local.requests.isEmpty)
            let started = expectation(description: "Prepared request started")
            local.onRequest = {
                local.suspended?.resume()
                local.suspended = nil
                started.fulfill()
            }
            c.leaveForAnotherApp()
            let result = await XCTWaiter.fulfillment(of: [started], timeout: 2)
            XCTAssertEqual(result, .completed)
            let request = try XCTUnwrap(local.requests.first)
            XCTAssertEqual(local.requests.count, 1)
            XCTAssertEqual(request.targetMedia, verified ? .gif : nil)
            XCTAssertEqual(request.ocrTranscript, "[Other] " + ChatMessage.Media.gif.label)
            XCTAssertTrue(request.hasSpeakerLabels)
            XCTAssertTrue(chat.requests.isEmpty)
            c.clearMemory()
            local.onRequest = nil
        }
    }

    @MainActor func testDetailsDoesNotReattachRedactedTextWhenItsLabelScrollsAway() async throws {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.historyMinutes = 0
        config.attachScreenshotForDetails = true
        chat.isolatedImage = true
        let label = ChatMessage("password:", author: .other, id: "1")
        let value = ChatMessage("apricot", author: .other, id: "2")
        let clean = ChatMessage("meet for lunch?", author: .other, id: "3")
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        chat.page = .init(messages: [label, value, clean])
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.handleKeyEvent(.keyD(modifiers: .option))
        chat.page = .init(messages: [value, clean])
        await c.handleKeyEvent(.keyR(modifiers: .option))
        await c.submitSteeringPrompt("shorter")
        XCTAssertEqual(chat.requests.map(\.mode), [.moreDetails, .moreDetails, .steerOrAsk])
        for request in chat.requests {
            XCTAssertTrue(request.ocrTranscript.contains("[REDACTED]"))
            XCTAssertFalse(request.ocrTranscript.contains(value.text))
            XCTAssertNil(request.screenshotPNGData)
        }
        chat.page = .init(messages: [clean])
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(chat.requests.last?.screenshotPNGData, Data([1]))
    }

    @MainActor func testAnsweredConversationSuppressesAutomaticLocalCachedAndModelReplies() async throws {
        for matching in [false, true] {
            for instant in [false, true] {
                var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
                config.conversation.matchMyStyle = matching
                config.conversation.instantSuggestions = instant
                config.conversation.continueWhileTyping = true
                let chat = ChatFixture()
                let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
                let field = UUID()
                var rows: [ChatMessage] = [.init("thanks", author: .other, id: "a")]
                chat.page = .init(messages: rows)
                await c.handleFocusUpdate(draftSnapshot(nil, id: field))
                await c.pollCaptureIfNeeded()
                let old = try XCTUnwrap(c.activeDisplayedToken)
                XCTAssertNil(c.inlineWaitReason)
                let sentCount = chat.requests.count
                // A mouse send or a send from another device has no Return hint.
                rows += [.init("my own message", author: .me, id: "b"), .init("status", author: .unknown)]
                chat.page = .init(messages: rows)
                await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
                XCTAssertTrue(chat.inserts.isEmpty)
                for _ in 0..<3 { await c.pollCaptureIfNeeded(incomingHint: true) }
                XCTAssertNil(c.activeDisplayedToken)
                XCTAssertNil(c.activeGhostText)
                XCTAssertFalse(c.awaitingDebounce)
                XCTAssertEqual(c.inlineWaitReason, .afterSend)
                XCTAssertEqual(chat.requests.count, sentCount)
                // A manual refresh is an explicit request, even in an answered chat.
                await c.handleKeyEvent(.keyR(modifiers: .option))
                XCTAssertEqual(chat.requests.count, sentCount + 1)
                XCTAssertEqual(chat.requests.last?.ocrTranscript, "[Other] thanks")
                await c.pollCaptureIfNeeded()
                XCTAssertNotNil(c.activeGhostText)
                XCTAssertNil(c.inlineWaitReason)
                await c.handleFocusUpdate(nil)
                XCTAssertNil(c.inlineWaitReason)
                await c.handleFocusUpdate(draftSnapshot(nil, id: field))
                await c.pollCaptureIfNeeded()
                XCTAssertNil(c.activeGhostText)
                chat.modelReply = "I was wondering if"
                await c.handleFocusUpdate(draftSnapshot("I was wond", id: field))
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeGhostText, "ering if")
                await c.handleFocusUpdate(draftSnapshot(nil, id: field))
                await c.pollCaptureIfNeeded()
                XCTAssertNil(c.activeGhostText)
                XCTAssertEqual(c.inlineWaitReason, .afterSend)
                rows.append(.init("thanks", author: .other, id: "c"))
                chat.page = .init(messages: rows)
                await c.pollCaptureIfNeeded(incomingHint: true)
                XCTAssertNotNil(c.activeDisplayedToken)
                XCTAssertNotEqual(c.activeDisplayedToken, old)
                XCTAssertNil(c.inlineWaitReason)
            }
        }
    }

    @MainActor func testReturnCoversDelayedTranscriptButDoesNotSuppressNewPostsOrDeletedDrafts() async {
        let chat = ChatFixture()
        let id = UUID()
        let time = OSAllocatedUnfairLock(initialState: Date())
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        let first = ChatMessage("hi", author: .other, id: "first")
        chat.page = .init(messages: [first])
        let empty = draftSnapshot(nil, id: id)
        await c.handleFocusUpdate(empty)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        await c.handleFocusUpdate(draftSnapshot("hey", id: id))
        await c.handleKeyEvent(.otherPrintableOrEditingKey)
        await c.handleFocusUpdate(empty)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        await c.handleFocusUpdate(draftSnapshot("hey", id: id))
        let origin = c.draftOrigin
        XCTAssertNotNil(origin)
        let action = await c.handleKeyEvent(.returnOrEnter)
        XCTAssertEqual(action, .passThrough)
        await c.handleFocusUpdate(empty)
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        time.withLock { $0.addTimeInterval(12) }
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        chat.page = .init(messages: [first, .init("hi", author: .other, id: "new")])
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNotNil(c.activeGhostText)
        await c.handleKeyEvent(.returnOrEnter, sendOrigin: origin)
        XCTAssertNotNil(c.activeGhostText, "A delayed key must not dismiss a new incoming message")
        chat.page = .init(messages: [first, .init("", author: .me, media: .gif)])
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertTrue(chat.requests.isEmpty)
    }

    @MainActor func testMissingSentBubbleDoesNotResurfaceAnAnsweredMessage() async {
        let chat = ChatFixture()
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        let question = ChatMessage("hi", author: .other, id: "a")
        let reply = ChatMessage("hey", author: .me, id: "b")
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        chat.page = .init(messages: [question])
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        for rows in [[question, reply], [], [question], [question, .init("status", author: .unknown)]] {
            chat.page = .init(messages: rows)
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertTrue(chat.requests.isEmpty)
        }
        chat.page = .init(messages: [question, reply, .init("hi", author: .other, id: "c")])
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNotNil(c.activeGhostText)
    }

    @MainActor func testOutgoingOnlyPageSuppressesThePreviousTurnWithoutPreparation() async {
        for instant in [true, false] {
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            XCTAssertFalse(config.conversation.prepareRecentReplies)
            config.conversation.instantSuggestions = instant
            config.conversation.matchMyStyle = false
            config.conversation.continueWhileTyping = true
            let chat = ChatFixture(), field = UUID()
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
            let question = ChatMessage("hi", author: .other, id: "a")
            let empty = draftSnapshot(nil, id: field)
            await c.handleFocusUpdate(empty)
            let incoming = instant ? [question, ChatMessage("typing", author: .unknown)] : [question]
            chat.page = .init(messages: incoming)
            await c.pollCaptureIfNeeded()
            XCTAssertNotNil(c.activeDisplayedToken)
            XCTAssertEqual(chat.requests.count, instant ? 0 : 1)
            // No Return event and no page containing both rows.
            let sent = ChatMessage("hey", author: .me, id: "x")
            for rows in [[sent], incoming, incoming] {
                chat.page = .init(messages: rows)
                await c.pollCaptureIfNeeded(incomingHint: true)
                XCTAssertNil(c.activeGhostText)
                XCTAssertNil(c.activeDisplayedToken)
                XCTAssertFalse(c.awaitingDebounce)
                XCTAssertEqual(chat.requests.count, instant ? 0 : 1)
            }
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(chat.requests.count, instant ? 1 : 2)
            XCTAssertEqual(chat.requests.last?.ocrTranscript, "[Other] hi")
            XCTAssertNotNil(c.activeDisplayedToken)
            chat.modelReply = "I was wondering if"
            await c.handleFocusUpdate(draftSnapshot("I was wond", id: field))
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(c.activeGhostText, "ering if")
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeDisplayedToken)
            chat.page = .init(messages: [.init("hi", author: .other, id: "new")])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNotNil(c.activeDisplayedToken)
        }
    }

    @MainActor func testRollbackKeepsMultipleAnsweredTurnsQuietWithoutPreparation() async {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.instantSuggestions = false
        let time = OSAllocatedUnfairLock(initialState: Date())
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        let a = ChatMessage("free tonight?", author: .other, id: "a")
        let b = ChatMessage("free tonight?", author: .other, id: "b")
        let x = ChatMessage("busy", author: .me, id: "x")
        let y = ChatMessage("still busy", author: .me, id: "y")
        for rows in [[a, x], [b, y], [a], [b], [a]] {
            chat.page = .init(messages: rows)
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertFalse(c.awaitingDebounce)
            XCTAssertTrue(chat.requests.isEmpty)
        }
        let lifetime = PreparedReplies.lifetime
        time.withLock { $0.addTimeInterval(lifetime + 1) }
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeDisplayedToken, "An active editor outlives the optional preparation cache")
        XCTAssertTrue(chat.requests.isEmpty)
        chat.page = .init(messages: [.init("free tonight?", author: .other, id: "new")])
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNotNil(c.activeDisplayedToken)
        XCTAssertEqual(chat.requests.count, 1)
    }

    @MainActor func testOutgoingOnlyEvidenceRequiresAnAdjacentIncomingPageInTheSameEditor() async {
        let now = Date()
        let a = ChatMessage("hi", author: .other, sentAt: now, id: "a")
        let x = ChatMessage("earlier", author: .me, id: "x")
        let y = ChatMessage("another one", author: .me, id: "y")
        let older = ChatMessage("earlier", author: .me, sentAt: now.addingTimeInterval(-60), id: "old")
        let corrected = ChatMessage("hi", author: .me, id: "a")
        let cases: [[[ChatMessage]]] = [[[x, a], [x]], [[x, y, a], [x]], [[a], [older]], [[a], [corrected]], [[a], [], [x]]]
        for pages in cases {
            let chat = ChatFixture()
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            for rows in pages {
                chat.page = .init(messages: rows)
                await c.pollCaptureIfNeeded(incomingHint: true)
            }
            XCTAssertNil(c.activeDisplayedToken)
            chat.page = .init(messages: [a])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNotNil(c.activeDisplayedToken)
        }
    }

    @MainActor func testRecheckingTheSameQuestionOnlyRemembersIDsOnTheLastPage() async {
        // A sent row that was already visible must not look like a new answer.
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.instantSuggestions = false
        for sentID in ["visible", "new"] {
            let chat = ChatFixture(), question = ChatMessage("tomorrow?", author: .other, id: "target")
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            for id in ["initial", "initial", "visible", "visible"] {
                chat.page = .init(messages: [.init("before", author: .me, id: id), question])
                await c.pollCaptureIfNeeded(incomingHint: true)
                XCTAssertNotNil(c.activeDisplayedToken)
            }
            chat.page = .init(messages: [.init("before", author: .me, id: sentID)])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNil(c.activeDisplayedToken)
            chat.page = .init(messages: [question])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(c.activeDisplayedToken == nil, sentID == "new", sentID)
        }
    }

    @MainActor func testDefaultAnswerMarksAndIncomingTailDoNotFollowFocus() async {
        let a = ChatMessage("hi", author: .other, id: "a")
        let x = ChatMessage("hey", author: .me, id: "x")
        for alreadyAnswered in [false, true] {
            let chat = ChatFixture()
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            chat.page = .init(messages: alreadyAnswered ? [a, x] : [a])
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeDisplayedToken == nil, alreadyAnswered)
            // Same app, window and title, different editor.
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            chat.page = .init(messages: [x])
            await c.pollCaptureIfNeeded()
            chat.page = .init(messages: [a])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNotNil(c.activeDisplayedToken)
        }
    }

    @MainActor func testLateDraftClearDoesNotConfirmReturnWithoutPreparation() async {
        let chat = ChatFixture(), field = UUID()
        let time = OSAllocatedUnfairLock(initialState: Date())
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        let empty = draftSnapshot(nil, id: field)
        chat.page = .init(messages: [.init("hi", author: .other, id: "a")])
        await c.handleFocusUpdate(empty)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeDisplayedToken)
        await c.handleFocusUpdate(draftSnapshot("hello", id: field))
        await c.handleKeyEvent(.returnOrEnter)
        time.withLock { $0.addTimeInterval(4) }
        await c.handleFocusUpdate(empty)
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeDisplayedToken)
    }

    @MainActor func testAppSwitchBetweenEnterAndSentBubblePreservesOnlyTheConfirmationWindow() async {
        for confirmed in [false, true] {
            let chat = ChatFixture()
            let time = OSAllocatedUnfairLock(initialState: Date())
            var config = AutospeakConfig(debounceSeconds: 0)
            config.conversation.prepareRecentReplies = true
            config.conversation.continueWhileTyping = true
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                         clock: { time.withLock { $0 } })
            let first = ChatMessage("hi", author: .other, id: "first")
            chat.page = .init(messages: [first])
            let id = UUID()
            await c.handleFocusUpdate(draftSnapshot(nil, id: id))
            await c.pollCaptureIfNeeded()
            XCTAssertNotNil(c.activeGhostText)
            await c.handleFocusUpdate(draftSnapshot("hello", id: id))
            await c.handleKeyEvent(.returnOrEnter)
            c.leaveForAnotherApp()
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeGhostText)
            if confirmed {
                chat.page = .init(messages: [first, .init("hello", author: .me)])
                await c.pollCaptureIfNeeded()
                c.leaveForAnotherApp()
                chat.page = .init(messages: [first])
                await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            }
            time.withLock { $0.addTimeInterval(4) }
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText == nil, confirmed)
            chat.page = .init(messages: [first, .init("thanks", author: .other, id: "new")])
            await c.pollCaptureIfNeeded()
            XCTAssertNotNil(c.activeGhostText)
        }
    }

    @MainActor func testIdenticalIncomingBubblesWithoutStableIDsReleaseSendSuppression() async {
        for stamp in [Date(), nil] {
            let chat = ChatFixture()
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            let id = UUID()
            let empty = draftSnapshot(nil, id: id)
            let incoming = ChatMessage("hi", author: .other, sentAt: stamp)
            chat.page = .init(messages: [incoming])
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            XCTAssertNotNil(c.activeGhostText)
            await c.handleFocusUpdate(draftSnapshot("hey", id: id))
            await c.handleKeyEvent(.returnOrEnter)
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeGhostText)
            // A different incoming bubble arrived in the same minute, before
            // the delayed outgoing bubble was ever exposed.
            chat.page = .init(messages: [incoming, .init("hey", author: .me, sentAt: stamp), incoming])
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNotNil(c.activeGhostText)
            XCTAssertTrue(chat.requests.isEmpty)
        }
    }

    @MainActor func testSendingWhileModelRunsDiscardsResultEvenWithStyleOff() async {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.matchMyStyle = false
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        let question = ChatMessage("what did you think about the plot?", author: .other, id: "first")
        chat.page = .init(messages: [question])
        let stream = AsyncStream<Void>.makeStream()
        chat.onRequest = { stream.continuation.yield(()) }
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        let pending = Task { await c.pollCaptureIfNeeded() }
        for await _ in stream.stream { break }
        chat.page = .init(messages: [question, .init("already replied", author: .me)])
        chat.onRequest = nil
        chat.suspended?.resume()
        await pending.value
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertNil(c.activeGhostText)
        XCTAssertEqual(chat.requests.count, 1)
    }

    @MainActor func testNoIncomingMessagesRevokeTheTokenAndAllowOnlyAnExplicitDraft() async throws {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        let field = UUID()
        chat.page = .init(messages: [.init("hey", author: .other, id: "same")])
        await c.handleFocusUpdate(draftSnapshot(nil, id: field))
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        chat.page = .init(messages: [.init("hey", author: .me, id: "same")])
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertTrue(chat.inserts.isEmpty)
        await c.pollCaptureIfNeeded()
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertNil(c.activeGhostText)
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertTrue(chat.requests.isEmpty)
        await c.handleFocusUpdate(draftSnapshot("I was wond", id: field))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "ering if")
        XCTAssertTrue(chat.requests.isEmpty)
        await c.handleFocusUpdate(draftSnapshot("I took", id: field))
        chat.modelReply = "I took a walk"
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(chat.requests.last?.draftPrefix, "I took")
        XCTAssertEqual(chat.requests.last?.ocrTranscript, "")
        XCTAssertEqual(c.activeGhostText, " a walk")
    }

    @MainActor func testLocalModelRoutesOnlySelectedRequestsAndStaysQuietAfterSending() async throws {
        for refreshWithCodex in [false, true] {
            let cloud = ChatFixture(), local = ChatFixture()
            cloud.modelReply = "from codex"
            local.modelReply = "from this mac"
            local.alternative = "another local reply"
            let first = ChatMessage("how do you feel about museums?", author: .other, id: "a")
            var rows = [first]
            cloud.page = .init(messages: rows)
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 60)
            config.usesLocalModel = true
            config.refreshWithCodex = refreshWithCodex
            config.conversation.instantSuggestions = false
            config.conversation.continueWhileTyping = true
            let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud)
            let focus = UUID()
            let field = draftSnapshot(nil, id: focus)
            await c.handleFocusUpdate(field)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "from this mac")
            XCTAssertEqual(local.requests.count, 1)
            XCTAssertTrue(cloud.requests.isEmpty)
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(c.activeGhostText, refreshWithCodex ? "from codex" : "another local reply")
            XCTAssertEqual(local.requests.count, refreshWithCodex ? 1 : 2)
            XCTAssertEqual(c.requestCount, refreshWithCodex ? 1 : 0)
            rows.append(.init("already answered", author: .me))
            cloud.page = .init(messages: rows)
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNil(c.activeGhostText)
            XCTAssertEqual(local.requests.count, refreshWithCodex ? 1 : 2)
            rows.append(.init("how do you feel about museums?", author: .other, id: "b"))
            cloud.page = .init(messages: rows)
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertEqual(c.activeGhostText, "from this mac", "Cloud limits should not delay local inference")
            XCTAssertFalse(try XCTUnwrap(local.requests.last?.ocrTranscript).contains("already answered"))
            await c.handleFocusUpdate(draftSnapshot("from", id: focus))
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, " this mac")
            let requests = local.requests.count
            await c.handleKeyEvent(.keyD(modifiers: .option))
            await c.submitSteeringPrompt("make it shorter")
            XCTAssertEqual(local.requests.count, requests)
            XCTAssertEqual(c.localModelRequestCount, requests)
            XCTAssertEqual(cloud.requests.map(\.mode).suffix(2), [.moreDetails, .steerOrAsk])
            XCTAssertTrue(cloud.inserts.isEmpty)
        }
    }

    @MainActor func testFailedLocalRefreshRetriesWithoutRestoringOldReplyAndPreservesOtherChatCache() async {
        for captureFails in [false, true] {
            let start = Date(timeIntervalSince1970: 1_000)
            let time = OSAllocatedUnfairLock(initialState: start)
            let cloud = ChatFixture(), local = ChatFixture()
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 5)
            config.usesLocalModel = true
            config.conversation.prepareRecentReplies = false
            config.conversation.instantSuggestions = false
            config.conversation.localEmptyDelay = 0
            let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud,
                                         clock: { time.withLock { $0 } })
            let other = composerFixture(title: "Other friend")
            let current = composerFixture(title: "Museum friend")
            let otherPage = ConversationPage(messages: [.init("what would you like to drink?", author: .other, id: "other")])
            cloud.page = otherPage
            local.modelReply = "green tea sounds good"
            await c.handleFocusUpdate(other)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "green tea sounds good")

            cloud.page = .init(messages: [.init("which museum should we visit?", author: .other, id: "current")])
            local.modelReply = "the art museum"
            await c.handleFocusUpdate(current)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "the art museum")
            XCTAssertEqual(local.requests.count, 2)
            let oldToken = c.activeDisplayedToken
            XCTAssertNotNil(oldToken)

            cloud.shouldFailNextCapture = captureFails
            local.shouldFailNextRequest = !captureFails
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertNotNil(c.lastErrorMessage)
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertFalse(c.isBusy)
            let failedRequests = local.requests.count
            XCTAssertEqual(failedRequests, captureFails ? 2 : 3)
            let failedCaptures = cloud.captures.count

            local.modelReply = "the science museum"
            time.withLock { $0 = start.addingTimeInterval(4) }
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeGhostText)
            XCTAssertEqual(local.requests.count, failedRequests)
            XCTAssertEqual(cloud.captures.count, failedCaptures)
            time.withLock { $0 = start.addingTimeInterval(5) }
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "the science museum")
            XCTAssertNotEqual(c.activeDisplayedToken, oldToken)
            XCTAssertEqual(local.requests.count, failedRequests + 1)
            XCTAssertNil(c.lastErrorMessage)

            cloud.page = otherPage
            await c.handleFocusUpdate(other)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "green tea sounds good")
            XCTAssertEqual(local.requests.count, failedRequests + 1, "Refreshing one chat must preserve another chat's cache")
            XCTAssertTrue(cloud.requests.isEmpty)
            XCTAssertTrue(cloud.inserts.isEmpty)
        }
    }

    @MainActor func testInstantReplyDoesNotReplaceAFailedRefreshWhileWaitingForRecovery() async {
        let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_000))
        let cloud = ChatFixture(), local = ChatFixture()
        cloud.page = .init(messages: [.init("thanks!", author: .other, id: "a")])
        var config = AutospeakConfig(debounceSeconds: 0)
        config.usesLocalModel = true
        config.conversation.localEmptyDelay = 0
        config.conversation.instantSuggestions = true
        let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud,
                                     clock: { time.withLock { $0 } })
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.pollCaptureIfNeeded()
        XCTAssertNotNil(c.activeGhostText)
        XCTAssertTrue(local.requests.isEmpty)
        local.shouldFailNextRequest = true
        await c.handleKeyEvent(.keyR(modifiers: .option))
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertNotNil(c.lastErrorMessage)
        XCTAssertEqual(local.requests.count, 1)
        local.modelReply = "happy to help"
        time.withLock { $0.addTimeInterval(5) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "happy to help")
        XCTAssertEqual(local.requests.count, 2)
        cloud.page = .init(messages: [.init("good night!", author: .other, id: "b")])
        await c.pollCaptureIfNeeded(incomingHint: true)
        XCTAssertNotNil(c.activeGhostText)
        XCTAssertNotEqual(c.activeGhostText, "happy to help")
        XCTAssertEqual(local.requests.count, 2)
        XCTAssertTrue(cloud.requests.isEmpty)
    }

    @MainActor func testFailedRefreshCannotRestoreEmptyReplyAsOldDraftSuffix() async {
        for refreshWhileTyping in [false, true] {
            let start = Date(timeIntervalSince1970: 1_000)
            let time = OSAllocatedUnfairLock(initialState: start)
            let cloud = ChatFixture(), local = ChatFixture()
            cloud.page = .init(messages: [.init("which kind of tea?", author: .other, id: "tea")])
            local.modelReply = "maybe green tea"
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.usesLocalModel = true
            config.conversation.prepareRecentReplies = false
            config.conversation.instantSuggestions = false
            config.conversation.continueWhileTyping = true
            config.conversation.localEmptyDelay = 0
            config.conversation.localTypingDelay = 0
            let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud,
                                         clock: { time.withLock { $0 } })
            let field = UUID()
            let empty = draftSnapshot(nil, id: field)
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "maybe green tea")
            if refreshWhileTyping {
                await c.handleFocusUpdate(draftSnapshot("maybe", id: field))
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeGhostText, " green tea")
            }
            XCTAssertEqual(local.requests.count, 1)

            local.shouldFailNextRequest = true
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertNotNil(c.lastErrorMessage)
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(local.requests.count, 2)
            local.modelReply = "maybe black tea"
            time.withLock { $0 = start.addingTimeInterval(5) }
            await c.handleFocusUpdate(draftSnapshot("maybe", id: field))
            XCTAssertFalse(c.canReuseTypingCandidates, "A failed refresh must revoke candidates from the old empty-field reply")
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, " black tea")
            XCTAssertEqual(local.requests.count, 3)
            XCTAssertEqual(local.requests.last?.draftPrefix, "maybe")

            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, "maybe black tea", "Clearing the draft must not resurrect the old empty-field cache")
            XCTAssertTrue(cloud.requests.isEmpty)
            XCTAssertTrue(cloud.inserts.isEmpty)
        }
    }

    @MainActor func testFailedExplicitCloudRefreshAutomaticallyRecoversOnlyWithLocalModel() async {
        let start = Date(timeIntervalSince1970: 1_000)
        let time = OSAllocatedUnfairLock(initialState: start)
        let cloud = ChatFixture(), local = ChatFixture()
        cloud.page = .init(messages: [.init("which museum should we visit?", author: .other, id: "museum")])
        local.modelReply = "the art museum"
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.usesLocalModel = true
        config.refreshWithCodex = true
        config.conversation.prepareRecentReplies = false
        config.conversation.instantSuggestions = false
        config.conversation.localEmptyDelay = 0
        let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud,
                                     clock: { time.withLock { $0 } })
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "the art museum")
        XCTAssertEqual(local.requests.count, 1)
        cloud.shouldFailNextRequest = true
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertNil(c.activeGhostText)
        XCTAssertNotNil(c.lastErrorMessage)
        XCTAssertEqual(cloud.requests.map(\.mode), [.ambientGhost])

        local.modelReply = "the science museum"
        time.withLock { $0 = start.addingTimeInterval(5) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "the science museum")
        XCTAssertEqual(local.requests.count, 2)
        XCTAssertEqual(cloud.requests.count, 1, "Automatic recovery must not retry the explicitly requested cloud provider")
        XCTAssertEqual(c.requestCount, 1)
        time.withLock { $0 = start.addingTimeInterval(10) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(local.requests.count, 2)
        XCTAssertEqual(cloud.requests.count, 1)
        XCTAssertTrue(cloud.inserts.isEmpty)
    }

    @MainActor func testRefreshUsesTheDisplayedSelectionAndOnlyReordersAnUnchangedConversation() async throws {
        let cloud = ChatFixture(), local = ChatFixture()
        cloud.page = .init(messages: [.init("which kind of tea?", author: .other, id: "a")])
        local.modelReply = "maybe green tea"
        local.alternative = "maybe black tea"
        var config = AutospeakConfig(debounceSeconds: 0)
        config.usesLocalModel = true
        config.conversation.instantSuggestions = false
        config.conversation.continueWhileTyping = true
        let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud)
        let id = UUID()
        await c.handleFocusUpdate(draftSnapshot(nil, id: id))
        await c.pollCaptureIfNeeded()
        let old = try XCTUnwrap(c.activeDisplayedToken)
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "maybe black tea")
        let accepted = await c.acceptDisplayedSuggestion(old)
        XCTAssertFalse(accepted)
        await c.handleKeyEvent(.tab(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "maybe green tea")
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "maybe black tea")
        cloud.page = .init(messages: [.init("what about iced tea?", author: .other, id: "b")])
        local.modelReply = "maybe black tea"
        local.alternative = "maybe mint tea"
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, "maybe black tea")
        await c.handleFocusUpdate(draftSnapshot("maybe", id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, " black tea")
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.activeGhostText, " mint tea")
        await c.handleFocusUpdate(draftSnapshot("maybe ", id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "mint tea")
        XCTAssertTrue(cloud.requests.isEmpty)
        XCTAssertTrue(cloud.inserts.isEmpty)
    }

    @MainActor func testRefreshFromTruncatedPreviewUsesTheChosenProvider() async {
        for remote in [false, true] {
            let cloud = ChatFixture(), local = ChatFixture()
            cloud.page = .init(messages: [.init("which museum should we visit?", author: .other)])
            cloud.modelReply = "codex details"
            local.modelReply = "the art museum"
            var config = AutospeakConfig(debounceSeconds: 0)
            config.usesLocalModel = true
            config.refreshWithCodex = remote
            config.conversation.instantSuggestions = false
            let c = AutospeakCoordinator(config: config, backend: cloud, localBackend: local, capturer: cloud, inserter: cloud)
            await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
            await c.pollCaptureIfNeeded()
            await c.handleKeyEvent(.tab(modifiers: []), isGhostTruncated: true)
            XCTAssertTrue(c.isDetailsOpen)
            XCTAssertEqual(c.previewedTruncatedSuggestion?.text, "the art museum")
            XCTAssertTrue(cloud.requests.isEmpty)
            local.modelReply = "maybe the science museum"
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertNil(c.previewedTruncatedSuggestion)
            XCTAssertEqual(c.isDetailsOpen, remote)
            XCTAssertEqual(cloud.requests.map(\.mode), remote ? [.moreDetails] : [])
            XCTAssertEqual(local.requests.count, remote ? 1 : 2)
            if !remote {
                XCTAssertEqual(c.activeGhostText, "maybe the science museum")
                await c.refreshDetails()
                XCTAssertTrue(cloud.requests.isEmpty)
                await c.handleKeyEvent(.keyD(modifiers: .option))
            }
            await c.refreshDetails()
            await c.submitSteeringPrompt("make it shorter")
            XCTAssertEqual(cloud.requests.map(\.mode), [.moreDetails, .moreDetails, .steerOrAsk])
            await c.handleKeyEvent(.keyR(modifiers: .option))
            XCTAssertEqual(c.isDetailsOpen, remote)
            XCTAssertEqual(cloud.requests.count, remote ? 4 : 3)
            XCTAssertEqual(local.requests.count, remote ? 1 : 3)
            XCTAssertTrue(cloud.inserts.isEmpty)
        }
    }

    @MainActor func testLocalPausesAreIndependentOfCodexLimits() async {
        let now = Date(timeIntervalSince1970: 1000)
        let time = OSAllocatedUnfairLock(initialState: now)
        let chat = ChatFixture(), local = ChatFixture()
        chat.page = .init(messages: [.init("what would you do?", author: .other)])
        var config = AutospeakConfig(debounceSeconds: 1.2, minimumRequestIntervalSeconds: 60)
        config.usesLocalModel = true
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        let c = AutospeakCoordinator(config: config, backend: chat, localBackend: local, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        let id = UUID()
        await c.handleFocusUpdate(draftSnapshot(nil, id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(local.requests.count, 1)
        await c.handleFocusUpdate(draftSnapshot("my guess", id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(0.15))
        XCTAssertEqual(local.requests.count, 1)
        time.withLock { $0 = now.addingTimeInterval(0.15) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(local.requests.count, 2)
        config.conversation.localEmptyDelay = 0.8
        c.config = config
        await c.handleFocusUpdate(draftSnapshot(nil, id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.nextRequestDate, now.addingTimeInterval(0.15).addingTimeInterval(0.8))
        XCTAssertEqual(local.requests.count, 2)
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertEqual(c.config.debounceSeconds, 1.2)
        XCTAssertEqual(c.config.minimumRequestIntervalSeconds, 60)
    }

    @MainActor func testMissingLocalRuntimeNeverSendsTextToCodex() async {
        let chat = ChatFixture()
        chat.page = .init(messages: [.init("what's your favorite record?", author: .other)])
        var config = AutospeakConfig(debounceSeconds: 0)
        config.usesLocalModel = true
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.pollCaptureIfNeeded()
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertEqual(c.requestCount, 0)
        XCTAssertNotNil(c.lastErrorMessage)
        XCTAssertNil(c.activeGhostText)
        XCTAssertFalse(c.isBusy)
        await c.handleKeyEvent(.keyD(modifiers: .option))
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertFalse(c.isDetailsOpen)
        XCTAssertEqual(chat.requests.map(\.mode), [.moreDetails])
        XCTAssertNotNil(c.lastErrorMessage)
        XCTAssertNil(c.activeGhostText)
    }

    @MainActor func testInstantRepliesPrecedeDebounceAndManualAndDetailsStillRequestModel() async throws {
        let chat = ChatFixture()
        let now = Date()
        chat.page = .init(messages: [.init("np", author: .me, sentAt: now), .init("thanks", author: .other, sentAt: now)])
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 30, minimumRequestIntervalSeconds: 60),
                                      backend: chat, capturer: chat, inserter: chat)
        let field = draftSnapshot(nil, id: UUID())
        await c.handleFocusUpdate(field)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "np")
        XCTAssertEqual(c.localSuggestionCount, 1)
        XCTAssertEqual(c.personalMessageCount, 1)
        XCTAssertEqual(c.requestCount, 0)
        let old = try XCTUnwrap(c.activeDisplayedToken)
        await c.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(c.requestCount, 1)
        XCTAssertEqual(c.activeGhostText, "hi")
        XCTAssertEqual(chat.requests.first?.voice?.sampleCount, 1)
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertTrue(chat.inserts.isEmpty)
        await c.handleKeyEvent(.keyD(modifiers: .option))
        XCTAssertEqual(chat.requests.map(\.mode), [.ambientGhost, .moreDetails])
        await c.submitSteeringPrompt("more concise")
        XCTAssertEqual(chat.requests.last?.mode, .steerOrAsk)
        c.clearMemory()
        XCTAssertEqual(c.personalMessageCount, 0)
        XCTAssertNil(c.activeGhostText)
    }

    @MainActor func testInstantSuggestionsRespectBothOptOutsManualModeAndCustomPersona() async {
        let chat = ChatFixture()
        chat.page = .init(messages: [.init("hey", author: .me), .init("hi", author: .other)])
        let field = draftSnapshot(nil, id: UUID())
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.automaticSuggestions = false
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await c.handleFocusUpdate(field)
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertTrue(chat.captures.isEmpty)
        config.conversation.automaticSuggestions = true
        config.conversation.instantSuggestions = false
        config.conversation.matchMyStyle = false
        c.config = config
        await c.handleFocusUpdate(field)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertNil(chat.requests.last?.voice)
        config.conversation.instantSuggestions = true
        config.personaStyle = .custom
        c.config = config
        await c.handleFocusUpdate(field)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.last?.personaStyle, .custom)
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(c.localSuggestionCount, 0)
    }

    @MainActor func testPersonalizedReplyCannotSurviveEditsEscapeOrFocusChanges() async throws {
        let chat = ChatFixture()
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 10), backend: chat, capturer: chat, inserter: chat)
        chat.page = .init(messages: [.init("thanks", author: .other, id: "1")])
        await c.handleFocusUpdate(draftSnapshot(nil, id: UUID()))
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertNil(c.inlineWaitReason)
        await c.handleKeyEvent(.escape)
        XCTAssertEqual(c.inlineWaitReason, .dismissed)
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertEqual(c.inlineWaitReason, .dismissed)
        chat.page = .init(messages: [.init("hey", author: .other, id: "1")])
        await c.pollCaptureIfNeeded()
        let current = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertNil(c.inlineWaitReason)
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertTrue(chat.inserts.isEmpty)
        chat.page = .init(messages: [.init("Hey", author: .other, id: "1")])
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: current)
        XCTAssertTrue(chat.inserts.isEmpty)
        XCTAssertNil(c.activeGhostText)
        XCTAssertTrue(chat.requests.isEmpty)
        await c.handleFocusUpdate(nil)
        XCTAssertNil(c.contextSummary)
        XCTAssertNil(c.inlineWaitReason)
    }

    @MainActor func testExactDraftCacheOnlyWithinVerifiedFieldAndThirtySeconds() async throws {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let chat = ChatFixture()
        chat.page = .init(messages: [.init("which draft looks best?", author: .other)])
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                      clock: { time.withLock { $0 } })
        let id = UUID()
        func suggest(_ text: String, field: UUID) async {
            await c.handleFocusUpdate(draftSnapshot(text, id: field))
            chat.modelReply = text + " instead"
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, " instead")
        }
        await suggest("the red one", field: id)
        let old = try XCTUnwrap(c.activeDisplayedToken)
        await suggest("the green one", field: id)
        await suggest("the red one", field: id)
        XCTAssertEqual(chat.requests.count, 2)
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertTrue(chat.inserts.isEmpty)
        time.withLock { $0.addTimeInterval(31) }
        await suggest("the green one", field: id)
        XCTAssertEqual(chat.requests.count, 3)
        await suggest("the green one", field: UUID())
        XCTAssertEqual(chat.requests.count, 4)
    }

    @MainActor func testPersonalSuggestionsRespectTimeCutoffOnVerifiedPageAndDraftRechecks() async throws {
        let now = Date()
        let time = OSAllocatedUnfairLock(initialState: now)
        let same = OSAllocatedUnfairLock(initialState: true)
        let chat = ChatFixture()
        chat.page = .init(messages: [.init("what time?", author: .me, sentAt: now.addingTimeInterval(-58)),
                                    .init("want to grab lunch?", author: .other, sentAt: now)]) { same.withLock { $0 } }
        var config = AutospeakConfig(debounceSeconds: 5)
        config.conversation.historyMinutes = 1
        config.conversation.continueWhileTyping = true
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                      clock: { time.withLock { $0 } })
        let id = UUID()
        await c.handleFocusUpdate(draftSnapshot(nil, id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.activeGhostText, "what time?")
        time.withLock { $0.addTimeInterval(3) }
        await c.handleFocusUpdate(draftSnapshot("what", id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.personalMessageCount, 0)
        XCTAssertEqual(c.activeGhostText, " time were you thinking?")
        same.withLock { $0 = false }
        chat.page = .init(messages: [.init("let's skip it", author: .other, sentAt: now)])
        await c.handleFocusUpdate(draftSnapshot("wha", id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertNil(c.activeGhostText)
        XCTAssertTrue(c.awaitingDebounce)
    }

    @MainActor func testPageVerificationReusesStableRowsButRejectsEditsAndExpiredHistoryOnTab() async throws {
        for condition in ["unchanged", "edited", "expired", "changed focus"] {
            let chat = ChatFixture()
            let snapshot = composerFixture("com.google.Chrome", url: "https://www.instagram.com/direct/t/123/",
                                           placeholder: "Message…")
            let now = Date(timeIntervalSince1970: 10_000)
            let time = OSAllocatedUnfairLock(initialState: now)
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let sameRows = OSAllocatedUnfairLock(initialState: true)
            chat.page = .init(messages: [.init("today?", author: .other, sentAt: now)]) {
                checks.withLock { $0 += 1 }
                return sameRows.withLock { $0 }
            }
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.historyMinutes = 1
            let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat,
                                                   inserter: chat, clock: { time.withLock { $0 } })
            await coordinator.handleFocusUpdate(snapshot)
            await coordinator.pollCaptureIfNeeded()
            let token = try XCTUnwrap(coordinator.activeDisplayedToken)
            let count = chat.captures.count
            await coordinator.pollCaptureIfNeeded()
            XCTAssertEqual(chat.captures.count, count)
            XCTAssertEqual(checks.withLock { $0 }, 1)
            switch condition {
            case "edited":
                sameRows.withLock { $0 = false }
                chat.page = .init(messages: [.init("tomorrow?", author: .other, sentAt: now)])
            case "expired":
                time.withLock { $0 = now.addingTimeInterval(61) }
            case "changed focus":
                coordinator.focusRevalidator = { checks.withLock { $0 } == 1 ? snapshot : nil }
            default: break
            }
            await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(chat.inserts, condition == "unchanged" ? [token.text] : [])
            XCTAssertEqual(chat.captures.count, count + (["edited", "expired"].contains(condition) ? 1 : 0))
            XCTAssertEqual(checks.withLock { $0 }, condition == "expired" ? 1 : 2)
        }
    }

    @MainActor func testWebDetailsPreviewDoesNotEditUntilTheUserChoosesAnExactRow() async throws {
        for (id, url) in [("com.hnc.Discord", "https://discord.com/channels/@me/123"),
                          ("com.google.Chrome", "https://www.instagram.com/direct/t/123/")] {
            let chat = ChatFixture()
            let snapshot = composerFixture(id, url: url, placeholder: "Message…")
            let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                                   backend: chat, capturer: chat, inserter: chat)
            await coordinator.handleFocusUpdate(snapshot)
            await coordinator.handleKeyEvent(.keyD(modifiers: .option))
            XCTAssertTrue(coordinator.usesEditorInput)
            let first = try XCTUnwrap(coordinator.displayedToken(forSuggestionAt: 0))
            let second = try XCTUnwrap(coordinator.displayedToken(forSuggestionAt: 1))
            coordinator.previewInline(first, at: 1)
            XCTAssertTrue(coordinator.isDetailsOpen)
            coordinator.focusRevalidator = { nil }
            coordinator.previewInline(second, at: 1)
            XCTAssertTrue(coordinator.isDetailsOpen)
            coordinator.focusRevalidator = { snapshot }
            coordinator.previewInline(second, at: 1)
            XCTAssertFalse(coordinator.isDetailsOpen)
            XCTAssertEqual(coordinator.activeGhostText, second.text)
            await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: first)
            XCTAssertTrue(chat.inserts.isEmpty)
            await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: second, isGhostTruncated: true)
            XCTAssertTrue(chat.inserts.isEmpty)
            XCTAssertEqual(coordinator.previewedTruncatedSuggestion?.id, second.suggestionID)
            let keyEditor = ChatFixture()
            await coordinator.handleKeyEvent(.numberKey(2, modifiers: []), expectedToken: second, via: keyEditor)
            XCTAssertEqual(keyEditor.inserts, [second.text])
            XCTAssertTrue(chat.inserts.isEmpty)
            XCTAssertEqual(chat.requests.count, 1)
        }
    }

    @MainActor func testNewMessageWhileGeneratingDoesNotFlashObsoleteReply() async {
        let chat = ChatFixture()
        chat.transcriptToReturn = "Where is the park?"
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                               backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        let stream = AsyncStream<Void>.makeStream()
        chat.onRequest = { stream.continuation.yield(()) }
        let work = Task { await coordinator.pollCaptureIfNeeded() }
        for await _ in stream.stream { break }
        XCTAssertTrue(coordinator.isGenerating)
        XCTAssertNil(coordinator.inlineWaitReason)
        chat.transcriptToReturn = "Never mind, found it!"
        chat.onRequest = nil
        chat.suspended?.resume()
        await work.value
        XCTAssertNil(coordinator.activeGhostText)
        XCTAssertNil(coordinator.currentBundle)
        XCTAssertFalse(coordinator.isBusy)
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.last?.ocrTranscript, chat.transcriptToReturn)
        XCTAssertNotNil(coordinator.activeGhostText)
    }

    @MainActor func testCompletedReplyReusesOnlyCurrentVerifiedHistory() async throws {
        enum Result: CaseIterable { case unchanged, unverifiable, edited, expired, lostFocus, lostFocusDuringFallback }
        for result in Result.allCases {
            let start = Date(timeIntervalSince1970: 10_000)
            let time = OSAllocatedUnfairLock(initialState: start)
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let chat = ChatFixture()
            chat.patch = try XCTUnwrap(CGContext(data: nil, width: 720, height: 56, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
            let message = ChatMessage("What did you think of the show?", author: .other, sentAt: start, id: "1")
            chat.page = .init(messages: [message]) {
                checks.withLock { $0 += 1 }
                if result == .expired { time.withLock { $0.addTimeInterval(61) } }
                return result != .edited && result != .unverifiable && result != .lostFocusDuringFallback
            }
            if result == .edited {
                chat.onRequest = { [unowned chat] in
                    chat.page = .init(messages: [.init("What did you think of the book?",
                                                      author: .other, sentAt: start, id: "1")])
                    chat.suspended?.resume()
                    chat.suspended = nil
                }
            }
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.historyMinutes = 1
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                          clock: { time.withLock { $0 } })
            let snapshot = composerFixture("com.hnc.Discord", url: "https://discord.com/channels/@me/1")
            let losesFocus = result == .lostFocus || result == .lostFocusDuringFallback
            c.focusRevalidator = { losesFocus && checks.withLock({ $0 }) > 0 ? nil : snapshot }
            await c.handleFocusUpdate(snapshot)
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1, "\(result)")
            XCTAssertEqual(chat.captures.count, 1, "\(result)")
            XCTAssertEqual(checks.withLock { $0 }, 1, "\(result)")
            XCTAssertEqual(chat.textChecks, result == .unchanged || losesFocus ? 0 : 1, "\(result)")
            XCTAssertEqual(c.activeGhostText != nil, result == .unchanged || result == .unverifiable, "\(result)")
            XCTAssertFalse(c.isBusy)
            if losesFocus { XCTAssertNil(c.activeSnapshot) }
        }
    }

    @MainActor func testSlowReplyDoesNotAddAnotherCooldownBeforeFollowingANewDraft() async {
        let chat = ChatFixture()
        let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 100))
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 3)
        config.conversation.continueWhileTyping = true
        let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                               clock: { time.withLock { $0 } })
        let id = UUID()
        await coordinator.handleFocusUpdate(draftSnapshot(nil, id: id))
        chat.onRequest = {}
        let initial = Task { await coordinator.pollCaptureIfNeeded() }
        while chat.suspended == nil { await Task.yield() }
        time.withLock { $0.addTimeInterval(5) }
        chat.onRequest = nil
        chat.suspended?.resume()
        await initial.value
        chat.modelReply = "would next weekend work?"
        await coordinator.handleFocusUpdate(draftSnapshot("would next", id: id))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(coordinator.activeGhostText, " weekend work?")
        XCTAssertEqual(chat.requests.count, 2)
        await coordinator.handleFocusUpdate(draftSnapshot("actually", id: id))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        time.withLock { $0.addTimeInterval(3) }
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 3)
    }

    @MainActor func testMessageChangedBeforeTabRevokesEvenWhenBetweenPolls() async throws {
        let chat = ChatFixture()
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        await coordinator.pollCaptureIfNeeded()
        let token = try XCTUnwrap(coordinator.activeDisplayedToken)
        chat.transcriptToReturn = "Actually, let's do something else"
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertTrue(chat.inserts.isEmpty)
        XCTAssertNil(coordinator.activeGhostText)
    }

    @MainActor func testManualModeEscapeAndAutomaticDeduplication() async {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.automaticSuggestions = false
        let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        XCTAssertEqual(coordinator.inlineWaitReason, .manual)
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.captures.count, 0)
        await coordinator.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertEqual(coordinator.requestCount, 1)
        XCTAssertNil(coordinator.inlineWaitReason)
        coordinator.config.conversation.automaticSuggestions = true
        await coordinator.handleFocusUpdate(composerFixture())
        await coordinator.pollCaptureIfNeeded()
        await coordinator.handleKeyEvent(.escape)
        for _ in 0..<4 { await coordinator.pollCaptureIfNeeded() }
        XCTAssertNil(coordinator.activeGhostText)
        XCTAssertEqual(coordinator.inlineWaitReason, .dismissed)
        XCTAssertEqual(coordinator.requestCount, 2)
        chat.transcriptToReturn = "Changed"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertNotNil(coordinator.activeGhostText)
        XCTAssertNil(coordinator.inlineWaitReason)
        XCTAssertEqual(coordinator.requestCount, 3)
    }

    @MainActor func testInlineWaitReasonTracksEditorStateWithoutReadingOrRequesting() async {
        let chat = ChatFixture()
        let c = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                     backend: chat, capturer: chat, inserter: chat)
        let field = UUID()
        let unverifiedDraft = composerFixture(focusToken: field, empty: false)
        XCTAssertNil(c.inlineWaitReason)
        await c.handleFocusUpdate(unverifiedDraft)
        var focusChecks = 0
        c.focusRevalidator = { focusChecks += 1; return unverifiedDraft }
        for _ in 0..<3 { XCTAssertEqual(c.inlineWaitReason, .emptyFieldRequired) }
        XCTAssertEqual(focusChecks, 0)
        c.focusRevalidator = nil

        c.config.conversation.continueWhileTyping = true
        XCTAssertNil(c.inlineWaitReason)
        await c.handleFocusUpdate(unverifiedDraft)
        XCTAssertEqual(c.inlineWaitReason, .draftUnavailable)
        await c.handleFocusUpdate(draftSnapshot("I can", id: field, focused: false))
        XCTAssertEqual(c.inlineWaitReason, .clickField)
        await c.handleFocusUpdate(draftSnapshot("I can", id: field))
        XCTAssertNil(c.inlineWaitReason)
        await c.handleFocusUpdate(draftSnapshot(nil, id: field))
        XCTAssertNil(c.inlineWaitReason)
        await c.handleFocusUpdate(nil)
        XCTAssertNil(c.inlineWaitReason)

        await c.handleFocusUpdate(unverifiedDraft)
        XCTAssertEqual(c.inlineWaitReason, .draftUnavailable)
        c.pause()
        await c.handleFocusUpdate(unverifiedDraft)
        XCTAssertNil(c.inlineWaitReason)
        XCTAssertTrue(chat.captures.isEmpty)
        XCTAssertEqual(chat.textChecks, 0)
        XCTAssertTrue(chat.requests.isEmpty)
        XCTAssertEqual(c.requestCount, 0)
        XCTAssertEqual(c.localModelRequestCount, 0)
    }

    private func draftSnapshot(_ text: String?, id: UUID, focused: Bool = true,
                               caretX: CGFloat = 195) -> FocusedComposerSnapshot {
        .init(focusToken: id, bundleIdentifier: "com.apple.MobileSMS", appName: "Messages", windowTitle: "Friend",
              windowID: 42, windowFrameAX: CGRect(x: 0, y: 0, width: 600, height: 400),
              inputFrameAX: CGRect(x: 90, y: 340, width: 480, height: 30),
              caretFrameAX: CGRect(x: caretX, y: 345, width: 0, height: 20), axRole: "AXTextField",
              isSecureField: false, isEmpty: text == nil, hasKeyboardFocus: focused, draft: text,
              placeholderValue: "iMessage", processID: 1234)
    }

    @MainActor func testOptInCompletionPreservesPrefixAndBindsToCurrentDraft() async throws {
        let chat = ChatFixture()
        chat.transcriptToReturn = "Want to meet tomorrow?"
        let id = UUID()
        let draft = draftSnapshot("I can", id: id)
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                               backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(draft)
        await coordinator.pollCaptureIfNeeded()
        XCTAssertTrue(chat.requests.isEmpty)
        coordinator.config.conversation.continueWhileTyping = true
        var live = draft
        coordinator.focusRevalidator = { live }
        await coordinator.handleFocusUpdate(draft)
        chat.modelReply = "I can do Friday"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.last?.draftPrefix, "I can")
        XCTAssertEqual(coordinator.activeGhostText, " do Friday")
        XCTAssertEqual(coordinator.currentBundle?.suggestions.count, 1)
        let stale = try XCTUnwrap(coordinator.activeDisplayedToken)
        live = draftSnapshot("Actually ", id: id)
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: stale)
        XCTAssertTrue(chat.inserts.isEmpty)
        await coordinator.handleFocusUpdate(live)
        chat.modelReply = "Actually I need to reschedule"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(coordinator.activeGhostText, "I need to reschedule")
        let fresh = try XCTUnwrap(coordinator.activeDisplayedToken)
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: fresh)
        XCTAssertEqual(chat.inserts, ["I need to reschedule"])
        XCTAssertEqual(chat.requests.count, 2)
    }

    @MainActor func testTypeThroughUsesLocalSuffixThenFollowsANewDirection() async throws {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        let id = UUID()
        let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        chat.transcriptToReturn = "What should we do?"
        chat.modelReply = "let's meet tomorrow"
        await coordinator.handleFocusUpdate(draftSnapshot(nil, id: id))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(coordinator.activeGhostText, "let's meet tomorrow")
        let old = try XCTUnwrap(coordinator.activeDisplayedToken)
        for (prefix, tail) in [("let", "'s meet tomorrow"), ("let's", " meet tomorrow"),
                               ("let's ", "meet tomorrow"), ("let's m", "eet tomorrow"), ("let's", " meet tomorrow")] {
            await coordinator.handleKeyEvent(.otherPrintableOrEditingKey)
            await coordinator.handleFocusUpdate(draftSnapshot(prefix, id: id))
            XCTAssertTrue(coordinator.canReuseTypingCandidates)
            await coordinator.pollCaptureIfNeeded()
            XCTAssertEqual(coordinator.activeGhostText, tail)
            XCTAssertEqual(chat.requests.count, 1)
        }
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertTrue(chat.inserts.isEmpty)
        await coordinator.handleFocusUpdate(draftSnapshot("maybe a", id: id))
        XCTAssertFalse(coordinator.canReuseTypingCandidates)
        chat.modelReply = "maybe a movie instead?"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(chat.requests.last?.draftPrefix, "maybe a")
        XCTAssertEqual(coordinator.activeGhostText, " movie instead?")
        let token = try XCTUnwrap(coordinator.activeDisplayedToken)
        await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertEqual(chat.inserts, [" movie instead?"])
    }

    @MainActor func testDraftRepliesNeverSeedWordsDeletedFromTheirOriginalPrefix() async {
        for reply in ["I can meet Friday after work", "I can meet Saturday", "I can meet Friday"] {
            let chat = ChatFixture(), id = UUID()
            chat.transcriptToReturn = "When can we meet?"
            chat.modelReply = reply
            chat.alternative = "I can meet Friday"
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.continueWhileTyping = true
            config.conversation.instantSuggestions = false
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
            await c.handleFocusUpdate(draftSnapshot("I can meet Friday", id: id))
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.activeGhostText, reply.hasSuffix("after work") ? " after work" : nil)
            await c.handleFocusUpdate(draftSnapshot("I can meet", id: id))
            XCTAssertFalse(c.canReuseTypingCandidates, reply)
            chat.modelReply = "I can meet Monday"
            chat.alternative = "I can meet"
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2, reply)
            XCTAssertEqual(chat.requests.last?.draftPrefix, "I can meet")
            XCTAssertEqual(c.activeGhostText, " Monday", reply)
        }
    }

    @MainActor func testDraftReuseRequiresOriginalPrefixBytesDespiteEquivalentText() async {
        for (original, edited) in [("café", "cafe\u{301}"), ("maybe  a", "maybe a")] {
            let chat = ChatFixture(), id = UUID()
            chat.transcriptToReturn = "What should we do?"
            chat.modelReply = original + " by the river?"
            chat.alternative = original
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.continueWhileTyping = true
            config.conversation.instantSuggestions = false
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
            await c.handleFocusUpdate(draftSnapshot(original, id: id))
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(c.activeGhostText, " by the river?")
            await c.handleFocusUpdate(draftSnapshot(edited, id: id))
            XCTAssertFalse(c.canReuseTypingCandidates)
            chat.modelReply = edited + " outside?"
            chat.alternative = edited
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2)
            XCTAssertTrue(chat.requests.last?.draftPrefix?.utf8.elementsEqual(edited.utf8) == true)
            XCTAssertEqual(c.activeGhostText, " outside?")
        }
    }

    @MainActor func testCorrectedDraftReusesEarlierVerifiedEndingsInTheirOriginalOrder() async throws {
        let chat = ChatFixture(), id = UUID()
        chat.transcriptToReturn = "What should we do?"
        chat.modelReply = "maybe a movie instead?"
        chat.alternative = "maybe a movie tomorrow?"
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await c.handleFocusUpdate(draftSnapshot("maybe a", id: id))
        await c.pollCaptureIfNeeded()
        let old = try XCTUnwrap(c.activeDisplayedToken)
        await c.handleFocusUpdate(draftSnapshot("maybe a movi", id: id))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(c.currentBundle?.suggestions.map(\.text), ["e instead?", "e tomorrow?"])
        XCTAssertEqual(chat.requests.count, 1)
        await c.handleFocusUpdate(draftSnapshot("maybe a movue", id: id))
        chat.modelReply = "maybe a movue night?"
        chat.alternative = "maybe a movue at home?"
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(c.activeGhostText, " night?")
        await c.handleFocusUpdate(draftSnapshot("maybe a movie", id: id))
        XCTAssertTrue(c.canReuseTypingCandidates)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(c.currentBundle?.suggestions.map(\.text), [" instead?", " tomorrow?"])
        XCTAssertEqual(c.activeGhostText, " instead?")
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertTrue(chat.inserts.isEmpty)
        XCTAssertEqual(c.activeGhostText, " instead?")
        let corrected = try XCTUnwrap(c.activeDisplayedToken)
        for _ in 0..<2 {
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: corrected)
            XCTAssertEqual(chat.inserts, [" instead?"])
        }
        XCTAssertEqual(chat.requests.count, 2)
    }

    @MainActor func testEarlierDraftEndingsCannotCrossInvalidationBoundaries() async throws {
        for boundary in ["escape", "idle escape", "queued escape", "restored before escape",
                         "return", "failed refresh", "expiry", "field", "revision"] {
            let time = OSAllocatedUnfairLock(initialState: Date())
            let chat = ChatFixture()
            var id = UUID()
            chat.page = .init(messages: [.init("What should we do?", author: .other, id: "first")])
            chat.modelReply = "maybe a movie instead?"
            chat.alternative = "maybe a movie tomorrow?"
            var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
            config.conversation.continueWhileTyping = true
            config.conversation.instantSuggestions = false
            let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                         clock: { time.withLock { $0 } })
            await c.handleFocusUpdate(draftSnapshot("maybe a", id: id))
            await c.pollCaptureIfNeeded()
            let seed = try XCTUnwrap(c.activeDisplayedToken)
            await c.handleFocusUpdate(draftSnapshot("maybe a movue", id: id))
            let idle = ["idle escape", "queued escape", "restored before escape"].contains(boundary)
            chat.modelReply = idle ? "not an extension" : "maybe a movue night?"
            chat.alternative = "maybe a movue"
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, 2, boundary)
            if idle { XCTAssertNil(c.activeDisplayedToken) }
            let session = c.detailsSession
            let old = c.activeDisplayedToken ?? seed
            switch boundary {
            case "escape", "idle escape": await c.handleKeyEvent(.escape)
            case "return": await c.handleKeyEvent(.returnOrEnter)
            case "failed refresh":
                chat.shouldFailNextRequest = true
                await c.handleKeyEvent(.keyR(modifiers: .option))
                XCTAssertNotNil(c.lastErrorMessage)
                time.withLock { $0.addTimeInterval(5) }
            case "field": id = UUID()
            case "revision":
                chat.page = .init(messages: [.init("What about tomorrow?", author: .other, id: "second")])
            default: break
            }
            await c.handleFocusUpdate(draftSnapshot("maybe a movie", id: id))
            if boundary == "queued escape" || boundary == "restored before escape" {
                XCTAssertNotEqual(c.detailsSession, session)
                if boundary == "restored before escape" {
                    await c.pollCaptureIfNeeded()
                    XCTAssertEqual(c.activeGhostText, " instead?")
                }
                let result = await c.handleKeyEvent(.escape, expectedDetailsSession: session)
                XCTAssertEqual(result, .passThrough)
                XCTAssertFalse(c.canReuseTypingCandidates)
                XCTAssertNil(c.activeDisplayedToken)
            }
            if boundary == "expiry" {
                XCTAssertTrue(c.canReuseTypingCandidates)
                time.withLock { $0.addTimeInterval(31) }
                XCTAssertFalse(c.canReuseTypingCandidates)
            }
            chat.modelReply = "maybe a movie outside?"
            chat.alternative = "maybe a movie"
            await c.pollCaptureIfNeeded()
            XCTAssertEqual(chat.requests.count, boundary == "failed refresh" ? 4 : 3, boundary)
            XCTAssertEqual(chat.requests.last?.draftPrefix, "maybe a movie", boundary)
            XCTAssertEqual(c.activeGhostText, " outside?", boundary)
            if boundary == "queued escape" {
                let fresh = try XCTUnwrap(c.activeDisplayedToken)
                await c.handleKeyEvent(.escape, expectedDetailsSession: session)
                XCTAssertEqual(c.activeDisplayedToken, fresh, "A delayed key cannot dismiss a newer reply")
                XCTAssertTrue(c.canReuseTypingCandidates)
            }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
            XCTAssertTrue(chat.inserts.isEmpty, boundary)
        }
    }

    @MainActor func testMovingVisibleCaretOnlyChangesItsPosition() async throws {
        let chat = ChatFixture()
        chat.transcriptToReturn = "What should we do?"
        chat.modelReply = "café by the river?"
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        let id = UUID()
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        let original = draftSnapshot("café", id: id)
        let moved = draftSnapshot("café", id: id, caretX: 236)
        await c.handleFocusUpdate(original)
        XCTAssertFalse(c.moveVisibleDraftCaret(to: moved))
        await c.pollCaptureIfNeeded()
        let before = try XCTUnwrap(c.activeDisplayedToken)
        let reads = chat.captures.count
        for rejected in [original, draftSnapshot(nil, id: id, caretX: 236),
                         draftSnapshot("café", id: UUID(), caretX: 236),
                         draftSnapshot("café", id: id, focused: false, caretX: 236),
                         draftSnapshot("cafe\u{301}", id: id, caretX: 236),
                         draftSnapshot("café ", id: id, caretX: 236),
                         draftSnapshot("café", id: id, caretX: 10)] {
            XCTAssertFalse(c.moveVisibleDraftCaret(to: rejected))
            XCTAssertEqual(c.activeSnapshot, original)
        }
        XCTAssertTrue(c.moveVisibleDraftCaret(to: moved))
        XCTAssertEqual(c.activeSnapshot, moved)
        XCTAssertEqual(c.activeDisplayedToken, before)
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertEqual(chat.captures.count, reads)
        await c.handleKeyEvent(.escape)
        XCTAssertFalse(c.moveVisibleDraftCaret(to: original))
    }

    @MainActor func testMovedCaretPublishesOnceAfterAnOtherwiseQuietPageCheck() async throws {
        try await checkCaretMovement(returnsToStart: false)
        try await checkCaretMovement(returnsToStart: true)
        try await checkCaretMovement(returnsToStart: true, coalesced: true)
        try await checkCaretMovement(returnsToStart: true, coalesced: true, fails: true)
    }

    @MainActor private func checkCaretMovement(returnsToStart: Bool, coalesced: Bool = false,
                                              fails: Bool = false) async throws {
        let chat = ChatFixture()
        chat.transcriptToReturn = "What should we do?"
        chat.modelReply = "café by the river?"
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        let id = UUID()
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await c.handleFocusUpdate(draftSnapshot("café", id: id))
        await c.pollCaptureIfNeeded()
        let before = try XCTUnwrap(c.activeDisplayedToken)
        let moved = draftSnapshot("café", id: id, caretX: 206)
        chat.holdCapture = true
        let start = expectation(description: "page check suspended")
        chat.onCapture = { start.fulfill() }
        let check = Task { await c.pollCaptureIfNeeded() }
        await fulfillment(of: [start], timeout: 3)
        XCTAssertTrue(c.isCheckingPage)
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertFalse(c.moveVisibleDraftCaret(to: moved))
        // The menu hides the old pixels synchronously. A later movement can
        // cancel the queued focus update before the coordinator sees it.
        c.inlineReplyWillHide()
        if !coalesced { await c.handleFocusUpdate(moved) }
        let final = returnsToStart ? draftSnapshot("café", id: id) : moved
        if returnsToStart { await c.handleFocusUpdate(final) }
        XCTAssertNil(c.activeGhostText)
        var publications = 0
        let observation = c.objectWillChange.sink { publications += 1 }
        defer { observation.cancel() }
        chat.holdCapture = false
        chat.onCapture = nil
        chat.shouldFailNextCapture = fails
        chat.captureContinuation?.resume()
        await check.value
        if fails {
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.activeDisplayedToken)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: before)
            XCTAssertTrue(chat.inserts.isEmpty)
            return
        }
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(c.activeSnapshot, final)
        XCTAssertEqual(c.activeDisplayedToken, before)
        XCTAssertEqual(chat.requests.count, 1)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(publications, 1, "The next unchanged check should stay quiet")
    }

    @MainActor func testEditorNormalizationRebindsTheSuffixBeforeTab() async throws {
        let chat = ChatFixture()
        chat.transcriptToReturn = "What should we do?"
        chat.modelReply = "café by the river?"
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        let id = UUID()
        let composed = draftSnapshot("café", id: id)
        let decomposed = draftSnapshot("cafe\u{301}", id: id)
        XCTAssertEqual(composed.draft, decomposed.draft)
        XCTAssertNotEqual(composed, decomposed)
        XCTAssertFalse(composed.matchesComposer(decomposed))
        XCTAssertFalse(composed.matchesFocusTarget(decomposed))
        XCTAssertTrue(composed.matchesFocusTarget(decomposed, allowInputReflow: true))

        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await c.handleFocusUpdate(draftSnapshot(nil, id: id))
        await c.pollCaptureIfNeeded()
        await c.handleFocusUpdate(composed)
        await c.pollCaptureIfNeeded()
        let old = try XCTUnwrap(c.activeDisplayedToken)
        await c.handleFocusUpdate(decomposed)
        XCTAssertNil(c.activeDisplayedToken)
        XCTAssertEqual(c.activeSnapshot?.draft?.utf16.count, 5)
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertTrue(chat.inserts.isEmpty)
        let current = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(current.text, " by the river?")
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: current)
        XCTAssertEqual(chat.inserts, [" by the river?"])
    }

    @MainActor func testTypedAlternativeExpiresBetweenTheEditAndTheNextPoll() async throws {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let chat = ChatFixture()
        chat.transcriptToReturn = "What should we do?"
        chat.modelReply = "a walk in the park?"
        chat.alternative = "café 👩‍💻 after work?"
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        config.conversation.instantSuggestions = false
        let id = UUID()
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        await c.handleFocusUpdate(draftSnapshot(nil, id: id))
        await c.pollCaptureIfNeeded()

        let typed = "cafe\u{301}  "
        await c.handleFocusUpdate(draftSnapshot(typed, id: id))
        XCTAssertTrue(c.canReuseTypingCandidates)
        await c.pollCaptureIfNeeded()
        let stale = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(stale.text, "👩‍💻 after work?")
        XCTAssertEqual(chat.requests.count, 1)

        let next = typed + "👩‍💻 "
        await c.handleFocusUpdate(draftSnapshot(next, id: id))
        XCTAssertTrue(c.canReuseTypingCandidates)
        time.withLock { $0.addTimeInterval(31) }
        XCTAssertFalse(c.canReuseTypingCandidates)
        chat.modelReply = "café 👩‍💻 by the river?"
        chat.alternative = "a walk?"
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 2)
        XCTAssertEqual(c.activeGhostText, "by the river?")
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: stale)
        XCTAssertTrue(chat.inserts.isEmpty)
        let fresh = try XCTUnwrap(c.activeDisplayedToken)
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: fresh)
        XCTAssertEqual(chat.inserts, ["by the river?"])
    }

    @MainActor func testLocalSuffixRequiresSameConversationAndLatestMessages() async {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        let id = UUID()
        let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        chat.transcriptToReturn = "Want to go out?"
        chat.modelReply = "how about dinner?"
        await coordinator.handleFocusUpdate(draftSnapshot(nil, id: id))
        await coordinator.pollCaptureIfNeeded()
        await coordinator.handleFocusUpdate(draftSnapshot("how", id: id))
        XCTAssertTrue(coordinator.canReuseTypingCandidates)
        chat.transcriptToReturn += "\nActually I'd like to stay home"
        chat.modelReply = "how about a call?"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertEqual(coordinator.activeGhostText, " about a call?")
        XCTAssertEqual(coordinator.requestCount, 2)
        await coordinator.handleFocusUpdate(draftSnapshot("how ab", id: UUID()))
        XCTAssertFalse(coordinator.canReuseTypingCandidates)
    }

    @MainActor func testManualModeRevokesOnNewMessagesWithoutAnotherRequest() async {
        let chat = ChatFixture()
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.automaticSuggestions = false
        let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(composerFixture())
        await coordinator.handleKeyEvent(.keyR(modifiers: .option))
        XCTAssertNotNil(coordinator.activeGhostText)
        chat.transcriptToReturn = "new topic"
        await coordinator.pollCaptureIfNeeded()
        XCTAssertNil(coordinator.activeGhostText)
        XCTAssertEqual(coordinator.requestCount, 1)
    }

    @MainActor func testChangingDraftWhileGeneratingAndSensitiveDraftBothBlock() async {
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.conversation.continueWhileTyping = true
        let chat = ChatFixture()
        let id = UUID()
        let coordinator = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(draftSnapshot("password: hidden", id: id))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertTrue(chat.requests.isEmpty)
        await coordinator.handleFocusUpdate(draftSnapshot("how", id: id))
        chat.modelReply = "how about Friday"
        chat.onRequest = {}
        let work = Task { await coordinator.pollCaptureIfNeeded() }
        while chat.suspended == nil { await Task.yield() }
        await coordinator.handleFocusUpdate(draftSnapshot("how about next week", id: id))
        chat.suspended?.resume()
        await work.value
        XCTAssertNil(coordinator.activeGhostText)
        XCTAssertFalse(coordinator.isBusy)
        XCTAssertEqual(chat.requests.count, 1)
    }

    @MainActor func testThreadPreviewCannotInterceptTabOrInsert() async {
        let chat = ChatFixture()
        let coordinator = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
        await coordinator.handleFocusUpdate(draftSnapshot(nil, id: UUID(), focused: false))
        await coordinator.pollCaptureIfNeeded()
        XCTAssertNotNil(coordinator.activeGhostText)
        XCTAssertTrue(coordinator.currentDisplayedTokens.isEmpty)
        XCTAssertEqual(coordinator.keyAction(for: .tab(modifiers: [])), .passThrough)
        await coordinator.acceptSuggestion(at: 0)
        XCTAssertTrue(chat.inserts.isEmpty)
    }

    @MainActor func testFocusingDuringGenerationKeepsOneRequestAndVerifiesTheNewField() async throws {
        for changed in [false, true] {
            let chat = ChatFixture()
            let fixture = ChatMessage("where would you go on vacation?", author: .other, id: "1")
            chat.page = .init(messages: [fixture])
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            let focus = UUID()
            let preview = draftSnapshot(nil, id: focus, focused: false)
            let field = draftSnapshot(nil, id: focus)
            var live = preview
            c.focusRevalidator = { live }
            let start = AsyncStream<Void>.makeStream()
            chat.onRequest = { start.continuation.yield(()) }
            await c.handleFocusUpdate(preview)
            let pending = Task { await c.pollCaptureIfNeeded() }
            for await _ in start.stream { break }
            live = field
            await c.handleFocusUpdate(field)
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertTrue(c.isGenerating)
            if changed { chat.page = .init(messages: [fixture, .init("already sent", author: .me)]) }
            chat.onRequest = nil
            chat.suspended?.resume()
            await pending.value
            XCTAssertEqual(chat.requests.count, 1)
            XCTAssertEqual(c.activeDisplayedToken?.focusToken, changed ? nil : focus)
            XCTAssertEqual(chat.captures, [false, false])
            XCTAssertTrue(chat.inserts.isEmpty)
        }
    }

    @MainActor func testFocusingDuringEmptyEditorDelayDoesNotRestartTheTimer() async {
        let time = OSAllocatedUnfairLock(initialState: Date())
        let chat = ChatFixture()
        chat.page = .init(messages: [.init("where do you want to go on vacation?", author: .other)])
        var config = AutospeakConfig(debounceSeconds: 2)
        config.conversation.emptyEditorDelay = 0.4
        let c = AutospeakCoordinator(config: config, backend: chat, capturer: chat, inserter: chat,
                                     clock: { time.withLock { $0 } })
        let focus = UUID()
        await c.handleFocusUpdate(draftSnapshot(nil, id: focus, focused: false))
        await c.pollCaptureIfNeeded()
        XCTAssertTrue(c.awaitingDebounce)
        time.withLock { $0.addTimeInterval(0.3) }
        await c.handleFocusUpdate(draftSnapshot(nil, id: focus))
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 0)
        time.withLock { $0.addTimeInterval(0.11) }
        await c.pollCaptureIfNeeded()
        XCTAssertEqual(chat.requests.count, 1)
        XCTAssertEqual(c.activeDisplayedToken?.focusToken, focus)
    }

    @MainActor func testFocusingPreviewKeepsOnlyAnUnchangedReplyAndRechecksBeforeTab() async throws {
        for changed in [false, true] {
            let chat = ChatFixture()
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            let focus = UUID()
            let preview = draftSnapshot(nil, id: focus, focused: false)
            let field = draftSnapshot(nil, id: focus)
            await c.handleFocusUpdate(preview)
            await c.pollCaptureIfNeeded()
            let before = try XCTUnwrap(c.currentBundle?.suggestions.first)
            XCTAssertTrue(c.canKeepPreview(whenFocusing: field))
            XCTAssertFalse(c.canKeepPreview(whenFocusing: draftSnapshot(nil, id: UUID())))
            XCTAssertFalse(c.canKeepPreview(whenFocusing: draftSnapshot("a", id: focus)))
            XCTAssertFalse(c.canKeepPreview(whenFocusing: preview))
            if changed { chat.transcriptToReturn = "A new question for the group" }
            chat.holdCapture = true
            let task = Task { await c.handleFocusUpdate(field) }
            for _ in 0..<100 where chat.captureContinuation == nil { await Task.yield() }
            XCTAssertTrue(c.isCapturing)
            XCTAssertTrue(c.isGhostVisible)
            XCTAssertEqual(c.currentBundle?.suggestions.first?.id, before.id)
            XCTAssertTrue(c.currentDisplayedTokens.isEmpty)
            XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])), .passThrough)
            chat.holdCapture = false
            chat.captureContinuation?.resume()
            await task.value
            if changed {
                XCTAssertNotEqual(c.activeDisplayedToken?.suggestionID, before.id)
            } else {
                XCTAssertEqual(c.activeDisplayedToken?.suggestionID, before.id)
                XCTAssertEqual(chat.requests.count, 1)
            }
            XCTAssertFalse(c.canKeepPreview(whenFocusing: preview))
            XCTAssertTrue(chat.inserts.isEmpty)
        }
    }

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

    @MainActor func testFormattedReadbackKeepsDetailsClosedBeforeOrAfterFocusNotification() async throws {
        for (app, url, expectedApp) in [
            ("com.hnc.Discord", "https://discord.com/channels/1/2", SupportedChatApp.discord),
            ("com.google.Chrome", "https://www.instagram.com/direct/t/42/", .instagram),
            ("com.apple.MobileSMS", nil, .messages)
        ] as [(String, String?, SupportedChatApp)] {
          for notified in [true, false] {
            let chat = ChatFixture(), edit = FormattedEditor()
            chat.modelReply = "that was wild 😭"
            chat.page = .init(messages: [.init("the dog stole my sandwich", author: .other)])
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            let token = UUID()
            let empty = composerFixture(app, focusToken: token, url: url)
            let filled = composerFixture(app, focusToken: token, url: url, empty: false)
            var live = empty
            c.focusRevalidator = { live }
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            let reply = try XCTUnwrap(c.activeDisplayedToken)
            edit.didEdit = {
                live = filled
                if notified { await c.handleFocusUpdate(filled) }
            }
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: reply, via: edit)
            await c.handleFocusUpdate(filled)
            XCTAssertFalse(c.isDetailsOpen)
            XCTAssertNil(c.activeGhostText)
            XCTAssertNil(c.lastErrorMessage)
            XCTAssertEqual(c.pendingManualCopyReply, reply.text)
            XCTAssertEqual(c.status, .watching(expectedApp))
            let duplicate = await c.acceptDisplayedSuggestion(reply, via: edit)
            XCTAssertFalse(duplicate)
            XCTAssertEqual(edit.edits, [reply.text])
            XCTAssertTrue(chat.inserts.isEmpty)
            XCTAssertEqual(chat.requests.count, 1)
            await c.handleFocusUpdate(composerFixture(app, title: "Another chat", url: url))
            XCTAssertNil(c.pendingManualCopyReply)
          }
        }
    }

    @MainActor func testDiscordCopyRecoveryRequiresTheSameComposerAndStillHandlesRealFailures() async throws {
        for changed in [true, false] {
            let chat = ChatFixture(), edit = FormattedEditor()
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0), backend: chat, capturer: chat, inserter: chat)
            var live = composerFixture("com.hnc.Discord", url: "https://discord.com/channels/1/2")
            c.focusRevalidator = { live }
            await c.handleFocusUpdate(live)
            await c.pollCaptureIfNeeded()
            let token = try XCTUnwrap(c.activeDisplayedToken)
            if changed {
                edit.didEdit = { live = composerFixture("com.hnc.Discord", url: "https://discord.com/channels/1/3", empty: false) }
                await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token, via: edit)
                XCTAssertFalse(c.isDetailsOpen)
                XCTAssertNil(c.pendingManualCopyReply)
            } else {
                chat.shouldFailNextInsert = true
                await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
                XCTAssertTrue(c.isDetailsOpen)
                XCTAssertEqual(c.pendingManualCopyReply, token.text)
            }
        }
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
            chat.holdCapture = false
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
        // One retry and one verification after the model returns.
        XCTAssertEqual(chat.captures.count, capturesAfterFail + 2)
        XCTAssertEqual(chat.requests.count, 2)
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
