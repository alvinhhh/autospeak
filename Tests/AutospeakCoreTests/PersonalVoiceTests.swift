import XCTest
@testable import AutospeakCore

final class PersonalVoiceTests: XCTestCase {
    private func voice(_ lines: [String]) -> PersonalVoice {
        PersonalVoice(turns: lines.map { .init(text: $0, author: .me) })
    }

    func testPastOpinionsAndQuestionsDoNotChooseAnAnswer() {
        let profile = voice(["not a fan", "not a fan", "where at?", "no", "no"])
        for options in [
            ["love the colors", "not a fan", "what inspired it?"],
            ["yes", "no", "maybe"],
            ["what time?", "where at?", "who else is going?"]
        ] {
            XCTAssertEqual(profile.ranked(options), options)
        }
    }

    func testVariantsKeepTheirSlotsAndTiesKeepTheirOrder() {
        let profile = voice(["np", "np", "congratulations!", "no worries", "no problem"])
        let options = ["no worries", "congrats!", "no problem", "not today", "np", "congratulations!"]
        XCTAssertEqual(profile.ranked(options),
                       ["np", "congratulations!", "no worries", "not today", "no problem", "congrats!"])
        XCTAssertEqual(profile.ranked(["no worries?", "np"]), ["no worries?", "np"])
        XCTAssertEqual(profile.ranked(["no worries ❤️", "np"]), ["no worries ❤️", "np"])
    }

    func testAmbiguousPhrasesAndMismatchedEmojiDoNotLearnSignoffs() {
        for (phrase, emoji) in [("sorry", "😂"), ("sorry", "❤️"), ("ok", "👍"), ("no worries", "🤣"),
                                ("thanks", "💀"), ("congrats", "😭"), ("haha", "🙏")] {
            let profile = voice(Array(repeating: phrase + " " + emoji, count: 2))
            XCTAssertEqual(profile.render(phrase, persona: .casualLowercase), phrase)
            XCTAssertEqual(profile.render("sorry ❤️", persona: .casualLowercase), "sorry ❤️")
        }
    }

    func testMatchingEmojiRequireAnExactUndecoratedExpression() {
        let profile = voice(["no worries 👍", "no worries 👍", "congrats! 🎉", "congrats! 🎉",
                             "haha 😂", "haha 😂", "when are we going", "how did it go"])
        XCTAssertEqual(profile.render("no worries", persona: .casualLowercase), "no worries 👍")
        XCTAssertEqual(profile.render("congrats!", persona: .casualLowercase), "congrats! 🎉")
        XCTAssertEqual(profile.render("haha", persona: .casualLowercase), "haha 😂")
        XCTAssertEqual(profile.render("np", persona: .casualLowercase), "np")
        XCTAssertEqual(profile.render("no worries?", persona: .casualLowercase), "no worries")
        XCTAssertEqual(profile.render("no worries", persona: .casualLowercase, after: "yeah "), "no worries")
        for decorated in ["no worries 👍", "no worries ❤️", "no worries 🐿️", "👍🏽 no worries", "no worries :)"] {
            XCTAssertEqual(profile.render(decorated, persona: .casualLowercase), decorated)
        }
    }

    func testSignoffNeedsRepeatedMajorityAndOnlyCountsOwnEligibleTurns() {
        let turns: [ConversationHistory.Turn] = [
            .init(text: "thanks 🙏", author: .me), .init(text: "thanks 🙏", author: .other),
            .init(text: "thanks 🙏", author: .unknown), .init(text: "thanks 🙏", author: .participant("Pine")),
            .init(text: "[REDACTED]", author: .me), .init(text: "> thanks 🙏", author: .me)
        ]
        let profile = PersonalVoice(turns: turns)
        XCTAssertEqual(profile.sampleCount, 1)
        XCTAssertEqual(profile.render("thanks", persona: .casualLowercase), "thanks")
        let tied = voice(["thanks 🙏", "thanks 🙏", "thanks", "thanks"])
        XCTAssertEqual(tied.render("thanks", persona: .casualLowercase), "thanks")
        let abbreviated = voice(["thank u 🙏", "thank u 🙏", "thank u"])
        XCTAssertEqual(abbreviated.render("thank you", persona: .casualLowercase), "thank u 🙏")
        let recent = voice(["thanks 🙏", "thanks 🙏"] + Array(repeating: "the paper kite glows", count: 40))
        XCTAssertEqual(recent.sampleCount, 40)
        XCTAssertEqual(recent.render("thanks", persona: .casualLowercase), "thanks")
        XCTAssertFalse(recent.modelGuidance?.contains("paper kite") == true)
    }

    func testUnspacedHistoryDoesNotShortenEnglishReplies() {
        let lines = ["明天我们一起去看风筝吧", "小狐狸已经找到回家的路了", "我们明天再来这里散步"]
        let profile = voice(lines)
        XCTAssertEqual(profile.sampleCount, 3)
        XCTAssertNil(profile.modelGuidance)
        XCTAssertFalse(profile.brief)
        let mixed = voice(lines + ["我们一起去Pine公园吧"] + Array(repeating: "the purple kite flew over town", count: 3))
        XCTAssertEqual(mixed.sampleCount, 7)
        XCTAssertTrue(mixed.modelGuidance?.contains("usually about 6 words") == true)
        XCTAssertFalse(mixed.brief)
        let short = voice(["hey", "hello", "hi"])
        XCTAssertTrue(short.brief)
        XCTAssertEqual(short.modelGuidance, "usually about 1 word, lowercase starts")
    }
}
