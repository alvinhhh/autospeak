import XCTest
@testable import AutospeakCore

final class HistoryRedactionBoundaryTests: XCTestCase {
    private func checkScans(_ rows: [String], covering examples: [String],
                            file: StaticString = #filePath, line: UInt = #line) {
        let privacy = PrivacyGuard()
        let text = rows.joined(separator: "\n")
        XCTAssertGreaterThanOrEqual(rows.reduce(0) { $0 + $1.utf8.count }, 64 * 1024, file: file, line: line)
        let expected = privacy.sensitiveRanges(in: text)
        let source = text as NSString
        for example in examples {
            let range = source.range(of: example, options: .literal)
            XCTAssertTrue(range.location != NSNotFound && expected.contains {
                $0.location <= range.location && NSMaxRange($0) >= NSMaxRange(range)
            }, "Missing whole-scan match for \(example)", file: file, line: line)
        }

        var history = HistoryRedactions()
        XCTAssertEqual(history.sensitiveRanges(in: rows, using: privacy.sensitiveRanges(in:)), expected, "cold", file: file, line: line)
        XCTAssertEqual(history.sensitiveRanges(in: rows, using: privacy.sensitiveRanges(in:)), expected, "warm", file: file, line: line)
    }

    func testCrossLineMatchesAndSafeCutsPreserveOriginalUTF16Ranges() {
        // Put candidate cuts throughout the page, with non-BMP text before later matches.
        let pad = String(repeating: "ordinary words. ", count: 512)
        var rows = [
            pad + "👩🏾‍💻 1234", "iſ your login code.",
            pad + "4321", "IS", "your", "security", "code,",
            pad + "56-78", "\u{200B}i\u{2060}s your otp;",
            pad + "+1", "(555)", "123", "4567",
            "Next phone 555", "234", "5678",
            pad + "password=pin=", "", "'two words'!",
            pad + "Authorization", ":", "Basic", "abcdef?",
            pad + "Be\u{200D}arer", "abcdefgh.",
            pad + "verification", "code", "is", "→", "𝟙𝟚\u{200B}𝟛𝟜!",
            "\u{0301}\u{FE0F} pass\u{200D}word", "is", "：", "👩‍💻.",
            "\u{200D} a@example.com,",
            "otp 1001", "In town? otp 1002", "in town! otp 1003", "iN town. otp 1004",
            "IN town; otp 1005", "Back tomorrow.", "\u{0301}otp 6789 / secret=done"
        ]
        checkScans(rows, covering: [
            "1234\niſ your login code", "4321\nIS\nyour\nsecurity\ncode",
            "56-78\n\u{200B}i\u{2060}s your otp", "+1\n(555)\n123\n4567", "555\n234\n5678",
            "password=pin=\n\n'two words'", "Authorization\n:\nBasic\nabcdef",
            "Be\u{200D}arer\nabcdefgh", "verification\ncode\nis\n→\n𝟙𝟚\u{200B}𝟛𝟜",
            "pass\u{200D}word\nis\n：\n👩‍💻", "a@example.com", "secret=done"
        ])

        // Both a closed block and an unterminated one cross otherwise safe cuts.
        // Neither header is visible as a contiguous marker in the original bytes.
        let dashes = "--\u{200B}---"
        let closed = ["\(dashes)BE\u{2060}GIN RSA PRIVATE KEY\(dashes)", "body.", "more!",
                      "\(dashes)END RSA PRIVATE KEY\(dashes)"]
        let partial = ["\(dashes)BE\u{2060}GIN PRI\u{200D}VATE KEY\(dashes)", "line 42", "Inside", "tail"]
        rows += closed + ["outside?"] + partial
        checkScans(rows, covering: [closed.joined(separator: "\n"), partial.joined(separator: "\n")])
    }
}
