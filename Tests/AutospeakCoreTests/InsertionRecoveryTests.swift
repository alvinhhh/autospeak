import XCTest
import os
@testable import AutospeakCore

@MainActor private final class SuspendedInsertion: TextInserting {
    var readback: CheckedContinuation<Bool, Never>?
    var writes = [String]()

    func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool {
        writes.append(text)
        return await withCheckedContinuation { readback = $0 }
    }
}

final class InsertionRecoveryTests: XCTestCase {
    @MainActor func testFailedReadbackOnlyOffersCopyForAnUninterruptedEdit() async throws {
        enum Event: CaseIterable { case none, delete, typing, returnBeforeNotification, escape, closeDetails, liveEdit }
        for event in Event.allCases {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: false)
            let empty = chat.current
            let filled = composerFixture(focusToken: empty.focusToken, empty: false)
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            let token = try XCTUnwrap(c.activeDisplayedToken)
            if event == .closeDetails {
                await c.handleKeyEvent(.tab(modifiers: []), expectedToken: token, isGhostTruncated: true)
                XCTAssertTrue(c.isDetailsOpen)
            }
            let edit = SuspendedInsertion()
            let attempt = Task { await c.acceptDisplayedSuggestion(token, via: edit) }
            try await chat.waitFor { edit.readback != nil }
            XCTAssertNil(c.activeDisplayedToken)
            switch event {
            case .none: break
            case .delete:
                chat.current = filled
                await c.handleFocusUpdate(filled)
                chat.current = empty
                await c.handleFocusUpdate(empty)
            case .typing: await c.handleKeyEvent(.otherPrintableOrEditingKey)
            case .returnBeforeNotification: await c.handleKeyEvent(.returnOrEnter)
            case .escape: await c.handleKeyEvent(.escape)
            case .closeDetails: await c.handleKeyEvent(.keyD(modifiers: .option))
            case .liveEdit: chat.current = filled
            }
            edit.readback?.resume(returning: false)
            let accepted = await attempt.value
            XCTAssertFalse(accepted)
            XCTAssertEqual(edit.writes, [token.text])
            XCTAssertFalse(c.isBusy)
            XCTAssertEqual(c.isDetailsOpen, event == .none)
            XCTAssertEqual(c.pendingManualCopyReply, event == .none ? token.text : nil)
            XCTAssertEqual(c.lastErrorMessage != nil, event == .none)
            if event == .delete {
                await c.pollCaptureIfNeeded()
                XCTAssertEqual(c.activeGhostText, token.text)
                XCTAssertEqual(c.requestCount, 1)
            }
        }
    }

    @MainActor func testSendDuringReadbackStaysQuietUntilANewIncomingMessage() async throws {
        for lateReturn in [false, true] {
            let chat = ActiveChat()
            let c = chat.coordinator(enabled: false)
            let empty = chat.current
            await c.handleFocusUpdate(empty)
            await c.pollCaptureIfNeeded()
            let token = try XCTUnwrap(c.activeDisplayedToken)
            let edit = SuspendedInsertion()
            let attempt = Task { await c.acceptDisplayedSuggestion(token, via: edit) }
            try await chat.waitFor { edit.readback != nil }
            chat.current = composerFixture(focusToken: empty.focusToken, empty: false)
            await c.handleFocusUpdate(chat.current)
            let origin = try XCTUnwrap(c.draftOrigin)
            if !lateReturn { await c.handleKeyEvent(.returnOrEnter) }
            chat.current = empty
            await c.handleFocusUpdate(empty)
            if lateReturn { await c.handleKeyEvent(.returnOrEnter, sendOrigin: origin) }
            edit.readback?.resume(returning: false)
            let accepted = await attempt.value
            XCTAssertFalse(accepted)
            XCTAssertFalse(c.isDetailsOpen)
            XCTAssertNil(c.pendingManualCopyReply)
            XCTAssertNil(c.lastErrorMessage)
            chat.clock.withLock { $0.addTimeInterval(12) }
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeDisplayedToken)
            XCTAssertEqual(c.requestCount, 1)
            chat.messages.append(.init("What about live recordings?", author: .other, id: "2"))
            await c.pollCaptureIfNeeded(incomingHint: true)
            XCTAssertNotNil(c.activeDisplayedToken)
            XCTAssertEqual(c.requestCount, 2)
            XCTAssertEqual(edit.writes, [token.text])
        }
    }
}
