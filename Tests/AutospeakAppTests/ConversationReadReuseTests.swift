import Foundation
import XCTest
@testable import AutospeakApp

final class ConversationReadReuseTests: XCTestCase {
  private final class Item {
    var reads = 0
    var onRead: (() -> Void)?
    var identifier: String
    var subrole: String
    var children: [Item]
    var frame = CGRect(x: 0, y: 0, width: 200, height: 40)

    init(_ identifier: String = "", subrole: String = "", children: [Item] = []) {
      self.identifier = identifier
      self.subrole = subrole
      self.children = children
    }
  }

  private struct Snapshot: ConversationElement {
    let element: Item
    let identifier: String
    let subrole: String
    let children: [Item]
    let role = "AXGroup"
    let frame: CGRect
    let extra = ""

    init(_ element: Item, reading attribute: String? = nil) {
      XCTAssertNil(attribute)
      element.onRead?()
      element.reads += 1
      self.element = element
      identifier = element.identifier
      subrole = element.subrole
      frame = element.frame
      children = element.children
    }

    func string(_ key: String) -> String {
      XCTFail("Unexpected attribute read: \(key)")
      return ""
    }
  }

  func testMessagesSkipsEntryAndStopsAtFirstTranscript() {
    let entry = Item("MessageEntryView")
    let list = Item("TranscriptCollectionView")
    let children = [entry, Item(), list, Item("TranscriptCollectionView")]
    let parent = Snapshot(Item(children: children))
    let found = ConversationReader.messagesList(in: parent, excluding: Snapshot(entry), same: { $0 === $1 })
    XCTAssertTrue(found?.element === list)
    XCTAssertEqual(children.map(\.reads), [1, 1, 1, 0])
  }

  func testInstagramProbesOnlySubrolesAndReadsRecycledRowsFresh() throws {
    let children = (0..<20).map { Item(String($0)) }
    children[17].subrole = "AXApplicationGroup"
    children[17].children = [Item("detached")]
    let list = Item(children: children)
    var probes: [String] = []
    let found = try XCTUnwrap(ConversationReader.instagramList(Snapshot(Item(children: [list]))) {
      probes.append($0.identifier)
      return $0.subrole
    })
    XCTAssertTrue(found.element === list)
    XCTAssertEqual(probes, (4...17).map(String.init))
    XCTAssertTrue(children.allSatisfy { $0.reads == 0 })

    children[17].identifier = "replacement"
    children[17].children = [Item("current")]
    let row = Snapshot(found.children[17])
    XCTAssertEqual(row.identifier, "replacement")
    XCTAssertEqual(row.children.map(\.identifier), ["current"])
  }

  func testInstagramSingleChildIsRecheckedAtConsumptionAndOnNextAttempt() throws {
    let child = Item(subrole: "AXApplicationGroup")
    let list = Item(children: [child])
    func probe(_ item: Item) -> String {
      XCTFail("A single child already exposed its subrole")
      return item.subrole
    }
    let found = try XCTUnwrap(ConversationReader.instagramList(Snapshot(list), subrole: probe))
    XCTAssertEqual(child.reads, 1)
    child.subrole = ""
    XCTAssertEqual(Snapshot(found.children[0]).subrole, "")
    XCTAssertNil(ConversationReader.instagramList(Snapshot(list), subrole: probe))
    XCTAssertEqual(child.reads, 3)
  }

  func testInstagramUnwrapAndSuffixLimitsExcludeUnrelatedElements() {
    let children = (0..<17).map { _ in Item() }
    children.first?.subrole = "AXApplicationGroup"
    XCTAssertNil(ConversationReader.instagramList(Snapshot(Item(children: children)), subrole: { $0.subrole }))
    var nested = Item(subrole: "AXApplicationGroup")
    for _ in 0..<7 { nested = Item(children: [nested]) }
    XCTAssertNil(ConversationReader.instagramList(Snapshot(nested), subrole: { $0.subrole }))
  }

