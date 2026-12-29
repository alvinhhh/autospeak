import XCTest
@testable import AutospeakCore

final class HistoryOverlapTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private var settings: ConversationPreferences {
        var settings = ConversationPreferences()
        settings.historyMinutes = 1
        settings.contextCharacters = 500
        return settings
    }

    private func read(_ messages: [ChatMessage], into history: inout ConversationHistory,
                      settings: ConversationPreferences, at seconds: TimeInterval = 0)
        -> (text: String, summary: ContextSummary) {
        history.read(.init(transcript: "", page: .init(messages: messages)), identity: "chat",
                     now: now.addingTimeInterval(seconds), settings: settings)
    }

    func testShorterOverlappingAnchorRevealsUnrenderedIncomingAndStyleSample() {
        var history = ConversationHistory()
        let earlier = ChatMessage("earlier question?", author: .other, sentAt: now, id: "earlier")
        let sample = ChatMessage("that works for me", author: .me, sentAt: now, id: "sample")
        let anchor = ChatMessage(String(repeating: "a", count: 480), author: .other,
                                 sentAt: now, id: "anchor")
        let initial = read([earlier, sample, anchor], into: &history, settings: settings)
        XCTAssertEqual(initial.text, "[Other] " + anchor.text)
        XCTAssertTrue(initial.summary.limited)
        XCTAssertEqual(history.turns.map(\.text), [anchor.text])
        XCTAssertEqual(history.voice.sampleCount, 0)

        let edited = ChatMessage("later?", author: .other, sentAt: now, id: anchor.id)
        let revealed = read([edited], into: &history, settings: settings)
        XCTAssertEqual(revealed.text, "[Other] earlier question?\n[Other] later?")
        XCTAssertEqual(revealed.summary.messageCount, 2)
        XCTAssertFalse(revealed.summary.includesUndated)
        XCTAssertFalse(revealed.summary.limited)
        XCTAssertEqual(history.turns.map(\.text), [earlier.text, edited.text])
        XCTAssertEqual(history.voice.sampleCount, 1)
    }

    func testOnlyRowsThatCanReturnKeepTextOutsideTheCurrentTranscript() {
        var history = ConversationHistory()
        let long = String(repeating: "abcde", count: 200)
        let rows = [
            ChatMessage(long, author: .other, sentAt: now, id: "dated"),
            ChatMessage(long, author: .other, id: "undated"),
            ChatMessage(long, author: .me, sentAt: now, id: "oversized sample"),
            ChatMessage("latest", author: .other, sentAt: now, id: "tail")
        ]
        let result = read(rows, into: &history, settings: settings)
        XCTAssertEqual(result.text, "[Other] latest")
        XCTAssertEqual(history.retainedRowTextBytes, settings.characterLimit + 1)
        var visible = settings
        visible.historyMinutes = 0
        XCTAssertEqual(read(rows, into: &history, settings: visible).text, result.text)
        XCTAssertEqual(history.retainedRowTextBytes, 0)
    }

    func testLargePageReceiptCannotHideAChangedSecretInAnotherBlock() throws {
        let pad = String(repeating: "x", count: 70_000)
        var history = ConversationHistory()
        let prefix = [ChatMessage(pad, author: .other, sentAt: now, id: "long")]
        let code = ChatMessage("123456", author: .other, sentAt: now, id: "code")
        let messages = prefix + [ChatMessage("meet at", author: .me), code]
        _ = read(messages, into: &history, settings: settings)
        let receipt = try XCTUnwrap(history.checkedPage)
        let sameSize = String(pad.dropLast()) + "y"
        let altered = [ChatMessage(sameSize, author: .other, sentAt: now, id: "long")] + messages.dropFirst()
        _ = read(Array(altered), into: &history, settings: settings)
        XCTAssertNotEqual(try XCTUnwrap(history.checkedPage), receipt)
        let changed = prefix + [ChatMessage("login code", author: .me), code]
        let checked = history.read(.init(transcript: "", page: .init(messages: changed)), identity: "chat",
                                   now: now, settings: settings, previouslyChecked: receipt)
        XCTAssertEqual(checked.text, "[Other] [REDACTED]")
        XCTAssertNil(history.checkedPage)
    }

    func testEmptyAnchorRevealsExactUnicodeSuffixWithoutACompleteTurn() {
        var history = ConversationHistory()
        let unicodeTail = String(repeating: "👩🏽‍💻e\u{301}🇯🇵", count: 200)
        let body = String(repeating: "a", count: ConversationPreferences.maximumCharacters + 100) + unicodeTail
        let earlier = ChatMessage(body, author: .other, sentAt: now, id: "earlier")
        let anchor = ChatMessage("latest?", author: .other, sentAt: now, id: "anchor")
        let initial = read([earlier, anchor], into: &history, settings: settings)
        XCTAssertEqual(initial.text, "[Other] latest?")
        XCTAssertTrue(initial.summary.limited)

        let deleted = ChatMessage("", author: .other, sentAt: now, id: anchor.id)
        let revealed = read([deleted], into: &history, settings: settings)
        let prefix = "[Other] …"
        XCTAssertEqual(revealed.text, prefix + unicodeTail.suffix(settings.characterLimit - prefix.count))
        XCTAssertEqual(revealed.text.count, settings.characterLimit)
        XCTAssertEqual(revealed.summary.messageCount, 1)
        XCTAssertFalse(revealed.summary.includesUndated)
        XCTAssertTrue(revealed.summary.limited)
        XCTAssertTrue(history.turns.isEmpty)
        XCTAssertEqual(history.voice.sampleCount, 0)
        XCTAssertNotNil(history.incomingID)
    }

    func testCarriedOversizedOutgoingConsumesStyleBudgetAndExpiresOnTime() {
        var history = ConversationHistory()
        var options = settings
        options.continueWhileTyping = true
        let samples = ["first", "second"].map {
            ChatMessage("that works", author: .me, sentAt: now.addingTimeInterval(-60), id: $0)
        }
        let oversized = ChatMessage(String(repeating: "x", count: ConversationPreferences.maximumCharacters + 1),
                                    author: .me, sentAt: now.addingTimeInterval(-59), id: "oversized")
        let anchor = ChatMessage("coming?", author: .other, sentAt: now, id: "anchor")
        for (messages, seconds, expiry) in [
            (samples + [oversized, anchor], 0.0, 0.0),
            ([anchor], 0, 0),
            ([anchor], 1, 1),
            ([anchor], 2, 60)
        ] {
            let result = read(messages, into: &history, settings: options, at: seconds)
            XCTAssertEqual(result.text, "[Other] coming?", "at \(seconds)")
            XCTAssertFalse(result.summary.limited)
            XCTAssertEqual(history.turns.map(\.text), [anchor.text])
            XCTAssertEqual(history.voice.sampleCount, 0, "at \(seconds)")
            XCTAssertTrue(history.familiarPhrases.isEmpty)
            XCTAssertEqual(history.validThrough, now.addingTimeInterval(expiry), "at \(seconds)")
        }
    }

    func testExpiredLargeUndatedBodiesDistinguishCorrectionsFromRecycledIDs() {
        let padding = String(repeating: "ordinary words ", count: ConversationPreferences.maximumCharacters / 15 + 1)
        let unicodeTail = String(repeating: "👩🏽‍💻e\u{301}🇯🇵", count: 200)
        let fixtures = [
            ("before " + padding + unicodeTail, "after " + padding + unicodeTail, false),
            (padding + "login code: 123456", padding + "login code: 654321", true)
        ]
        for (originalBody, changedBody, redacted) in fixtures {
            for (sender, body, recycled) in [
                ("second", originalBody, false),
                ("first", changedBody, false),
                ("second", changedBody, true)
            ] {
                var history = ConversationHistory()
                let original = ChatMessage(originalBody, author: .participant("first"), id: "slot")
                let initial = read([original], into: &history, settings: settings)
                let originalID = history.incomingID
                XCTAssertTrue(initial.summary.limited)
                XCTAssertEqual(initial.text.count, settings.characterLimit)
                XCTAssertTrue(history.turns.isEmpty)
                if redacted {
                    XCTAssertTrue(initial.text.contains("[REDACTED]"))
                    XCTAssertFalse(initial.text.contains("123456"))
                    XCTAssertNil(history.checkedPage)
                }
                XCTAssertTrue(read([original], into: &history, settings: settings, at: 61).text.isEmpty)

                let replacement = ChatMessage(body, author: .participant(sender), id: original.id)
                let changed = read([replacement], into: &history, settings: settings, at: 62)
                XCTAssertEqual(changed.text, recycled ? initial.text : "", "sender: \(sender), redacted: \(redacted)")
                XCTAssertEqual(changed.summary.messageCount, recycled ? 1 : 0)
                XCTAssertEqual(changed.summary.limited, recycled)
                XCTAssertTrue(history.turns.isEmpty)
                if recycled {
                    XCTAssertNotNil(history.incomingID)
                    XCTAssertNotEqual(history.incomingID, originalID)
                    XCTAssertEqual(read([replacement], into: &history, settings: settings, at: 122).text, initial.text)
                    XCTAssertTrue(read([replacement], into: &history, settings: settings, at: 123).text.isEmpty)
                } else {
                    XCTAssertNil(history.incomingID)
                }
            }
        }
    }
}
