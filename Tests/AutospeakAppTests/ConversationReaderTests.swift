import XCTest
import ApplicationServices
import ScreenCaptureKit
@testable import AutospeakCore
@testable import AutospeakApp

final class ConversationReaderTests: XCTestCase {
  func testDiscordProfileRecognizesBothAccessibilitySwitchLayouts() {
    for label in ["Mute", "Unmute"] {
      XCTAssertTrue(ConversationReader.isDiscordMuteSwitch(role: "AXSwitch", subrole: "", label: label))
      XCTAssertTrue(ConversationReader.isDiscordMuteSwitch(role: "AXCheckBox", subrole: "AXSwitch", label: label))
      XCTAssertFalse(ConversationReader.isDiscordMuteSwitch(role: "AXCheckBox", subrole: "", label: label))
      XCTAssertFalse(ConversationReader.isDiscordMuteSwitch(role: "AXButton", subrole: "AXSwitch", label: label))
    }
    XCTAssertFalse(ConversationReader.isDiscordMuteSwitch(role: "AXSwitch", subrole: "", label: "Other"))
    XCTAssertEqual(ConversationReader.mediaType(role: "AXButton", description: "GIF", width: 400), .gif)
    XCTAssertEqual(ConversationReader.mediaType(role: "AXButton", description: "Open image", width: 160), .image)
    XCTAssertEqual(ConversationReader.mediaType(role: "AXButton", description: "Play video", width: 160), .video)
    XCTAssertNil(ConversationReader.mediaType(role: "AXImage", description: "reaction", width: 16))
    XCTAssertNil(ConversationReader.mediaType(role: "AXButton", description: "Open thread", width: 120))
  }

  func testSenderMatchingUsesExactProfileOrNicknameAndRejectsAmbiguousAlignment() {
    var settings = ConversationPreferences()
    settings.discordDisplayNames = ["Sky"]
    XCTAssertEqual(ConversationReader.discordAuthor("Example", profile: "Example", settings: settings), .me)
    XCTAssertEqual(ConversationReader.discordAuthor("Sky", profile: nil, settings: settings), .me)
    XCTAssertEqual(ConversationReader.discordAuthor("sky", profile: "Example", settings: settings), .participant("sky"))
    XCTAssertEqual(ConversationReader.discordAuthor("", profile: "", settings: settings), .unknown)
    settings.matchMyStyle = false
    XCTAssertEqual(ConversationReader.discordAuthor("Sky", profile: "Sky", settings: settings), .me)
    XCTAssertEqual(ConversationReader.discordAuthor("Sky", profile: "Example", settings: settings), .me)
    XCTAssertEqual(ConversationReader.discordAuthor("Example", profile: nil, settings: .init()), .unknown)
    let list = CGRect(x: 0, y: 0, width: 400, height: 500)
    func sender(_ x: CGFloat) -> ChatMessage.Author {
      ConversationReader.directAuthor(article: CGRect(x: x, y: 0, width: 120, height: 30), list: list)
    }
    XCTAssertEqual(sender(20), .other)
    XCTAssertEqual(sender(260), .me)
    XCTAssertEqual(sender(141), .unknown)
    XCTAssertEqual(ConversationReader.directAuthor(article: list, list: list), .unknown)
  }

  private typealias DiscordRow = (label: ConversationReader.DiscordLabel, hasText: Bool)

  private func discordSenders(_ rows: [DiscordRow?], inherited: ChatMessage.Author = .unknown,
                              profile: String?, settings: ConversationPreferences) -> [(author: ChatMessage.Author, keep: Bool)] {
    var group = ConversationReader.DiscordGroup(profile: profile, settings: settings)
    group.author = inherited
    return rows.enumerated().map { index, row in
      group.read(row, index: index, sentAt: Date(timeIntervalSince1970: Double(index)))
    }
  }

