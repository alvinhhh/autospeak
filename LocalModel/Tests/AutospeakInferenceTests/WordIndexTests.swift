import XCTest
@testable import AutospeakInference

final class WordIndexTests: XCTestCase {
    func testFragmentPreservesCaseAndPrecedingSpace() {
        for (draft, expected) in [
            ("ca", "ca"),
            ("Ca", "Ca"),
            (" ca", " ca"),
            ("hello Ca", " Ca"),
            ("hello  ca", " ca"),
            ("映画を ca", " ca")
        ] {
            XCTAssertEqual(WordIndex.fragment(in: draft), expected, draft)
        }
    }

    func testFragmentRejectsInvalidInputWithoutAnIndex() {
        for draft in ["", " ", "hello ", "café", "映画", "ca2", "ca!",
                      "ca\n", "ca\t", "ca\0", "hello\nca", "hello\tca",
                      String(repeating: "a", count: 33),
                      " " + String(repeating: "a", count: 32)] {
            XCTAssertNil(WordIndex.fragment(in: draft), draft)
        }
        for fragment in [String(repeating: "a", count: 32),
                         " " + String(repeating: "a", count: 31)] {
            XCTAssertEqual(WordIndex.fragment(in: fragment), fragment)
        }
    }

    func testExactMatchNeedsALongerTokenButCanThenWin() throws {
        var index = WordIndex()
        append("car", id: 9, to: &index)
        append("cat", id: 1, to: &index)
        XCTAssertNil(index.choices(for: "car"))
        XCTAssertNil(index.choices(for: "dog"))

        append("cart", id: 4, to: &index)
        let choices = try XCTUnwrap(index.choices(for: "car"))
        XCTAssertEqual(choices.fragment, "car")
        let exact = try XCTUnwrap(choices.best { $0 == 9 ? 2 : 1 })
        XCTAssertEqual(exact.id, 9)
        XCTAssertEqual(exact.piece, "car")
        let longer = try XCTUnwrap(choices.best { $0 == 4 ? 2 : 1 })
        XCTAssertEqual(longer.id, 4)
        XCTAssertEqual(longer.piece, "cart")
        XCTAssertNil(index.choices(for: "cart"))
    }

    func testOneLetterTokensStaySeparateAcrossAllInitials() throws {
        var index = WordIndex()
        let initials = ["", " "].flatMap { space in
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".map { space + String($0) }
        }
        for (offset, initial) in initials.enumerated() {
            let id = Int32(offset * 2)
            append(initial, id: id, to: &index)
            append(initial + "s", id: id + 1, to: &index)
        }
        for (offset, initial) in initials.enumerated() {
            let choices = try XCTUnwrap(index.choices(for: initial))
            let id = Int32(offset * 2)
            var scored = [Int32]()
            let exact = try XCTUnwrap(choices.best {
                scored.append($0)
                return 0
            })
            XCTAssertEqual(scored, [id, id + 1], initial)
            XCTAssertEqual(exact.piece, initial)
            XCTAssertEqual(choices.best(score: { Float($0) })?.piece, initial + "s")
        }
    }

    func testOverlappingStemsHaveExactCandidatesAndStableTies() throws {
        var index = WordIndex()
        let words: [(Int32, String)] = [
            (40, "car"), (7, "cart"), (31, "carbon"), (2, "cat"),
            (60, "cart"), (90, " ca"), (11, " car"), (5, " cart"),
            (8, "Car"), (6, "Cart"), (1, " CAR"), (3, " CARD"), (70, "dog")
        ]
        for (id, piece) in words {
            append(piece, id: id, to: &index)
        }
        let cases: [(String, [(Int32, String)])] = [
            ("c", [(40, "car"), (7, "cart"), (31, "carbon"), (2, "cat"), (60, "cart")]),
            ("car", [(40, "car"), (7, "cart"), (31, "carbon"), (60, "cart")]),
            ("carb", [(31, "carbon")]),
            (" ca", [(90, " ca"), (11, " car"), (5, " cart")]),
            (" car", [(11, " car"), (5, " cart")]),
            ("Car", [(8, "Car"), (6, "Cart")]),
            (" CAR", [(1, " CAR"), (3, " CARD")])
        ]
        for (fragment, expected) in cases {
            let choices = try XCTUnwrap(index.choices(for: fragment), fragment)
            XCTAssertEqual(choices.fragment, fragment)
            var scored = Set<Int32>()
            let tied = try XCTUnwrap(choices.best {
                scored.insert($0)
                return -10
            })
            XCTAssertEqual(scored, Set(expected.map { $0.0 }), fragment)
            XCTAssertEqual(tied.id, expected[0].0, fragment)
            XCTAssertEqual(tied.piece, expected[0].1, fragment)
            for (id, piece) in expected {
                let best = try XCTUnwrap(choices.best { $0 == id ? -1 : -10 })
                XCTAssertEqual(best.id, id, fragment)
                XCTAssertEqual(best.piece, piece, fragment)
            }
        }
        for fragment in ["cart", "cat", "dog", "CAR", " Ca", " carb"] {
            XCTAssertNil(index.choices(for: fragment), fragment)
        }
    }

    func testInvalidTokenBytesCannotSupplyALongerMatch() {
        var index = WordIndex()
        let invalid: [[UInt8]] = [
            [], [32], Array("  car".utf8), Array("car café".utf8),
            Array("café".utf8), Array("ca2".utf8), Array("ca!".utf8),
            Array("ca\n".utf8), Array("ca\t".utf8), Array("ca\0".utf8),
            [99, 97, 0xFF], [99, 97, 0xC3],
            Array(("ca" + String(repeating: "a", count: 31)).utf8),
            Array((" ca" + String(repeating: "a", count: 30)).utf8)
        ]
        for (offset, bytes) in invalid.enumerated() {
            bytes.withUnsafeBytes { index.append(Int32(offset), bytes: $0) }
        }
        append("ca", id: 100, to: &index)
        append(" ca", id: 101, to: &index)
        XCTAssertNil(index.choices(for: "ca"))
        XCTAssertNil(index.choices(for: " ca"))
        XCTAssertNil(index.choices(for: " "))
    }

    func testTokenLengthLimitIncludesLeadingSpace() throws {
        var index = WordIndex()
        let plain = String(repeating: "a", count: 32)
        let spaced = " " + String(repeating: "a", count: 31)
        append(plain, id: 7, to: &index)
        append(spaced, id: 3, to: &index)
        let cases: [(String, Int32, String)] = [
            (String(plain.dropLast()), 7, plain),
            (String(spaced.dropLast()), 3, spaced)
        ]
        for (fragment, id, piece) in cases {
            let choices = try XCTUnwrap(index.choices(for: fragment))
            let best = try XCTUnwrap(choices.best { _ in 0 })
            XCTAssertEqual(best.id, id)
            XCTAssertEqual(best.piece, piece)
            XCTAssertNil(index.choices(for: piece))
        }
    }

    private func append(_ piece: String, id: Int32, to index: inout WordIndex) {
        let bytes = Array(piece.utf8)
        bytes.withUnsafeBytes { index.append(id, bytes: $0) }
    }
}
