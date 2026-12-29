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

    func testPageReuseRequiresCurrentSettingsIdentityTimeAndExactRows() {
        var history = ConversationHistory()
        var preferences = settings
        preferences.historyMinutes = 1
        func reused(_ id: String?, at seconds: Double = 0, chat: String = "a") -> Bool {
            let rows = [ChatMessage("earlier", author: .me, sentAt: now, id: id),
                        ChatMessage("tomorrow?", author: .other, sentAt: now, id: "target")]
            let page = CapturedWindowContext(transcript: "", page: .init(messages: rows))
            _ = history.read(page, identity: chat, now: now.addingTimeInterval(seconds), settings: preferences)
            return history.reusedPage
        }
        XCTAssertFalse(reused("first"))
        XCTAssertTrue(reused("first", at: 1))
        XCTAssertFalse(reused("edited", at: 2))
        XCTAssertTrue(reused("edited", at: 3))
        XCTAssertFalse(reused(nil, at: 4))
        XCTAssertFalse(reused("", at: 5))
        XCTAssertTrue(reused("", at: 6))
        preferences.matchMyStyle.toggle()
        XCTAssertFalse(reused("", at: 7))
        XCTAssertTrue(reused("", at: 8))
        XCTAssertFalse(reused("", at: 61))
        XCTAssertFalse(reused("", at: 62, chat: "b"))
        XCTAssertTrue(reused("", at: 63, chat: "b"))
        _ = history.read(.init(transcript: "screen text"), identity: "b", now: now, settings: preferences)
        XCTAssertFalse(history.reusedPage)
        XCTAssertFalse(reused("", at: 64, chat: "b"))
    }

    func testChangingAnIDAtABlockBoundaryInvalidatesThePage() throws {
        var history = ConversationHistory()
        func check(_ id: String, text: String = "hello") throws -> ConversationHistory.CheckedPage {
            let messages = [ChatMessage(text, author: .other, sentAt: now, id: id)]
            _ = read(messages, into: &history)
            return try XCTUnwrap(history.checkedPage)
        }
        // 28 bytes precede this ID. Exercise an exact fill, a split before
        // the next length, and fields large enough to bypass the buffer.
        for size in [8_192 - 29, 8_192 - 28, 8_191, 8_192, 8_193] {
            let prefix = String(repeating: "x", count: size - 3) + "\0"
            let original = try check(prefix + "é")
            XCTAssertEqual(try check(prefix + "é"), original)
            XCTAssertTrue(history.reusedPage)
            let edited = try check(prefix + "ê")
            XCTAssertFalse(history.reusedPage)
            XCTAssertNotEqual(edited, original)
            XCTAssertNotEqual(try check(prefix + "ê", text: "hullo"), edited)
        }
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
