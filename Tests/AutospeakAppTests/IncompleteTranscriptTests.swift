import ApplicationServices
import Foundation
import XCTest
@testable import AutospeakCore
@testable import AutospeakApp

final class IncompleteTranscriptTests: XCTestCase {
  private enum ReadFailure {
    case status(AXError)
    case attribute(AXValue)
  }

  private final class Item {
    let role: String
    let subrole: String
    let children: [Item]
    let frame: CGRect
    let attributes: [String: String]
    var failure: ReadFailure?
    var failureSlot = 1

    init(role: String = "AXGroup", subrole: String = "", children: [Item] = [],
         frame: CGRect = CGRect(x: 10, y: 10, width: 140, height: 20),
         attributes: [String: String] = [:]) {
      self.role = role
      self.subrole = subrole
      self.children = children
      self.frame = frame
      self.attributes = attributes
    }

    func read(_ values: [Any], failureSlot: Int = 0) -> [Any] {
      AccessibilityRead.batch(count: values.count) { result in
        var values = values
        switch self.failure {
        case .status(let error): return error
        case .attribute(let error): values[failureSlot] = error
        case nil: break
        }
        result.pointee = values as CFArray
        return .success
      } ?? []
    }
  }

  private struct Snapshot: ConversationElement {
    let element: Item
    let role: String
    let subrole: String
    let identifier: String
    let frame: CGRect
    let children: [Item]
    let extra: String

    init(_ element: Item, reading attribute: String? = nil) {
      self.element = element
      frame = element.frame
      let extra = attribute.flatMap { element.attributes[$0] } ?? ""
      let values = element.read([element.role, element.subrole, element.children, extra,
                                 element.attributes["AXDOMIdentifier"] ?? ""], failureSlot: element.failureSlot)
      func at(_ index: Int) -> Any? { values.indices.contains(index) ? values[index] : nil }
      role = at(0) as? String ?? ""
      subrole = at(1) as? String ?? ""
      children = at(2) as? [Item] ?? []
      self.extra = at(3) as? String ?? ""
      identifier = at(4) as? String ?? ""
    }

    func string(_ key: String) -> String {
      element.read([element.attributes[key] ?? ""]).first as? String ?? ""
    }
  }

  private let pane = CGRect(x: 0, y: 0, width: 400, height: 400)

