import Foundation
import XCTest
@testable import AutospeakCore

final class LongRedactionTests: XCTestCase {
    private let conversation = String(
        repeating: "The rehearsal notes are in the blue folder. We can review the seating plan after lunch.\n",
        count: 64
    )

    func testSparseRulesAtBeginningAndAcrossLongASCIIOffsets() {
        let cases: [(offset: Int, sensitive: String)] = [
            (0, "sk-stageRehearsalOnly"),
            (1, "Authorization:\tBasic ZmljdGlvbmFsOnByb3A="),
            (255, "000-12-3456"),
            (256, "0000 0000 0000 0000"),
            (1023, "mara@rehearsal.example"),
            (1024, "+1 (202) 555-0147"),
            (4095, "-----BEGIN PRIVATE KEY-----\nFictional rehearsal prop\n-----END PRIVATE KEY-----"),
            (4096, "eyJmaWN0aW9uYWw.eyJyZWhlYXJzYWw.exampleSignature")
        ]
        for item in cases {
            let prefix = item.offset == 0 ? "" : String(conversation.prefix(item.offset - 1)) + "\n"
            let suffix = "\n" + conversation
            assertRedaction(
                prefix + item.sensitive + suffix,
                ranges: [NSRange(location: item.offset, length: item.sensitive.utf16.count)],
                redacted: prefix + "[REDACTED]" + suffix
            )
        }
    }

    func testQuotedSecretEndsAtTheTranscriptEdge() {
        let sensitive = "access-token = \"painted paper lantern\""
        assertRedaction(
            conversation + sensitive,
            ranges: [NSRange(location: conversation.utf16.count, length: sensitive.utf16.count)],
            redacted: conversation + "[REDACTED]"
        )
    }

    func testUnquotedValueExtendsBeyondItsLabelUntilWhitespaceOrEOF() {
        let sensitive = "api_key: " + String(repeating: "rehearsal_prop_", count: 128)
        for suffix in ["", "\nBring the folder back after the rehearsal."] {
            assertRedaction(
                conversation + sensitive + suffix,
                ranges: [NSRange(location: conversation.utf16.count, length: sensitive.utf16.count)],
                redacted: conversation + "[REDACTED]" + suffix
            )
        }
    }

    func testColonAdjacentSecretAndNewlineSeparatedLabelKeepExactCoverage() {
        let prefix = conversation + "Props:"
        let sensitive = "API KEY\n:\n'painted lantern'"
        let suffix = "; return the prop after the show.\n" + conversation
        assertRedaction(
            prefix + sensitive + suffix,
            ranges: [NSRange(location: prefix.utf16.count, length: sensitive.utf16.count)],
            redacted: prefix + "[REDACTED]" + suffix
        )
    }

    func testGroupedLoginCodesInBothOrdersPreserveSurroundingPunctuation() {
        let prefix = conversation + "Rehearsal notice:"
        let first = "LOGIN\nCODE is:\n24 68.10"
        let middle = "; the second notice reads ("
        let second = "13-57 90 is your one-time code"
        let suffix = "). Keep the printed notices together.\n" + conversation
        assertRedaction(
            prefix + first + middle + second + suffix,
            ranges: [
                NSRange(location: prefix.utf16.count, length: first.utf16.count),
                NSRange(location: (prefix + first + middle).utf16.count, length: second.utf16.count)
            ],
            redacted: prefix + "[REDACTED]" + middle + "[REDACTED]" + suffix
        )
    }

    func testNestedAndOverlappingRulesExtendThroughEachCompleteValue() {
        let prefix = conversation + "Fictional prop labels: "
        let first = "password: secret: api key = \"Bearer stageRehearsalToken\""
        let middle = "\nNext prop: "
        let second = "secret: login code:\n24 68 10"
        let lastMiddle = "\nLast prop: "
        let third = "private_key: -----BEGIN PRIVATE KEY-----\nFictional stage material\n-----END PRIVATE KEY-----"
        let suffix = "\nReturn all props to the blue folder."
        assertRedaction(
            prefix + first + middle + second + lastMiddle + third + suffix,
            ranges: [
                NSRange(location: prefix.utf16.count, length: first.utf16.count),
                NSRange(location: (prefix + first + middle).utf16.count, length: second.utf16.count),
                NSRange(location: (prefix + first + middle + second + lastMiddle).utf16.count,
                        length: third.utf16.count)
            ],
            redacted: prefix + "[REDACTED]" + middle + "[REDACTED]" + lastMiddle + "[REDACTED]" + suffix
        )
    }

    func testNearbySecretLabelsRemainSeparateInLongConversation() {
        let sensitive = "pwd='stage prop'"
        let separator = "; "
        let count = 32
        let labels = String(repeating: sensitive + separator, count: count)
        let stride = (sensitive + separator).utf16.count
        let ranges = (0..<count).map {
            NSRange(location: conversation.utf16.count + $0 * stride, length: sensitive.utf16.count)
        }
        assertRedaction(
            conversation + labels + "put the props away.",
            ranges: ranges,
            redacted: conversation + String(repeating: "[REDACTED]" + separator, count: count)
                + "put the props away."
        )
    }

