import XCTest
@testable import AutospeakInference

final class DraftJoinTests: XCTestCase {
    func testChineseAndJapaneseLetterJoinsKeepAlternatives() {
        for (prefix, ending) in [
            ("要不我们去", "看电影？"),
            ("映画を", "観る"),
            ("お昼は", "パスタにしよう！"),
            ("今日は", "カレーを食べる"),
            ("Watch映画を", "観る！"),
            ("映画を", "𠮷野で観る")
        ] {
            XCTAssertFalse(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }

    func testSharedKanaAndHanLettersUseScriptExtensions() {
        for (prefix, ending) in [
            ("カレー", "ライスにする"),
            ("カレ", "ーライスにする"),
            ("ｶﾚ", "ｰﾗｲｽ"),
            ("葛\u{E0100}", "飾"),
            ("人々", "が集まる"),
            ("映画を", "〆切前に観る"),
            ("〆", "切を確認する"),
            ("く", "ゝりつける"),
            ("ク", "ヽと笑う")
        ] {
            XCTAssertFalse(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }

    func testDecomposedKanaAndCombiningMarksKeepAlternatives() {
        for (prefix, ending) in [
            ("お昼は", "ハ\u{3099}ナナにする"),
            ("お昼はハ\u{3099}", "ナナにする"),
            ("お昼は", "ハ\u{309A}ンにする"),
            ("映画を", "観\u{0301}る"),
            ("映画を\u{0301}", "観る")
        ] {
            XCTAssertFalse(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }

    func testMixedInitialLetterRunsRemainSuppressed() {
        for (prefix, ending) in [
            ("お昼は", "パizza!"),
            ("映画を", "Watch!"),
            ("映画を", "観るWatch!"),
            ("映画を", "観るＷａｔｃｈ"),
            ("お昼は", "ハ\u{3099}nana!"),
            ("映画を", "パé!"),
            ("映画を", "観るع！"),
            ("tomorr", "観る")
        ] {
            XCTAssertTrue(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }

    func testOnlyTheInitialLetterRunControlsTheJoin() {
        for ending in ["観る Watch!", "観る、Watch!", "観る2Watch!", "観る🍿Watch!"] {
            XCTAssertFalse(DraftJoin.suppressesAlternative(after: "映画を", ending: ending), ending)
        }
    }

    func testLatinPartialWordGuardIsPreserved() {
        for (prefix, ending) in [
            ("yeah tomorr", "ow"),
            ("hasta mañ", "ana"),
            ("caf", "é"),
            ("café", "s"),
            ("cafe\u{0301}", "s"),
            ("ñ", "é")
        ] {
            XCTAssertTrue(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }

    func testArabicAndOtherLetterJoinsRemainSuppressed() {
        for (prefix, ending) in [
            ("مر", "حبا"),
            ("مَر", "حَبًا"),
            ("прив", "ет"),
            ("안", "녕하세요"),
            ("电影", "حبا")
        ] {
            XCTAssertTrue(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }

    func testEmptyAndNonletterBoundariesKeepTheirBypass() {
        for (prefix, ending) in [
            ("", "hello"),
            ("hello", ""),
            ("hello ", "world"),
            ("hello", " world"),
            ("hello,", "world"),
            ("hello", ", world"),
            ("hello", "'s fine"),
            ("hello", "2"),
            ("映画を ", "Watch!"),
            ("映画を", " Watch!"),
            ("映画を", "🍿Watch!"),
            ("🍿", "Watch!"),
            ("hello", "\u{0301}"),
            ("\u{0301}", "world"),
            ("映画を", "゛Watch!")
        ] {
            XCTAssertFalse(DraftJoin.suppressesAlternative(after: prefix, ending: ending), prefix + ending)
        }
    }
}
