import XCTest
@testable import AutospeakCore

final class DraftCompletionTests: XCTestCase {
    func testNaturalCompletionsPreservePartialWordsShorthandAndUnicode() {
        let cases: [(String, String, String)] = [
            ("I was wond", "I was wondering if", "ering if"),
            ("Yeah tomorr", "Yeah tomorrow evening", "ow evening"),
            ("brb", "brb in a sec", " in a sec"),
            ("u", "u free later?", " free later?"),
            ("can't", "can't wait", " wait"),
            ("今日は", "今日はどう？", "どう？"),
            ("cafe\u{301}", "café later", " later"),
            ("ready 👩‍💻", "ready 👩‍💻 now", " now"),
            ("good 👍🏽", "good 👍🏽 thanks", " thanks"),
            ("done ❤️", "done ❤️ see you", " see you")
        ]
        for (draft, completion, expected) in cases {
            XCTAssertEqual(DraftCompletion.suffix(of: completion, after: draft), expected, draft)
        }
    }

    func testSpacingUsesTheExistingDraftBoundary() {
        for draft in ["I can ", "I can   ", "I can\t", "I can\u{a0}"] {
            XCTAssertEqual(DraftCompletion.suffix(of: "I can help", after: draft), "help", draft)
            XCTAssertNil(DraftCompletion.suffix(of: "I cannot help", after: draft), draft)
        }
        XCTAssertEqual(DraftCompletion.suffix(of: "I can help", after: "  I  can"), " help")
        XCTAssertEqual(DraftCompletion.suffix(of: "I\tcan\u{a0}help", after: "I can"), " help")
    }

    func testSuffixPreservesExactTailBytesAcrossEquivalentPrefixes() {
        let cases: [(String, String, String)] = [
            ("café", "cafe\u{301} re\u{301}sumé", " re\u{301}sumé"),
            ("cafe\u{301}", "café résumé", " résumé"),
            ("👩‍💻", "👩‍💻 café", " café"),
            ("🇺🇸", "🇺🇸 👍🏽", " 👍🏽"),
            (" \tgo  now", "go\tnow  café", " café"),
            ("\tgo  ", "go\t\t re\u{301}sumé", "re\u{301}sumé"),
            ("a", "ab", "b"),
            ("é", "éx", "x")
        ]
        for (draft, completion, expected) in cases {
            guard let tail = DraftCompletion.suffix(of: completion, after: draft) else {
                XCTFail("Missing suffix for \(draft)")
                continue
            }
            XCTAssertEqual(Array(tail.utf8), Array(expected.utf8), draft)
        }
    }

    func testRewritesAndChangesToTheLastGraphemeAreRejected() {
        let cases = [
            ("u", "you can go"),
            ("idk", "I don't know yet"),
            ("i can", "I can help"),
            ("I'm", "I am ready"),
            ("tomorr ", "tomorrow evening"),
            ("I can ", "I can't wait"),
            ("a", "a\u{301}bc"),
            ("👍", "👍🏽 sounds good"),
            ("👩", "👩‍💻 sounds good"),
            ("👩‍", "👩‍💻 sounds good"),
            ("🇺", "🇺🇸 sounds good")
        ]
        for (draft, completion) in cases {
            XCTAssertNil(DraftCompletion.suffix(of: completion, after: draft), draft)
        }
    }

    func testEmptyAndExhaustedCompletionsHaveNoSuffix() {
        for (draft, completion) in [("", "hello"), (" \t", "hello"), ("hello", "hello"),
                                    ("hello ", "hello  "), ("hello", "hell")] {
            XCTAssertNil(DraftCompletion.suffix(of: completion, after: draft), draft)
        }
    }

    func testEndingFitsWhatWillActuallyBeAppendedToTheEditor() {
        for hidden in ["\u{200B}", "\u{FEFF}", "\u{202C}"] {
            let draft = "tomorr " + hidden
            XCTAssertNil(DraftCompletion.suffix(of: "tomorrow", after: draft))
            XCTAssertEqual(DraftCompletion.suffix(of: "okay then", after: "okay " + hidden), "then")
            XCTAssertEqual(DraftCompletion.suffix(of: "tomorrow", after: "tomorr" + hidden), "ow")
        }
        XCTAssertNil(DraftCompletion.suffix(of: "ok now", after: "ok\n"))
    }

    func testInsertionPreservesNormalizedLeadingWhitespaceOnlyWhenContinuing() {
        for whitespace in [" ", "  ", "\t", "\u{a0}", "\u{2003}"] {
            XCTAssertEqual(DraftCompletion.cleanInsertion(whitespace + "friend", continuing: true), " friend")
            XCTAssertEqual(DraftCompletion.cleanInsertion(whitespace + "friend", continuing: false), "friend")
            XCTAssertEqual(DraftCompletion.cleanInsertion(whitespace, continuing: true), "")
        }
        XCTAssertEqual(DraftCompletion.cleanInsertion("ering if", continuing: true), "ering if")
        XCTAssertEqual(DraftCompletion.cleanInsertion(" 👩‍💻\u{202e}\0", continuing: true), " 👩‍💻")
    }

    func testControlRemovalStillChecksTheOriginalRejoinedDraft() {
        let tail = DraftCompletion.suffix(of: "okay café", after: "ok\0")
        XCTAssertEqual(tail.map { Array($0.utf8) }, Array("ay café".utf8))
        XCTAssertNil(DraftCompletion.suffix(of: "sk-secret1234567890 later",
                                           after: "sk-secret1234567890\0"))
    }

    func testContinuationsDeduplicateSuffixesAndKeepBundleDetails() {
        let term = TermExplanation(term: "brb", explanation: "be right back")
        let bundle = SuggestionBundle(suggestions: [
            .init(text: "brb in a sec", tone: "casual"),
            .init(text: "brb\t in a sec", tone: "duplicate"),
            .init(text: "be right back soon", tone: "rewrite"),
            .init(text: "brb after lunch", tone: "conversational")
        ], topicSummary: "Timing", terms: [term], answerToUserQuestion: "Soon")
        let result = DraftCompletion.continuations(bundle, after: "brb ")
        XCTAssertEqual(result.suggestions.map(\.text), ["in a sec", "after lunch"])
        XCTAssertEqual(result.suggestions.map(\.tone), ["casual", "conversational"])
        XCTAssertEqual(result.topicSummary, bundle.topicSummary)
        XCTAssertEqual(result.terms, bundle.terms)
        XCTAssertEqual(result.answerToUserQuestion, bundle.answerToUserQuestion)
    }

    func testEligibilityKeepsLengthNewlineAndSensitiveTextGuards() {
        XCTAssertTrue(DraftCompletion.canComplete("brb 👩‍💻"))
        XCTAssertTrue(DraftCompletion.canComplete(String(repeating: "a", count: DraftCompletion.maximumLength)))
        XCTAssertTrue(DraftCompletion.canComplete(String(repeating: "😀", count: DraftCompletion.maximumLength / 2)))
        for draft in ["", " \t\u{a0}", "hello\nthere", "hello\r\nthere", "hello\u{2028}there",
                      "OTP: 123456", "name@example.com", "sk-secret1234567890",
                      String(repeating: "😀", count: DraftCompletion.maximumLength / 2 + 1)] {
            XCTAssertFalse(DraftCompletion.canComplete(draft), draft)
        }
    }
}
