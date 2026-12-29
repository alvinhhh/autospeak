import XCTest
@testable import AutospeakCore

@MainActor private final class DetailsProvider: SuggestionBackend {
    var requests = [SuggestionRequest]()
    var holdNext = false
    var held: CheckedContinuation<Void, Never>?

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        let number = requests.count
        if holdNext {
            holdNext = false
            await withCheckedContinuation { held = $0 }
        }
        try Task.checkCancellation()
        return .init(suggestions: [.init(text: "Reply \(number)", tone: "")])
    }
}

final class DetailsSessionTests: XCTestCase {
    @MainActor func testOldPanelCannotReplaceOrCloseTheNextRequest() async throws {
        for changeField in [true, false] {
            let chat = ActiveChat()
            let provider = DetailsProvider()
            let c = AutospeakCoordinator(config: .init(debounceSeconds: 0, minimumRequestIntervalSeconds: 0),
                                         backend: provider, capturer: chat, inserter: chat)
            c.focusRevalidator = { chat.current }
            await c.handleFocusUpdate(chat.current)
            let closed = c.detailsSession
            await c.handleKeyEvent(.keyD(modifiers: .option), expectedDetailsSession: closed)
            let first = c.detailsSession
            XCTAssertTrue(first.isOpen)
            if changeField {
                chat.current = composerFixture(title: "Another chat")
                await c.handleFocusUpdate(chat.current)
            } else {
                c.closeDetails(in: first)
            }
            c.closeDetails(in: first)
            await c.handleKeyEvent(.keyD(modifiers: .option), expectedDetailsSession: closed)
            XCTAssertFalse(c.isDetailsOpen)
            XCTAssertEqual(provider.requests.count, 1)

            provider.holdNext = true
            let opening = Task { await c.handleKeyEvent(.keyD(modifiers: .option)) }
            defer {
                provider.holdNext = false
                provider.held?.resume()
            }
            try await chat.waitFor { provider.held != nil }
            let held = try XCTUnwrap(provider.held)
            let second = c.detailsSession
            let generation = c.currentGenerationID
            let reads = chat.reads + chat.checks
            XCTAssertNotEqual(first, second)
            await c.submitSteeringPrompt("Old question", in: first)
            await c.refreshDetails(in: first)
            await c.handleKeyEvent(.keyR(modifiers: .option), expectedDetailsSession: first)
            c.closeDetails(in: first)
            XCTAssertEqual(c.detailsSession, second)
            XCTAssertEqual(c.currentGenerationID, generation)
            XCTAssertEqual(chat.reads + chat.checks, reads)
            XCTAssertTrue(c.isGenerating)
            held.resume()
            provider.held = nil
            _ = await opening.value
            await c.submitSteeringPrompt("Old question", in: first)
            await c.refreshDetails(in: first)
            XCTAssertEqual(c.currentBundle?.suggestions.first?.text, "Reply 2")
            XCTAssertEqual(provider.requests.map(\.mode), [.moreDetails, .moreDetails])

            await c.handleFocusUpdate(chat.current)
            await c.submitSteeringPrompt("Current question", in: second)
            XCTAssertEqual(provider.requests.last?.userSteeringPrompt, "Current question")
            await c.refreshDetails(in: second)
            XCTAssertEqual(provider.requests.map(\.mode), [.moreDetails, .moreDetails, .steerOrAsk, .moreDetails])
            XCTAssertEqual(c.detailsSession, second)
            c.closeDetails(in: second)
            XCTAssertFalse(c.isDetailsOpen)
            XCTAssertNil(c.currentBundle)
        }
    }

    @MainActor func testLocalRefreshShortcutOnlyLeavesItsOwnPanel() async {
        let chat = ActiveChat()
        let c = chat.coordinator(enabled: false)
        c.config.usesLocalModel = true
        await c.handleFocusUpdate(chat.current)
        await c.handleKeyEvent(.keyD(modifiers: .option))
        let first = c.detailsSession
        c.closeDetails(in: first)
        await c.handleKeyEvent(.keyD(modifiers: .option))
        let second = c.detailsSession
        await c.handleKeyEvent(.keyR(modifiers: .option), expectedDetailsSession: first)
        XCTAssertTrue(c.isDetailsOpen)
        XCTAssertEqual(c.localModelRequestCount, 0)
        await c.handleKeyEvent(.keyR(modifiers: .option), expectedDetailsSession: second)
        XCTAssertFalse(c.isDetailsOpen)
        XCTAssertEqual(c.localModelRequestCount, 1)
        XCTAssertEqual(c.requestCount, 2)
    }

    @MainActor func testTruncatedPreviewRequiresCurrentSessionAndExactToken() async throws {
        let chat = ActiveChat()
        let c = chat.coordinator(enabled: false)
        await c.handleFocusUpdate(chat.current)
        let closed = c.detailsSession
        await c.pollCaptureIfNeeded()
        let token = try XCTUnwrap(c.activeDisplayedToken)
        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token, isGhostTruncated: true)
        let preview = c.detailsSession
        XCTAssertTrue(preview.isOpen)
        let altered = DisplayedSuggestionToken(generationID: token.generationID, suggestionID: token.suggestionID,
                                               text: token.text + "!", focusToken: token.focusToken)
        let stale = await c.acceptDisplayedSuggestion(token, in: closed)
        let mismatch = await c.acceptDisplayedSuggestion(altered, in: preview)
        XCTAssertFalse(stale)
        XCTAssertFalse(mismatch)
        XCTAssertTrue(chat.inserted.isEmpty)
        let accepted = await c.acceptDisplayedSuggestion(token, in: preview)
        XCTAssertTrue(accepted)
        XCTAssertEqual(chat.inserted, [token.text])
        XCTAssertFalse(c.isDetailsOpen)
    }
}
