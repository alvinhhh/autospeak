import XCTest
@testable import AutospeakCore
@testable import AutospeakApp

final class MessageTimestampTests: XCTestCase {
  private func calendar(_ zone: String = "UTC", locale: String = "en_US_POSIX") throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
    calendar.locale = Locale(identifier: locale)
    return calendar
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0,
                    _ second: Int = 0, in calendar: Calendar) throws -> Date {
    try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day,
                                                    hour: hour, minute: minute, second: second)))
  }

  private func label(_ date: Date, in calendar: Calendar) -> String {
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(format: "%04d-%02d-%02d %02d:%02d", parts.year!, parts.month!, parts.day!,
                  parts.hour!, parts.minute!)
  }

  func testNonbreakingSpacesRelativeDaysAndClockBoundaries() throws {
    let calendar = try calendar()
    let now = try date(2027, 1, 1, 0, 5, in: calendar)
    let parser = MessageTimestamps(now: now, calendar: calendar)
    let midnight = try date(2027, 1, 1, in: calendar)
    for value in ["Today 12:00\u{00a0}AM", "\u{200e}Today, at 12:00\u{202f}a.m.", "Today · 00:00",
                  "Today at, 12:00 AM"] {
      XCTAssertEqual(parser.parse(value), midnight, value)
    }
    let yesterday = try date(2026, 12, 31, 23, 59, in: calendar)
    XCTAssertEqual(parser.parse("Yesterday, at 11:59\u{202f}PM"), yesterday)
    XCTAssertEqual(parser.parse("Yesterday 23:59"), yesterday)
    XCTAssertEqual(parser.parse("12:00 PM", on: yesterday), try date(2026, 12, 31, 12, in: calendar))
    for value in ["24:00", "12:60 AM", "00:00 AM", "13:00 PM", "123:45", "Today 10:00", "Fri 10:00",
                  "See you at 00:01", "2027-01-02 00:00", "00:05 trailing"] {
      XCTAssertNil(parser.parse(value), value)
    }
    let partialMinute = MessageTimestamps(now: now.addingTimeInterval(40), calendar: calendar)
    XCTAssertNil(partialMinute.parse("Today 00:06"))
    XCTAssertEqual(partialMinute.parse("00:06"), try date(2026, 12, 31, 0, 6, in: calendar))
  }

  func testClockOnlyRowsInheritDayAndResolveMultipleMidnightsBackwards() throws {
    let calendar = try calendar()
    let now = try date(2027, 1, 2, 0, 5, in: calendar)
    let parser = MessageTimestamps(now: now, calendar: calendar)
    let expected = try [date(2026, 12, 31, 23, 59, in: calendar), date(2027, 1, 1, 0, 1, in: calendar),
                        date(2027, 1, 1, 23, 59, in: calendar), date(2027, 1, 2, 0, 1, in: calendar)]
    var upper = now
    for (clock, expectedDate) in zip(["23:59", "00:01", "23:59", "00:01"], expected).reversed() {
      let parsed = try XCTUnwrap(parser.parse(clock, before: upper))
      XCTAssertEqual(parsed, expectedDate)
      upper = parsed
    }
    let separator = try XCTUnwrap(parser.parse("Yesterday 23:59"))
    XCTAssertEqual(parser.parse("00:01", on: separator), expected[1])
    XCTAssertNil(parser.parse("23:59", on: now))
    XCTAssertNil(parser.parse("Today 00:04", before: try date(2027, 1, 2, 0, 3, in: calendar)))
    XCTAssertEqual(parser.parse("00:01", before: now.addingTimeInterval(86_400)), expected[3])
  }

  func testNamedDatesUseTheInjectedYearAndRejectInvalidOrAmbiguousDates() throws {
    for locale in ["en_US_POSIX", "en_GB"] {
      let calendar = try calendar(locale: locale)
      let parser = MessageTimestamps(now: try date(2027, 1, 1, 1, in: calendar), calendar: calendar)
      let expected = try date(2026, 12, 14, 23, 30, in: calendar)
      for value in ["Dec 14, 2026, 11:30 PM", "December 14 2026 at 23:30", "Dec 14, 23:30",
                    "12/14/2026 23:30", "14/12/2026 23:30", "12/14/26 23:30", "2026-12-14 23:30"] {
        XCTAssertEqual(parser.parse(value), expected, "\(locale): \(value)")
      }
      XCTAssertEqual(parser.parse("03/03/2026 12:00"), try date(2026, 3, 3, 12, in: calendar))
      for value in ["03/04/2026 12:00", "03/04/26 12:00", "2026-02-30 12:00", "Feb 29, 2025 12:00",
                    "Apr 31, 2026 12:00", "31/04/2026 12:00", "2026-13-01 12:00", "Dec 32 12:00"] {
        XCTAssertNil(parser.parse(value), "\(locale): \(value)")
      }
    }
    let calendar = try calendar(locale: "de_DE")
    let parser = MessageTimestamps(now: try date(2026, 3, 25, 12, in: calendar), calendar: calendar)
    XCTAssertEqual(parser.parse("März 24, 2026 11:30"), try date(2026, 3, 24, 11, 30, in: calendar))
    XCTAssertEqual(parser.parse("Dienstag 11:30"), try date(2026, 3, 24, 11, 30, in: calendar))
    let later = MessageTimestamps(now: try date(2035, 12, 28, 12, in: calendar), calendar: calendar)
    XCTAssertEqual(later.parse("Dec 14 11:30"), try date(2035, 12, 14, 11, 30, in: calendar))
  }

  func testShortNumericYearsUseInjectedNowAndRequireUnambiguousOrder() throws {
    let calendar = try calendar()
    let parser = MessageTimestamps(now: try date(2026, 12, 28, 13, in: calendar), calendar: calendar)
    let expected = try date(2026, 12, 28, 12, 30, in: calendar)
    for value in ["12/28/26 12:30 PM", "28/12/26, 12:30"] {
      XCTAssertEqual(parser.parse(value), expected, value)
      XCTAssertNil(parser.parse(value, before: expected.addingTimeInterval(-1)), value)
    }
    for value in ["12/28/27 12:30", "12/29/26 12:30", "12/28/26 13:01", "02/29/26 12:30",
                  "01/02/26 12:30", "12/28/6 12:30", "12/28/026 12:30"] {
      XCTAssertNil(parser.parse(value), value)
    }
    let later = MessageTimestamps(now: try date(2126, 12, 28, 13, in: calendar), calendar: calendar)
    XCTAssertEqual(later.parse("12/28/26 12:30"), try date(2126, 12, 28, 12, 30, in: calendar))
  }

  func testISODayIsGregorianInTheConversationTimeZone() throws {
    let utc = try calendar()
    var buddhist = Calendar(identifier: .buddhist)
    buddhist.locale = Locale(identifier: "th_TH")
    buddhist.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
    let parser = MessageTimestamps(now: try date(2027, 1, 1, 0, 15, in: utc), calendar: buddhist)
    XCTAssertEqual(parser.parse("2026-12-31 16:00"), try date(2027, 1, 1, 0, in: utc))
    XCTAssertNil(parser.parse("2026-12-31 16:16"))
    XCTAssertNil(parser.parse("2026-02-29 12:00"))
  }

  func testMessageSeparatorCanEstablishDayWithoutAUniqueInstant() throws {
    let utc = try calendar()
    let local = try calendar("America/Los_Angeles")
    let parser = MessageTimestamps(now: try date(2026, 11, 1, 10, 15, in: utc), calendar: local)
    let yesterday = parser.messageDay(after: "Yesterday 23:50", inheriting: .unspecified)
    let today = parser.messageDay(after: "Today 01:30", inheriting: yesterday)
    let bubble = try XCTUnwrap(parser.bubble("Alice, hello, 02:05 AM"))
    XCTAssertNil(parser.parse("01:30", inheriting: today))
    XCTAssertEqual(parser.messages(from: [(bubble, today, true)]).first?.sentAt,
                   try date(2026, 11, 1, 10, 5, in: utc))
    let spring = MessageTimestamps(now: try date(2026, 3, 8, 12, in: utc), calendar: local)
    let gap = spring.messageDay(after: "Today 02:30", inheriting: .unspecified)
    XCTAssertNil(spring.parse("23:50", inheriting: gap))
    XCTAssertEqual(spring.parse("03:05", inheriting: gap), try date(2026, 3, 8, 10, 5, in: utc))
  }

  func testMessageSeparatorsBlockStaleDaysAndIgnoreUnrelatedLabels() throws {
    let calendar = try calendar()
    let parser = MessageTimestamps(now: try date(2026, 12, 28, 12, in: calendar), calendar: calendar)
    let yesterday = parser.messageDay(after: "Yesterday 23:50", inheriting: .unspecified)
    for caption in ["Unread Messages", "Delivered at 10:20", "Read 2", ""] {
      let day = parser.messageDay(after: caption, inheriting: yesterday)
      XCTAssertEqual(parser.parse("11:30", inheriting: day), try date(2026, 12, 27, 11, 30, in: calendar), caption)
    }
    let today = parser.messageDay(after: "Today 12:01", inheriting: yesterday)
    XCTAssertNil(parser.parse("12:01", inheriting: today))
    XCTAssertEqual(parser.parse("11:59", inheriting: today), try date(2026, 12, 28, 11, 59, in: calendar))
    for caption in ["2026-02-30 10:00", "03/04/26 12:00", "Apr 31, 2026 at 10:00", "2026-12-29 10:00",
                    "Tomorrow 09:00", "12/28/27", "31/04/2026"] {
      let day = parser.messageDay(after: caption, inheriting: yesterday)
      XCTAssertNil(parser.parse("11:30", inheriting: day), caption)
      let recovered = parser.messageDay(after: "12/28/26 11:00", inheriting: day)
      XCTAssertEqual(parser.parse("11:30", inheriting: recovered), try date(2026, 12, 28, 11, 30, in: calendar), caption)
    }
  }

  func testRelativeDaysFollowTheConversationCalendarTimeZone() throws {
    let utc = try calendar()
    let local = try calendar("America/Los_Angeles")
    let now = try date(2027, 1, 1, 0, 15, in: utc)
    let parser = MessageTimestamps(now: now, calendar: local)
    XCTAssertEqual(parser.parse("Today 16:00"), try date(2027, 1, 1, 0, in: utc))
    XCTAssertEqual(parser.parse("Yesterday 16:00"), try date(2026, 12, 31, 0, in: utc))
    XCTAssertEqual(parser.parse("2026-12-31 16:00"), try date(2027, 1, 1, 0, in: utc))
  }

  func testDSTGapsStayUndatedAndFoldsNeedAnUnambiguousUpperBound() throws {
    let utc = try calendar()
    let local = try calendar("America/Los_Angeles")
    let spring = MessageTimestamps(now: try date(2026, 3, 8, 12, in: utc), calendar: local)
    XCTAssertNil(spring.parse("Today 02:30"))
    XCTAssertNil(spring.parse("02:30"))
    XCTAssertEqual(spring.parse("Yesterday 02:30"), try date(2026, 3, 7, 10, 30, in: utc))
    let fall = MessageTimestamps(now: try date(2026, 11, 1, 10, 15, in: utc), calendar: local)
    XCTAssertNil(fall.parse("Today 01:30"))
    XCTAssertNil(fall.parse("01:30"))
    let between = try date(2026, 11, 1, 9, 15, in: utc)
    let first = try date(2026, 11, 1, 8, 30, in: utc)
    XCTAssertEqual(fall.parse("Today 01:30", before: between), first)
    XCTAssertEqual(fall.parse("01:30", before: between), first)
    XCTAssertNil(fall.parse("Today 01:30", before: try date(2026, 11, 1, 8, 15, in: utc)))
  }

  func testParsedDatesRespectTheActualSelectedRollingWindow() throws {
    let calendar = try calendar()
    let now = try date(2027, 1, 10, 12, 30, in: calendar)
    let parser = MessageTimestamps(now: now, calendar: calendar)
    for minutes in [1, 5, 27, 60, 1_440, 10_080] {
      var settings = ConversationPreferences()
      settings.historyMinutes = minutes
      settings.includeUndatedVisible = false
      settings.matchMyStyle = false
      let cutoff = now.addingTimeInterval(-settings.window)
      let rows = try [("old", cutoff.addingTimeInterval(-60)), ("boundary", cutoff), ("current", now)].map {
        ChatMessage($0.0, author: .other, sentAt: try XCTUnwrap(parser.parse(label($0.1, in: calendar))), visible: false)
      }
      var history = ConversationHistory()
      let result = history.read(.init(transcript: "", page: .init(messages: rows)), identity: "fixture",
                                now: now, settings: settings)
      XCTAssertEqual(result.text, "[Other] boundary\n[Other] current", "\(minutes) minutes")
      let expired = history.read(.init(transcript: "", page: .init(messages: rows)), identity: "fixture",
                                 now: now.addingTimeInterval(1), settings: settings)
      XCTAssertEqual(expired.text, "[Other] current", "\(minutes) minutes")
    }
  }

  func testSelectedDayWindowUsesElapsedTimeAcrossDST() throws {
    let utc = try calendar()
    let local = try calendar("America/Los_Angeles")
    var settings = ConversationPreferences()
    settings.historyMinutes = 1_440
    settings.includeUndatedVisible = false
    settings.matchMyStyle = false
    let fixtures = try [(date(2026, 3, 9, 7, 30, in: utc), "[Other] previous day", 23 * 3_600 + 15 * 60),
                        (date(2026, 11, 2, 8, 30, in: utc), "", 25 * 3_600 + 15 * 60)]
    for (now, expected, age) in fixtures {
      let parser = MessageTimestamps(now: now, calendar: local)
      let sentAt = try XCTUnwrap(parser.parse("Yesterday 00:15"))
      XCTAssertEqual(now.timeIntervalSince(sentAt), TimeInterval(age))
      var history = ConversationHistory()
      let row = ChatMessage("previous day", author: .other, sentAt: sentAt, visible: false)
      let result = history.read(.init(transcript: "", page: .init(messages: [row])), identity: "fixture",
                                now: now, settings: settings)
      XCTAssertEqual(result.text, expected)
    }
  }

  func testDiscordSnowflakesKeepMillisecondsAndRequireCanonicalIDs() throws {
    let milliseconds: UInt64 = 1_800_000_000_123
    let snowflake = (milliseconds - 1_420_070_400_000) << 22
    let channel = "123456789012345678"
    for lowBits in [UInt64(0), 4_194_303] {
      let id = String(snowflake | lowBits)
      let parsed = try XCTUnwrap(MessageTimestamps.discordID("chat-messages-\(channel)-\(id)", inChannel: channel))
      XCTAssertEqual(parsed.id, id)
      XCTAssertEqual(parsed.sentAt.timeIntervalSince1970, Double(milliseconds) / 1_000, accuracy: 0.000_001)
    }
    let id = String(snowflake)
    for raw in ["chat-messages-\(channel)-0\(id)", "chat-messages-\(channel)-18446744073709551616",
                "chat-messages-\(channel)-١٢٣٤٥٦٧٨٩٠١٢٣٤٥٦", "chat-messages-\(channel)-\(id)-edited",
                "chat-messages-123-\(id)", "message-content-\(id)"] {
      XCTAssertNil(MessageTimestamps.discordID(raw, inChannel: channel), raw)
    }
    XCTAssertNil(MessageTimestamps.discordID("chat-messages--\(id)", inChannel: ""))
    XCTAssertNil(MessageTimestamps.discordID("chat-messages-123-456-\(id)", inChannel: "123-456"))
  }

  func testShortClocksAgreeWithDatedLabelsForEveryMinute() throws {
    let calendar = try calendar()
    let start = try date(2026, 12, 28, in: calendar)
    let parser = MessageTimestamps(now: start.addingTimeInterval(86_399), calendar: calendar)
    for i in 0..<1440 {
      let hour = i / 60
      let minute = String(format: "%02d", i % 60)
      let suffix = hour < 12 ? "aM" : "Pm"
      let twelve = hour % 12 == 0 ? 12 : hour % 12
      let reference = try XCTUnwrap(parser.clockLabel("Today \(hour):\(minute)"))
      for label in ["\(hour):\(minute)", "\(twelve):\(minute)\(suffix)", "\(twelve):\(minute) \(suffix)"] {
        let parts = try XCTUnwrap(parser.clockLabel(label), label)
        XCTAssertNil(parts.day, label)
        XCTAssertEqual(parts.hour, reference.hour, label)
        XCTAssertEqual(parts.minute, reference.minute, label)
      }
    }
  }

  func testBubbleSeparatorsPreserveSenderAndUnmodifiedUnicodeBody() throws {
    let parser = MessageTimestamps(now: Date(timeIntervalSince1970: 1_800_000_000))
    for (name, author) in [("Lee,Sam", "lee,sam"), ("Éloïse", "éloïse"), ("李", "李")] {
      for text in ["👨‍👩‍👧, a,b", "yes, e\u{301}!", "🇬🇧, 🇨🇦, 🇫🇷", ", start, then,,"] {
        let bubble = try XCTUnwrap(parser.bubble("\(name), \(text), 1:02 PM"))
        XCTAssertEqual(bubble.author, .participant(author))
        XCTAssertEqual(Array(bubble.text.utf8), Array(text.utf8))
        XCTAssertEqual(bubble.clock.hour, 13)
      }
    }
    XCTAssertNil(parser.bubble("You,body,09:01"))
    XCTAssertNil(parser.bubble("Name, 09:01"))
  }

  func testBubblePreservesBodyCommasAndNormalizesClockWhitespace() throws {
    let calendar = try calendar()
    let parser = MessageTimestamps(now: try date(2026, 12, 28, 13, in: calendar), calendar: calendar)
    let bubble = try XCTUnwrap(parser.bubble("Your iMessage, yes, after lunch, 12:30\u{202f}PM"))
    XCTAssertEqual(bubble.text, "yes, after lunch")
    XCTAssertEqual(bubble.author, .me)
    XCTAssertEqual(bubble.clock.hour, 12)
    XCTAssertEqual(bubble.clock.minute, 30)
    XCTAssertEqual(parser.messages(from: [(bubble, .unspecified, true)]).first?.sentAt,
                   try date(2026, 12, 28, 12, 30, in: calendar))
  }

  func testBubbleConsumesTheWholeDatedSuffixAndPreservesBodyCommas() throws {
    let calendar = try calendar()
    let now = try date(2026, 12, 28, 20, in: calendar)
    let parser = MessageTimestamps(now: now, calendar: calendar)
    let expected = try date(2026, 12, 14, 19, 59, in: calendar)
    let body = "👨‍👩‍👧, yes, e\u{301}, after lunch"
    for timestamp in ["Dec 14, 2026, 7:59 PM", "December 14, 2026 at 19:59",
                      "Dec\u{00a0}14, 2026, 7:59 PM", "Dec 14, 2026\u{202f}at, 7:59 PM",
                      "Dec 14,\u{202f}2026, 7:59 PM", "Dec 14, \u{200e}2026 AT,\u{00a0}7:59 PM",
                      "Dec 14, 19:59", "Dec 14, 2026 at, 7:59\u{202f}PM", "14/12/26, 19:59"] {
      let bubble = try XCTUnwrap(parser.bubble("Alice, \(body), \(timestamp)"), timestamp)
      XCTAssertEqual(Array(bubble.text.utf8), Array(body.utf8), timestamp)
      XCTAssertEqual(bubble.author, .participant("alice"), timestamp)
      for day in [MessageTimestamps.Day.unspecified, .known(now), .invalid] {
        XCTAssertEqual(parser.messages(from: [(bubble, day, true)]).first?.sentAt, expected, timestamp)
      }
      XCTAssertNil(parser.bubble("Alice, \(timestamp)"), timestamp)
      let attachment = try XCTUnwrap(parser.bubble("Your iMessage, \(timestamp)"), timestamp)
      XCTAssertEqual(attachment.author, .me, timestamp)
      XCTAssertEqual(attachment.text, "", timestamp)
      XCTAssertEqual(parser.messages(from: [(attachment, .unspecified, true)]).first?.sentAt, expected, timestamp)
    }
  }

  func testAmbiguousDatedOutgoingBubblesRetainOnlyDirection() throws {
    let calendar = try calendar()
    let now = try date(2026, 3, 4, 20, in: calendar)
    let parser = MessageTimestamps(now: now, calendar: calendar)
    for timestamp in ["03/04/26 19:59", "03/04/2026, 7:59 PM", "01/02/26, at 19:59"] {
      XCTAssertNil(parser.clockLabel(timestamp), timestamp)
      XCTAssertNil(parser.parse(timestamp), timestamp)
      for sender in ["You", "Your iMessage", "You iMessage", "Your text message", "You text message",
                     "Your SMS", "You SMS", "Your RCS", "You RCS"] {
        for body in ["", "yes, secret reply, "] {
          let bubble = try XCTUnwrap(parser.bubble("\(sender), \(body)\(timestamp)"), timestamp)
          XCTAssertEqual(bubble.author, .me, sender)
          XCTAssertEqual(bubble.text, "", timestamp)
          for day in [MessageTimestamps.Day.unspecified, .known(now), .invalid] {
            let message = try XCTUnwrap(parser.messages(from: [(bubble, day, true)]).first)
            XCTAssertNil(message.sentAt, timestamp)
            XCTAssertEqual(message.text, "", timestamp)
          }
        }
      }
      for sender in ["Alice", "Your iMessage Support", "Younger", "Your RCSbot"] {
        XCTAssertNil(parser.bubble("\(sender), body, \(timestamp)"), sender)
        XCTAssertNil(parser.bubble("\(sender), \(timestamp)"), sender)
      }
    }
  }

  func testMonthLookupTracksTheCalendarAndAlwaysAllowsEnglish() throws {
    for (locale, month, number) in [("it_IT", "Giugno", 6), ("fr_FR", "février", 2), ("de_DE", "März", 3)] {
      let calendar = try calendar(locale: locale)
      let parser = MessageTimestamps(now: try date(2026, 12, 28, 20, in: calendar), calendar: calendar)
      for (name, expected) in [(month, number), (month.uppercased(), number), ("January", 1)] {
        let bubble = try XCTUnwrap(parser.bubble("Alice, dinner, \(name) 14, 2026, 7:59 PM"))
        XCTAssertEqual(bubble.text, "dinner", name)
        XCTAssertEqual(parser.messages(from: [(bubble, .unspecified, true)]).first?.sentAt,
                       try date(2026, expected, 14, 19, 59, in: calendar), name)
      }
    }
  }

  func testBareClockNeverConsumesADayOfTheWeekOrRelativeDayFromTheReply() throws {
    let calendar = try calendar()
    let now = try date(2026, 12, 28, 20, in: calendar)
    let parser = MessageTimestamps(now: now, calendar: calendar)
    let long = String(repeating: "👨‍👩‍👧e\u{301}", count: 3_000)
    for body in ["Tomorrow", "yes, Friday", "Today", "no, yesterday", "meet at gate 14", "2026", long] {
      for sender in ["Alice", "Your iMessage"] {
        let bubble = try XCTUnwrap(parser.bubble("\(sender), \(body), 19:59"))
        XCTAssertEqual(Array(bubble.text.utf8), Array(body.utf8))
        XCTAssertNil(bubble.clock.day)
        XCTAssertEqual(bubble.author, sender == "Alice" ? .participant("alice") : .me)
      }
    }
  }

  func testInvalidDatedSuffixesCannotFallBackToTheirFinalClock() throws {
    let calendar = try calendar()
    let parser = MessageTimestamps(now: try date(2026, 12, 28, 20, in: calendar), calendar: calendar)
    for timestamp in ["2026-02-30, 19:59", "Feb 29, 2025, 7:59 PM", "Apr 31, 2026 at 19:59",
                      "31/04/26, 19:59", "Tomorrow 19:59"] {
      for sender in ["Alice", "Your iMessage"] {
        XCTAssertNil(parser.bubble("\(sender), body, \(timestamp)"), timestamp)
        XCTAssertNil(parser.bubble("\(sender), \(timestamp)"), timestamp)
      }
    }
  }
}
