import Foundation
import XCTest
@testable import AutospeakCore

final class HistoryRedactionEditTests: XCTestCase {
    private let privacy = PrivacyGuard()
    private let padding = String(repeating: " ", count: 65 * 1_024) + "."

    func testSingleEditScansOnlyTheChangedSectionAndDropsEvictedEntries() {
        var cache = HistoryRedactions()
        var checked: [String] = []
        func replay(_ rows: [String], expecting scanned: [String]) {
            checked.removeAll()
            let result = cache.sensitiveRanges(in: rows) { section in
                checked.append(section)
                return privacy.sensitiveRanges(in: section)
            }
            XCTAssertEqual(result, privacy.sensitiveRanges(in: rows.joined(separator: "\n")))
            XCTAssertEqual(checked, scanned)
        }
        let code = ["login code:", "246810"]
        let old = [padding, "Hello."] + code + ["See you!"]
        replay(old, expecting: [padding, "Hello.", code.joined(separator: "\n"), "See you!"])
        replay(old, expecting: [])
        replay([padding, "Hello."] + code + ["Tomorrow?"], expecting: ["Tomorrow?"])
        replay(["Tomorrow?", padding, "Hello.", "login code:", "123456"], expecting: ["login code:\n123456"])
        replay(old, expecting: [code.joined(separator: "\n"), "See you!"])
    }

    func testTooManyMatchesAreReturnedEvenWhenNotCached() {
        let dense = String(repeating: "otp 1234 ", count: 2_049) + "."
        var cache = HistoryRedactions()
        var denseReads = 0
        for _ in 0..<2 {
            let result = cache.sensitiveRanges(in: [padding, dense, "otp 4567"]) { section in
                if section == dense { denseReads += 1 }
                return privacy.sensitiveRanges(in: section)
            }
            XCTAssertEqual(result.count, 2_050)
        }
        XCTAssertEqual(denseReads, 2)
    }

    func testEditedRowsInvalidateRangesAndUndoRestoresThem() {
        var cache = HistoryRedactions()
        let original = [padding, "Stage notes.", "password: 'painted lantern'.",
                        "mara@example.invalid;", "End!"]
        assertMatchesFullScan(original, cache: &cache, expectedCount: 2, context: "original")

        var edited = original
        edited[2] = "Bring the painted lantern."
        edited[3] = "The address is on the printed list;"
        assertMatchesFullScan(edited, cache: &cache, expectedCount: 0, context: "secrets removed")

        edited[1] = "🪴 password: 'violet curtain'."
        edited[3] = "other.person@example.invalid;"
        assertMatchesFullScan(edited, cache: &cache, expectedCount: 2, context: "new secrets")

        edited[1] = "🪴 password: 'the longer violet curtain'."
        edited[3] = "Bring the paper list;"
        assertMatchesFullScan(edited, cache: &cache, expectedCount: 1, context: "value length changed")
        assertMatchesFullScan(original, cache: &cache, expectedCount: 2, context: "undo")
    }

    func testUnchangedRowsMoveToCurrentUTF16OffsetsAfterSlidingAndInsertion() {
        var cache = HistoryRedactions()
        let opening = "Opening 🎭."
        let secret = "password: 'painted lantern'."
        let email = "mara@example.invalid;"
        let closing = "Closing?"
        let pages = [
            [padding, opening, secret, email, closing],
            [padding, secret, email, closing],
            [padding, "👩🏾‍💻 cafe\u{301} is ready!", opening, secret, email, closing],
            [opening, secret, email, closing, padding],
            [secret, email, closing, padding],
            [padding, opening, secret, email, closing]
        ]

        for (index, rows) in pages.enumerated() {
            assertMatchesFullScan(rows, cache: &cache, expectedCount: 2, context: "page \(index)")
        }
    }

