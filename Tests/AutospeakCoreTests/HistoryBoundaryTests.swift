import XCTest
@testable import AutospeakCore

final class HistoryBoundaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var settings: ConversationPreferences {
        var settings = ConversationPreferences()
        settings.contextCharacters = 500
        return settings
    }

    private func read(_ messages: [ChatMessage], into history: inout ConversationHistory)
        -> (text: String, summary: ContextSummary) {
        history.read(.init(transcript: "", page: .init(messages: messages)),
                     identity: "chat", now: now, settings: settings)
    }

    func testClearingAnAnchorRevealsALongDatedBodyButNotAnUndatedBody() {
        let body = String(repeating: "x", count: 8_192)
        for dated in [true, false] {
            var history = ConversationHistory()
            let earlier = ChatMessage(body, author: .other, sentAt: dated ? now : nil, id: "earlier")
            let anchor = ChatMessage("latest?", author: .other, sentAt: now, id: "anchor")
            _ = read([earlier, anchor], into: &history)

            let cleared = ChatMessage("", author: .other, sentAt: now, id: anchor.id)
            let result = read([cleared], into: &history)
            XCTAssertEqual(result.text, dated ? "[Other] …" + String(repeating: "x", count: 491) : "")
            XCTAssertEqual(result.summary.messageCount, dated ? 1 : 0)
        }
    }

    func testLongASCIISuffixKeepsCombiningAndJoinedCharactersAtTheCut() {
        for character in ["e\u{301}", "👩‍💻"] {
            for asciiCount in [490, 491] {
                let tail = String(repeating: "x", count: asciiCount)
                let body = String(repeating: "p", count: 8_192 - character.utf8.count - asciiCount)
                    + character + tail
                let expected = "[Other] …" + (asciiCount == 490 ? character : "") + tail
                let earlier = ChatMessage(body, author: .other, sentAt: now, id: "earlier")
                var direct = ConversationHistory()
                XCTAssertEqual(read([earlier], into: &direct).text, expected,
                               "newest row, \(character), \(asciiCount) ASCII characters")

                var carried = ConversationHistory()
                let anchor = ChatMessage("latest?", author: .other, sentAt: now, id: "anchor")
                _ = read([earlier, anchor], into: &carried)
                let cleared = ChatMessage("", author: .other, sentAt: now, id: anchor.id)
                XCTAssertEqual(read([cleared], into: &carried).text, expected,
                               "carried row, \(character), \(asciiCount) ASCII characters")
            }
        }
    }

    func testCarriedStyleSampleCrossesTheBudgetByOneCharacter() {
        var history = ConversationHistory()
        let sample = ChatMessage("see you later, friend", author: .me, sentAt: now, id: "sample")
        let anchor = ChatMessage(String(repeating: "x", count: 470), author: .other,
                                 sentAt: now, id: "anchor")
        // The incoming line and its separator leave exactly 21 characters for style.
        _ = read([sample, anchor], into: &history)
        XCTAssertEqual(history.voice.sampleCount, 1)

        let longer = ChatMessage(anchor.text + "x", author: .other, sentAt: now, id: anchor.id)
        XCTAssertEqual(read([longer], into: &history).text, "[Other] " + longer.text)
        XCTAssertEqual(history.voice.sampleCount, 0)

        _ = read([anchor], into: &history)
        XCTAssertEqual(history.voice.sampleCount, 1)
    }

    func testSplitLoginLabelBeyondTheDisplayBudgetStillMasksTheValue() {
        let ending = " login \t "
        let longLabel = ChatMessage(String(repeating: "x", count: 8_192 - ending.utf8.count) + ending,
                                    author: .other, sentAt: now, id: "label")
        let suffixes: [[ChatMessage]] = [
            [.init(" \t code:   246810 \t ", author: .other, sentAt: now, id: "value")],
            [.init(" \t code: \t ", author: .unknown, sentAt: now, id: "word"),
             .init(" \t ", author: .unknown, sentAt: now, id: "space"),
             .init(" \t 246810 \t ", author: .other, sentAt: now, id: "value")]
        ]
        for suffix in suffixes {
            var history = ConversationHistory()
            XCTAssertEqual(read([longLabel] + suffix, into: &history).text, "[Other] [REDACTED]")
            XCTAssertNil(history.checkedPage)
        }
    }
}