  func testDiscordSenderCannotCrossAChannelGapDividerOrReorderedTimestamp() {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    for (next, delay) in [(2, 20.0), (1, 481.0), (1, -1.0)] {
      var group = ConversationReader.DiscordGroup(profile: "Example", settings: discordSettings())
      XCTAssertEqual(group.read((.sender("Friend"), true), index: 0, sentAt: start).author, .participant("Friend"))
      let date = start.addingTimeInterval(delay)
      XCTAssertEqual(group.read((.continuation, true), index: next, sentAt: date).author, .unknown)
      XCTAssertEqual(group.read((.continuation, true), index: next + 1, sentAt: date).author, .unknown)
      XCTAssertEqual(group.read((.sender("Example"), false), index: next + 2, sentAt: date).author, .me)
    }
  }

  private func discordSettings() -> ConversationPreferences {
    var settings = ConversationPreferences()
    settings.discordDisplayNames = ["Sky"]
    return settings
  }

  func testDiscordGroupKeepsItsSenderUntilALabelOrAnUnreadableRow() {
    let rows: [DiscordRow?] = [
      (.sender("Friend"), true),
      (.continuation, false),    // an incoming sticker has nothing to answer
      (.sender("Example"), true),
      (.continuation, true),
      (.continuation, false),    // sent without readable text: still a reply
      nil,                       // a row without an article ends the group
      (.continuation, false),
      (.continuation, true),
      (.sender(""), true),       // a label which could not be read
      (.continuation, false),
      (.sender("Sky"), false),   // server nickname, attachment only
    ]
    let result = discordSenders(rows, profile: "Example", settings: discordSettings())
    XCTAssertEqual(result.map(\.author), [.participant("Friend"), .participant("Friend"), .me, .me, .me,
                                          .unknown, .unknown, .unknown, .unknown, .unknown, .me])
    XCTAssertEqual(result.map(\.keep), [true, false, true, true, true, false, false, true, true, false, true])
    // Never retain a textless row for a sender who could not be identified.
    let anonymous = discordSenders(rows, profile: nil, settings: .init())
    XCTAssertTrue(anonymous.allSatisfy { $0.author == .unknown })
    XCTAssertEqual(anonymous.map(\.keep), rows.map { $0?.hasText ?? false })
  }

  func testDiscordFirstRowsContinueOnlyTheVerifiedGroupAboveThePage() {
    let edge: [DiscordRow?] = [(.continuation, false), (.continuation, true), (.sender("Friend"), true), (.continuation, true)]
    func senders(_ inherited: ChatMessage.Author) -> [ChatMessage.Author] {
      discordSenders(edge, inherited: inherited, profile: "Example", settings: discordSettings()).map(\.author)
    }
    XCTAssertEqual(senders(.me), [.me, .me, .participant("Friend"), .participant("Friend")])
    XCTAssertEqual(senders(.participant("Other")).prefix(2), [.participant("Other"), .participant("Other")])
    XCTAssertEqual(senders(.unknown).prefix(2), [.unknown, .unknown])
    let kept = discordSenders(edge, profile: "Example", settings: discordSettings()).map(\.keep)
    XCTAssertEqual(kept, [false, true, true, true])

    let first = Date(timeIntervalSince1970: 1_800_000_000)
    func row(_ seconds: TimeInterval, _ name: String? = nil) -> ConversationReader.DiscordHeader? {
      .init(id: String(Int(seconds)), sentAt: first.addingTimeInterval(seconds),
            label: name.map { .sender($0) } ?? .continuation)
    }
    func leader(_ above: [ConversationReader.DiscordHeader?]) -> String? {
      ConversationReader.discordGroupLeader(above: above, first: first)?.name
    }
    XCTAssertEqual(leader([row(-10, "Sky")]), "Sky")
    let found = ConversationReader.discordGroupLeader(
      above: [row(-10), row(-30), row(-60, "Sky"), row(-90, "Friend")], first: first)
    XCTAssertEqual(found?.offset, 2)
    XCTAssertEqual(found?.id, "-60")
    XCTAssertEqual(found?.name, "Sky")
    XCTAssertNil(leader([]))
    XCTAssertNil(leader([row(-10)]))
    // A divider, another channel's row or an unreadable row is not part of the group.
    XCTAssertNil(leader([nil, row(-20, "Sky")]))
    XCTAssertNil(leader([row(-10), nil, row(-20, "Sky")]))
    XCTAssertNil(leader([row(-10, ""), row(-20, "Sky")]))
    // Discord would have repeated the sender after a long pause.
    XCTAssertEqual(leader([row(-480, "Sky")]), "Sky")
    XCTAssertNil(leader([row(-481, "Sky")]))
    XCTAssertNil(leader([row(1, "Sky")]))
    XCTAssertNil(leader([row(481, "Sky")]))
    XCTAssertNil(leader([row(-10), row(-500, "Sky")]))
    XCTAssertEqual(leader([row(-400), row(-800, "Sky")]), "Sky")
  }

