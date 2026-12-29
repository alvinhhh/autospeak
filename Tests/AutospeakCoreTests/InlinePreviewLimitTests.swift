import XCTest
import os
@testable import AutospeakCore

@MainActor private final class InlinePreviewBackend: SuggestionBackend {
    let replies: [String]
    var requests = [SuggestionRequest]()

    init(_ replies: [String]) { self.replies = replies }

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        return .init(suggestions: replies.map { .init(text: $0, tone: "") })
    }
}

@MainActor
final class InlinePreviewLimitTests: XCTestCase {
    private func shown(_ replies: [String], draft: String? = nil) async
        -> (chat: ActiveChat, backend: InlinePreviewBackend, coordinator: AutospeakCoordinator) {
        let chat = ActiveChat()
        if let draft { chat.current = chat.typing(draft) }
        let backend = InlinePreviewBackend(replies)
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0,
                                     maxGhostTextCharacters: 5)
        config.usesLocalModel = false
        config.temporaryLocalReplies = false
        config.conversation.instantSuggestions = false
        config.conversation.prepareRecentReplies = false
        config.conversation.continueWhileTyping = true
        let coordinator = AutospeakCoordinator(config: config, backend: backend, capturer: chat, inserter: chat,
                                               clock: { [clock = chat.clock] in clock.withLock { $0 } })
        coordinator.focusRevalidator = { [weak chat] in chat?.current }
        await coordinator.handleFocusUpdate(chat.current)
        await coordinator.pollCaptureIfNeeded()
        return (chat, backend, coordinator)
    }

    func testOverBudgetReplyOpensFullPreviewWithoutCallerTruncationFlag() async throws {
        let reply = "I cannot agree."
        let (chat, backend, c) = await shown([reply])
        let token = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(token.text, reply)
        XCTAssertEqual(c.currentBundle?.suggestions.map(\.text), [reply])
        XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])),
                       .consumeAndPreviewTruncated(index: 0, text: reply))

        let action = await c.handleKeyEvent(.tab(modifiers: []))
        XCTAssertEqual(action, .consumeAndPreviewTruncated(index: 0, text: reply))
        XCTAssertTrue(c.isDetailsOpen)
        XCTAssertFalse(c.isGhostVisible)
        XCTAssertEqual(c.previewedTruncatedSuggestion?.text, reply)
        XCTAssertTrue(chat.inserted.isEmpty)
        XCTAssertEqual(backend.requests.count, 1)

        let panel = c.detailsSession
        let accepted = await c.handleKeyEvent(.numberKey(1, modifiers: []), expectedToken: token,
                                             expectedDetailsSession: panel)
        XCTAssertEqual(accepted, .consumeAndAcceptSuggestion(index: 0, text: reply))
        XCTAssertFalse(c.isDetailsOpen)
        await c.handleKeyEvent(.numberKey(1, modifiers: []), expectedToken: token,
                               expectedDetailsSession: panel)
        XCTAssertEqual(chat.inserted, [reply])
        XCTAssertEqual(backend.requests.count, 1)
    }

    func testLongDraftEndingPreviewsAndInsertsTheCompleteSuffix() async throws {
        let draft = "I can", reply = "I cannot agree.", suffix = "not agree."
        let (chat, backend, c) = await shown([reply], draft: draft)
        let token = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(backend.requests.first?.draftPrefix, draft)
        XCTAssertEqual(c.currentBundle?.suggestions.map(\.text), [suffix])
        XCTAssertEqual(token.text, suffix)

        let action = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertEqual(action, .consumeAndPreviewTruncated(index: 0, text: suffix))
        XCTAssertTrue(c.isDetailsOpen)
        XCTAssertEqual(c.previewedTruncatedSuggestion?.text, suffix)
        XCTAssertTrue(chat.inserted.isEmpty)
        XCTAssertEqual(backend.requests.count, 1)

        await c.handleKeyEvent(.numberKey(1, modifiers: []), expectedToken: token,
                               expectedDetailsSession: c.detailsSession)
        XCTAssertEqual(chat.inserted, [suffix])
        XCTAssertEqual(draft + chat.inserted.joined(), reply)
        XCTAssertFalse(c.isDetailsOpen)
        XCTAssertEqual(backend.requests.count, 1)
    }

    func testExactFitEmojiReplyAcceptsDirectlyWithTab() async throws {
        let reply = "abcd👩🏽‍💻"
        XCTAssertEqual(reply.count, 5)
        let (chat, backend, c) = await shown([reply])
        let token = try XCTUnwrap(c.activeDisplayedToken)
        XCTAssertEqual(token.text, reply)
        XCTAssertEqual(c.currentBundle?.suggestions.map(\.text), [reply])
        XCTAssertEqual(c.keyAction(for: .tab(modifiers: [])),
                       .consumeAndAcceptSuggestion(index: 0, text: reply))

        let action = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token)
        XCTAssertEqual(action, .consumeAndAcceptSuggestion(index: 0, text: reply))
        XCTAssertEqual(chat.inserted, [reply])
        XCTAssertFalse(c.isDetailsOpen)
        XCTAssertNil(c.previewedTruncatedSuggestion)
        XCTAssertEqual(backend.requests.count, 1)
    }

    func testCyclingToLongReplyRejectsOldTokenAndPreviewsCurrentReply() async throws {
        let reply = "I cannot agree."
        let (chat, backend, c) = await shown(["short", reply])
        let old = try XCTUnwrap(c.activeDisplayedToken)
        let next = try XCTUnwrap(c.displayedToken(forSuggestionAt: 1))
        let cycle = await c.handleKeyEvent(.tab(modifiers: .option), expectedToken: next)
        XCTAssertEqual(cycle, .consumeAndCycleSuggestion(newIndex: 1, text: reply))
        XCTAssertEqual(c.activeDisplayedToken, next)

        let stale = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: old)
        XCTAssertEqual(stale, .passThrough)
        XCTAssertFalse(c.isDetailsOpen)
        XCTAssertTrue(chat.inserted.isEmpty)

        let action = await c.handleKeyEvent(.tab(modifiers: []), expectedToken: next)
        XCTAssertEqual(action, .consumeAndPreviewTruncated(index: 1, text: reply))
        XCTAssertTrue(c.isDetailsOpen)
        XCTAssertEqual(c.previewedTruncatedSuggestion?.id, next.suggestionID)
        XCTAssertEqual(c.previewedTruncatedSuggestion?.text, reply)
        XCTAssertTrue(chat.inserted.isEmpty)
        await c.handleKeyEvent(.numberKey(2, modifiers: []), expectedToken: next,
                               expectedDetailsSession: c.detailsSession)
        XCTAssertEqual(chat.inserted, [reply])
        XCTAssertEqual(backend.requests.count, 1)
    }

    func testExtraInlineChoiceHasAnInsertKeyInDetails() async throws {
        let replies = ["ok", "why", "sure", "fine", "maybe", "that depends on the day", "which one?"]
        let (chat, backend, c) = await shown(replies)
        let original = c.currentDisplayedTokens
        for index in 1...5 {
            await c.handleKeyEvent(.tab(modifiers: .option), expectedToken: original[index])
        }
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: original[5])
        XCTAssertEqual(c.previewedTruncatedSuggestion?.id, original[5].suggestionID)
        XCTAssertEqual(Set(c.currentDisplayedTokens.map(\.suggestionID)), Set(original.map(\.suggestionID)))
        let index = c.selectedSuggestionIndex
        XCTAssertLessThan(index, 5)
        XCTAssertEqual(c.displayedToken(forSuggestionAt: index), original[5])
        XCTAssertTrue(chat.inserted.isEmpty)
        let panel = c.detailsSession
        await c.handleKeyEvent(.numberKey(index + 1, modifiers: []), expectedToken: original[0],
                               expectedDetailsSession: panel)
        XCTAssertTrue(chat.inserted.isEmpty)
        await c.handleKeyEvent(.numberKey(index + 1, modifiers: []), expectedToken: original[5],
                               expectedDetailsSession: panel)
        XCTAssertEqual(chat.inserted, [replies[5]])
        XCTAssertEqual(backend.requests.count, 1)
    }
}
