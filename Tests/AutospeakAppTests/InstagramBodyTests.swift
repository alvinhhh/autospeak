import XCTest
@testable import AutospeakCore
@testable import AutospeakApp

final class InstagramBodyTests: XCTestCase {
  private struct Part: ConversationElement {
    var element: Part { self }
    let role: String
    let subrole: String
    var identifier: String { "" }
    var frame = CGRect(x: 20, y: 40, width: 160, height: 80)
    let children: [Part]
    var extra = ""
    let attributes: [String: String]

    init(_ role: String = "AXGroup", subrole: String = "", attributes: [String: String] = [:],
         children: [Part] = []) {
      self.role = role
      self.subrole = subrole
      self.attributes = attributes
      self.children = children
    }

    init(_ element: Part, reading attribute: String?) {
      self = element
      if let attribute { extra = string(attribute) }
    }

    func string(_ key: String) -> String {
      if attributes[key] == "<unreadable>" { XCTFail("Unexpected read of \(key)") }
      return attributes[key] ?? ""
    }

    static func article(_ children: [Part], title: String = "") -> Part {
      Part("AXArticle", subrole: "AXDocumentArticle", attributes: ["AXTitle": title], children: children)
    }

    static func text(_ value: String) -> Part { Part("AXStaticText", attributes: ["AXValue": value]) }
    static func image(_ name: String) -> Part { Part("AXImage", attributes: ["AXDescription": name]) }
  }

  func testReplyKeepsOnlyBodyWithOrWithoutFlattenedTitle() {
    let quote = Part(subrole: "AXBlockQuote", attributes: ["AXValue": "<unreadable>"],
                     children: [.text("my outgoing words")])
    for title in ["", "my outgoing words what did you mean?"] {
      let article = Part.article([quote, .text("what did you mean?")], title: title)
      let body = ConversationReader.instagramBody(article)
      XCTAssertEqual(body.text, "what did you mean?")
      XCTAssertNil(body.frame)
    }
  }

  func testMixedMediaSkipsNestedPreviewsAndExcludesTheirEntireRow() {
    let hidden: [Part] = [.text("<unreadable>"), .image("<unreadable>")]
    for preview in [
      Part("AXBlockQuote", children: hidden), .article(hidden),
      Part(subrole: "AXApplicationGroup", children: hidden), Part("AXHeading", children: hidden),
      Part("AXButton", children: hidden), Part("AXImage", attributes: ["AXDescription": "<unreadable>"], children: hidden)
    ] {
      let article = Part.article([.text("look"), Part("AXLink", children: [
        Part(children: [preview, .image("photo")])
      ])], title: "<unreadable>")
      let body = ConversationReader.instagramBody(article)
      XCTAssertEqual(body.text, "look photo")
      XCTAssertNil(body.frame)
      var regions = MessageRegions()
      regions.record(row: article.frame, body: body.frame, author: .other)
      XCTAssertTrue(regions.allowed.isEmpty)
    }
  }

  func testPreviewAloneAndTruncatedScansCannotSupplyTitleOrPixels() {
    let quote = Part("AXBlockQuote", children: [.text("sent")])
    let deep = (0..<5).reduce(quote) { node, _ in Part(children: [node]) }
    let wide = Array(repeating: Part.text("word"), count: 32)
    for children in [[quote], [.text("partial"), deep], wide + [quote],
                     Array(repeating: Part(children: wide), count: 3)] {
      let body = ConversationReader.instagramBody(Part.article(children, title: "<unreadable>"))
      XCTAssertEqual(body.text, "")
      XCTAssertNil(body.frame)
    }
  }

  func testSimpleTitlesTextLinksAndMediaKeepTheirBodyBounds() {
    for (article, expected) in [
      (Part.article([], title: "hello"), "hello"),
      (Part.article([.text("<unreadable>")], title: "title"), "title"),
      (Part.article([Part(children: [.text("see"), Part("AXLink", children: [.text("here")])])]), "see here"),
      (Part.article([.image("photo")]), "photo"),
      (Part.article([.image("photo"), .text("caption")]), "photo caption")
    ] {
      let body = ConversationReader.instagramBody(article)
      XCTAssertEqual(body.text, expected)
      XCTAssertEqual(body.frame, article.frame)
      var regions = MessageRegions()
      regions.record(row: article.frame, body: body.frame, author: .me)
      XCTAssertTrue(regions.allowed.isEmpty)
    }
    let empty = ConversationReader.instagramBody(Part.article([.image("")]))
    XCTAssertEqual(empty.text, "")
    XCTAssertNil(empty.frame)
  }

  func testReusedDirectRowsWithIdenticalTextStillRecheckTheSender() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12)))
    let dates = MessageTimestamps(now: now, calendar: calendar)
    var date = Part.text("Today 11:59")
    date.frame = CGRect(x: 360, y: 200, width: 80, height: 14)
    var history = ConversationHistory()
    var firstFingerprint: String?
    for isMine in [false, true, false] {
      let rows = (0..<12).map { index in
        let y = 215 + 26 * index
        var article = Part.article([.text("ok")])
        article.frame = CGRect(x: isMine && index == 11 ? 580 : 120, y: y, width: 100, height: 24)
        var row = Part(subrole: "AXApplicationGroup", children: [article])
        row.frame = CGRect(x: 100, y: y, width: 600, height: 24)
        return row
      }
      var list = Part(children: [date] + rows)
      list.frame = CGRect(x: 100, y: 200, width: 600, height: 400)
      let read = try XCTUnwrap(ConversationReader.instagram(in: list, dates: dates, limit: 512, collectRegions: true))
      XCTAssertNil(read.page.verifyUnchanged)
      XCTAssertEqual(read.page.messages.count, 12)
      XCTAssertTrue(read.page.messages.allSatisfy { $0.text == "ok" && $0.sentAt == now.addingTimeInterval(-60) })
      XCTAssertEqual(read.page.messages.last?.author, isMine ? .me : .other)
      XCTAssertEqual(read.regions.allowed.count, isMine ? 11 : 12)
      _ = history.read(.init(transcript: "", page: read.page), identity: "direct", now: now, settings: .init())
      XCTAssertEqual(history.latestIsOutgoing, isMine)
      if let firstFingerprint {
        XCTAssertEqual(history.textFingerprint == firstFingerprint, !isMine)
      } else {
        firstFingerprint = history.textFingerprint
      }
    }
  }
}
