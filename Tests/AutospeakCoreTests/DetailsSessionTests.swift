import Combine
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

@MainActor private final class CancellationIgnoringDetailsProvider: SuggestionBackend {
    var requests = [SuggestionRequest]()
    var cancelledRequests = Set<Int>()
    private var responses = [Int: CheckedContinuation<SuggestionBundle, Error>]()
    private let started = [XCTestExpectation(description: "Old Details request"),
                           XCTestExpectation(description: "New Details request")]

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        requests.append(request)
        let number = requests.count
        guard number <= started.count else {
            XCTFail("Unexpected Details retry")
            throw CancellationError()
        }
        defer {
            if Task.isCancelled { cancelledRequests.insert(number) }
        }
        // The provider deliberately completes even after its caller is cancelled.
        return try await withCheckedThrowingContinuation { continuation in
            responses[number] = continuation
            started[number - 1].fulfill()
        }
    }

    func waitForRequest(_ number: Int) async throws {
        let result = await XCTWaiter.fulfillment(of: [started[number - 1]], timeout: 2)
        XCTAssertEqual(result, .completed)
        _ = try XCTUnwrap(responses[number])
    }

    func finish(_ number: Int, with result: Result<SuggestionBundle, Error>) {
        responses.removeValue(forKey: number)?.resume(with: result)
    }

    func finishAll() {
        let pending = responses
        responses.removeAll()
        for continuation in pending.values { continuation.resume(throwing: CancellationError()) }
    }
}

