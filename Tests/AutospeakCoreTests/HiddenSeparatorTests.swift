import XCTest
@testable import AutospeakCore

final class HiddenSeparatorTests: XCTestCase {
    private let guardrail = PrivacyGuard()

    func testOriginalOnlyAndCleanedOnlyMatchesAreRetainedTogether() {
        let original = "OTP: 2468"
        let bearer = "B\0earer rehearsalToken"
        let password = "password i\u{2060}s 'paper moon'"
        // Cleaning joins draft and OTP, removing the original-only boundary.
        for fragments in [["draft\0" + original, bearer, password],
                          [bearer, password, "draft\0" + original]] {
            let input = fragments.joined(separator: " | ")
            let spans = [original, bearer, password]
                .map { (input as NSString).range(of: $0) }
                .sorted { $0.location < $1.location }
            assertScan(input, ranges: spans,
                       redacted: fragments.map { $0.hasPrefix("draft") ? "draft\0[REDACTED]" : "[REDACTED]" }
                           .joined(separator: " | "))
        }
    }

    func testUnicodeDigitCountsCrossRemovedScalars() {
        for sensitive in [
            "١٩\0٧٢ is your login code",
            "٠٠٠\u{2060}-١٢-٣٤٥٦",
            "００００ ００\0００ ００００ ００００",
            "(２０２) ５５\u{2060}５-０１４７"
        ] {
            assertScan(sensitive, ranges: [NSRange(location: 0, length: sensitive.utf16.count)],
                       redacted: "[REDACTED]")
        }
    }

    func testConsecutiveControlsJoinLettersOnlyWhenNoVisibleSpaceRemains() {
        let gap = "\u{200B}\0\u{E0001}"
        for prefix in ["", String(repeating: "scene ", count: 360)] {
            for token in ["B\(gap)earer rehearsalToken", "password i\(gap)s 'paper moon'"] {
                assertScan(prefix + token, ranges: [NSRange(location: prefix.utf16.count, length: token.utf16.count)],
                           redacted: prefix + "[REDACTED]")
            }
            for token in ["B\(gap) earer rehearsalToken", "password i \(gap)s 'paper moon'"] {
                assertScan(prefix + token, ranges: [], redacted: prefix + token)
            }
        }
    }

    func testCleanedEmailAndAssignmentKeepOffsetsAfterJapaneseAndEmoji() {
        for prefix in ["舞台の連絡 🎭👩🏾‍💻 ", String(repeating: "舞台 🎭 ", count: 80)] {
            for sensitive in ["prop@exam\u{2060}ple.test", "api\0_key = 'paper lantern'"] {
                let suffix = " 🏳️‍🌈 また明日"
                assertScan(prefix + sensitive + suffix,
                           ranges: [NSRange(location: prefix.utf16.count, length: sensitive.utf16.count)],
                           redacted: prefix + "[REDACTED]" + suffix)
            }
        }
    }

    func testRepeatedLowBytesDoNotMixDigitsLettersAndControls() {
        // U+0660, U+4E60 and U+2060 have the same low byte.
        let prefix = String(repeating: "习٠习\u{2060} ", count: 48)
        let secret = "OTP ٠\u{2060}٠٠٠"
        assertScan(prefix + secret, ranges: [NSRange(location: prefix.utf16.count, length: secret.utf16.count)],
                   redacted: prefix + "[REDACTED]")
        let nearMiss = prefix + "OTP ٠习٠٠٠"
        assertScan(nearMiss, ranges: [], redacted: nearMiss)
    }

    func testNearMissesKeepTheirOriginalBytes() {
        for input in [
            "B\0earer short", "password i\u{2060}s", "OTP: ١\0٢٣",
            "OTP: １２３４\u{2060}５６７８９", "prop\u{2060}@rehearsal",
            "舞台 👩🏾‍💻\0 また明日 ❤️"
        ] {
            assertScan(input, ranges: [], redacted: input)
        }
    }

    private func assertScan(_ input: String, ranges: [NSRange], redacted: String,
                            file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(guardrail.containsSensitivePatterns(in: input), !ranges.isEmpty, file: file, line: line)
        XCTAssertEqual(guardrail.sensitiveRanges(in: input), ranges, file: file, line: line)
        XCTAssertEqual(Array(guardrail.redactSensitivePatterns(in: input).utf8), Array(redacted.utf8),
                       file: file, line: line)
    }
}
