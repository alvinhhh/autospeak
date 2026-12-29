import XCTest
@testable import AutospeakCore

final class LocalDraftBoundaryTests: XCTestCase {
    private func reply(draft: String? = nil, limit: Int = 140,
                       voice: PersonalVoice? = nil) throws -> LocalReply {
        var config = AutospeakConfig()
        config.personaStyle = .casualLowercase
        config.maxGhostTextCharacters = limit
        config.conversation.continueWhileTyping = true
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
            ocrTranscript: "[Other] any thoughts?", draftPrefix: draft, mode: .ambientGhost,
            personaStyle: config.personaStyle, voice: voice, hasSpeakerLabels: true)
        return try XCTUnwrap(LocalReply(request, config: config))
    }

    private func assertContinuation(draft: String, answer: String, full: String, suffix: String,
                                    file: StaticString = #filePath, line: UInt = #line) throws {
        let bundle = try reply(draft: draft).bundle(from: [answer])
        XCTAssertEqual(bundle.suggestions.map(\.text), [full], file: file, line: line)
        XCTAssertEqual(DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text),
                       [suffix], file: file, line: line)
    }

    func testContractionsKeepTheirApostropheAndQuotedEnding() throws {
        for (answer, suffix) in [
            ("I can't say 'no'", "'t say 'no'"),
            ("I can’t say ‘no’", "’t say ‘no’"),
            ("I can't say \"no\"", "'t say \"no\"")
        ] {
            try assertContinuation(draft: "I can", answer: answer, full: answer, suffix: suffix)
        }
    }

    func testQuotedSuffixesKeepStraightAndCurlyQuotePairs() throws {
        for quoted in ["'amor'", "\"amor\"", "‘amor’", "“amor”"] {
            let answer = "lo llamo " + quoted
            try assertContinuation(draft: "lo llamo ", answer: answer, full: answer, suffix: quoted)
        }
        try assertContinuation(draft: "say '", answer: "say 'no'", full: "say 'no'", suffix: "no'")
    }

    func testControlsAreFilteredWithoutRemovingQuotesOrEmoji() throws {
        try assertContinuation(draft: "I can", answer: "I can'\u{0000}t\tsay 'no'\u{007F}",
                               full: "I can't say 'no'", suffix: "'t say 'no'")
        try assertContinuation(draft: "lo llamo ",
                               answer: "lo llamo \t'\u{202E}amor \u{0000}👩🏽‍💻\u{200B}'\r\n",
                               full: "lo llamo 'amor 👩🏽‍💻'", suffix: "'amor 👩🏽‍💻'")
    }

    func testBoundarySpacingAndPartialWordsStayIntact() throws {
        try assertContinuation(draft: "hel", answer: "hello 'friend'",
                               full: "hello 'friend'", suffix: "lo 'friend'")
        try assertContinuation(draft: "lo llamo", answer: "lo llamo   'amor'",
                               full: "lo llamo 'amor'", suffix: " 'amor'")
        try assertContinuation(draft: "lo llamo  ", answer: "lo llamo \t'amor'",
                               full: "lo llamo 'amor'", suffix: "'amor'")
    }

    func testRewritesEmptySuffixesAndUnsafeAnswersAreRejected() throws {
        let draft = "Okay "
        let local = try reply(draft: draft)
        for answer in [
            "okay 'fine'", "Okay", "Okay \t\u{202E}",
            "Okay 'fine'\nYou: sure", "Okay 'your password is secret'",
            "Okay 'try 482'", "Okay 'I booked a train'", "Okay 'https://example.com'"
        ] {
            let bundle = local.bundle(from: [answer])
            XCTAssertTrue(bundle.suggestions.isEmpty, answer)
            XCTAssertTrue(DraftCompletion.continuations(bundle, after: draft).suggestions.isEmpty, answer)
        }
    }

    func testSuffixKeepsQuotedTextForPreviewBeyondTheInlineLimit() throws {
        let draft = "lo llamo "
        let answer = "lo llamo 'amor'"
        let accepted = try reply(draft: draft, limit: 6).bundle(from: [answer])
        XCTAssertEqual(accepted.suggestions.map(\.text), [answer])
        XCTAssertEqual(DraftCompletion.continuations(accepted, after: draft).suggestions.map(\.text), ["'amor'"])
        let preview = try reply(draft: draft, limit: 5).bundle(from: [answer])
        XCTAssertEqual(DraftCompletion.continuations(preview, after: draft).suggestions.map(\.text), ["'amor'"])
        let rejected = try reply(draft: draft, limit: 0).bundle(from: [answer])
        XCTAssertTrue(rejected.suggestions.isEmpty)
        XCTAssertTrue(DraftCompletion.continuations(rejected, after: draft).suggestions.isEmpty)
    }

    func testQuoteVariantsStillDeduplicateWithinTheFirstThreeChoices() throws {
        let draft = "lo llamo "
        let bundle = try reply(draft: draft).bundle(from: [
            "lo llamo 'amor'", "lo llamo \"amor\"", "lo llamo ‘amor’", "lo llamo 'cariño'"
        ])
        XCTAssertEqual(bundle.suggestions.map(\.text), ["lo llamo 'amor'"])
        XCTAssertEqual(DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text), ["'amor'"])
    }

    func testVoiceRenderingAndDeduplicationKeepQuotes() throws {
        let voice = PersonalVoice(turns: [.init(text: "see u later", author: .me),
                                          .init(text: "thank u", author: .me)])
        let draft = "say "
        let bundle = try reply(draft: draft, voice: voice).bundle(from: [
            "say 'after you finish'", "say 'after u finish'", "say 'before you finish'"
        ])
        XCTAssertEqual(bundle.suggestions.map(\.text), ["say 'after u finish'", "say 'before u finish'"])
        XCTAssertEqual(DraftCompletion.continuations(bundle, after: draft).suggestions.map(\.text),
                       ["'after u finish'", "'before u finish'"])
    }

    func testAbbreviationsOnlyApplyToWholeWordsWhenFinishingADraft() throws {
        let voice = PersonalVoice(turns: [.init(text: "see u later", author: .me),
                                          .init(text: "thank u", author: .me)])
        for (draft, answer, expected) in [
            ("the ba", "the bayou you mentioned", "the bayou u mentioned"),
            ("which ba", "which bayou?", "which bayou?"),
            ("did", "did you?", "did u?"),
            ("did ", "did you?", "did u?")
        ] {
            let bundle = try reply(draft: draft, voice: voice).bundle(from: [answer])
            XCTAssertEqual(bundle.suggestions.map(\.text), [expected], draft)
            let endings = DraftCompletion.continuations(bundle, after: draft)
            XCTAssertEqual(endings.suggestions.map { draft + $0.text }, [expected], draft)
        }
    }

    func testStandaloneRepliesStillUnwrapQuotePairs() throws {
        let local = try reply()
        for quoted in ["'amor'", "\"amor\"", "‘amor’", "“amor”"] {
            XCTAssertEqual(local.bundle(from: [quoted]).suggestions.map(\.text), ["amor"])
        }
    }

    func testOriginalDraftAndEndingAreCheckedTogetherOnBothRoutes() throws {
        let draft = "x \u{200B}"
        let full = "xpassword: papaya"
        let privacy = PrivacyGuard()
        XCTAssertTrue(DraftCompletion.canComplete(draft))
        XCTAssertFalse(privacy.containsSensitivePatterns(in: full))
        XCTAssertTrue(privacy.containsSensitivePatterns(in: draft + "password: papaya"))
        XCTAssertNil(DraftCompletion.suffix(of: full, after: draft))

        let local = try reply(draft: draft).bundle(from: [full])
        XCTAssertTrue(local.suggestions.isEmpty)
        let request = SuggestionRequest(generationID: 1, app: .discord, windowTitle: "",
            ocrTranscript: "[Other] any thoughts?", draftPrefix: draft, mode: .ambientGhost,
            personaStyle: .casualLowercase, hasSpeakerLabels: true)
        let cli = PromptSanitizer.sanitizeBundle(.init(suggestions: [.init(text: full, tone: "")]),
                                               maxGhostCharacters: 140, request: request)
        XCTAssertTrue(cli.suggestions.isEmpty)
    }
}
