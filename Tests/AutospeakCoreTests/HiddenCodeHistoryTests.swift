import XCTest
@testable import AutospeakCore

final class HiddenCodeHistoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func original(_ value: String, prefix: String = "") -> String {
        prefix + String(repeating: "x", count: 540) + " ref " + value
    }

    private func read(_ messages: [ChatMessage], into history: inout ConversationHistory,
                      chat: String = "chat", style: Bool = true) -> String {
        var settings = ConversationPreferences()
        settings.contextCharacters = 500
        settings.matchMyStyle = style
        settings.continueWhileTyping = true
        settings.instantSuggestions = true
        return history.read(.init(transcript: "", page: .init(messages: messages)),
                            identity: chat, now: now, settings: settings).text
    }

    private func assertNoOutgoingStyle(_ history: ConversationHistory,
                                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(history.voice, PersonalVoice(), file: file, line: line)
        XCTAssertTrue(history.familiarPhrases.isEmpty, file: file, line: line)
    }

    private func assertDiscarded(_ value: String, prefix: String = "", from history: ConversationHistory,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(history.retainedRowTextBytes, 0, file: file, line: line)
        // Include private carry metadata and caches in the retention check.
        let retained = String(reflecting: history)
        XCTAssertFalse(retained.contains(original(value, prefix: prefix)), file: file, line: line)
        XCTAssertFalse(retained.contains("ref " + value), file: file, line: line)
        XCTAssertFalse(retained.contains(String(reflecting: value)), file: file, line: line)
    }

    private func carry(_ value: String, prefix: String = "", label: String = "is your login code",
                       into history: inout ConversationHistory, style: Bool = true,
                       file: StaticString = #filePath, line: UInt = #line) -> String {
        let outgoing = ChatMessage(original(value, prefix: prefix), author: .me,
                                   sentAt: now.addingTimeInterval(-1), id: "a")
        let anchor = ChatMessage("later?", author: .other, sentAt: now, id: "b")
        XCTAssertEqual(read([outgoing, anchor], into: &history, style: style), "[Other] later?",
                       file: file, line: line)
        XCTAssertNotNil(history.checkedPage, file: file, line: line)
        assertDiscarded(value, prefix: prefix, from: history, file: file, line: line)
        assertNoOutgoingStyle(history, file: file, line: line)

        let edited = ChatMessage(label, author: .other, sentAt: now, id: "b")
        let carried = read([edited], into: &history, style: style)
        assertDiscarded(value, prefix: prefix, from: history, file: file, line: line)
        assertNoOutgoingStyle(history, file: file, line: line)
        return carried
    }

    func testDiscardedOutgoingCodeStaysMaskedWhenRestoredAsIncoming() {
        for (prefix, value) in [("", "197234"), ("📦 ", "197 234")] {
            for style in [true, false] {
                var history = ConversationHistory()
                XCTAssertEqual(carry(value, prefix: prefix, into: &history, style: style),
                               "[Other] [REDACTED]")
                XCTAssertNil(history.checkedPage)

                let restored = ChatMessage(value, author: .other,
                                           sentAt: now.addingTimeInterval(-1), id: "a")
                let other = ChatMessage("hello", author: .other, sentAt: now, id: "other")
                XCTAssertEqual(read([restored, other], into: &history, style: style),
                               "[Other] [REDACTED]\n[Other] hello")
                XCTAssertNil(history.checkedPage)
                XCTAssertFalse(history.turns.contains { $0.text.contains(value) })
                XCTAssertFalse(String(reflecting: history).contains("ref " + value))
                assertNoOutgoingStyle(history)
            }
        }
    }

    func testFullOutgoingRowRestoredAsIncomingKeepsItsCodeMasked() {
        var history = ConversationHistory()
        XCTAssertEqual(carry("197234", prefix: "📦 ", into: &history), "[Other] [REDACTED]")
        let restored = ChatMessage(original("197234", prefix: "📦 "), author: .other,
                                   sentAt: now.addingTimeInterval(-1), id: "a")
        let text = read([restored], into: &history)
        XCTAssertTrue(text.hasSuffix("ref [REDACTED]"))
        XCTAssertFalse(text.contains("197234"))
        XCTAssertNil(history.checkedPage)
        XCTAssertFalse(history.turns.contains { $0.text.contains("197234") })
        assertDiscarded("197234", prefix: "📦 ", from: history)
        assertNoOutgoingStyle(history)
    }

    func testRestoredOutgoingCodeIsMaskedBeforeStyleSampling() {
        var history = ConversationHistory()
        XCTAssertEqual(carry("197234", into: &history), "[Other] [REDACTED]")
        let outgoing = ChatMessage("197234", author: .me,
                                   sentAt: now.addingTimeInterval(-1), id: "a")
        let other = ChatMessage("hello", author: .other, sentAt: now, id: "other")
        XCTAssertEqual(read([outgoing, other], into: &history), "[Other] hello")
        XCTAssertNil(history.checkedPage)

        var expected = ConversationHistory()
        _ = read([.init("[REDACTED]", author: .me, sentAt: now.addingTimeInterval(-1), id: "a"), other],
                 into: &expected)
        XCTAssertEqual(history.textFingerprint, expected.textFingerprint)
        XCTAssertEqual(history.voice, expected.voice)
        XCTAssertEqual(history.familiarPhrases, expected.familiarPhrases)
        XCTAssertFalse(String(reflecting: history).contains("ref 197234"))
        XCTAssertFalse(String(reflecting: history).contains(String(reflecting: "197234")))
    }

    func testOrdinaryEditedLabelLeavesTheRestoredNumberVisible() {
        var history = ConversationHistory()
        XCTAssertEqual(carry("197234", label: "is the order number", into: &history),
                       "[Other] is the order number")
        XCTAssertNotNil(history.checkedPage)
        let restored = ChatMessage("197234", author: .other,
                                   sentAt: now.addingTimeInterval(-1), id: "a")
        let other = ChatMessage("hello", author: .other, sentAt: now, id: "other")
        XCTAssertEqual(read([restored, other], into: &history), "[Other] 197234\n[Other] hello")
        XCTAssertNotNil(history.checkedPage)
        XCTAssertTrue(history.turns.contains { $0.text == "197234" })
    }

    func testHiddenCodeDoesNotConcealAnUnrelatedStableID() {
        var history = ConversationHistory()
        XCTAssertEqual(carry("197234", into: &history), "[Other] [REDACTED]")
        let unrelated = ChatMessage("197234", author: .other, sentAt: now, id: "unrelated")
        let other = ChatMessage("hello", author: .other, sentAt: now, id: "other")
        XCTAssertEqual(read([unrelated, other], into: &history), "[Other] 197234\n[Other] hello")
        XCTAssertNotNil(history.checkedPage)
        XCTAssertTrue(history.turns.contains { $0.text == "197234" })
    }

    func testHiddenCodeIsForgottenWhenTheChatChanges() {
        var history = ConversationHistory()
        XCTAssertEqual(carry("197234", into: &history), "[Other] [REDACTED]")
        let restored = ChatMessage("197234", author: .other,
                                   sentAt: now.addingTimeInterval(-1), id: "a")
        let other = ChatMessage("hello", author: .other, sentAt: now, id: "other")
        XCTAssertEqual(read([restored, other], into: &history, chat: "separate"),
                       "[Other] 197234\n[Other] hello")
        XCTAssertNotNil(history.checkedPage)
        XCTAssertTrue(history.turns.contains { $0.text == "197234" })
    }

    func testRememberedCodeDoesNotMaskTheSuffixOfALongerNumber() {
        for (value, larger) in [("197234", "9197234"), ("197 234", "9197 234")] {
            var history = ConversationHistory()
            let reference = ChatMessage("ref " + value, author: .other, sentAt: now, id: "a")
            let label = ChatMessage("is your login code", author: .other, sentAt: now, id: "b")
            XCTAssertEqual(read([reference, label], into: &history),
                           "[Other] ref [REDACTED]\n[Other] [REDACTED]")
            XCTAssertNil(history.checkedPage)

            for prefix in ["order ", "no "] {
                let edited = ChatMessage(prefix + larger, author: .other, sentAt: now, id: "a")
                let text = read([edited], into: &history)
                XCTAssertEqual(text, "[Other] " + edited.text)
                XCTAssertNotNil(history.checkedPage)
                XCTAssertTrue(history.turns.contains { $0.text == edited.text })
            }
        }
    }
}
