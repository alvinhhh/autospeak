import XCTest
import AutospeakCore
@testable import AutospeakApp

final class ConversationReaderTests: XCTestCase {
  func testSenderMatchingUsesExactProfileOrNicknameAndRejectsAmbiguousAlignment() {
    var settings = ConversationPreferences()
    settings.discordDisplayNames = ["Sky"]
    XCTAssertEqual(ConversationReader.discordAuthor("Example", profile: "Example", settings: settings), .me)
    XCTAssertEqual(ConversationReader.discordAuthor("Sky", profile: nil, settings: settings), .me)
    XCTAssertEqual(ConversationReader.discordAuthor("sky", profile: "Example", settings: settings), .participant("sky"))
    XCTAssertEqual(ConversationReader.discordAuthor("", profile: "", settings: settings), .unknown)
    settings.matchMyStyle = false
    XCTAssertEqual(ConversationReader.discordAuthor("Sky", profile: "Sky", settings: settings), .participant("Sky"))
    let list = CGRect(x: 0, y: 0, width: 400, height: 500)
    func sender(_ x: CGFloat) -> ChatMessage.Author {
      ConversationReader.directAuthor(article: CGRect(x: x, y: 0, width: 120, height: 30), list: list)
    }
    XCTAssertEqual(sender(20), .other)
    XCTAssertEqual(sender(260), .me)
    XCTAssertEqual(sender(141), .unknown)
    XCTAssertEqual(ConversationReader.directAuthor(article: list, list: list), .unknown)
  }

  func testFastVerificationRequiresEveryMessageInOrderIncludingRepeats() {
    let rows = [ChatMessage("can we meet?"), ChatMessage("yes"), ChatMessage("yes"), ChatMessage("📚 tomorrow")]
    XCTAssertTrue(ConversationReader.coversMessages("A 8:41 can we meet?B yes A yes B 📚tomorrow", messages: rows))
    for other in ["", "can we meet? yes 📚tomorrow", "can we meet? yes yes 📚today",
                  "can we meet? yes 📚tomorrow yes", "can we Meet? yes yes 📚tomorrow"] {
      XCTAssertFalse(ConversationReader.coversMessages(other, messages: rows))
    }
    XCTAssertFalse(ConversationReader.coversMessages("metadata", messages: []))
    XCTAssertFalse(ConversationReader.coversMessages("metadata", messages: [ChatMessage("  ")]))
  }

  func testChannelAndSnowflakeMustAgree() throws {
    let milliseconds: UInt64 = 1_800_000_000_000
    let id = String(((milliseconds - 1_420_070_400_000) << 22) + 15)
    let value = "chat-messages-555-" + id
    let parsed = try XCTUnwrap(MessageTimestamps.discordID(value, inChannel: "555"))
    XCTAssertEqual(parsed.id, id)
    XCTAssertEqual(parsed.sentAt.timeIntervalSince1970, 1_800_000_000, accuracy: 0.001)
    XCTAssertNil(MessageTimestamps.discordID(value, inChannel: "55"))
    XCTAssertNil(MessageTimestamps.discordID(value, inChannel: "556"))
    XCTAssertNil(MessageTimestamps.discordID("message-content-" + id, inChannel: "555"))
    XCTAssertNil(MessageTimestamps.discordID(value + "-edited", inChannel: "555"))
  }

  func testMessageDescriptionLeavesCommasInBodyAndFindsSender() throws {
    let outgoing = try XCTUnwrap(MessageTimestamps.bubble("Your iMessage, yeah, let's go, 18:13"))
    XCTAssertEqual(outgoing.author, .me)
    XCTAssertEqual(outgoing.text, "yeah, let's go")
    XCTAssertEqual(outgoing.clock, "18:13")
    let incoming = try XCTUnwrap(MessageTimestamps.bubble("Friend, are you around?, 3:10 PM"))
    XCTAssertEqual(incoming.author, .participant("friend"))
    XCTAssertEqual(incoming.text, "are you around?")
    XCTAssertNil(MessageTimestamps.bubble("Typing…"))
    XCTAssertNil(MessageTimestamps.bubble("Delivered, today"))
    XCTAssertNil(MessageTimestamps.bubble("Name, message, more text"))
  }

