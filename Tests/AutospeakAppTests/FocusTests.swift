import XCTest
@testable import AutospeakApp

final class FocusTests: XCTestCase {
    func testEqualGeometryRequiresUniqueTitleOrVerifiedWindowHit() {
        let matches: [(id: UInt32, name: String?)] = [(7, "one"), (9, "two")]
        func resolve(_ title: String, _ hit: UInt32?) -> UInt32? {
            AccessibilityTracker.chooseWindowID(matches: matches, title: title) { hit }
        }
        XCTAssertEqual(resolve("two", nil), 9)
        XCTAssertEqual(resolve("other", 7), 7)
        XCTAssertNil(resolve("other", 3))
        XCTAssertNil(resolve("other", nil))
    }

    func testUnresolvedWorkspacePIDRequiresMatchingFocusedBundle() {
        func matches(_ workspace: Int32, _ focused: Int32, _ bundle: String?) -> Bool {
            AccessibilityTracker.matchesFocusedProcess(workspacePID: workspace, focusedPID: focused, bundleID: "com.hnc.Discord", focusedBundleID: bundle)
        }
        XCTAssertTrue(matches(-1, 123, "com.hnc.Discord"))
        XCTAssertTrue(matches(123, 123, "com.hnc.Discord"))
        XCTAssertFalse(matches(456, 123, "com.hnc.Discord"))
        XCTAssertFalse(matches(-1, -1, "com.hnc.Discord"))
        XCTAssertFalse(matches(-1, 123, "com.google.Chrome"))
        XCTAssertFalse(matches(-1, 123, nil))
    }

    func testInstagramEmptyLineRequiresPlaceholderAndEmptyLineGroup() {
        var nodes: [[String: Any]] = [
            ["AXNumberOfCharacters": 1, "AXValue": "\n", "AXChildren": [1], "AXPlaceholderValue": "Message…"],
            ["AXValue": "", "AXRole": "AXGroup", "AXChildren": [Int]()]
        ]
        func empty(_ url: String = "https://www.instagram.com/direct/t/1") -> Bool {
            AccessibilityTracker.isEmptyEditor(0, bundleID: "com.google.Chrome", url: url, role: "AXTextArea") { nodes[$0][$1] }
        }
        XCTAssertTrue(empty())
        XCTAssertFalse(empty("https://www.instagram.com/accounts/login"))
        nodes[1]["AXChildren"] = [2]
        XCTAssertFalse(empty())
        nodes[1]["AXChildren"] = [Int]()
        nodes[0]["AXValue"] = " "
        XCTAssertFalse(empty())
        nodes[0]["AXValue"] = "\n"
        nodes[0].removeValue(forKey: "AXPlaceholderValue")
        XCTAssertFalse(empty())
    }

    func testEmptySlateLineRequiresExactOriginValueAndTree() {
        var nodes: [[String: Any]] = [
            ["AXNumberOfCharacters": 2, "AXValue": "\u{feff}\n", "AXChildren": [1]],
            ["AXValue": "", "AXRole": "AXGroup", "AXChildren": [2]],
            ["AXRole": "AXStaticText", "AXValue": "\u{feff}"]
        ]
        func empty(_ bundle: String = "com.hnc.Discord", _ url: String = "https://discord.com/channels/@me/123") -> Bool {
            AccessibilityTracker.isEmptyEditor(0, bundleID: bundle, url: url, role: "AXTextArea") { nodes[$0][$1] }
        }
        XCTAssertTrue(empty())
        XCTAssertFalse(empty("com.apple.MobileSMS"))
        XCTAssertFalse(empty("com.hnc.Discord", "file:///channels/123"))
        nodes[0]["AXValue"] = "hi"
        XCTAssertFalse(empty())
        nodes[0]["AXValue"] = "\u{feff}\n"
        nodes[1]["AXChildren"] = [2, 2]
        XCTAssertFalse(empty())
        nodes[1]["AXChildren"] = [2]
        nodes[2]["AXValue"] = "draft"
        XCTAssertFalse(empty())
        nodes[0] = [:]
        XCTAssertFalse(empty())
    }
}
