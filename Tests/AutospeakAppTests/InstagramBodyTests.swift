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

    func framed(_ frame: CGRect) -> Part {
      var part = self
      part.frame = frame
      return part
    }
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

  func testIncomingUncaptionedImageReplacesAnAnsweredQuestionWithoutPixels() throws {
    let question = Part.article([.text("What time works?")])
      .framed(CGRect(x: 120, y: 230, width: 220, height: 26))
    let sent = Part.article([.text("At noon.")])
      .framed(CGRect(x: 480, y: 270, width: 200, height: 26))
    let frame = CGRect(x: 120, y: 310, width: 240, height: 180)
    let image = Part.article([Part("AXImage").framed(frame.insetBy(dx: 8, dy: 8))]).framed(frame)
    var history = ConversationHistory()
    let before = try readDirect([question, sent])
    _ = history.read(.init(transcript: "", page: before.page), identity: "direct",
                     now: before.now, settings: .init())
    XCTAssertTrue(history.latestIsOutgoing)

    let read = try readDirect([question, sent, image])
    XCTAssertEqual(read.page.messages.count, 3)
    let latest = try XCTUnwrap(read.page.messages.last)
    XCTAssertEqual(latest.author, .other)
    XCTAssertEqual(latest.media, .image)
    XCTAssertNil(latest.id)
    XCTAssertEqual(read.regions.allowed.count, 1)
    XCTAssertTrue(read.regions.allowed.allSatisfy { $0.attachmentID == nil })
    XCTAssertFalse(read.regions.allowed.contains { $0.frame.intersects(frame) })
    _ = history.read(.init(transcript: "", page: read.page), identity: "direct",
                     now: read.now, settings: .init())
    XCTAssertFalse(history.latestIsOutgoing)
    XCTAssertEqual(history.turns.last?.media, .image)
    XCTAssertEqual(history.turns.last?.text, "[Shared an image]")
  }

  func testUncaptionedSentImageKeepsTheEarlierQuestionAnswered() throws {
    let question = Part.article([.text("What time works?")])
      .framed(CGRect(x: 120, y: 230, width: 220, height: 26))
    let frame = CGRect(x: 440, y: 270, width: 240, height: 180)
    let image = Part.article([Part("AXImage").framed(frame.insetBy(dx: 8, dy: 8))]).framed(frame)
    let read = try readDirect([question, image])
    XCTAssertEqual(read.page.messages.count, 2)
    XCTAssertEqual(read.page.messages.last?.author, .me)
    XCTAssertNil(read.page.messages.last?.id)
    XCTAssertEqual(read.regions.allowed.count, 1)
    XCTAssertFalse(read.regions.allowed.contains { $0.frame.intersects(frame) })
    var history = ConversationHistory()
    _ = history.read(.init(transcript: "", page: read.page), identity: "direct",
                     now: read.now, settings: .init())
    XCTAssertTrue(history.latestIsOutgoing)
  }

  func testSentImageInsideWideArticleCannotReopenAnEarlierQuestion() throws {
    let question = Part.article([.text("What time works?")])
      .framed(CGRect(x: 120, y: 230, width: 220, height: 26))
    let image = Part("AXImage").framed(CGRect(x: 480, y: 318, width: 132, height: 164))
    let wide = Part.article([image]).framed(CGRect(x: 120, y: 310, width: 500, height: 180))
    let read = try readDirect([question, wide])
    var history = ConversationHistory()
    _ = history.read(.init(transcript: "", page: read.page), identity: "direct",
                     now: read.now, settings: .init())
    XCTAssertTrue(history.latestIsOutgoing)
    XCTAssertEqual(history.turns.map(\.text), ["What time works?"])
    XCTAssertEqual(history.voice.sampleCount, 0)
    XCTAssertEqual(read.regions.allowed.count, 1)
  }

  func testWideSentArticleCannotOfferItsCaptionOrPixelsAsIncoming() throws {
    let question = Part.article([.text("What time works?")])
      .framed(CGRect(x: 120, y: 230, width: 220, height: 26))
    let frame = CGRect(x: 120, y: 310, width: 500, height: 220)
    let picture = CGRect(x: 480, y: 318, width: 132, height: 164)
    let caption = Part.text("At noon.").framed(CGRect(x: 480, y: 490, width: 132, height: 24))
    let image = Part.image("").framed(picture)
    for wide in [
      Part.article([image, caption]),
      Part.article([Part(children: [image, caption])], title: "At noon."),
      Part.article([Part.image("Meeting place").framed(picture)]),
      Part.article([image], title: "Meeting place"),
      Part.article([caption]),
      Part.article([Part.text("<unreadable>").framed(CGRect(x: 350, y: 318, width: 262, height: 24))],
                   title: "<unreadable>")
    ] {
      let read = try readDirect([question, wide.framed(frame)])
      XCTAssertEqual(read.page.messages.last?.author, .me)
      XCTAssertEqual(read.regions.allowed.count, 1)
      XCTAssertFalse(read.regions.allowed.contains { $0.frame.intersects(frame) })
      var history = ConversationHistory()
      let result = history.read(.init(transcript: "", page: read.page), identity: "direct",
                                now: read.now, settings: .init())
      XCTAssertTrue(history.latestIsOutgoing)
      XCTAssertEqual(result.text, "[Other] What time works?")
      XCTAssertEqual(history.voice.sampleCount, 0)
    }
  }

  func testWideArticleKeepsTheWholeLineWhenItsLinkEndsOnTheRight() throws {
    let frame = CGRect(x: 120, y: 310, width: 500, height: 48)
    let message = Part.text("The menu is").framed(CGRect(x: 128, y: 318, width: 352, height: 24))
    let link = Part.text("here").framed(CGRect(x: 480, y: 318, width: 132, height: 24))
    let article = Part.article([message, Part("AXLink", children: [link])]).framed(frame)
    let read = try readDirect([article])
    XCTAssertEqual(read.page.messages.last?.author, .other)
    XCTAssertEqual(read.page.messages.last?.text, "The menu is here")
    XCTAssertEqual(read.regions.allowed.count, 1)
  }

  func testWideArticleWithPhotoAndTextOnOppositeSidesExposesNeither() throws {
    let frame = CGRect(x: 120, y: 310, width: 500, height: 220)
    let photo = Part.image("<unreadable>").framed(CGRect(x: 480, y: 318, width: 132, height: 164))
    let caption = Part.text("<unreadable>").framed(CGRect(x: 128, y: 490, width: 132, height: 24))
    let article = Part.article([photo, caption], title: "<unreadable>").framed(frame)
    let read = try readDirect([article])
    XCTAssertTrue(read.page.messages.isEmpty)
    XCTAssertTrue(read.regions.allowed.isEmpty)
  }

  func testWideIncomingArticleKeepsAnAlignedPhotoAndCaption() throws {
    let frame = CGRect(x: 120, y: 310, width: 500, height: 220)
    let image = Part.image("").framed(CGRect(x: 128, y: 318, width: 132, height: 164))
    let caption = Part.text("At noon?").framed(CGRect(x: 128, y: 490, width: 132, height: 24))
    let read = try readDirect([Part.article([image, caption]).framed(frame)])
    XCTAssertEqual(read.page.messages.last?.author, .other)
    XCTAssertEqual(read.page.messages.last?.text, "At noon?")
    XCTAssertEqual(read.regions.allowed.count, 1)
  }

  func testUncaptionedAvatarsPreviewsAndUnverifiedImagesDoNotBecomeTargets() throws {
    let question = Part.article([.text("What time works?")])
      .framed(CGRect(x: 120, y: 230, width: 220, height: 26))
    let sent = Part.article([.text("At noon.")])
      .framed(CGRect(x: 480, y: 270, width: 200, height: 26))
    let frame = CGRect(x: 120, y: 310, width: 240, height: 180)
    let largeImage = Part("AXImage").framed(frame.insetBy(dx: 8, dy: 8))
    let avatarFrame = CGRect(x: 120, y: 310, width: 32, height: 32)
    let outsideList = CGRect(x: 80, y: 310, width: 240, height: 180)
    let belowList = CGRect(x: 120, y: 720, width: 240, height: 180)
    let centered = CGRect(x: 280, y: 310, width: 240, height: 180)
    let wide = CGRect(x: 120, y: 310, width: 500, height: 180)
    for (name, article) in [
      ("tiny", Part.article([Part("AXImage").framed(avatarFrame)]).framed(avatarFrame)),
      ("avatar", Part.article([Part("AXImage").framed(avatarFrame)]).framed(frame)),
      ("image on sent side", Part.article([
        Part("AXImage").framed(CGRect(x: 480, y: 318, width: 132, height: 164))
      ]).framed(wide)),
      ("centered image", Part.article([
        Part("AXImage").framed(CGRect(x: 330, y: 318, width: 140, height: 164))
      ]).framed(wide)),
      ("quote", Part.article([Part("AXBlockQuote", children: [largeImage]).framed(frame)]).framed(frame)),
      ("link preview", Part.article([Part("AXLink", children: [largeImage]).framed(frame)]).framed(frame)),
      ("image outside article", Part.article([
        Part("AXImage").framed(frame.offsetBy(dx: 0, dy: 200))
      ]).framed(frame)),
      ("article outside list", Part.article([
        Part("AXImage").framed(outsideList.insetBy(dx: 8, dy: 8))
      ]).framed(outsideList)),
      ("article below list", Part.article([
        Part("AXImage").framed(belowList.insetBy(dx: 8, dy: 8))
      ]).framed(belowList)),
      ("ambiguous sender", Part.article([
        Part("AXImage").framed(centered.insetBy(dx: 8, dy: 8))
      ]).framed(centered))
    ] {
      let read = try readDirect([question, sent, article])
      XCTAssertFalse(read.page.messages.contains { $0.media != nil }, name)
      XCTAssertEqual(read.regions.allowed.count, 1, name)
      var history = ConversationHistory()
      _ = history.read(.init(transcript: "", page: read.page), identity: "direct",
                       now: read.now, settings: .init())
      XCTAssertTrue(history.latestIsOutgoing, name)
      XCTAssertNil(history.turns.last?.media, name)
    }
  }

  private func readDirect(_ articles: [Part]) throws
    -> (page: ConversationPage, regions: MessageRegions, now: Date) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 12)))
    let dates = MessageTimestamps(now: now, calendar: calendar)
    let date = Part.text("Today 11:59").framed(CGRect(x: 360, y: 205, width: 80, height: 14))
    let rows = articles.map { article in
      Part(subrole: "AXApplicationGroup", children: [article])
        .framed(CGRect(x: 100, y: article.frame.minY, width: 600, height: article.frame.height))
    }
    let list = Part(children: [date] + rows).framed(CGRect(x: 100, y: 200, width: 600, height: 500))
    let read = try XCTUnwrap(ConversationReader.instagram(in: list, dates: dates, limit: 512, collectRegions: true))
    return (read.page, read.regions, now)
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
