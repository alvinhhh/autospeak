import XCTest
@testable import AutospeakCore

final class HistoryBoundaryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var settings: ConversationPreferences {
        var settings = ConversationPreferences()
        settings.contextCharacters = 500
        return settings
    }

    private func read(_ messages: [ChatMessage], into history: inout ConversationHistory,
                      preferences: ConversationPreferences? = nil)
        -> (text: String, summary: ContextSummary) {
        history.read(.init(transcript: "", page: .init(messages: messages)),
                     identity: "chat", now: now, settings: preferences ?? settings)
    }

    private func boundaryTail(count: Int = ConversationHistory.rowLimit - 1) -> [ChatMessage] {
        (0..<count).map { ChatMessage("ok.", author: .other, id: "later-\($0)") }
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

    func testOverLimitPageScansTheCompleteDiscardedLabelWithoutRetainingText() {
        let value = ChatMessage("'painted lantern'", author: .other, id: "value")
        for parts in [["API KEY", ":"], ["secret", "is", "→"], ["password", "", ":", "\u{200D}"]] {
            let heading = parts.map { ChatMessage($0, author: .unknown) }
            var control = ConversationHistory()
            XCTAssertEqual(read(heading + [value], into: &control).text, "[Other] [REDACTED]")

            var history = ConversationHistory()
            let result = read(heading + [value] + boundaryTail(), into: &history,
                              preferences: ConversationPreferences())
            XCTAssertTrue(result.text.hasPrefix("[Other] [REDACTED]\n"), "\(parts)")
            XCTAssertFalse(result.text.contains(value.text))
            XCTAssertEqual(result.summary.messageCount, ConversationHistory.rowLimit)
            XCTAssertTrue(result.summary.limited)
            XCTAssertNil(history.checkedPage)
            XCTAssertFalse(history.permitsDetailsImage)
            XCTAssertEqual(history.retainedRowTextBytes, 0)
            XCTAssertFalse(history.turns.contains { $0.text.contains(value.text) })

            // The new look-behind must still feed the existing split masks.
            let restored = read([value] + boundaryTail(), into: &history,
                                preferences: ConversationPreferences())
            XCTAssertTrue(restored.text.hasPrefix("[Other] [REDACTED]\n"))
            let edited = ChatMessage("'violet curtain'", author: .other, id: value.id)
            let revised = read([edited] + boundaryTail(), into: &history,
                               preferences: ConversationPreferences())
            XCTAssertTrue(revised.text.hasPrefix("[Other] [REDACTED]\n"))
            XCTAssertFalse(revised.text.contains(edited.text))
            XCTAssertEqual(history.retainedRowTextBytes, 0)
        }
    }

    func testEditingADiscardedMultirowLabelInvalidatesThePageCache() {
        var history = ConversationHistory()
        let value = ChatMessage("'painted lantern'", author: .other, id: "value")
        let rest = [ChatMessage(":", author: .me, id: "separator"), value] + boundaryTail()
        func page(_ heading: String) -> [ChatMessage] {
            [ChatMessage(heading, author: .me, id: "heading")] + rest
        }
        let ordinary = page("PROP LABEL")
        XCTAssertTrue(read(ordinary, into: &history, preferences: ConversationPreferences()).text.contains(value.text))
        _ = read(ordinary, into: &history, preferences: ConversationPreferences())
        XCTAssertTrue(history.reusedPage)

        let sensitive = page("API KEY")
        let edited = read(sensitive, into: &history, preferences: ConversationPreferences())
        XCTAssertFalse(history.reusedPage)
        XCTAssertTrue(edited.text.hasPrefix("[Other] [REDACTED]\n"))
        XCTAssertFalse(edited.text.contains(value.text))
        XCTAssertNil(history.checkedPage)
        _ = read(sensitive, into: &history, preferences: ConversationPreferences())
        XCTAssertTrue(history.reusedPage)
    }

    func testMediaChangesInDiscardedContextInvalidateThePrivacyScan() {
        let value = ChatMessage("'painted lantern'", author: .other, id: "value")
        let typed = ChatMessage("[Shared an image]", author: .other, id: "bridge")
        let media = ChatMessage("", author: .other, id: "bridge", media: .image)
        // Exercise an attachment on each side of the retained-row boundary.
        for tailCount in [ConversationHistory.rowLimit - 3, ConversationHistory.rowLimit - 1] {
            var history = ConversationHistory()
            func page(_ bridge: ChatMessage) -> [ChatMessage] {
                [ChatMessage("API KEY", author: .me, id: "heading"), bridge,
                 ChatMessage(":", author: .me, id: "separator"), value] + boundaryTail(count: tailCount)
            }
            let before = read(page(typed), into: &history, preferences: ConversationPreferences())
            XCTAssertTrue(before.text.contains(value.text))
            let after = read(page(media), into: &history, preferences: ConversationPreferences())
            XCTAssertFalse(history.reusedPage)
            XCTAssertFalse(after.text.contains(value.text))
            XCTAssertTrue(after.text.contains("[Other] [REDACTED]"))
            if tailCount == ConversationHistory.rowLimit - 3 {
                XCTAssertTrue(after.text.hasPrefix("[Other] [Shared an image]\n"))
            }
            XCTAssertNil(history.checkedPage)
            XCTAssertEqual(history.retainedRowTextBytes, 0)
        }
    }

    func testOverLimitPagesConcealTextWhenDiscardedContextExceedsEitherBound() {
        let heading = [ChatMessage("API KEY", author: .unknown), ChatMessage(":", author: .unknown)]
        let excessiveRows = heading + Array(repeating: ChatMessage("", author: .unknown),
                                           count: ConversationHistory.rowLimit)
        let excessiveBytes = heading + [ChatMessage(String(repeating: " ", count: 65 * 1_024), author: .unknown)]
        let value = ChatMessage("'painted lantern'", author: .other, id: "value")
        for context in [excessiveRows, excessiveBytes] {
            var history = ConversationHistory()
            let messages = context + [value] + boundaryTail()
            let result = read(messages, into: &history, preferences: ConversationPreferences())
            XCTAssertEqual(result.text, Array(repeating: "[Other] [REDACTED]",
                                             count: ConversationHistory.rowLimit).joined(separator: "\n"))
            XCTAssertTrue(result.summary.limited)
            XCTAssertNil(history.checkedPage)
            XCTAssertFalse(history.permitsDetailsImage)
            XCTAssertEqual(history.retainedRowTextBytes, 0)
            _ = read(messages, into: &history, preferences: ConversationPreferences())
            XCTAssertTrue(history.reusedPage)
        }
    }
}