    func testCanonicallyEqualRowsWithDifferentBytesUseNewOffsetsAndLengths() {
        var cache = HistoryRedactions()
        let composed = "café 🎭 password: 'café'."
        let decomposed = "cafe\u{301} 🎭 password: 'cafe\u{301}'."
        XCTAssertEqual(composed, decomposed)
        XCTAssertNotEqual(Array(composed.utf8), Array(decomposed.utf8))
        XCTAssertEqual(decomposed.utf16.count, composed.utf16.count + 2)

        let tail = "mara@example.invalid;"
        let original = assertMatchesFullScan(
            [padding, composed, tail], cache: &cache, expectedCount: 2, context: "composed"
        )
        let expanded = assertMatchesFullScan(
            [padding, decomposed, tail], cache: &cache, expectedCount: 2, context: "decomposed"
        )
        XCTAssertEqual(expanded.first?.location, original.first.map { $0.location + 1 })
        XCTAssertEqual(expanded.first?.length, original.first.map { $0.length + 1 })
        XCTAssertEqual(expanded.last?.location, original.last.map { $0.location + 2 })

        assertMatchesFullScan(
            [padding, composed, tail], cache: &cache, expectedCount: 2, context: "composed again"
        )
    }

    func testEditingPunctuationBoundaryIntoSplitLoginCodeInvalidatesReuse() {
        for boundary in [".", "!", "?", ";", ","] {
            var cache = HistoryRedactions()
            let ordinary = [padding, "Stage notes\(boundary)", "246810", "Next note."]
            assertMatchesFullScan(
                ordinary, cache: &cache, expectedCount: 0, context: "boundary \(boundary)"
            )

            var linked = ordinary
            linked[1] = "login code:"
            assertMatchesFullScan(
                linked, cache: &cache, expectedCount: 1, context: "split code after \(boundary) edit"
            )
            assertMatchesFullScan(
                ordinary, cache: &cache, expectedCount: 0, context: "restored boundary \(boundary)"
            )
        }
    }

    func testNumericEndingEditsDoNotRetainAnOldCodeRange() {
        var cache = HistoryRedactions()
        let cases = [("246810", 1), ("246810123", 0), ("246810!", 1), ("246810", 1)]
        for (value, expectedCount) in cases {
            assertMatchesFullScan(
                [padding, "login code: \(value)", "Next note."], cache: &cache,
                expectedCount: expectedCount, context: "numeric ending \(value)"
            )
        }
    }

    func testShortAndLongPagesShareNoStaleRedactions() {
        var cache = HistoryRedactions()
        let sensitive = ["login code:", "246810", "Done."]
        let ordinary = ["Stage notes.", "246810", "Done."]
        let pages = [sensitive, [padding] + sensitive, ordinary, [padding] + ordinary,
                     [padding] + sensitive, sensitive]

        for (index, rows) in pages.enumerated() {
            assertMatchesFullScan(
                rows, cache: &cache, expectedCount: index == 2 || index == 3 ? 0 : 1,
                context: "page size transition \(index)"
            )
        }
    }

    func testRepeatedRowsKeepEachOccurrenceAfterRemovalAndReinsertion() {
        var cache = HistoryRedactions()
        let secret = "password: 'painted lantern'."
        let first = "First note."
        let second = "Second note."
        let pages: [(rows: [String], count: Int)] = [
            ([padding, secret, first, secret, second, secret], 3),
            ([padding, first, secret, second, secret], 2),
            ([padding, secret, secret, first, secret, second, secret], 4),
            ([secret, first, padding, secret, second, secret], 3),
            ([padding, secret, first, second], 1),
            ([padding, secret, first, secret, second, secret], 3)
        ]

        for (index, page) in pages.enumerated() {
            assertMatchesFullScan(
                page.rows, cache: &cache, expectedCount: page.count, context: "repeated rows \(index)"
            )
        }
    }

    @discardableResult
    private func assertMatchesFullScan(
        _ rows: [String], cache: inout HistoryRedactions, expectedCount: Int, context: String,
        file: StaticString = #filePath, line: UInt = #line
    ) -> [NSRange] {
        let expected = privacy.sensitiveRanges(in: rows.joined(separator: "\n"))
        XCTAssertEqual(expected.count, expectedCount, context, file: file, line: line)
        let actual = cache.sensitiveRanges(in: rows, using: privacy.sensitiveRanges(in:))
        XCTAssertEqual(actual, expected, context, file: file, line: line)
        return actual
    }
}