    func testUnicodeAndInvisibleScalarsKeepOriginalUTF16OffsetsInLongText() {
        let cases: [(prefix: String, sensitive: String, suffix: String)] = [
            (conversation + "🎭 cafe\u{301} ", "O\u{200B}TP:\n𝟚𝟜\u{2060}𝟞𝟠", " 👩🏾‍💻 ready"),
            (conversation + "Costume note: ", "Bearer stageRehearsalToken\u{301}", " 🎨"),
            (conversation + "draft\u{0}", "OTP: 2468", " after the break.")
        ]
        for item in cases {
            assertRedaction(
                item.prefix + item.sensitive + item.suffix,
                ranges: [NSRange(location: item.prefix.utf16.count, length: item.sensitive.utf16.count)],
                redacted: item.prefix + "[REDACTED]" + item.suffix
            )
        }
    }

    func testSimilarWordsAndInvalidNumericBoundariesStayVisibleInLongASCIIText() {
        let notes = """
        passwordless: painted lantern
        secretary: blue folder
        desk-abcdefghijk
        xghp_rehearsalExample
        preBearer stageRehearsalToken
        prelogin code: 246810
        246810 is your pinboard
        login code: 246810123
        login code: 24
        68
        9202-555-0147
        (202) 555-01470
        """
        let text = conversation + notes + "\n" + conversation
        assertRedaction(text, ranges: [], redacted: text)
    }

    func testUnicodeLettersDoNotCreateNewLabelWordBoundaries() {
        let text = conversation + "épassword: painted\néBearer stageRehearsalToken\n246810 is your pinboardé\n"
        assertRedaction(text, ranges: [], redacted: text)
    }

    func testSparseSearchMatchesOrdinarySearchForEachLabelAndAdjacentValue() {
        let privacy = PrivacyGuard()
        let prefix = String(repeating: " ", count: 2_048)
        let assignments = ["password", "passwd", "pwd", "pin", "passcode", "secret",
                           "api key", "access-token", "private_key"].map { "\($0.uppercased()): prop" }
        let codes = ["verification", "security", "login", "one-time", "2fa", "otp",
                     "passcode", "auth", "pin"].map { "\($0.uppercased()) CODE: 246810" }
        let keys = ["sk-", "ghp_", "gho_", "ghu_", "ghr_", "ghs_", "github_pat_",
                    "xoxb-", "xoxa-", "xoxp-", "xoxr-", "xoxs-"]
            .map { $0 + String(repeating: "X", count: 36) }
        let samples = assignments + codes + keys + [
            "Authorization: Basic theatrical", "Bearer theatrical",
            "AKIA" + String(repeating: "X", count: 16), "AIza" + String(repeating: "X", count: 35),
            "eyJtestonly123.eyJtestonly456.stageprop",
            "pwd=pwd= abc", #"pwd="a"pwd="b""#, "pa\u{200B}ssword=x",
            "one@example.invalid,two@example.invalid", "one@example.invalid@two.invalid",
            ".local-part+x@example.invalid\ta@b.invalid\u{7}c@d.invalid"
        ]
        for line in samples {
            let expected = privacy.sensitiveRanges(in: line)
            XCTAssertFalse(expected.isEmpty, line)
            let moved = expected.map { NSRange(location: $0.location + prefix.utf16.count, length: $0.length) }
            assertRedaction(prefix + line, ranges: moved, redacted: prefix + privacy.redactSensitivePatterns(in: line))
        }
    }

    func testUnicodeWordBoundariesMatchInShortAndLongText() {
        let cases: [(prefix: String, candidate: String, suffix: String, matches: Bool)] = [
            ("é", "password: fictional", "", false),
            ("密", "Bearer fictionalStageToken", "", false),
            ("e\u{301}", "OTP: 2468", "", false),
            ("\u{203F}", "password: fictional", "", false),
            ("", "OTP: 2468", "é", false),
            ("", "2468 is your pin", "密", false),
            ("🎭", "OTP: 2468", " 🪴", true),
            ("é:", "password: 'fictional'", " 🌿", true),
            // The original form has a boundary that disappears when cleaned.
            ("draft\u{0}", "OTP: 2468", " after rehearsal.", true)
        ]
        for item in cases {
            let ranges = item.matches
                ? [NSRange(location: item.prefix.utf16.count, length: item.candidate.utf16.count)] : []
            let redacted = item.prefix + (item.matches ? "[REDACTED]" : item.candidate) + item.suffix
            assertShortAndLongRedaction(
                item.prefix + item.candidate + item.suffix,
                ranges: ranges,
                redacted: redacted
            )
        }
    }

    func testUnicodeCaseFoldingMatchesInShortAndLongText() {
        // Long s and Kelvin sign fold to ASCII letters in ICU's label rules.
        let samples = [
            "paſſword: \"fictional café lantern\"",
            "api Key = 'fictional 庭園 prop'",
            "ſecurity code: 246810"
        ]
        for text in samples {
            assertShortAndLongRedaction(
                text,
                ranges: [NSRange(location: 0, length: text.utf16.count)],
                redacted: "[REDACTED]"
            )
        }
    }

