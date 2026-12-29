import XCTest
@testable import AutospeakCore

final class SingleLineSanitizerTests: XCTestCase {
    func testASCIIWhitespaceAndDiscardedControls() {
        let samples: [(String, String)] = [
            ("", ""),
            ("already clean", "already clean"),
            ("  leading and trailing  ", "leading and trailing"),
            ("a   b", "a b"),
            ("\t\n\u{000B}\u{000C}\r ", ""),
            ("a\t\r\n\u{000B}\u{000C}b", "a b"),
            ("a\0\u{0001}\u{001F}\u{007F}b", "ab"),
            ("\0 a \0\u{007F}\t b \0", "a b"),
            ("\0\u{0001}\u{007F}", "")
        ]
        for (input, expected) in samples {
            XCTAssertEqual(PromptSanitizer.sanitizeSingleLinePreserveEmoji(input), expected)
            assertMatchesScalarBehavior(input)
        }
    }

    func testEveryASCIIByteMatchesScalarBehavior() {
        for byte in UInt32(0)...UInt32(127) {
            let character = String(UnicodeScalar(byte)!)
            for input in [character, "  \(character)  ", "a\(character)b", "a \0\(character)\u{007F} \tb   "] {
                assertMatchesScalarBehavior(input)
            }
        }
    }

    func testLongASCIIWhitespaceMatchesScalarBehavior() {
        let input = String(repeating: "x  ", count: 2730) + "  "
        XCTAssertEqual(input.utf8.count, 8192)
        XCTAssertEqual(PromptSanitizer.sanitizeSingleLinePreserveEmoji(input),
                       Array(repeating: "x", count: 2730).joined(separator: " "))
        assertMatchesScalarBehavior(input)
        assertMatchesScalarBehavior(String(repeating: " \t\0\r\n\u{007F}", count: 1365))
    }

    func testUnicodeGraphemesMatchScalarBehaviorExactly() {
        let samples = [
            "é e\u{0301} \u{0301}a",
            " \u{0301} \u{0308} \u{200D} ",
            "a \u{0301}\t\u{0308} b",
            "a\u{00A0}\u{1680}\u{2000}\u{2007}\u{202F}\u{205F}\u{3000}b",
            "a\u{0085}\u{2028}\u{2029}\r\nb",
            "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}",
            "a\u{061C}\u{200E}\u{200F}\u{202A}\u{202E}\u{2066}\u{2069}b",
            "👩🏽‍💻  👨‍👩‍👧‍👦\t🏳️‍🌈 🇺🇸 1️⃣",
            "\u{FE0E}\u{FE0F}❤️\u{E0100}",
            "\u{1F3F4}\u{E0067}\u{E0062}\u{E0065}\u{E006E}\u{E0067}\u{E007F}",
            "각\tक्‍ष\r\nก้",
            "\0\u{007F}\u{0080}\u{009F}a\u{034F}\u{180E}\u{FFFD}\u{FFFF}\u{10FFFF}",
            "ascii  prefix\t\0then e\u{0301}  👋🏿 trailing  "
        ]
        for input in samples {
            assertMatchesScalarBehavior(input)
        }
    }

    func testSeededASCIISamplesMatchScalarBehavior() {
        var generator = SeededGenerator(state: 0x4153434949)
        let whitespace: [UInt8] = [9, 10, 11, 12, 13, 32, 32, 32]
        for _ in 0..<384 {
            let count = Int(generator.next() % 257)
            let bytes = (0..<count).map { _ -> UInt8 in
                let random = generator.next()
                return random % 3 == 0 ? whitespace[Int(generator.next() % UInt64(whitespace.count))] : UInt8(random % 128)
            }
            assertMatchesScalarBehavior(String(decoding: bytes, as: UTF8.self))
        }
    }

