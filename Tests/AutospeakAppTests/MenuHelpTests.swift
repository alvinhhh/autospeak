import AppKit
import XCTest
@testable import AutospeakApp

final class MenuHelpTests: XCTestCase {
  @MainActor func testRebuildingTheMenuOnlyOpensPagesOnSelection() async throws {
    _ = NSApplication.shared
    var opened: [URL] = []
    let help = MenuHelp { opened.append($0) }
    let parent = NSMenu()
    parent.autoenablesItems = false
    for _ in 0..<3 {
      parent.removeAllItems()
      parent.addItem(help.item)
      parent.update()
      XCTAssertTrue(help.item.isEnabled)
    }
    let menu = try XCTUnwrap(parent.item(at: 0)?.submenu)
    menu.update()
    XCTAssertTrue(opened.isEmpty)
    let expected = [
      "blob/main/docs/guide.md", "blob/main/docs/guide.md#troubleshooting",
      "blob/main/docs/privacy.md", "releases", "issues/new"
    ]
    for (index, entry) in menu.items.enumerated() where !entry.isSeparatorItem {
      XCTAssertTrue(entry.isEnabled)
      menu.performActionForItem(at: index)
    }
    XCTAssertEqual(opened.map(\.absoluteString), expected.map { "https://github.com/alvinhhh/autospeak/" + $0 })
  }
}
