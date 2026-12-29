import XCTest
@testable import AutospeakCore

final class EmojiSeparatorPrivacyTests: XCTestCase {
    private let guardrail = PrivacyGuard()
    private let formats = ["\u{200D}", "\u{FE0E}", "\u{FE0F}"]
    private let padding = String(repeating: "Routine update for tomorrow. ", count: 96)

    func testUnformattedWavyDashMasksTheFullAssignment() {
        assertSensitiveSpan("password\u{3030} abc")
    }

    func testJoinerAndPresentationSelectorsAfterEmojiDashMaskShortAssignments() {
        // Keep other invisible scalars out of these inputs: an unrelated one
        // could trigger cleaning and hide a missed separator after this dash.
        for format in formats {
            assertSensitiveSpan("password\u{3030}\(format) abc")
        }
    }

    func testJoinerAndPresentationSelectorsAfterEmojiDashMaskLongAssignments() {
        for format in formats {
            assertSensitiveSpan("password\u{3030}\(format) abc",
                                prefix: padding, suffix: " after the meeting.")
        }
    }

    func testOriginalUTF16RangesStayBoundedAndSurroundingEmojiArePreserved() {
        // Cleaning removes joiners and selectors before the match too. The
        // returned range must still address only the original assignment.
        for prefix in ["👩🏾‍💻 ❤️ ", padding + "👩🏾‍💻 ❤️ "] {
            for format in formats {
                assertSensitiveSpan("password\u{3030}\(format) abc",
                                    prefix: prefix, suffix: " 👨‍👩‍👧‍👦 ❤️ ready")
            }
        }
    }

    func testConsecutiveSelectorsMapToTheFullOriginalAssignment() {
        for selectors in ["\u{FE0E}\u{FE0F}", "\u{FE0F}\u{FE0E}"] {
            assertSensitiveSpan("password\u{3030}\(selectors) abc",
                                prefix: "👩🏾‍💻 ❤️ ", suffix: " 👨‍👩‍👧‍👦")
        }
    }

    func testNonAssignmentsAndOrdinaryEmojiRemainUnchanged() {
        var controls = ["ready 👩🏾‍💻 ❤️ 🏳️‍🌈", "password ❤️ abc"]
        for format in formats {
            controls.append(contentsOf: [
                "notes\u{3030}\(format) abc",
                "password\u{3030}\(format)abc",
                "password\u{3030}\(format) ",
                "password🙂\(format) abc"
            ])
        }
        for prefix in ["", padding] {
            for control in controls {
                let input = prefix + control
                XCTAssertFalse(guardrail.containsSensitivePatterns(in: input), control)
                XCTAssertEqual(guardrail.sensitiveRanges(in: input), [], control)
                XCTAssertEqual(Array(guardrail.redactSensitivePatterns(in: input).utf8),
                               Array(input.utf8), control)
            }
        }
    }

    private func assertSensitiveSpan(_ sensitive: String, prefix: String = "", suffix: String = "",
                                     file: StaticString = #filePath, line: UInt = #line) {
        let input = prefix + sensitive + suffix
        XCTAssertTrue(guardrail.containsSensitivePatterns(in: input), sensitive, file: file, line: line)
        XCTAssertEqual(guardrail.sensitiveRanges(in: input),
                       [NSRange(location: prefix.utf16.count, length: sensitive.utf16.count)],
                       sensitive, file: file, line: line)
        XCTAssertEqual(guardrail.redactSensitivePatterns(in: input),
                       prefix + "[REDACTED]" + suffix, sensitive, file: file, line: line)
    }
}