  private func timestamps() throws -> MessageTimestamps {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 20)))
    return MessageTimestamps(now: now, calendar: calendar)
  }

  private func attributeError(_ status: AXError) throws -> ReadFailure {
    var status = status
    return .attribute(try XCTUnwrap(AXValueCreate(.axError, &status)))
  }

  private func messages(_ rows: [Item], dates: MessageTimestamps) -> ConversationPage? {
    ConversationReader.messages(in: Snapshot(Item(children: rows, frame: pane)), dates: dates,
                                pane: pane, limit: 512).page
  }

  private func assertIncomplete(_ read: () -> ConversationPage?,
                                file: StaticString = #filePath, line: UInt = #line) {
    var delivered: ConversationPage?
    XCTAssertThrowsError(delivered = try AccessibilityRead.complete(read), file: file, line: line) { error in
      guard case AutospeakError.captureUnavailable = error else {
        XCTFail("Expected captureUnavailable, got \(error)", file: file, line: line)
        return
      }
    }
    XCTAssertNil(delivered, "An incomplete page must not expose an older reply target", file: file, line: line)
  }

  private func assertAnswered(_ page: ConversationPage, dates: MessageTimestamps,
                              file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertFalse(page.containsOnlyIncomingMessages, file: file, line: line)
    var history = ConversationHistory()
    _ = history.read(.init(transcript: "", page: page), identity: "fixture", now: dates.now, settings: .init())
    XCTAssertTrue(history.latestIsOutgoing, file: file, line: line)
  }

  func testMessagesFailedNewestIncomingCannotExposeOlderQuestionAndFreshReadRecoversSender() throws {
    let dates = try timestamps()
    let older = Item(attributes: ["AXDescription": "Alice, older question, 18:13"])
    let newest = Item(attributes: ["AXDescription": "Bob, newest question, 18:14"])
    newest.failure = .status(.cannotComplete)

    assertIncomplete { self.messages([older, newest], dates: dates) }

    newest.failure = nil
    let page = try XCTUnwrap(AccessibilityRead.complete { self.messages([older, newest], dates: dates) })
    XCTAssertEqual(page.messages.map(\.text), ["older question", "newest question"])
    XCTAssertEqual(page.messages.map(\.author), [.participant("alice"), .participant("bob")])
    XCTAssertTrue(page.containsOnlyIncomingMessages)
  }

  func testMessagesEmbeddedNewestFailureCannotSilentlyLoseSentReply() throws {
    let dates = try timestamps()
    let older = Item(attributes: ["AXDescription": "Alice, older question, 18:13"])
    let sent = Item(attributes: ["AXDescription": "Your iMessage, already answered, 18:14"])
    sent.failure = try attributeError(.cannotComplete)

    assertIncomplete { self.messages([older, sent], dates: dates) }

    sent.failure = nil
    let page = try XCTUnwrap(AccessibilityRead.complete { self.messages([older, sent], dates: dates) })
    XCTAssertEqual(page.messages.map(\.text), ["older question", "already answered"])
    XCTAssertEqual(page.messages.map(\.author), [.participant("alice"), .me])
    assertAnswered(page, dates: dates)
  }

  func testInstagramEmbeddedNewestArticleFailureCannotSilentlyLoseSentReply() throws {
    let dates = try timestamps()
    let incoming = Item(role: "AXArticle", subrole: "AXDocumentArticle",
                        frame: CGRect(x: 20, y: 40, width: 120, height: 30),
                        attributes: ["AXTitle": "older question"])
    let sent = Item(role: "AXArticle", subrole: "AXDocumentArticle",
                    frame: CGRect(x: 260, y: 80, width: 120, height: 30),
                    attributes: ["AXTitle": "already answered"])
    let rows = [incoming, sent].map { article in
      Item(subrole: "AXApplicationGroup", children: [article],
           frame: CGRect(x: 0, y: article.frame.minY, width: 400, height: 30))
    }
    let list = Item(children: rows, frame: pane)
    func read() -> ConversationPage? {
      ConversationReader.instagram(in: Snapshot(list), dates: dates, limit: 512, collectRegions: false)?.page
    }
    sent.failure = try attributeError(.cannotComplete)

    assertIncomplete(read)

    sent.failure = nil
    let page = try XCTUnwrap(AccessibilityRead.complete(read))
    XCTAssertEqual(page.messages.map(\.text), ["older question", "already answered"])
    XCTAssertEqual(page.messages.map(\.author), [.other, .me])
    assertAnswered(page, dates: dates)
  }

  func testDiscordInterruptedSenderChildrenCannotInheritPreviousParticipant() throws {
    let dates = try timestamps()
    let name = Item(children: [Item(role: "AXButton", attributes: ["AXTitle": "Robin"])],
                    attributes: ["AXDOMIdentifier": "message-username-2"])
    let wrapper = Item(children: [Item(role: "AXHeading", children: [name])])
    let content = Item(children: [Item(role: "AXStaticText", attributes: ["AXValue": "already answered"])],
                       attributes: ["AXDOMIdentifier": "message-content-2"])
    let row = Item(children: [Item(subrole: "AXDocumentArticle", children: [wrapper, content])])
    func read() -> ConversationPage? {
      var group = ConversationReader.DiscordGroup(profile: "Robin", settings: .init())
      _ = group.read((.sender("June"), true), index: 0, sentAt: dates.now.addingTimeInterval(-5))
      var source = DiscordSource<Snapshot>(profile: nil)
      _ = source.append(DiscordPost(Snapshot(row), id: "2"), id: "2", index: 1,
                        sentAt: dates.now, visible: true, group: &group)
      return ConversationPage(messages: source.messages)
    }
    wrapper.failureSlot = 2
    wrapper.failure = try attributeError(.cannotComplete)
    assertIncomplete(read)

    wrapper.failure = nil
    let page = try XCTUnwrap(AccessibilityRead.complete(read))
    XCTAssertEqual(page.messages.map(\.text), ["already answered"])
    XCTAssertEqual(page.messages.map(\.author), [.me])
    assertAnswered(page, dates: dates)
  }

  func testOptionalMissingSubroleStillPreservesMessagesBodyAndSender() throws {
    let dates = try timestamps()
    let older = Item(attributes: ["AXDescription": "Alice, older question, 18:13"])
    let sent = Item(attributes: ["AXDescription": "Your iMessage, already answered, 18:14"])
    for status: AXError in [.noValue, .attributeUnsupported] {
      sent.failure = try attributeError(status)
      let page = try XCTUnwrap(AccessibilityRead.complete { self.messages([older, sent], dates: dates) })
      XCTAssertEqual(page.messages.map(\.text), ["older question", "already answered"])
      XCTAssertEqual(page.messages.map(\.author), [.participant("alice"), .me])
      assertAnswered(page, dates: dates)
    }
  }
}