  func testTimeDividersTwelveAndTwentyFourHourClocksAndMidnight() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
    let now = try XCTUnwrap(calendar.date(from: .init(year: 2026, month: 12, day: 15, hour: 1)))
    let dates = MessageTimestamps(now: now, calendar: calendar)
    XCTAssertEqual(dates.parse("\u{200e}Today 00:55"), now.addingTimeInterval(-300))
    XCTAssertEqual(dates.parse("12:55\u{202f}AM"), now.addingTimeInterval(-300))
    XCTAssertEqual(dates.parse("11:30 PM"), now.addingTimeInterval(-5400))
    XCTAssertEqual(dates.parse("yesterday at 23:30"), now.addingTimeInterval(-5400))
    XCTAssertEqual(dates.parse("Dec 14, 2026, 11:30 PM"), now.addingTimeInterval(-5400))
    XCTAssertEqual(dates.parse("Mon 11:30 pm"), now.addingTimeInterval(-5400))
    XCTAssertEqual(dates.parse("Dec 14, 11:30 pm"), now.addingTimeInterval(-5400))
    XCTAssertNil(dates.parse("99:99"))
    XCTAssertNil(dates.parse("See you at 10:20"))
    XCTAssertNil(dates.parse("13:30 pm"))
  }

  func testOCRColumnCannotExpandIntoSidebarsOrComposer() throws {
    let content = CGRect(x: 0, y: 110, width: 1720, height: 900)
    let composer = CGRect(x: 430, y: 973, width: 1162, height: 15)
    let pane = CGRect(x: 378, y: 233, width: 1332, height: 717)
    XCTAssertEqual(ScreenCaptureService.conversationBounds(content: content, composer: composer, pane: pane), pane)
    let fallback = try XCTUnwrap(ScreenCaptureService.conversationBounds(content: content, composer: composer, pane: nil))
    XCTAssertEqual(fallback.minX, composer.minX)
    XCTAssertEqual(fallback.width, composer.width)
    XCTAssertLessThan(fallback.maxY, composer.minY)
    XCTAssertGreaterThanOrEqual(fallback.minY, content.minY)
    XCTAssertNil(ScreenCaptureService.conversationBounds(content: content, composer: composer,
                                                        pane: CGRect(x: 0, y: 120, width: 250, height: 800)))
  }

  func testDraftCaptureKeepsOnlyASmallBackgroundSample() throws {
    let bitmap = try XCTUnwrap(CGContext(data: nil, width: 1000, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try XCTUnwrap(bitmap.makeImage())
    let box = CGRect(x: 200, y: 470, width: 740, height: 30)
    let full = try XCTUnwrap(ScreenCaptureService.detachedPatch(from: image, crop: box, empty: true))
    XCTAssertEqual(full.width, 740)
    XCTAssertEqual(full.height, 30)
    let swatch = try XCTUnwrap(ScreenCaptureService.detachedPatch(from: image, crop: box, empty: false))
    XCTAssertEqual(swatch.width, 6)
    XCTAssertEqual(swatch.height, 6)
  }

  func testOnlyCompleteUnselectedDraftAtTheCaretCanBeExtended() {
    func draft(_ value: String, _ position: Int, length: Int = 0, web: Bool = true) -> String? {
      AccessibilityTracker.draftText(value, selection: CFRange(location: position, length: length), web: web)
    }
    XCTAssertEqual(draft("can we \n", 7), "can we ")
    XCTAssertEqual(draft("👋\n", 2), "👋")
    XCTAssertEqual(draft("yes", 3, web: false), "yes")
    XCTAssertNil(draft("hello", 2))
    XCTAssertNil(draft("hello", 5, length: 1))
    XCTAssertNil(draft("hello\n", 6, web: false))
    XCTAssertNil(draft("hello\nworld\n", 11))
    XCTAssertNil(draft("OTP: 123456", 11))
    XCTAssertNil(draft("\u{feff}\n", 1))
    XCTAssertNil(draft(" ", 1))
  }
}
