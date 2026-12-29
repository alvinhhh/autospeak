import XCTest
@testable import AutospeakCore

final class MediaHistoryPrivacyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func read(_ messages: [ChatMessage], into history: inout ConversationHistory,
                      style: Bool = true, clipped: Bool = false) -> String {
        var settings = ConversationPreferences()
        settings.matchMyStyle = style
        return history.read(.init(transcript: "", page: .init(messages: messages, reachedReadLimit: clipped)),
                            identity: "chat", now: now, settings: settings).text
    }

    private func assertMasked(_ code: String, in text: String, history: ConversationHistory,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(text.contains(code), file: file, line: line)
        XCTAssertTrue(text.contains("[REDACTED]"), file: file, line: line)
        XCTAssertFalse(history.turns.contains { $0.text.contains(code) }, file: file, line: line)
        XCTAssertNil(history.checkedPage, file: file, line: line)
    }

    func testOutgoingVerificationLabelProtectsCodeAcrossIncomingImage() {
        for style in [true, false] {
            var history = ConversationHistory()
            let image = ChatMessage("", author: .other, id: "image", media: .image)
            let code = ChatMessage("583921", author: .other, id: "code")
            let text = read([.init("verification code:", author: .me), image, code],
                            into: &history, style: style)

            assertMasked(code.text, in: text, history: history)
            XCTAssertEqual(text, "[Other] \(image.text)\n[Other] [REDACTED]")
            XCTAssertEqual(history.turns.first?.media, .image)
            XCTAssertTrue(history.turns.allSatisfy { $0.author.isIncoming })
        }
    }

    func testCodeBeforeGIFAndLoginLabelIsMasked() {
        var history = ConversationHistory()
        let code = ChatMessage("694283", author: .other, id: "code")
        let gif = ChatMessage("", author: .other, id: "gif", media: .gif)
        let text = read([code, gif, .init("is your login code", author: .other)], into: &history)

        assertMasked(code.text, in: text, history: history)
        XCTAssertTrue(text.contains("[Other] \(gif.text)"))
        XCTAssertEqual(history.turns.filter { $0.media != nil }, [.init(text: gif.text, author: .other, media: .gif)])
    }

    func testOverlappingVideoKeepsEarlierOutgoingLabelEffective() {
        for style in [true, false] {
            var history = ConversationHistory()
            let label = ChatMessage("verification code:", author: .me, sentAt: now, id: "label")
            let video = ChatMessage("", author: .other, sentAt: now, id: "shared-video", media: .video)
            _ = read([label, video], into: &history, style: style)
            let code = ChatMessage("826495", author: .other, sentAt: now, id: "code")
            let text = read([video, code], into: &history, style: style)

            assertMasked(code.text, in: text, history: history)
            XCTAssertEqual(text, "[Other] \(video.text)\n[Other] [REDACTED]")
            XCTAssertEqual(history.turns.first?.media, .video)
            let restored = read([code], into: &history, style: style)
            assertMasked(code.text, in: restored, history: history)
        }
    }

    func testClippedPageMasksFirstIsolatedCodeAfterMedia() {
        var history = ConversationHistory()
        let image = ChatMessage("", author: .other, id: "image", media: .image)
        let code = ChatMessage("735862", author: .other, id: "code")
        let text = read([image, code], into: &history, clipped: true)

        assertMasked(code.text, in: text, history: history)
        XCTAssertEqual(text, "[Other] \(image.text)\n[Other] [REDACTED]")
        XCTAssertEqual(history.turns.first?.media, .image)
    }

    func testInvisibleRowsCannotHideTheFirstTextOfAClippedPage() {
        let image = ChatMessage("", author: .other, media: .image)
        for gap in ["\u{200D}", "\u{FE0F}", "\u{200D} \u{FE0F}"] {
            var history = ConversationHistory()
            let text = read([image, .init(gap, author: .me), .init("123456", author: .other)],
                            into: &history, clipped: true)
            assertMasked("123456", in: text, history: history)
            let wrapped = read([image, .init(gap + " 123456 " + gap, author: .other)],
                               into: &history, clipped: true)
            assertMasked("123456", in: wrapped, history: history)
        }
    }

    func testLookBehindAtRowLimitDoesNotTreatMediaAsContextForACode() {
        let boundary = ChatMessage("", author: .other, media: .video)
        let code = ChatMessage("８５１２０２", author: .other)
        let rest = Array(repeating: ChatMessage("ok", author: .other), count: ConversationHistory.rowLimit - 1)
        var history = ConversationHistory()
        let text = read([boundary, code] + rest, into: &history)
        assertMasked(code.text, in: text, history: history)
        XCTAssertFalse(text.contains(boundary.text))
    }

    func testLookBehindCrossesAttachmentsAndInvalidatesCachedPageWhenTheLabelChanges() {
        let value = ChatMessage("violet", author: .other)
        let boundary = [ChatMessage("", author: .other, media: .image),
                        ChatMessage("\u{200D}", author: .other), value]
        let rest = Array(repeating: ChatMessage("ok", author: .other), count: ConversationHistory.rowLimit - 1)
        var history = ConversationHistory()
        let before = read([.init("favorite color?", author: .me)] + boundary + rest, into: &history)
        XCTAssertTrue(before.hasPrefix("[Other] violet"))
        let after = read([.init("password:", author: .me)] + boundary + rest, into: &history)
        assertMasked(value.text, in: after, history: history)
        XCTAssertTrue(after.hasPrefix("[Other] [REDACTED]"))
        XCTAssertFalse(after.contains("password"))
        XCTAssertFalse(after.contains("Shared an image"))
    }

    func testMediaDoesNotShiftRedactionOffsetsInFollowingPosts() {
        let before = ChatMessage("🎬 password:", author: .me)
        let image = ChatMessage("", author: .other, media: .image)
        let clip = ChatMessage("", author: .other, media: .video)
        let value = ChatMessage("rehearsal 🎭 starts at noon", author: .other)
        let later = ChatMessage("音楽 🎵 stage@example.test", author: .other)
        var history = ConversationHistory()
        let text = read([before, image, clip, value, later], into: &history)
        XCTAssertEqual(text, """
        [Other] [Shared an image]
        [Other] [Shared a video]
        [Other] [REDACTED] 🎭 starts at noon
        [Other] 音楽 🎵 [REDACTED]
        """)
        XCTAssertNil(history.checkedPage)
    }

    func testSafeMediaRemainReplyTargetsAndOutgoingMediaDoNotTrainStyle() {
        var history = ConversationHistory()
        var previousTarget: String?
        for media in [ChatMessage.Media.gif, .image, .video] {
            let sent = ChatMessage("", author: .me, id: "sent-media", media: media)
            let received = ChatMessage("", author: .other, id: "received-media", media: media)
            let text = read([sent, received], into: &history)

            XCTAssertEqual(text, "[Other] \(received.text)")
            XCTAssertEqual(history.turns, [.init(text: received.text, author: .other, media: media)])
            XCTAssertEqual(history.voice.sampleCount, 0)
            XCTAssertNotNil(history.checkedPage)
            XCTAssertNotNil(history.incomingID)
            XCTAssertNotEqual(history.incomingID, previousTarget)
            XCTAssertFalse(history.latestIsOutgoing)
            previousTarget = history.incomingID
        }
    }

    func testTypedMediaLabelsRemainOrdinaryTextBoundaries() {
        for media in [ChatMessage.Media.gif, .image, .video] {
            var history = ConversationHistory()
            let typed = ChatMessage(media.label, author: .other, id: "typed-label")
            let code = ChatMessage("948275", author: .other, id: "number")
            let text = read([.init("verification code:", author: .me), typed, code], into: &history)

            XCTAssertEqual(text, "[Other] \(typed.text)\n[Other] \(code.text)")
            XCTAssertTrue(history.turns.allSatisfy { $0.media == nil })
            XCTAssertNotNil(history.checkedPage)
        }
    }
}