    func testSingleSpaceUnicodeSuffixesAndLateControlsMatchScalarBehaviorExactly() {
        let suffixes = [
            "\u{0301}mark", "\u{0308}\u{034F}mark",
            "\u{FE0E}text", "\u{FE0F}emoji", "\u{E0100}漢",
            "\u{1F3FD}👋", "\u{200D}👩🏽‍💻",
            "한글", "漢字", "العَرَبِيَّة"
        ]
        for suffix in suffixes {
            let input = "ordinary prefix \(suffix) clean tail"
            assertMatchesScalarBehavior(input)
            assertMatchesScalarBehavior(input + "\u{0001} late")
            assertMatchesScalarBehavior(input + " \u{2060}late")
        }
        let body = String(repeating: "한글 漢字 العَرَبِيَّة e\u{0301} 👩🏽‍💻 ", count: 128)
        assertMatchesScalarBehavior(body + "end")
        assertMatchesScalarBehavior(body + "\u{200B}end")
        assertMatchesScalarBehavior(body + "\u{061C}end")
        assertMatchesScalarBehavior(body + "\u{0085}end")
    }

    func testSpaceRunsAroundJoinedCharactersAndRemovedControls() {
        for space in ["  ", "\u{2003}\t", "\0 \u{2060} ", "\r\n\u{85}", " \u{200B}"] {
            for next in ["\u{301}a", "\u{FE0F}字", "\u{200D}👩", "👩🏽‍💻", "العربية", "résumé"] {
                assertMatchesScalarBehavior(space + next + space)
                assertMatchesScalarBehavior("prefix\u{0D4E}" + space + next + space + "end")
                assertMatchesScalarBehavior("a" + space + "\0" + next + "  b")
            }
        }
    }

    func testSeededUnicodeSamplesMatchScalarBehaviorExactly() {
        var generator = SeededGenerator(state: 0x554E49434F4445)
        let representative: [UInt32] = [
            0, 9, 10, 11, 12, 13, 32, 32, 65, 97, 127, 128, 133, 160,
            0x0301, 0x0308, 0x034F, 0x061C, 0x1680, 0x180E,
            0x2000, 0x2007, 0x200B, 0x200C, 0x200D, 0x2028, 0x2029,
            0x202E, 0x202F, 0x2060, 0x2066, 0x2069, 0x3000,
            0xFE0E, 0xFE0F, 0xFEFF, 0x1F3FD, 0x1F469, 0x1F4BB, 0xE0067, 0xE0100
        ]
        for _ in 0..<384 {
            var input = ""
            let count = Int(generator.next() % 97)
            for _ in 0..<count {
                let random = generator.next()
                let value = random % 4 == 0
                    ? UInt32(generator.next() % 0x110000)
                    : representative[Int(generator.next() % UInt64(representative.count))]
                if let scalar = UnicodeScalar(value) {
                    input.unicodeScalars.append(scalar)
                }
            }
            assertMatchesScalarBehavior(input)
        }
    }

    private func assertMatchesScalarBehavior(_ input: String, file: StaticString = #filePath, line: UInt = #line) {
        let expected = scalarReference(input)
        let actual = PromptSanitizer.sanitizeSingleLinePreserveEmoji(input)
        // String equality permits canonical equivalence; compare bytes to preserve exact output.
        XCTAssertEqual(Array(actual.utf8), Array(expected.utf8), "Input: \(input.debugDescription)", file: file, line: line)
    }

    private func scalarReference(_ value: String) -> String {
        let lineSeparators: Set<UInt32> = [0x000A, 0x000B, 0x000C, 0x000D, 0x0085, 0x2028, 0x2029]
        let preservedFormatScalars: Set<UInt32> = [0x200D, 0xFE0E, 0xFE0F]
        var out = ""
        out.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            if lineSeparators.contains(scalar.value) || scalar.properties.isWhitespace {
                out.append(" ")
            } else if preservedFormatScalars.contains(scalar.value)
                        || ![.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory) {
                out.unicodeScalars.append(scalar)
            }
        }
        return out.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private struct SeededGenerator {
        var state: UInt64

        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 32
        }
    }
}
