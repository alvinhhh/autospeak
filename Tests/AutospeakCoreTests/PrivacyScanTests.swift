import XCTest
@testable import AutospeakCore

final class PrivacyScanTests: XCTestCase {
    private let guardrail = PrivacyGuard()

    func testDeletedRunsAtBothEdgesAndInsideSupplementaryText() {
        let controls = "\u{200B}\u{E0001}\u{0}"
        let prefix = "👩🏾‍💻 ❤️ " + controls
        let code = "O\(controls)TP: 𝟙𝟚\(controls)𝟛𝟜"
        let gap = controls + " 🏳️‍🌈 " + controls
        let secret = "pass\(controls)word=🔑"
        let input = prefix + code + gap + secret + controls
        XCTAssertTrue(guardrail.containsSensitivePatterns(in: input))
        XCTAssertEqual(guardrail.sensitiveRanges(in: input), [
            NSRange(location: prefix.utf16.count, length: code.utf16.count),
            NSRange(location: (prefix + code + gap).utf16.count, length: secret.utf16.count)
        ])
        XCTAssertEqual(guardrail.redactSensitivePatterns(in: input),
                       prefix + "[REDACTED]" + gap + "[REDACTED]" + controls)
    }

    func testCleanedFeaturesAndOriginalGraphemeExpansion() {
        for input in ["B\u{0}earer abcdefgh", "password i\u{2060}s 👩‍💻❤️"] {
            XCTAssertTrue(guardrail.containsSensitivePatterns(in: input))
            XCTAssertEqual(guardrail.sensitiveRanges(in: input), [NSRange(location: 0, length: input.utf16.count)])
            XCTAssertEqual(guardrail.redactSensitivePatterns(in: input), "[REDACTED]")
        }
        XCTAssertFalse(guardrail.containsSensitivePatterns(in: "\u{0}\u{E0001}\u{200B}"))
    }

    func testNestedLabelCanExtendBeyondFirstUnquotedValue() {
        for input in [#"password=pin="two words""#, "password=pi\u{0}n=\"two words\""] {
            XCTAssertEqual(guardrail.redactSensitivePatterns(in: input + " safe"), "[REDACTED] safe")
        }
    }

    func testAssignmentAtEOFStillScansLaterRulesAndCleanedText() {
        let chain = String(repeating: "pwd=", count: 2_048) + "value"
        let input = "O\u{0}TP: 1234 / a@example.com / " + chain
        XCTAssertEqual(guardrail.redactSensitivePatterns(in: input), "[REDACTED] / [REDACTED] / [REDACTED]")
    }

    func testNestedValuesShareOnlyAnUnquotedWord() {
        let chain = String(repeating: "pwd=", count: 2_048)
        for (value, suffix) in [("x", " safe"), ("pin=\"two words\"", "\tmore"),
                                ("secret= 🧩", "\nnext"), ("pin=1234", "   ")] {
            XCTAssertEqual(guardrail.redactSensitivePatterns(in: chain + value + suffix), "[REDACTED]" + suffix)
        }
        XCTAssertEqual(guardrail.redactSensitivePatterns(in: "pin=four pwd='five six' pwd=七 #"),
                       "[REDACTED] [REDACTED] [REDACTED] #")
    }
}
