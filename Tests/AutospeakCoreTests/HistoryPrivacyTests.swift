import XCTest
@testable import AutospeakCore

final class HistoryPrivacyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func read(_ messages: [ChatMessage], into history: inout ConversationHistory,
                      chat: String = "chat", style: Bool = true) -> String {
        var settings = ConversationPreferences()
        settings.matchMyStyle = style
        return history.read(.init(transcript: "", page: .init(messages: messages)),
                            identity: chat, now: now, settings: settings).text
    }

    func testUndatedValueStaysMaskedAcrossAnIntermediatePage() {
        for id in ["value", nil] {
            var history = ConversationHistory()
            let label = ChatMessage("login code:", author: .other, id: "label")
            let value = ChatMessage("197234", author: .other, id: id)
            let followup = ChatMessage("see you later", author: .other, id: "next")
            XCTAssertFalse(read([label, value, followup], into: &history).contains(value.text))
            XCTAssertEqual(read([followup], into: &history), "[Other] see you later")
            XCTAssertEqual(read([value, followup], into: &history), "[Other] [REDACTED]\n[Other] see you later")
            XCTAssertNil(history.checkedPage)
            XCTAssertEqual(history.retainedRowTextBytes, 0)
            let correction = ChatMessage("Thursday?", author: .other, id: id)
            XCTAssertTrue(read([correction, followup], into: &history).contains(correction.text))
            XCTAssertTrue(read([value, followup], into: &history, chat: "separate").contains(value.text))
        }
    }

    func testRestoredPrefixProtectsAnEditedValueEvenWhenTheLabelWasExcluded() {
        for author in [ChatMessage.Author.other, .me, .unknown] {
            for (heading, first, second) in [("login code:", "197234", "532809"), ("password:", "violet", "tulip")] {
                var history = ConversationHistory()
                let label = ChatMessage(heading, author: author, sentAt: now, id: "label")
                let anchor = ChatMessage("later?", author: .other, sentAt: now, id: "anchor")
                _ = read([label, anchor], into: &history, style: false)
                for raw in [first, second] {
                    let edited = ChatMessage(raw, author: .other, sentAt: now, id: "anchor")
                    let text = read([edited], into: &history, style: false)
                    XCTAssertTrue(text.hasSuffix("[Other] [REDACTED]"), "\(heading) \(author)")
                    XCTAssertFalse(text.contains(raw))
                    XCTAssertNil(history.checkedPage)
                    XCTAssertFalse(history.turns.contains { $0.text.contains(raw) })
                }
            }
        }
    }

    func testOrdinaryRestoredPrefixDoesNotConcealAStandaloneNumber() {
        var history = ConversationHistory()
        let label = ChatMessage("meet at", author: .other, sentAt: now, id: "label")
        let anchor = ChatMessage("later?", author: .other, sentAt: now, id: "anchor")
        _ = read([label, anchor], into: &history)
        let edited = ChatMessage("2027", author: .other, sentAt: now, id: "anchor")
        XCTAssertEqual(read([edited], into: &history), "[Other] meet at\n[Other] 2027")
        XCTAssertNotNil(history.checkedPage)
    }

    func testChangedValueAndMissingMessageIDsCannotRestoreASplitCode() {
        for (oldID, newID, replacement) in [("value" as String?, "value" as String?, "532809"),
                                            ("value", nil, "197234"), (nil, "value", "197234")] {
            var history = ConversationHistory()
            let label = ChatMessage("login code:", author: .other, id: "label")
            let initial = ChatMessage("197234", author: .other, id: oldID)
            let next = ChatMessage("later?", author: .other, id: "next")
            _ = read([label, initial, next], into: &history)
            _ = read([next], into: &history)
            let value = ChatMessage(replacement, author: .other, id: newID)
            XCTAssertEqual(read([value, next], into: &history), "[Other] [REDACTED]\n[Other] later?")
            XCTAssertNil(history.checkedPage)
            XCTAssertFalse(history.turns.contains { $0.text.contains(replacement) })
        }
    }

    func testAnonymousSplitValuesAtTheSameOffsetsRemainDistinct() {
        var history = ConversationHistory()
        let labelsAndValues = (0..<256).flatMap { number in
            [ChatMessage("login code:", author: .other), ChatMessage("\(300000 + number)", author: .other)]
        }
        _ = read(labelsAndValues, into: &history)
        let values = [300000, 300200, 300255].map { ChatMessage(String($0), author: .other) }
        let unrelated = ChatMessage("300256", author: .other)
        let safe = read(values + [unrelated], into: &history)
        XCTAssertEqual(safe, String(repeating: "[Other] [REDACTED]\n", count: values.count) + "[Other] 300256")
        XCTAssertNil(history.checkedPage)
        XCTAssertEqual(history.retainedRowTextBytes, 0)
    }

    func testWholeValueWhenIDsAppearIsAlsoProtectedOnSubsequentEdits() {
        var history = ConversationHistory()
        _ = read([.init("password:", author: .other), .init("violet", author: .other)], into: &history)
        XCTAssertEqual(read([.init("violet", author: .other, id: "id")], into: &history), "[Other] [REDACTED]")
        _ = read([.init("other", author: .other, id: "else")], into: &history)
        let updated = read([.init("violet (changed)", author: .other, id: "id")], into: &history)
        XCTAssertEqual(updated, "[Other] [REDACTED] (changed)")
    }

    func testBoundaryIgnoresEmptyRowsButRespectsAnExcludedPost() {
        for (middle, redacted) in [("", true), ("  \t", true), ("meet at", false)] {
            var history = ConversationHistory()
            let label = ChatMessage("login code:", author: .other, sentAt: now, id: "label")
            let gap = ChatMessage(middle, author: .unknown, sentAt: now, id: "gap")
            let anchor = ChatMessage("later?", author: .other, sentAt: now, id: "anchor")
            _ = read([label, gap, anchor], into: &history)
            let edited = ChatMessage("197234", author: .other, sentAt: now, id: "anchor")
            let updated = read([edited], into: &history)
            XCTAssertEqual(updated.contains(edited.text), !redacted)
            XCTAssertEqual(history.checkedPage == nil, redacted)
        }
    }

    func testRestoredNumberBeforeEditedLabelIsMaskedInBothDirections() {
        var history = ConversationHistory()
        let code = ChatMessage("197234", author: .other, sentAt: now, id: "number")
        let anchor = ChatMessage("later?", author: .other, sentAt: now, id: "anchor")
        _ = read([code, anchor], into: &history)
        let label = ChatMessage("is your login code", author: .other, sentAt: now, id: "anchor")
        let updated = read([label], into: &history)
        XCTAssertFalse(updated.contains(code.text))
        XCTAssertFalse(history.turns.contains { $0.text.contains(code.text) })
        XCTAssertNil(history.checkedPage)
        XCTAssertFalse(read([code], into: &history).contains(code.text))
    }
}
