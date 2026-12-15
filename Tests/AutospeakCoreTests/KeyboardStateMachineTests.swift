import XCTest
@testable import AutospeakCore

final class KeyboardStateMachineTests: XCTestCase {
    func testScreenshotShortcutsKeepTheDisplayedRowAndItsTruncationState() {
        for modifiers: KeyboardStateMachine.KeyModifiers in [[.command, .shift], [.command, .shift, .control]] {
            for number in 3...5 {
                var keys = KeyboardStateMachine()
                keys.isAllowedContext = true
                keys.canInsertInline = true
                keys.isGhostVisible = true
                keys.isGhostTruncated = true
                keys.suggestions = ["first", "second"]
                keys.selectedSuggestionIndex = 1
                XCTAssertEqual(keys.handle(.numberKey(number, modifiers: modifiers)), .passThrough)
                XCTAssertTrue(keys.isGhostVisible)
                XCTAssertEqual(keys.handle(.tab(modifiers: [])), .consumeAndPreviewTruncated(index: 1, text: "second"))
            }
        }
    }

    func testScreenshotExceptionDoesNotCoverOtherNumbersOrModifierCombinations() {
        for event: KeyboardStateMachine.KeyEvent in [
            .numberKey(4, modifiers: []), .numberKey(4, modifiers: .shift),
            .numberKey(4, modifiers: .command), .numberKey(4, modifiers: [.command, .shift, .option]),
            .numberKey(2, modifiers: [.command, .shift]), .numberKey(7, modifiers: [.command, .shift])
        ] {
            var keys = KeyboardStateMachine()
            keys.isAllowedContext = true
            keys.isGhostVisible = true
            XCTAssertEqual(keys.handle(event), .dismissGhostAndPassThrough)
            XCTAssertFalse(keys.isGhostVisible)
        }
    }

    func testUnaddressedKeyRequiresActiveExpectedProcess() {
        XCTAssertTrue(KeyboardStateMachine.matchesDestination(target: 0, expected: 42, active: true))
        XCTAssertFalse(KeyboardStateMachine.matchesDestination(target: 0, expected: 42, active: false))
        XCTAssertFalse(KeyboardStateMachine.matchesDestination(target: 21, expected: 42, active: true))
        XCTAssertFalse(KeyboardStateMachine.matchesDestination(target: 0, expected: 0, active: true))
        XCTAssertTrue(KeyboardStateMachine.matchesDestination(target: 42, expected: 42, active: false))
    }

    func testKeys() {
        var keys = KeyboardStateMachine()
        keys.isAllowedContext = true
        keys.suggestions = ["one", "two"]
        XCTAssertEqual(keys.handle(.keyD(modifiers: .option)), .consumeAndToggleDetails)
        XCTAssertEqual(keys.handle(.keyR(modifiers: .option)), .consumeAndRefresh)
        for visible in [false, true] {
            for empty in [false, true] {
                keys.isGhostVisible = visible
                keys.isGhostTruncated = false
                keys.canInsertInline = empty
                XCTAssertEqual(
                    keys.handle(.tab(modifiers: [])),
                    visible && empty ? .consumeAndAcceptSuggestion(index: 0, text: "one") : .passThrough
                )
            }
        }
        keys.isGhostVisible = true
        keys.canInsertInline = true
        keys.isGhostTruncated = true
        XCTAssertEqual(keys.handle(.tab(modifiers: [])), .consumeAndPreviewTruncated(index: 0, text: "one"))
        XCTAssertFalse(keys.isGhostVisible)

        keys.isGhostTruncated = false
        keys.isDetailsOpen = true
        keys.isGhostVisible = true
        XCTAssertEqual(keys.handle(.numberKey(2, modifiers: [])), .consumeAndAcceptSuggestion(index: 1, text: "two"))

        // Cycling MUST immediately clear isGhostVisible so a rapid Tab cannot accept before the new row renders!
        keys.isDetailsOpen = false
        keys.isGhostVisible = true
        XCTAssertEqual(keys.handle(.tab(modifiers: .option)), .consumeAndCycleSuggestion(newIndex: 1, text: "two"))
        XCTAssertFalse(keys.isGhostVisible)
        XCTAssertEqual(keys.handle(.tab(modifiers: [])), .passThrough)
        // Once rendered again, cycling wraps back cleanly
        keys.isGhostVisible = true
        XCTAssertEqual(keys.handle(.tab(modifiers: .option)), .consumeAndCycleSuggestion(newIndex: 0, text: "one"))

        for event: KeyboardStateMachine.KeyEvent in [.escape, .returnOrEnter, .otherPrintableOrEditingKey, .mouseClick, .scrollOrWindowMoved] {
            keys.isGhostVisible = true
            XCTAssertEqual(keys.handle(event), .dismissGhostAndPassThrough)
            XCTAssertFalse(keys.isGhostVisible)
            XCTAssertEqual(keys.handle(event), .passThrough)
        }
    }
}
