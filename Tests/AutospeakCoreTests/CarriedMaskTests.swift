import XCTest
@testable import AutospeakCore

final class CarriedMaskTests: XCTestCase {
    // The discarded prefix has different grapheme and UTF-16 lengths.
    private let longRow = "📦 " + String(repeating: "paper ", count: 90) + "reference 197234"

    private func replay(_ text: String, edit: String, id: String? = "value")
        -> (initial: String, carried: String, restored: String) {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let value = ChatMessage(text, author: .other, sentAt: now.addingTimeInterval(-1), id: id)
        let anchor = ChatMessage("later?", author: .other, sentAt: now, id: "anchor")
        let edited = ChatMessage(edit, author: .other, sentAt: now, id: "anchor")
        var history = ConversationHistory()
        var settings = ConversationPreferences()
        settings.contextCharacters = 500
        func read(_ messages: [ChatMessage]) -> String {
            history.read(.init(transcript: "", page: .init(messages: messages)),
                         identity: "chat", now: now, settings: settings).text
        }

        let initial = read([value, anchor])
        let carried = read([edited])
        let restored = read([value])
        if edit == "is your login code" {
            XCTAssertNil(history.checkedPage)
            XCTAssertFalse(history.turns.contains { $0.text.contains("197234") })
            let other = history.read(.init(transcript: "", page: .init(messages: [value])),
                                     identity: "other", now: now, settings: settings)
            XCTAssertTrue(other.text.hasSuffix("197234"))
        }
        return (initial, carried, restored)
    }

    func testRestoredCodeStaysMaskedAfterCarryingOnlyTheSuffix() {
        let pages = replay(longRow, edit: "is your login code")
        XCTAssertEqual(pages.carried, "[Other] [REDACTED]")
        XCTAssertTrue(pages.restored.hasSuffix("reference [REDACTED]"))
        XCTAssertFalse(pages.restored.contains("197234"))
    }

    func testRestoredCodeStaysMaskedAfterAnEarlierEmailRedaction() {
        let pages = replay("Ask robin@example.test about 197234", edit: "is your login code")
        XCTAssertEqual(pages.initial, "[Other] Ask [REDACTED] about 197234\n[Other] later?")
        XCTAssertEqual(pages.carried, "[Other] Ask [REDACTED] about [REDACTED]\n[Other] [REDACTED]")
        XCTAssertEqual(pages.restored, "[Other] Ask [REDACTED] about [REDACTED]")
    }

    func testAnonymousValueAfterExpandingAndShrinkingRedactions() {
        for text in ["pwd:x about 197234", "pwd:x ask robin@example.test about 197234",
                     "pwd:x " + longRow, longRow.replacingOccurrences(of: "reference", with: "robin@example.test")] {
            let pages = replay(text, edit: "is your login code", id: nil)
            XCTAssertTrue(pages.restored.hasSuffix("[REDACTED]"))
            XCTAssertFalse(pages.restored.contains("197234"))
        }
    }

    func testOrdinaryEditLeavesRestoredReferenceNumberVisible() {
        let pages = replay(longRow, edit: "is the order number")
        XCTAssertTrue(pages.restored.hasSuffix("reference 197234"))
    }

    func testSuffixSurvivesAnEditOrAnIDTransitionButDoesNotMaskDifferentRows() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let original = "reference 197234"
        let changes: [(String?, String?, String, Bool)] = [
            ("a", "a", "updated " + original, true),
            ("a", "a", "197234", true),
            ("a", nil, original, true),
            (nil, "a", original, true),
            ("a", "b", original, false),
            ("a", nil, "different " + original, false),
            ("a", "a", "reference 197235", false)
        ]
        for (oldID, newID, text, hidden) in changes {
            var history = ConversationHistory()
            func read(_ rows: [ChatMessage]) -> String {
                history.read(.init(transcript: "", page: .init(messages: rows)),
                             identity: "chat", now: now, settings: .init()).text
            }
            _ = read([.init(original, author: .other, sentAt: now, id: oldID),
                      .init("later?", author: .other, sentAt: now, id: "b2")])
            _ = read([.init("is your login code", author: .other, sentAt: now, id: "b2")])
            _ = read([.init("something else", author: .other, sentAt: now, id: "c")])
            let restored = read([.init(text, author: .other, sentAt: now, id: newID)])
            XCTAssertEqual(restored.hasSuffix("[REDACTED]"), hidden, text)
            XCTAssertEqual(history.checkedPage == nil, hidden, text)
            XCTAssertEqual(history.turns.contains { $0.text == text }, !hidden, text)
        }
    }

    func testEditedTextIsRememberedWhenTheCodeDoesNotMove() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var history = ConversationHistory()
        func read(_ rows: [ChatMessage]) -> String {
            history.read(.init(transcript: "", page: .init(messages: rows)),
                         identity: "chat", now: now, settings: .init()).text
        }
        _ = read([.init("ref 197234", author: .other, sentAt: now, id: "a"),
                  .init("is your login code", author: .other, sentAt: now, id: "b")])
        let updated = read([.init("new 197234", author: .other, sentAt: now, id: "a")])
        XCTAssertEqual(updated, "[Other] new [REDACTED]")
        _ = read([.init("later", author: .other, sentAt: now, id: "c")])
        XCTAssertEqual(read([.init("new 197234", author: .other, sentAt: now)]), updated)
        XCTAssertNil(history.checkedPage)
    }
}