  func testDiscordGroupSearchReadsNoRowBeyondTheLabelOrTheLimit() {
    let first = Date(timeIntervalSince1970: 1_800_000_000)
    let limit = ConversationReader.discordGroupLookback
    func search(labelAt position: Int) -> (name: String?, read: Int) {
      var read = 0
      let above = (0..<100).lazy.map { index -> ConversationReader.DiscordHeader? in
        read += 1
        return .init(id: String(index), sentAt: first.addingTimeInterval(TimeInterval(-index)),
                     label: index == position ? .sender("Sky") : .continuation)
      }
      let name = ConversationReader.discordGroupLeader(above: above, first: first)?.name
      return (name, read)
    }
    XCTAssertEqual(search(labelAt: 3).name, "Sky")
    XCTAssertEqual(search(labelAt: 3).read, 4)
    XCTAssertEqual(search(labelAt: limit - 1).name, "Sky")
    XCTAssertNil(search(labelAt: limit).name)
    XCTAssertEqual(search(labelAt: limit).read, limit)
  }

  func testSentDiscordPostsSuppressAReplyAndNeverBecomeTheTargetOrTheTranscript() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let chat = ["are you coming tonight?", "yes around eight", "", "", "see you there"]
    func history(_ rows: [DiscordRow?], texts: [String]? = nil, inherited: ChatMessage.Author = .unknown,
                 visibleOnly: Bool = false) -> (history: ConversationHistory, text: String) {
      let texts = texts ?? chat
      var settings = discordSettings()
      if visibleOnly { settings.historyMinutes = 0 }
      let senders = discordSenders(rows, inherited: inherited, profile: "Example", settings: settings)
      var messages: [ChatMessage] = []
      for (index, sender) in senders.enumerated() where sender.keep {
        messages.append(ChatMessage(rows[index]?.hasText == true ? texts[index] : "", author: sender.author,
                                    sentAt: now.addingTimeInterval(TimeInterval(index - 60)), id: String(index)))
      }
      var history = ConversationHistory()
      let text = history.read(.init(transcript: "", page: .init(messages: messages)), identity: "discord|synthetic",
                              now: now, settings: settings).text
      return (history, text)
    }
    // A sticker, a file or a pending upload after the answer has no readable text.
    let answered = history([(.sender("Friend"), true), (.sender("Example"), true), (.continuation, false)])
    XCTAssertTrue(answered.history.latestIsOutgoing)
    XCTAssertEqual(answered.text, "[Speaker 1] are you coming tonight?")
    XCTAssertFalse(answered.history.turns.contains { $0.author == .me })
    // The same posts with only an attachment, and no text anywhere in the answer.
    let media = history([(.sender("Friend"), true), (.sender("Sky"), false), (.continuation, false)])
    XCTAssertTrue(media.history.latestIsOutgoing)
    XCTAssertEqual(media.text, "[Speaker 1] are you coming tonight?")
    // A later incoming post is the only new target.
    let followUp = history([(.sender("Friend"), true), (.sender("Example"), true), (.continuation, false), nil,
                            (.sender("Friend"), true)])
    XCTAssertFalse(followUp.history.latestIsOutgoing)
    XCTAssertNotEqual(followUp.history.incomingID, answered.history.incomingID)
    XCTAssertFalse(followUp.text.contains("yes around eight"))
    // The sender's label is scrolled out of view. Only attachments and a continuation remain.
    let edge: [DiscordRow?] = [(.continuation, false), (.continuation, false), (.continuation, true)]
    let own = ["", "", "see you there"]
    for visibleOnly in [false, true] {
      let sent = history(edge, texts: own, inherited: .me, visibleOnly: visibleOnly)
      XCTAssertEqual(sent.history.turns, [])
      XCTAssertTrue(sent.history.latestIsOutgoing)
      XCTAssertEqual(sent.text, "")
      XCTAssertNil(sent.history.incomingID)
      // Without a verified label these rows have no sender and are not an answer or a target.
      let unverified = history(edge, texts: own, visibleOnly: visibleOnly)
      XCTAssertFalse(unverified.history.latestIsOutgoing)
      XCTAssertEqual(unverified.text, "")
      XCTAssertNil(unverified.history.incomingID)
    }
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