final class DetailsSessionTests: XCTestCase {
    @MainActor func testCancelledDetailsCannotLeakIntoNewSessionAfterMemoryClear() async throws {
        for oldFails in [false, true] {
            for oldFinishesFirst in [true, false] {
                let scenario = "old \(oldFails ? "failure" : "success") finishes \(oldFinishesFirst ? "first" : "last")"
                let chat = ActiveChat()
                chat.messages = [.init("Should we meet at the imaginary observatory?", author: .other, id: "observatory")]
                let originalComposer = chat.current
                let provider = CancellationIgnoringDetailsProvider()
                var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
                config.conversation.instantSuggestions = false
                config.conversation.prepareRecentReplies = false
                let c = AutospeakCoordinator(config: config, backend: provider, capturer: chat, inserter: chat,
                                             clock: { Date(timeIntervalSince1970: 300) })
                c.focusRevalidator = { chat.current }
                var publishedBundles = [SuggestionBundle]()
                var publishedErrors = [String]()
                let bundles = c.$currentBundle.compactMap { $0 }.sink { publishedBundles.append($0) }
                let errors = c.$lastErrorMessage.compactMap { $0 }.sink { publishedErrors.append($0) }
                defer {
                    bundles.cancel()
                    errors.cancel()
                    c.clearMemory()
                    provider.finishAll()
                }

                await c.handleFocusUpdate(originalComposer)
                let oldRequest = Task { await c.handleKeyEvent(.keyD(modifiers: .option)) }
                try await provider.waitForRequest(1)
                let oldSession = c.detailsSession
                let oldGeneration = c.currentGenerationID
                let oldEpoch = c.memoryClearEpoch
                XCTAssertTrue(oldSession.isOpen, scenario)
                XCTAssertTrue(c.isGenerating, scenario)

                // Lock drops all context; unlock reacquires the same editor with a fresh token.
                c.clearMemory()
                XCTAssertEqual(c.memoryClearEpoch, oldEpoch + 1, scenario)
                XCTAssertNotEqual(c.currentGenerationID, oldGeneration, scenario)
                XCTAssertFalse(c.isDetailsOpen, scenario)
                XCTAssertFalse(c.isGenerating, scenario)
                XCTAssertNil(c.activeSnapshot, scenario)
                XCTAssertNil(c.currentBundle, scenario)
                XCTAssertNil(c.contextSummary, scenario)
                XCTAssertTrue(c.currentDisplayedTokens.isEmpty, scenario)

                chat.current = composerFixture()
                XCTAssertNotEqual(chat.current.focusToken, originalComposer.focusToken, scenario)
                await c.handleFocusUpdate(chat.current)
                let newRequest = Task { await c.handleKeyEvent(.keyD(modifiers: .option)) }
                try await provider.waitForRequest(2)
                let newSession = c.detailsSession
                let newGeneration = c.currentGenerationID
                let newEpoch = c.memoryClearEpoch
                let newSummary = c.contextSummary
                XCTAssertTrue(newSession.isOpen, scenario)
                XCTAssertNotEqual(oldSession, newSession, scenario)
                XCTAssertTrue(c.isGenerating, scenario)

                let stale = SuggestionBundle(
                    suggestions: [.init(text: "An obsolete reply about the observatory.", tone: "")],
                    topicSummary: "Obsolete observatory details",
                    terms: [.init(term: "Old dome", explanation: "An obsolete fictional meeting place.")],
                    answerToUserQuestion: "An obsolete answer."
                )
                let fresh = SuggestionBundle(
                    suggestions: [.init(text: "Let's meet at the fictional moon garden instead.", tone: "")],
                    topicSummary: "Current moon garden details",
                    terms: [.init(term: "Moon garden", explanation: "A fictional garden.")],
                    answerToUserQuestion: "The current answer."
                )
                let oldResult: Result<SuggestionBundle, Error> = oldFails
                    ? .failure(URLError(.notConnectedToInternet)) : .success(stale)

                if oldFinishesFirst {
                    provider.finish(1, with: oldResult)
                    _ = await oldRequest.value
                    XCTAssertEqual(c.detailsSession, newSession, scenario)
                    XCTAssertEqual(c.currentGenerationID, newGeneration, scenario)
                    XCTAssertEqual(c.memoryClearEpoch, newEpoch, scenario)
                    XCTAssertEqual(c.contextSummary, newSummary, scenario)
                    XCTAssertEqual(c.activeSnapshot?.focusToken, chat.current.focusToken, scenario)
                    XCTAssertTrue(c.isGenerating, scenario)
                    XCTAssertEqual(c.status, .generating(.messages), scenario)
                    XCTAssertNil(c.currentBundle, scenario)
                    XCTAssertTrue(c.currentDisplayedTokens.isEmpty, scenario)
                    XCTAssertTrue(publishedBundles.isEmpty, scenario)
                    XCTAssertTrue(publishedErrors.isEmpty, scenario)
                }

                provider.finish(2, with: .success(fresh))
                _ = await newRequest.value
                let tokens = c.currentDisplayedTokens
                XCTAssertEqual(tokens.map(\.text), fresh.suggestions.map(\.text), scenario)
                XCTAssertEqual(tokens.map(\.focusToken), [chat.current.focusToken], scenario)

                if !oldFinishesFirst {
                    provider.finish(1, with: oldResult)
                    _ = await oldRequest.value
                }

                XCTAssertEqual(provider.cancelledRequests, [1], scenario)
                XCTAssertEqual(provider.requests.map(\.mode), [.moreDetails, .moreDetails], scenario)
                XCTAssertEqual(provider.requests.map(\.windowTitle), [originalComposer.windowTitle, originalComposer.windowTitle], scenario)
                XCTAssertEqual(c.detailsSession, newSession, scenario)
                XCTAssertEqual(c.currentGenerationID, newGeneration, scenario)
                XCTAssertEqual(c.memoryClearEpoch, newEpoch, scenario)
                XCTAssertEqual(c.currentBundle, fresh, scenario)
                XCTAssertEqual(c.currentDisplayedTokens, tokens, scenario)
                XCTAssertFalse(c.isGenerating, scenario)
                XCTAssertNil(c.lastErrorMessage, scenario)
                XCTAssertEqual(publishedBundles, [fresh], scenario)
                XCTAssertTrue(publishedErrors.isEmpty, scenario)
                XCTAssertTrue(chat.inserted.isEmpty, scenario)
            }
        }
    }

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
