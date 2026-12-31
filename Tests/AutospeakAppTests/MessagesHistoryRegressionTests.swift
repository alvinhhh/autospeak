import Foundation
import XCTest
@testable import AutospeakCore
@testable import AutospeakApp

final class MessagesHistoryRegressionTests: XCTestCase {
  private final class Item {
    let role: String
    let description: String
    let children: [Item]
    let frame: CGRect
    var snapshots = 0
    var attributes: [String] = []
    var unreadable = false

    init(role: String = "AXGroup", description: String = "", children: [Item] = [], visible: Bool = true) {
      self.role = role
      self.description = description
      self.children = children
      frame = CGRect(x: 10, y: visible ? 10 : -100, width: 140, height: 20)
    }

    func string(_ attribute: String) -> String {
      XCTAssertFalse(unreadable, "Unexpected old-row read: \(attribute)")
      XCTAssertEqual(attribute, "AXDescription")
      attributes.append(attribute)
      return description
    }

    static func separator(_ label: String) -> Item {
      Item(children: [Item(role: "AXStaticText", description: label)])
    }
  }

  private struct Snapshot: ConversationElement {
    let element: Item
    let role: String
    let subrole = ""
    let identifier = ""
    let frame: CGRect
    let children: [Item]
    let extra: String

    init(_ element: Item, reading attribute: String? = nil) {
      XCTAssertFalse(element.unreadable, "Unexpected old-row snapshot")
      element.snapshots += 1
      self.element = element
      role = element.role
      frame = element.frame
      children = element.children
      extra = attribute.map { element.string($0) } ?? ""
    }

    func string(_ key: String) -> String { element.string(key) }
  }

  private func instant(_ value: String) throws -> Date {
    try XCTUnwrap(ISO8601DateFormatter().date(from: value))
  }

