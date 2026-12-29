import XCTest
@testable import AutospeakCore

@MainActor private final class SessionReplyProvider: SuggestionBackend {
    private var calls = 0

    func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        calls += 1
        return .init(suggestions: [.init(text: "Reply \(calls)", tone: "")])
    }
}

@MainActor private final class HeldSessionInsertion: TextInserting {
    private let started = XCTestExpectation(description: "Tab insertion held")
    private var pending: CheckedContinuation<InsertionResult, Never>?
    private(set) var targets = [FocusedComposerSnapshot]()
    private(set) var writes = [String]()

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        XCTFail("Tab must use the checked insertion")
        return false
    }

    func insertAndCheck(_ text: String, into snapshot: FocusedComposerSnapshot) async -> InsertionResult {
        targets.append(snapshot)
        writes.append(text)
        return await withCheckedContinuation {
            pending = $0
            started.fulfill()
        }
    }

    func waitUntilHeld() async throws {
        let result = await XCTWaiter.fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(result, .completed)
        _ = try XCTUnwrap(pending)
    }

    func finish(_ result: InsertionResult) {
        let continuation = pending
        pending = nil
        continuation?.resume(returning: result)
    }
}

final class SessionInsertionTests: XCTestCase {
    @MainActor func testFormattedEditCannotOfferCopyAfterExplicitDismissal() async throws {
        for input in [KeyboardStateMachine.KeyEvent.escape, .otherPrintableOrEditingKey,
                      .returnOrEnter, .keyD(modifiers: .option)] {
            let chat = ActiveChat()
            let coordinator = chat.coordinator(enabled: false)
            let field = chat.current
            await coordinator.handleFocusUpdate(field)
            await coordinator.pollCaptureIfNeeded()
            let original = try XCTUnwrap(coordinator.activeDisplayedToken)
            if input == .keyD(modifiers: .option) {
                await coordinator.handleKeyEvent(.tab(modifiers: []), expectedToken: original, isGhostTruncated: true)
                XCTAssertTrue(coordinator.isDetailsOpen)
            }
            let edit = HeldSessionInsertion()
            let tab = Task { await coordinator.acceptDisplayedSuggestion(original, via: edit) }
            defer { tab.cancel(); edit.finish(.failed) }
            try await edit.waitUntilHeld()
            await coordinator.handleKeyEvent(input)
            // The editor reflects its own rich-text formatting after the key.
            chat.current = composerFixture(focusToken: field.focusToken, empty: false)
            edit.finish(.editorChanged)
            _ = await tab.value
            XCTAssertNil(coordinator.pendingManualCopyReply, String(describing: input))
            XCTAssertNil(coordinator.lastErrorMessage)
            XCTAssertFalse(coordinator.isDetailsOpen)
            XCTAssertEqual(edit.writes, [original.text])
        }
    }