  private func discordItem(_ second: Int, channel: String = "555") -> Item {
    let snowflake = UInt64(1_800_000_000 + second - 1_420_070_400) << 22
    return Item("chat-messages-\(channel)-\(snowflake * 1_000)")
  }

  func testDiscordReadsRowsInOrderAndKeepsOnlyTheLastPrecedingLabel() {
    let rows = [discordItem(0), discordItem(1), Item(), discordItem(2), discordItem(3, channel: "556"),
                discordItem(4), discordItem(5), discordItem(6)]
    let list = Snapshot(Item(children: rows))
    let cutoff = Date(timeIntervalSince1970: 1_800_000_004)
    var received: [Int] = []
    let scan = ConversationReader.readDiscordRows(in: list, channel: "555", limit: 7, cutoff: cutoff) {
      index, row, _, _, _ in
      received.append(index)
      if index == 3 { rows[5].children = [Item("refreshed")] }
      if index == 5 {
        XCTAssertEqual(row.children.map(\.identifier), ["refreshed"])
        XCTAssertEqual(rows[6].reads, 0)
        rows[6].identifier = self.discordItem(7, channel: "556").identifier
        rows[7].children = [Item("current")]
      }
      if index == 7 { XCTAssertEqual(row.children.map(\.identifier), ["current"]) }
    }
    XCTAssertEqual(scan, .matched)
    XCTAssertEqual(received, [3, 5, 7])
    XCTAssertEqual(rows.map(\.reads), [0, 1, 1, 2, 1, 2, 1, 1])
  }

  func testDiscordRecycledRowAtTheCutoffInvalidatesThePage() {
    let rows = [discordItem(0), discordItem(1)]
    let list = Snapshot(Item(children: rows))
    let cutoff = Date(timeIntervalSince1970: 1_800_000_001)
    let scan = ConversationReader.readDiscordRows(in: list, channel: "555", limit: 2, cutoff: cutoff) {
      index, _, _, _, _ in
      XCTAssertEqual(index, 0)
      rows[1].identifier = self.discordItem(2).identifier
    }
    XCTAssertEqual(scan, .changed)
  }

  func testDiscordRecycledLabelCannotBePairedWithAnInWindowValue() {
    let prior = discordItem(0)
    let current = discordItem(1)
    current.onRead = { prior.identifier = "unrelated" }
    let list = Snapshot(Item(children: [prior, current]))
    let cutoff = Date(timeIntervalSince1970: 1_800_000_001)
    let scan = ConversationReader.readDiscordRows(in: list, channel: "555", limit: 2, cutoff: cutoff) {
      _, _, _, _, _ in XCTFail("Unverified pair reached the transcript")
    }
    XCTAssertEqual(scan, .changed)
  }

  func testDiscordVisibleOnlyAndExpiredRowsCannotSupplyAReply() {
    let rows = [discordItem(0), discordItem(1), discordItem(2)]
    rows[0].frame.origin.y = 120
    rows[2].frame.size.height = 1
    let list = Snapshot(Item(children: rows))
    var received: [Int] = []
    XCTAssertEqual(ConversationReader.readDiscordRows(in: list, channel: "555", limit: 3, cutoff: nil) {
      index, _, _, _, visible in
      XCTAssertTrue(visible)
      received.append(index)
    }, .matched)
    XCTAssertEqual(received, [1])
    XCTAssertEqual(ConversationReader.readDiscordRows(in: list, channel: "555", limit: 3, cutoff: .distantFuture) {
      _, _, _, _, _ in XCTFail("No eligible row followed the expired messages")
    }, .matched)
    XCTAssertEqual(ConversationReader.readDiscordRows(in: list, channel: "556", limit: 3, cutoff: nil) {
      _, _, _, _, _ in XCTFail("A row from another channel was accepted")
    }, .unmatched)
  }
}
