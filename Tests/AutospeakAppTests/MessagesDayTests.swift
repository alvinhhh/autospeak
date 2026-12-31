import XCTest
@testable import AutospeakApp

final class MessagesDayTests: XCTestCase {
  private typealias ClockRow = (clock: String, day: MessageTimestamps.Day)

  private func calendar(_ zone: String) throws -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try XCTUnwrap(TimeZone(identifier: zone))
    calendar.locale = Locale(identifier: "en_US_POSIX")
    return calendar
  }

  private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0,
                    in calendar: Calendar) throws -> Date {
    try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: month, day: day,
                                                    hour: hour, minute: minute)))
  }

  /// Resolve the same chronological rows independently, retaining the last valid upper bound.
  @discardableResult
  private func page(_ input: [ClockRow], using dates: MessageTimestamps, now: Date,
                    file: StaticString = #filePath, line: UInt = #line) throws -> [Date?] {
    let rows: [MessageTimestamps.Row] = try input.enumerated().map { index, row in
      (bubble: try XCTUnwrap(dates.bubble("Alice, message \(index), \(row.clock)"), file: file, line: line),
       day: row.day, visible: true)
    }
    var upper = now
    var expected = [Date?](repeating: nil, count: input.count)
    for index in input.indices.reversed() {
      let row = input[index]
      let parsed = dates.parse(row.clock, inheriting: row.day, before: upper)
      expected[index] = parsed
      if let parsed { upper = parsed }
    }
    let actual = dates.messages(from: rows).map(\.sentAt)
    XCTAssertEqual(actual, expected, file: file, line: line)
    return actual
  }

  func testOrdinaryDaysInNonWholeHourZonesIncludeFirstAndLastMinutes() throws {
    for zone in ["Asia/Kathmandu", "Australia/Adelaide"] {
      let calendar = try calendar(zone)
      let first = try date(2026, 1, 30, in: calendar)
      let middle = try date(2026, 1, 31, in: calendar)
      let last = try date(2026, 2, 1, in: calendar)
      let now = try date(2026, 2, 1, 12, 5, in: calendar)
      let dates = MessageTimestamps(now: now, calendar: calendar)
      let actual = try page([
        ("12:00 AM", .known(first)), ("12:34 PM", .known(first)), ("11:59 PM", .known(first)),
        ("00:00", .known(middle)), ("08:17", .known(middle)), ("23:59", .known(middle)),
        ("12:00\u{202f}AM", .known(last)), ("11:59 AM", .known(last)), ("12:01 PM", .known(last))
      ], using: dates, now: now)
      XCTAssertEqual(actual, try [
        first, date(2026, 1, 30, 12, 34, in: calendar), date(2026, 1, 30, 23, 59, in: calendar),
        middle, date(2026, 1, 31, 8, 17, in: calendar), date(2026, 1, 31, 23, 59, in: calendar),
        last, date(2026, 2, 1, 11, 59, in: calendar), date(2026, 2, 1, 12, 1, in: calendar)
      ], zone)
    }
  }

  func testClockOnlyRowsMoveBackAcrossMultipleMidnights() throws {
    let calendar = try calendar("Asia/Kathmandu")
    let now = try date(2027, 1, 2, 0, 5, in: calendar)
    let dates = MessageTimestamps(now: now, calendar: calendar)
    let actual = try page([
      ("23:59", .unspecified), ("00:01", .unspecified),
      ("11:59 PM", .unspecified), ("2027-01-02 00:01", .unspecified)
    ], using: dates, now: now)
    XCTAssertEqual(actual, try [
      date(2026, 12, 31, 23, 59, in: calendar), date(2027, 1, 1, 0, 1, in: calendar),
      date(2027, 1, 1, 23, 59, in: calendar), date(2027, 1, 2, 0, 1, in: calendar)
    ])
  }

  func testClockOnlySeparatorsLeaveReverseMidnightRolloverUnconstrained() throws {
    for zone in ["UTC", "Asia/Kathmandu"] {
      let calendar = try calendar(zone)
      let now = try date(2027, 1, 2, 0, 5, in: calendar)
      let dates = MessageTimestamps(now: now, calendar: calendar)
      var day = MessageTimestamps.Day.unspecified
      let input: [ClockRow] = ["23:59", "00:01", "11:59 PM", "12:01 AM"].map { clock in
        day = dates.messageDay(after: clock, inheriting: day)
        return (clock, day)
      }
      let actual = try page(input, using: dates, now: now)
      XCTAssertEqual(actual, try [
        date(2026, 12, 31, 23, 59, in: calendar), date(2027, 1, 1, 0, 1, in: calendar),
        date(2027, 1, 1, 23, 59, in: calendar), date(2027, 1, 2, 0, 1, in: calendar)
      ], zone)
    }
  }

  func testClockOnlySeparatorsPreserveKnownAndUncertainDays() throws {
    let calendar = try calendar("UTC")
    let now = try date(2027, 1, 2, 0, 5, in: calendar)
    let dates = MessageTimestamps(now: now, calendar: calendar)
    let yesterday = dates.messageDay(after: "Yesterday", inheriting: .unspecified)
    for caption in ["23:59", "00:01", "11:59 PM"] {
      let known = dates.messageDay(after: caption, inheriting: yesterday)
      XCTAssertEqual(dates.parse("23:59", inheriting: known), try date(2027, 1, 1, 23, 59, in: calendar), caption)
      for uncertain in [MessageTimestamps.Day.invalid,
                        dates.messageDay(after: "03/04/26", inheriting: .unspecified)] {
        let day = dates.messageDay(after: caption, inheriting: uncertain)
        XCTAssertNil(dates.parse("00:01", inheriting: day), caption)
      }
    }
  }

  func testLosAngelesFoldRechecksTheSameClockAfterUpperBoundChanges() throws {
    let calendar = try calendar("America/Los_Angeles")
    let utc = try self.calendar("UTC")
    let now = try date(2026, 11, 1, 9, 15, in: utc)
    let dates = MessageTimestamps(now: now, calendar: calendar)
    let day = MessageTimestamps.Day.known(now)
    // The final 01:10 is ambiguous; 01:30 then constrains the earlier 01:10 to the first occurrence.
    let input: [ClockRow] = [("00:55", day), ("01:10", day), ("01:30", day), ("01:10", day)]
    let actual = try page(input, using: dates, now: now)
    XCTAssertEqual(actual, try [
      date(2026, 11, 1, 7, 55, in: utc), date(2026, 11, 1, 8, 10, in: utc),
      date(2026, 11, 1, 8, 30, in: utc), nil
    ])

    let later = try date(2026, 11, 1, 10, 15, in: utc)
    let afterFold = MessageTimestamps(now: later, calendar: calendar)
    let laterActual = try page(input + [("02:05", day)], using: afterFold, now: later)
    XCTAssertEqual(laterActual, try [
      date(2026, 11, 1, 7, 55, in: utc), nil, nil, nil, date(2026, 11, 1, 10, 5, in: utc)
    ])
  }

  func testLosAngelesGapLeavesTheBoundForEarlierRowsIntact() throws {
    let calendar = try calendar("America/Los_Angeles")
    let utc = try self.calendar("UTC")
    let now = try date(2026, 3, 9, 0, 5, in: calendar)
    let dates = MessageTimestamps(now: now, calendar: calendar)
    let before = try date(2026, 3, 7, in: calendar)
    let transition = try date(2026, 3, 8, in: calendar)
    let actual = try page([
      ("23:59", .known(before)), ("00:00", .known(transition)),
      ("01:59", .known(transition)), ("02:30", .known(transition)),
      ("03:00", .known(transition)), ("23:59", .known(transition)), ("00:00", .known(now))
    ], using: dates, now: now)
    XCTAssertEqual(actual, try [
      date(2026, 3, 8, 7, 59, in: utc), date(2026, 3, 8, 8, in: utc),
      date(2026, 3, 8, 9, 59, in: utc), nil, date(2026, 3, 8, 10, in: utc),
      date(2026, 3, 9, 6, 59, in: utc), date(2026, 3, 9, 7, in: utc)
    ])
  }

  func testLordHoweHalfHourTransitionsMatchStrictParsingAndAdjacentDays() throws {
    let calendar = try calendar("Australia/Lord_Howe")
    for (month, day) in [(4, 5), (10, 4)] {
      let previous = try date(2026, month, day - 1, in: calendar)
      let transition = try date(2026, month, day, in: calendar)
      let next = try date(2026, month, day + 1, in: calendar)
      let now = try date(2026, month, day + 1, 0, 5, in: calendar)
      let dates = MessageTimestamps(now: now, calendar: calendar)
      let actual = try page([
        ("00:00", .known(previous)), ("23:59", .known(previous)),
        ("00:00", .known(transition)), ("01:45", .known(transition)),
        ("02:15", .known(transition)), ("03:00", .known(transition)),
        ("23:59", .known(transition)), ("00:00", .known(next))
      ], using: dates, now: now)
      // Foundation's strict transition resolution is the oracle for the fold/gap clocks.
      XCTAssertEqual(actual.first!, previous)
      XCTAssertEqual(actual[2], transition)
      XCTAssertEqual(actual[5], try date(2026, month, day, 3, in: calendar))
      XCTAssertEqual(actual.last!, next)
    }
  }

  func testApiaClockOnlyRowsSkipTheMissingCivilDay() throws {
    let calendar = try calendar("Pacific/Apia")
    let before = try date(2011, 12, 29, in: calendar)
    let after = try date(2011, 12, 31, in: calendar)
    let now = try date(2011, 12, 31, 0, 5, in: calendar)
    let dates = MessageTimestamps(now: now, calendar: calendar)
    let actual = try page([
      ("00:00", .known(before)), ("23:59", .unspecified),
      ("00:00", .known(after)), ("00:01", .unspecified)
    ], using: dates, now: now)
    XCTAssertEqual(actual, try [
      before, date(2011, 12, 29, 23, 59, in: calendar), after, date(2011, 12, 31, 0, 1, in: calendar)
    ])
  }
}