  private func timestamps(_ now: String = "2026-12-28T20:00:00Z", zone: String = "UTC") throws -> MessageTimestamps {
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "en_US_POSIX")
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
    return MessageTimestamps(now: try instant(now), calendar: calendar)
  }

  private func page(_ items: [Item], dates: MessageTimestamps, limit: Int = 512) throws -> ConversationPage {
    try XCTUnwrap(ConversationReader.messages(
      in: Snapshot(Item(children: items)), dates: dates,
      pane: CGRect(x: 0, y: 0, width: 400, height: 400), limit: limit).page)
  }

  func testYesterdayAttachmentSurvivesTodaysDSTFold() throws {
    let dates = try timestamps("2026-11-01T10:15:00Z", zone: "America/Los_Angeles")
    XCTAssertNil(dates.parse("01:30"))
    let result = try page([
      .separator("Yesterday"),
      Item(description: "Alice, did you get this?, 01:29"),
      Item(description: "Your iMessage, 01:30")
    ], dates: dates)

    XCTAssertEqual(result.messages.map(\.author), [.participant("alice"), .me])
    XCTAssertEqual(result.messages.map(\.text), ["did you get this?", ""])
    let expected: [Date?] = try [instant("2026-10-31T08:29:00Z"), instant("2026-10-31T08:30:00Z")]
    XCTAssertEqual(result.messages.map(\.sentAt), expected)
    XCTAssertFalse(result.containsOnlyIncomingMessages)
    var settings = ConversationPreferences()
    settings.historyMinutes = 10_080
    var history = ConversationHistory()
    _ = history.read(.init(transcript: "", page: result), identity: "fixture", now: dates.now, settings: settings)
    XCTAssertTrue(history.latestIsOutgoing)
  }

  func testUnresolvableAttachmentClocksKeepOutgoingDirection() throws {
    let fixtures = [
      ("2026-11-01T10:15:00Z", "01:30"),
      ("2026-03-08T12:00:00Z", "02:30")
    ]
    for (now, clock) in fixtures {
      let dates = try timestamps(now, zone: "America/Los_Angeles")
      let prefixes: [[Item]] = [[], [.separator("Today")]]
      for prefix in prefixes {
        let result = try page(prefix + [
          Item(description: "Alice, did you get this?, \(clock)"),
          Item(description: "Your iMessage, \(clock)")
        ], dates: dates)
        XCTAssertEqual(result.messages.map(\.author), [.participant("alice"), .me])
        XCTAssertNil(result.messages.last?.sentAt)
        XCTAssertEqual(result.messages.last?.text, "")
        XCTAssertFalse(result.containsOnlyIncomingMessages)
        var history = ConversationHistory()
        _ = history.read(.init(transcript: "", page: result), identity: "fixture", now: dates.now, settings: .init())
        XCTAssertTrue(history.latestIsOutgoing)
      }
    }
  }

  func testClockValidationDoesNotRequireADateOrAcceptBodyText() throws {
    let dates = try timestamps("2026-11-01T10:15:00Z", zone: "America/Los_Angeles")
    for clock in ["01:30", "1:30 AM", "Yesterday 01:30", "Today 01:30"] {
      XCTAssertNotNil(dates.clockLabel(clock), clock)
      let bubble = try XCTUnwrap(dates.bubble("You, \(clock)"))
      XCTAssertEqual(bubble.author, .me)
      XCTAssertEqual(bubble.text, "")
    }
    for clock in ["99:99", "24:00", "00:30 AM", "13:30 PM", "1:60 AM", "123:45",
                  "see you at 18:13", "a reminder 01:30", "18:13 trailing", "not a clock",
                  "2026-02-30 01:30"] {
      XCTAssertNil(dates.clockLabel(clock), clock)
      XCTAssertNil(dates.bubble("You, \(clock)"), clock)
      XCTAssertNil(dates.bubble("You, , \(clock)"), clock)
      XCTAssertNil(dates.bubble("Alice, body, \(clock)"), clock)
    }
    XCTAssertNil(dates.bubble("Alice, 01:30"))
  }

  func testAmbiguousDatedSentReplyAffectsDirectionWithoutAdmittingItsContent() throws {
    let dates = try timestamps("2026-03-04T20:00:00Z")
    for visible in [true, false] {
      for timestamp in ["03/04/26 19:59", "03/04/2026, 7:59 PM"] {
        for body in ["", "yes, secret reply, "] {
          let items: [Item] = [
            .separator("Today"), Item(description: "Alice, did you get this?, 19:58"),
            Item(description: "Your iMessage, \(body)\(timestamp)", visible: visible)
          ]
          let result = try page(items, dates: dates)
          XCTAssertEqual(result.messages.map(\.author), [.participant("alice"), .me])
          XCTAssertEqual(result.messages.map(\.text), ["did you get this?", ""])
          XCTAssertEqual(result.messages.first?.sentAt, try instant("2026-03-04T19:58:00Z"))
          XCTAssertNil(result.messages.last?.sentAt)
          XCTAssertFalse(result.containsOnlyIncomingMessages)
          for includeUndated in [true, false] {
            var settings = ConversationPreferences()
            settings.includeUndatedVisible = includeUndated
            var history = ConversationHistory()
            let context = history.read(.init(transcript: "", page: result), identity: "fixture",
                                       now: dates.now, settings: settings)
            XCTAssertEqual(context.text, "[Speaker 1] did you get this?")
            XCTAssertTrue(history.familiarPhrases.isEmpty)
            XCTAssertTrue(history.latestIsOutgoing)
            let followup = try page(items + [Item(description: "Alice, are you there?, 20:00")], dates: dates)
            _ = history.read(.init(transcript: "", page: followup), identity: "fixture",
                             now: dates.now, settings: settings)
            XCTAssertFalse(history.latestIsOutgoing)
          }
        }
      }
    }
  }

  func testCommaDatedOldMessagesAndAttachmentsStayOutsideTheHistoryWindow() throws {
    let dates = try timestamps()
    let expected = try instant("2026-12-14T19:59:00Z")
    for timestamp in ["Dec 14, 2026, 7:59 PM", "December 14, 2026 at 19:59", "Dec 14, 19:59",
                      "Dec\u{00a0}14, 2026, 7:59 PM", "Dec 14, 2026\u{202f}at, 7:59 PM",
                      "Dec 14,\u{202f}2026, 7:59 PM", "Dec 14, \u{200e}2026 AT,\u{00a0}7:59 PM"] {
      let result = try page([
        .separator("Today"),
        Item(description: "Alice, old question, with commas, \(timestamp)"),
        Item(description: "Alice, \(timestamp)"),
        Item(description: "Your iMessage, \(timestamp)")
      ], dates: dates)
      XCTAssertEqual(result.messages.map(\.author), [.participant("alice"), .me], timestamp)
      XCTAssertEqual(result.messages.map(\.text), ["old question, with commas", ""], timestamp)
      XCTAssertEqual(result.messages.map(\.sentAt), [expected, expected], timestamp)
      for includeUndated in [true, false] {
        var settings = ConversationPreferences()
        settings.historyMinutes = 60
        settings.includeUndatedVisible = includeUndated
        var history = ConversationHistory()
        let context = history.read(.init(transcript: "", page: result), identity: "fixture",
                                   now: dates.now, settings: settings)
        XCTAssertEqual(context.text, "", timestamp)
        XCTAssertTrue(history.familiarPhrases.isEmpty, timestamp)
        XCTAssertFalse(history.latestIsOutgoing, timestamp)
      }
    }
  }

  func testReplyEndingInADateCannotMoveAnAnsweredQuestionOutOfOrder() throws {
    let dates = try timestamps()
    for body in ["Dec 14", "yes, Dec 14", "yes, December 14, 2026", "yes, 14/12/26", "yes, 2026-12-14"] {
      for visible in [true, false] {
        let items: [Item] = [
          .separator("Today"), Item(description: "Alice, did you get this?, 19:58"),
          Item(description: "Your iMessage, \(body), 19:59", visible: visible)
        ]
        let result = try page(items, dates: dates)
        XCTAssertEqual(result.messages.map(\.author), [.participant("alice"), .me], body)
        XCTAssertEqual(result.messages.map(\.sentAt), [try instant("2026-12-28T19:58:00Z"), nil], body)
        XCTAssertEqual(result.messages.last?.text, "", body)
        for includeUndated in [true, false] {
          var settings = ConversationPreferences()
          settings.includeUndatedVisible = includeUndated
          var history = ConversationHistory()
          let context = history.read(.init(transcript: "", page: result), identity: "fixture",
                                     now: dates.now, settings: settings)
          XCTAssertEqual(context.text, "[Speaker 1] did you get this?", body)
          XCTAssertTrue(history.familiarPhrases.isEmpty)
          XCTAssertTrue(history.latestIsOutgoing, body)
          let followup = try page(items + [Item(description: "Alice, and tomorrow?, 20:00")], dates: dates)
          _ = history.read(.init(transcript: "", page: followup), identity: "fixture",
                           now: dates.now, settings: settings)
          XCTAssertFalse(history.latestIsOutgoing)
        }
      }
    }
  }

  func testOffscreenSentBubbleAfterAnEligibleQuestionOnlyAffectsDirectionDuringAFold() throws {
    let dates = try timestamps("2026-11-01T10:15:00Z", zone: "America/Los_Angeles")
    for description in ["Your iMessage, 01:30", "Your iMessage, secret reply, 01:30"] {
      let items: [Item] = [
        .separator("Today"),
        Item(description: "Alice, did you get this?, 00:59"),
        Item(description: description, visible: false)
      ]
      let result = try page(items, dates: dates)
      XCTAssertEqual(result.messages.first?.sentAt, try instant("2026-11-01T07:59:00Z"))
      XCTAssertNil(result.messages.last?.sentAt)
      for includeUndated in [true, false] {
        var settings = ConversationPreferences()
        settings.includeUndatedVisible = includeUndated
        var history = ConversationHistory()
        func read(_ page: ConversationPage) -> String {
          history.read(.init(transcript: "", page: page), identity: "fixture", now: dates.now, settings: settings).text
        }
        let text = read(result)
        XCTAssertTrue(text.contains("did you get this?"))
        XCTAssertFalse(text.contains("secret reply"))
        XCTAssertTrue(history.familiarPhrases.isEmpty)
        XCTAssertTrue(history.latestIsOutgoing)
        let followup = try page(items + [Item(description: "Alice, are you there?, 02:02")], dates: dates)
        XCTAssertTrue(read(followup).contains("are you there?"))
        XCTAssertFalse(history.latestIsOutgoing)
        settings.historyMinutes = 0
        XCTAssertTrue(read(result).contains("did you get this?"))
        XCTAssertFalse(history.latestIsOutgoing)
      }
    }
  }

  func testOnlyCompleteStandardSenderLabelsAreOutgoing() throws {
    let dates = try timestamps()
    for label in ["You", "\u{200e}Your\u{202f}iMessage", "Your iMessage", "You iMessage", "Your text message", "You text message",
                  "Your SMS", "You SMS", "Your RCS", "You RCS"] {
      let text = try XCTUnwrap(dates.bubble("\(label), yes, after lunch, 18:13"))
      XCTAssertEqual(text.author, .me, label)
      XCTAssertEqual(text.text, "yes, after lunch")
      for row in ["\(label), 18:13", "\(label), , 6:13 PM"] {
        let attachment = try XCTUnwrap(dates.bubble(row))
        XCTAssertEqual(attachment.author, .me, row)
        XCTAssertEqual(attachment.text, "")
      }
    }
    for label in ["Your RCS Support", "Your iMessage Support", "You SMS Support", "Your text messages",
                  "Your RCSbot", "You iMessageBackup", "Younger"] {
      let bubble = try XCTUnwrap(dates.bubble("\(label), can you help?, 18:13"))
      XCTAssertEqual(bubble.author, .participant(label.lowercased()), label)
      XCTAssertNil(dates.bubble("\(label), 18:13"), label)
    }
    let result = try page([Item(description: "Your RCS Support, can you help?, 18:13")], dates: dates)
    XCTAssertTrue(result.containsOnlyIncomingMessages)
  }

  func testTruncatedSeparatorDoesNotDateOldPostsTodayOrReadOldRows() throws {
    let dates = try timestamps()
    let oldSeparator = Item.separator("Dec 14, 2026")
    oldSeparator.unreadable = true
    oldSeparator.children[0].unreadable = true
    let oldMessage = Item(description: "Alice, old body, 18:00", children: [
      Item(role: "AXStaticText", description: "Today")
    ])
    oldMessage.unreadable = true
    oldMessage.children[0].unreadable = true
    let result = try page([
      oldSeparator, oldMessage,
      Item(description: "Alice, old question, 18:13", visible: false),
      Item(description: "Your iMessage, 18:14", visible: false)
    ], dates: dates, limit: 2)

    XCTAssertEqual(result.messages.count, 2)
    XCTAssertTrue(result.messages.allSatisfy { $0.sentAt == nil })
    XCTAssertEqual(result.messages.map(\.author), [.participant("alice"), .me])
    XCTAssertTrue(result.reachedReadLimit)
    for item in [oldSeparator, oldSeparator.children[0], oldMessage, oldMessage.children[0]] {
      XCTAssertEqual(item.snapshots, 0)
      XCTAssertTrue(item.attributes.isEmpty)
    }
    var settings = ConversationPreferences()
    settings.includeUndatedVisible = false
    var history = ConversationHistory()
    let context = history.read(.init(transcript: "", page: result), identity: "fixture", now: dates.now, settings: settings)
    XCTAssertEqual(context.text, "")
  }

  func testInPageSeparatorRestoresDatesAfterUnknownTruncatedPrefix() throws {
    let dates = try timestamps()
    let skipped = Item.separator("Dec 14, 2026")
    skipped.unreadable = true
    let result = try page([
      skipped,
      Item(description: "Alice, unknown day, 18:13"),
      .separator("Yesterday"),
      Item(description: "Alice, known day, 18:14")
    ], dates: dates, limit: 3)

    XCTAssertEqual(result.messages.map(\.text), ["unknown day", "known day"])
    XCTAssertNil(result.messages[0].sentAt)
    XCTAssertEqual(result.messages[1].sentAt, try instant("2026-12-27T18:14:00Z"))
    XCTAssertEqual(skipped.snapshots, 0)
    XCTAssertTrue(result.reachedReadLimit)
  }

  func testClockOnlyCaptionCannotRestoreATruncatedDay() throws {
    let dates = try timestamps()
    let skipped = Item.separator("Dec 14, 2026")
    skipped.unreadable = true
    let result = try page([
      skipped, .separator("18:12"), Item(description: "Alice, still old, 18:13")
    ], dates: dates, limit: 2)
    XCTAssertNil(result.messages[0].sentAt)
    XCTAssertEqual(skipped.snapshots, 0)
  }

  func testUntruncatedClockOnlyRowsStillResolveAcrossMidnight() throws {
    let dates = try timestamps("2027-01-02T00:05:00Z")
    let result = try page([
      Item(description: "Alice, before midnight, 23:59"),
      Item(description: "You SMS, after midnight, 00:01")
    ], dates: dates)
    let expected: [Date?] = try [instant("2027-01-01T23:59:00Z"), instant("2027-01-02T00:01:00Z")]
    XCTAssertEqual(result.messages.map(\.sentAt), expected)
    XCTAssertFalse(result.reachedReadLimit)
  }

  func testClockOnlySeparatorsMatchUnseparatedRowsAcrossMidnight() throws {
    let dates = try timestamps("2027-01-02T00:05:00Z")
    let before = Item(description: "Alice, before midnight, 23:59")
    let after = Item(description: "Alice, after midnight, 00:01")
    let control = try page([before, after], dates: dates)
    let result = try page([.separator("23:59"), before, .separator("00:01"), after], dates: dates)
    let expected: [Date?] = try [instant("2027-01-01T23:59:00Z"), instant("2027-01-02T00:01:00Z")]
    XCTAssertEqual(result.messages.map(\.sentAt), expected)
    XCTAssertEqual(result.messages.map(\.sentAt), control.messages.map(\.sentAt))
    XCTAssertEqual(result.messages.map(\.text), ["before midnight", "after midnight"])
    XCTAssertFalse(result.reachedReadLimit)
  }
}