  func testOnlyUnambiguousMissingPostsCanUseDirectVerification() {
    let rows = ["first", "[Shared a GIF]", "formatted 🎶", "final"].map { ChatMessage($0) }
    let media = IndexSet(integer: 1)
    // Literal text that looks like an attachment must never validate a real attachment.
    XCTAssertEqual(ConversationReader.markerGaps("first [Shared a GIF] final", messages: rows, media: media),
                   IndexSet([1, 2]))
    XCTAssertEqual(ConversationReader.markerGaps("first formatted 🎶 final", messages: rows, media: media), media)
    XCTAssertTrue(ConversationReader.coversMessages("first [Shared a GIF] formatted 🎶 final", messages: rows))
    XCTAssertNil(ConversationReader.markerGaps("final first", messages: rows, media: media))
    XCTAssertNil(ConversationReader.markerGaps("ok", messages: [.init("ok"), .init("ok")], media: []))
    XCTAssertNil(ConversationReader.markerGaps("first", messages: rows, media: IndexSet(integer: 4)))
    XCTAssertNil(ConversationReader.markerGaps("metadata", messages: rows, media: media))
    XCTAssertNil(ConversationReader.markerGaps("first", messages: [.init("first")] + Array(repeating: .init("x"), count: 9),
                                              media: []))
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

  func testDetailsMaskKeepsOnlyWholeIncomingBodyPixelsBeforeOCR() throws {
    let canvas = try XCTUnwrap(CGContext(data: nil, width: 24, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    canvas.fill(CGRect(x: 0, y: 0, width: 24, height: 20))
    canvas.setFillColor(red: 0, green: 1, blue: 0, alpha: 1)
    canvas.fill(CGRect(x: 4, y: 14, width: 8, height: 4))
    let image = try XCTUnwrap(canvas.makeImage())
    var regions = MessageRegions()
    regions.record(row: CGRect(x: 0, y: 0, width: 24, height: 6),
                   body: CGRect(x: 3.1, y: 1.1, width: 9.8, height: 7), author: .other)
    let outgoing = CGRect(x: 0, y: 6, width: 24, height: 5)
    regions.record(row: outgoing, body: outgoing, author: .me)
    let uncertain = CGRect(x: 0, y: 13, width: 20, height: 6)
    regions.record(row: uncertain, body: uncertain, author: .unknown)
    // A stale frame crossing an unidentified row is never eligible.
    regions.record(row: uncertain, body: uncertain, author: .other)
    XCTAssertEqual(regions.allowed.count, 1)
    let masked = try XCTUnwrap(ScreenCaptureService.incomingImage(image, topLeftRects: regions.allowed))
    let data = try XCTUnwrap(masked.dataProvider?.data)
    let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
    for y in 0..<20 {
      for x in 0..<24 {
        let start = y * masked.bytesPerRow + x * 4
        let expected: UInt8 = (4..<12).contains(x) && (2..<6).contains(y) ? 255 : 0
        XCTAssertEqual([bytes[start], bytes[start + 1], bytes[start + 2], bytes[start + 3]], [0, expected, 0, 255])
      }
    }
    XCTAssertNil(ScreenCaptureService.incomingImage(image, topLeftRects: [.zero, .null, .infinite]))
  }

  func testDetailsImageNeedsTheSameListSendersAndBodyLocationsAfterCapture() {
    let item = AXUIElementCreateApplication(getpid())
    func read(_ author: ChatMessage.Author, y: CGFloat = 2, limited: Bool = false) -> ConversationRead {
      let frame = CGRect(x: 20, y: y, width: 15, height: 6)
      var regions = MessageRegions()
      regions.record(row: frame, body: frame, author: author)
      return .init(page: .init(messages: [.init("same text", author: author)], reachedReadLimit: limited),
                   pane: CGRect(x: 0, y: 0, width: 200, height: 200), watch: .init(element: item), regions: regions)
    }
    let original = read(.other)
    XCTAssertTrue(original.matchesImageSource(read(.other)))
    XCTAssertFalse(original.matchesImageSource(read(.me)))
    XCTAssertFalse(original.matchesImageSource(read(.other, y: 3)))
    XCTAssertFalse(original.matchesImageSource(read(.other, limited: true)))
    XCTAssertFalse(original.matchesImageSource(.init(page: nil, pane: nil)))
  }

  func testComposerCropFollowsOnlyTheHostWindowAcrossMovesAndScaleChanges() throws {
    for origin in [CGPoint(x: 0, y: 38), CGPoint(x: 220, y: 93), CGPoint(x: -1792, y: -400)] {
      let window = CGRect(origin: origin, size: CGSize(width: 1710, height: 973))
      let field = CGRect(x: origin.x + 447, y: origin.y + 908, width: 785, height: 56)
      for scale in [1, 2] {
        let crop = try XCTUnwrap(CoordinateConverter.windowRelativePixelRect(
          forAXRect: field, insideWindowAX: window,
          imageWidthPixels: 1710 * scale, imageHeightPixels: 973 * scale)).integral
        let full = try XCTUnwrap(ScreenCaptureService.captureConfiguration(
          crop: crop, window: window, scale: CGFloat(scale), composerOnly: false, empty: true))
        XCTAssertFalse(full.cropped)
        XCTAssertEqual(full.config.width, 1710 * scale)
        XCTAssertEqual(full.config.height, 973 * scale)
        let empty = try XCTUnwrap(ScreenCaptureService.captureConfiguration(
          crop: crop, window: window, scale: CGFloat(scale), composerOnly: true, empty: true))
        let draft = try XCTUnwrap(ScreenCaptureService.captureConfiguration(
          crop: crop, window: window, scale: CGFloat(scale), composerOnly: true, empty: false))
        guard #available(macOS 14.2, *) else {
          XCTAssertFalse(empty.cropped)
          XCTAssertFalse(draft.cropped)
          continue
        }
        for config in [full.config, empty.config, draft.config] {
          XCTAssertFalse(config.includeChildWindows)
          XCTAssertFalse(config.showsCursor)
          XCTAssertTrue(config.ignoreShadowsSingleWindow)
        }
        XCTAssertTrue(empty.cropped)
        XCTAssertEqual(empty.config.sourceRect.offsetBy(dx: origin.x, dy: origin.y), field)
        XCTAssertEqual(empty.config.width, 785 * scale)
        XCTAssertEqual(empty.config.height, 56 * scale)
        let swatch = draft.config.sourceRect.offsetBy(dx: origin.x, dy: origin.y)
        XCTAssertTrue(draft.cropped)
        XCTAssertTrue(field.contains(swatch))
        XCTAssertEqual(swatch.maxX, field.maxX)
        XCTAssertEqual(swatch.midY, field.midY)
        XCTAssertEqual(draft.config.width, 16)
        XCTAssertEqual(draft.config.height, 16)
        XCTAssertEqual(swatch.width, 16 / CGFloat(scale))
      }
    }
  }

  func testComposerCropRejectsInvalidOrOutOfWindowGeometry() {
    let window = CGRect(x: 100, y: 38, width: 900, height: 710)
    let crop = CGRect(x: 100, y: 1300, width: 1500, height: 112)
    for scale: CGFloat in [.nan, .infinity, 0, -1, 1, 9] {
      XCTAssertNil(ScreenCaptureService.captureConfiguration(crop: crop, window: window, scale: scale,
                                                            composerOnly: true, empty: true))
    }
    for invalid in [crop.offsetBy(dx: -110, dy: 0), crop.offsetBy(dx: 0, dy: 10),
                    crop.offsetBy(dx: 0.5, dy: 0), .zero, .null, .infinite] {
      XCTAssertNil(ScreenCaptureService.captureConfiguration(crop: invalid, window: window, scale: 2,
                                                            composerOnly: true, empty: false))
    }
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