    func testOverlappingHiddenValuesMatchInShortAndLongText() {
        let samples = [
            "pa\u{200B}ssword: se\u{2060}cret: api\u{200C}_key = \"Bearer fictionalStageToken\u{301}\"",
            "pwd=pw\u{200B}d= \"fictional 🪴 prop\"",
            "secret: O\u{200B}TP:\n𝟚𝟜\u{2060}𝟞𝟠"
        ]
        for text in samples {
            assertShortAndLongRedaction(
                text,
                ranges: [NSRange(location: 0, length: text.utf16.count)],
                redacted: "[REDACTED]"
            )
        }
    }

    func testAdjacentHiddenValuesRemainSeparateInShortAndLongText() {
        let first = "pwd=\"fictional café\""
        let second = "pw\u{200B}d=\"fictional 庭園\""
        assertShortAndLongRedaction(
            first + second,
            ranges: [
                NSRange(location: 0, length: first.utf16.count),
                NSRange(location: first.utf16.count, length: second.utf16.count)
            ],
            redacted: "[REDACTED][REDACTED]"
        )
    }

    func testCollidingScalarPropertiesDoNotHideCodesOrSplitValues() {
        // Each visible character has the same low byte as a hidden character
        // or decimal used below. Alternate which one reaches the lookup first.
        let padding = String(repeating: "\u{300B}\u{0761}\u{0762}\u{0763}\u{0764} 🏮 ", count: 55)
        let value = "pa\u{200B}ssword = \"café \u{300B} 授業\""
        let code = "OTP: ١٢٣٤"
        for lead in [padding, ""] {
            let middle = " " + padding
            let tail = " " + padding
            assertRedaction(lead + value + middle + code + tail, ranges: [
                NSRange(location: lead.utf16.count, length: value.utf16.count),
                NSRange(location: (lead + value + middle).utf16.count, length: code.utf16.count)
            ], redacted: lead + "[REDACTED]" + middle + "[REDACTED]" + tail)
        }
    }

    func testMixedScriptAddressesKeepBoundariesOffsetsAndDenseFallback() {
        let padding = String(repeating: "場景 🎭\t", count: 100)
        let pairs = ["a@b.test,c@d.test", "雪a@b.test", "a@b.test雪", "a@b.test\u{301}",
                     "a\u{2060}@b.test", "a@b.test\nb@c.test", "a@b.test\u{1F}b@c.test"]
        let privacy = PrivacyGuard()
        for pair in pairs {
            let ranges = privacy.sensitiveRanges(in: pair)
            let moved = ranges.map { NSRange(location: padding.utf16.count + $0.location, length: $0.length) }
            assertRedaction(padding + pair, ranges: moved, redacted: padding + privacy.redactSensitivePatterns(in: pair))
        }
        let label = "a@b.test"
        let item = "🎭 " + label + "\n"
        let expected = (0..<96).map { NSRange(location: $0 * item.utf16.count + 3, length: label.utf16.count) }
        assertRedaction(String(repeating: item, count: 96), ranges: expected,
                        redacted: String(repeating: "🎭 [REDACTED]\n", count: 96))
    }

    func testOnlyHiddenASCIIControlsAreRemovedWhenRejoiningLabels() {
        for scalar in Array(0...31) + [127] {
            let label = "pa" + String(Unicode.Scalar(scalar)!) + "ssword: prop"
            let visible = (9...13).contains(scalar)
            let matches = visible ? [] : [NSRange(location: 0, length: label.utf16.count)]
            assertShortAndLongRedaction(label, ranges: matches, redacted: visible ? label : "[REDACTED]")
        }
    }

    private func assertShortAndLongRedaction(
        _ text: String,
        ranges: [NSRange],
        redacted: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        assertRedaction(text, ranges: ranges, redacted: redacted, file: file, line: line)
        let prefix = conversation + "🎭 庭園 cafe\u{301} مرحبا\n"
        let suffix = "\n🪴 Return the fictional props after rehearsal."
        let moved = ranges.map { NSRange(location: prefix.utf16.count + $0.location, length: $0.length) }
        assertRedaction(
            prefix + text + suffix,
            ranges: moved,
            redacted: prefix + redacted + suffix,
            file: file,
            line: line
        )
    }

    private func assertRedaction(
        _ text: String,
        ranges: [NSRange],
        redacted: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let guardrail = PrivacyGuard()
        XCTAssertEqual(guardrail.containsSensitivePatterns(in: text), !ranges.isEmpty, file: file, line: line)
        XCTAssertEqual(guardrail.sensitiveRanges(in: text), ranges, file: file, line: line)
        XCTAssertTrue(
            guardrail.redactSensitivePatterns(in: text).utf8.elementsEqual(redacted.utf8),
            "Redacted UTF-8 bytes differ",
            file: file,
            line: line
        )
    }
}