    @MainActor func testLateTabResultCannotAffectFreshReplyAfterMemoryClearOrChatSwitch() async throws {
        for result in [InsertionResult.verified, .editorChanged, .failed] {
            for (reset, freshInsertionPending) in [(true, false), (true, true), (false, true)] {
                let scenario = "\(result), reset \(reset), fresh insertion pending \(freshInsertionPending)"
                let chat = ActiveChat()
                var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
                config.conversation.instantSuggestions = false
                let c = AutospeakCoordinator(config: config, backend: SessionReplyProvider(),
                                             capturer: chat, inserter: chat,
                                             clock: { Date(timeIntervalSince1970: 300) })
                c.focusRevalidator = { chat.current }
                await c.handleFocusUpdate(chat.current)
                await c.pollCaptureIfNeeded()
                let original = try XCTUnwrap(c.activeDisplayedToken)
                let oldEdit = HeldSessionInsertion()
                let freshEdit = HeldSessionInsertion()
                let oldTab = Task {
                    await c.handleKeyEvent(.tab(modifiers: []), expectedToken: original, via: oldEdit)
                }
                var freshTab: Task<KeyboardStateMachine.KeyAction, Never>?
                defer {
                    oldTab.cancel()
                    freshTab?.cancel()
                    oldEdit.finish(.failed)
                    freshEdit.finish(.failed)
                }
                try await oldEdit.waitUntilHeld()
                XCTAssertTrue(c.isBusy, scenario)
                let oldEpoch = c.memoryClearEpoch
                if reset {
                    c.clearMemory()
                    XCTAssertFalse(c.isBusy, "A reset must release the old insertion, \(scenario)")
                    chat.current = composerFixture()
                } else {
                    chat.current = composerFixture(title: "Rehearsal")
                    chat.messages = [.init("What time is practice?", author: .other, id: "2")]
                }
                await c.handleFocusUpdate(chat.current)
                XCTAssertGreaterThan(c.memoryClearEpoch, oldEpoch, scenario)
                XCTAssertFalse(c.isBusy, scenario)
                await c.pollCaptureIfNeeded()
                let fresh = try XCTUnwrap(c.activeDisplayedToken, scenario)
                XCTAssertNotEqual(fresh.focusToken, original.focusToken, scenario)
                XCTAssertNotEqual(fresh.text, original.text, scenario)
                XCTAssertEqual(c.requestCount, 2, scenario)
                if freshInsertionPending {
                    freshTab = Task {
                        await c.handleKeyEvent(.tab(modifiers: []), expectedToken: fresh, via: freshEdit)
                    }
                    try await freshEdit.waitUntilHeld()
                }
                let session = c.detailsSession
                let generation = c.currentGenerationID
                let epoch = c.memoryClearEpoch
                let status = c.status

                oldEdit.finish(result)
                _ = await oldTab.value
                XCTAssertEqual(c.activeSnapshot, chat.current, scenario)
                XCTAssertEqual(c.currentGenerationID, generation, scenario)
                XCTAssertEqual(c.bundleGenerationID, fresh.generationID, scenario)
                XCTAssertEqual(c.currentBundle?.suggestions.map(\.text), [fresh.text], scenario)
                XCTAssertEqual(c.memoryClearEpoch, epoch, scenario)
                XCTAssertEqual(c.detailsSession, session, scenario)
                XCTAssertEqual(c.status, status, scenario)
                XCTAssertFalse(c.isDetailsOpen, scenario)
                XCTAssertNil(c.pendingManualCopyReply, scenario)
                XCTAssertNil(c.lastErrorMessage, scenario)
                XCTAssertEqual(c.isBusy, freshInsertionPending, scenario)
                XCTAssertEqual(c.activeDisplayedToken, freshInsertionPending ? nil : fresh, scenario)
                XCTAssertEqual(oldEdit.writes, [original.text], scenario)
                XCTAssertEqual(oldEdit.targets.map(\.focusToken), [original.focusToken], scenario)
                XCTAssertTrue(chat.inserted.isEmpty, scenario)

                if let freshTab {
                    freshEdit.finish(.failed)
                    _ = await freshTab.value
                    XCTAssertEqual(freshEdit.writes, [fresh.text], scenario)
                    XCTAssertEqual(freshEdit.targets, [chat.current], scenario)
                    XCTAssertEqual(c.pendingManualCopyReply, fresh.text, scenario)
                    XCTAssertTrue(c.isDetailsOpen, scenario)
                    XCTAssertNotNil(c.lastErrorMessage, scenario)
                } else {
                    await c.handleKeyEvent(.tab(modifiers: []), expectedToken: fresh)
                    XCTAssertEqual(chat.inserted, [fresh.text], scenario)
                    XCTAssertNil(c.pendingManualCopyReply, scenario)
                    XCTAssertFalse(c.isDetailsOpen, scenario)
                }
                XCTAssertFalse(c.isBusy, scenario)
            }
        }
    }
}
