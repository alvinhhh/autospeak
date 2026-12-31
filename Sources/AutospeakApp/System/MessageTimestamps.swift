import Foundation
import AutospeakCore

/// Parsers only receive timestamp labels or the accessibility description of a message row.
struct MessageTimestamps {
  let now: Date
  let calendar: Calendar
  private let monthIndex: MonthIndex
  private static let timePattern = #"(?i)(?<![0-9])([0-9]{1,2}):([0-9]{2})(?:\s*([ap])\.?m\.?)?$"#
  private static let time = try! NSRegularExpression(pattern: timePattern)
  private static let namedDay = try! NSRegularExpression(
    pattern: #"^([\p{L}]+\.?) ([0-9]{1,2})(?:,? ([0-9]{4}))?$"#)
  private static let months = ["january", "february", "march", "april", "may", "june",
                               "july", "august", "september", "october", "november", "december"]
  private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

  // Most reads use the same calendar. Refresh the lookup for a different
  // locale or calendar instead of rebuilding it on every conversation check.
  private static let defaultCalendar = Calendar.current
  private static let defaultMonths = indexMonths(in: defaultCalendar)

  init(now: Date, calendar: Calendar = .current) {
    self.now = now
    self.calendar = calendar
    monthIndex = calendar == Self.defaultCalendar ? Self.defaultMonths : Self.indexMonths(in: calendar)
  }

  private struct MonthIndex {
    let numbers: [String: Set<Int>]
    let initials: Set<UInt8>
  }

  private static func indexMonths(in calendar: Calendar) -> MonthIndex {
    var numbers: [String: Set<Int>] = [:]
    for names in [calendar.monthSymbols, calendar.shortMonthSymbols, Self.months, Self.months.map({ String($0.prefix(3)) })] {
      for (index, name) in names.enumerated() {
        numbers[Self.symbol(name), default: []].insert(index + 1)
      }
    }
    let initials = numbers.keys.flatMap { [$0.utf8.first, $0.uppercased().utf8.first].compactMap { $0 } }
    return MonthIndex(numbers: numbers, initials: Set(initials))
  }

  static func discordID(_ raw: String, inChannel channel: String) -> (id: String, sentAt: Date)? {
    guard !channel.isEmpty, channel.count <= 20,
          channel.utf8.allSatisfy({ (48...57).contains($0) }), UInt64(channel) != nil else { return nil }
    let prefix = "chat-messages-" + channel + "-"
    guard raw.hasPrefix(prefix) else { return nil }
    let digits = raw.dropFirst(prefix.count)
    guard (16...20).contains(digits.count), digits.first != "0",
          digits.utf8.allSatisfy({ (48...57).contains($0) }), let snowflake = UInt64(digits) else { return nil }
    let milliseconds = (snowflake >> 22) + 1_420_070_400_000
    return (String(digits), Date(timeIntervalSince1970: Double(milliseconds) / 1_000))
  }

  enum Day {
    case unspecified, known(Date), invalid, ambiguous

    static func explicit(_ date: Date?) -> Day {
      date.map(Day.known) ?? .invalid
    }
  }

  private static func dayPrefix(_ value: String, before clock: String.Index) -> String {
    let separators = CharacterSet(charactersIn: ", ·")
    var prefix = String(value[..<clock]).trimmingCharacters(in: separators)
    if prefix.hasSuffix(" at") { prefix.removeLast(3) }
    return prefix.trimmingCharacters(in: separators)
  }

  struct Clock {
    let hour: Int
    let minute: Int
    let day: Date?
  }

  // Most bubbles contain just H:mm or HH:mm, optionally followed by AM/PM.
  // Leave dates, localized spacing and punctuated suffixes to the full parser.
  private static func shortClock(_ value: String) -> Clock? {
    var raw = value
    return raw.withUTF8 { bytes in
      guard (4...8).contains(bytes.count) else { return nil }
      let colon = bytes[1] == UInt8(ascii: ":") ? 1 : 2
      let end = colon + 3
      guard end <= bytes.count, bytes[colon] == UInt8(ascii: ":") else { return nil }
      func digit(_ i: Int) -> Int? {
        let n = Int(bytes[i]) - Int(UInt8(ascii: "0"))
        return (0...9).contains(n) ? n : nil
      }
      guard let h = digit(0), let unit = digit(colon - 1),
            let tens = digit(colon + 1), tens <= 5, let minutes = digit(colon + 2) else { return nil }
      var hour = colon == 1 ? h : h * 10 + unit
      guard hour < 24 else { return nil }
      if end < bytes.count {
        let start = bytes[end] == UInt8(ascii: " ") ? end + 1 : end
        guard start + 2 == bytes.count, (1...12).contains(hour),
              bytes[start + 1] == UInt8(ascii: "M") || bytes[start + 1] == UInt8(ascii: "m") else { return nil }
        switch bytes[start] {
        case UInt8(ascii: "A"), UInt8(ascii: "a"): hour %= 12
        case UInt8(ascii: "P"), UInt8(ascii: "p"): hour = hour % 12 + 12
        default: return nil
        }
      }
      return Clock(hour: hour, minute: tens * 10 + minutes, day: nil)
    }
  }

  /// Validate the label independently of the date. A valid clock may have
  /// two possible times or none on the day the clocks change.
  func clockLabel(_ raw: String) -> Clock? {
    guard let label = timestampLabel(raw) else { return nil }
    switch label.day {
    case .unspecified, .known: return label.clock
    case .invalid, .ambiguous: return nil
    }
  }

  private func timestampLabel(_ raw: String) -> (clock: Clock, day: Day)? {
    if let clock = Self.shortClock(raw) { return (clock, .unspecified) }
    let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(raw).lowercased()
    guard value.count <= 80,
          let match = Self.time.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count)),
          let range = Range(match.range, in: value) else { return nil }
    func number(_ i: Int) -> Int? {
      Range(match.range(at: i), in: value).flatMap { Int(value[$0]) }
    }
    guard var hour = number(1), let minute = number(2), minute < 60, hour < 24 else { return nil }
    if let marker = Range(match.range(at: 3), in: value) {
      guard (1...12).contains(hour) else { return nil }
      hour = hour % 12 + (value[marker] == "p" ? 12 : 0)
    }
    let prefix = Self.dayPrefix(value, before: range.lowerBound)
    if prefix.isEmpty { return (Clock(hour: hour, minute: minute, day: nil), .unspecified) }
    let day = parseDay(prefix)
    switch day {
    case .unspecified: return nil
    case .known(let date): return (Clock(hour: hour, minute: minute, day: date), day)
    case .invalid, .ambiguous: return (Clock(hour: hour, minute: minute, day: nil), day)
    }
  }

  /// A separator can establish the day even when its clock falls in a DST fold
  /// or lies ahead of now. Clock-only and unrelated captions retain the previous day.
  func messageDay(after caption: String, inheriting previous: Day) -> Day {
    let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(caption).lowercased()
    guard !value.isEmpty, value.count <= 80 else { return previous }
    var label = value
    if let match = Self.time.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count)),
       let range = Range(match.range, in: value) {
      label = Self.dayPrefix(value, before: range.lowerBound)
      if label.isEmpty { return previous }
    }
    let day = parseDay(label)
    if case .unspecified = day { return previous }
    return day
  }

  /// Clock-only rows inherit a preceding day separator. In its absence, resolve the
  /// clock time backwards from the next row, including conversations that cross midnight.
  func parse(_ raw: String, on day: Date? = nil, before upperBound: Date? = nil) -> Date? {
    parse(raw, inheriting: day.map(Day.known) ?? .unspecified, before: upperBound)
  }

  func parse(_ raw: String, inheriting day: Day, before upperBound: Date? = nil) -> Date? {
    guard let parts = clockLabel(raw) else { return nil }
    return resolve(parts, inheriting: day, before: min(upperBound ?? now, now))
  }

  private func resolve(_ parts: Clock, inheriting day: Day, before upper: Date,
                       ordinaryMidnight: (Date) -> Date? = { _ in nil }) -> Date? {
    let base: Date
    let effectiveDay = parts.day.map(Day.known) ?? day
    switch effectiveDay {
    case .known(let date): base = date
    case .unspecified: base = upper
    case .invalid, .ambiguous: return nil
    }
    if let midnight = ordinaryMidnight(base) {
      let date = midnight.addingTimeInterval(TimeInterval(parts.hour * 3600 + parts.minute * 60))
      if date <= upper { return date }
    } else {
      let candidates = clock(hour: parts.hour, minute: parts.minute, on: base)
      let preceding = candidates.filter { $0 <= upper }
      if preceding.count == 1 { return preceding[0] }
      // A nonexistent clock or two possible occurrences have no reliable date.
      guard preceding.isEmpty, !candidates.isEmpty else { return nil }
    }
    guard case .unspecified = effectiveDay,
          let previous = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: base)) else {
      return nil
    }
    let previousCandidates = clock(hour: parts.hour, minute: parts.minute, on: previous).filter { $0 <= upper }
    return previousCandidates.count == 1 ? previousCandidates[0] : nil
  }

  private func clock(hour: Int, minute: Int, on day: Date) -> [Date] {
    let start = calendar.startOfDay(for: day).addingTimeInterval(-1)
    let components = DateComponents(hour: hour, minute: minute, second: 0)
    var candidates: [Date] = []
    for policy in [Calendar.RepeatedTimePolicy.first, .last] {
      if let date = calendar.nextDate(after: start, matching: components, matchingPolicy: .strict,
                                      repeatedTimePolicy: policy),
         calendar.isDate(date, inSameDayAs: day), !candidates.contains(date) {
        candidates.append(date)
      }
    }
    return candidates
  }

  private func parseDay(_ label: String) -> Day {
    if label == "today" { return .known(now) }
    if label == "yesterday" { return .explicit(calendar.date(byAdding: .day, value: -1, to: now)) }
    if label == "tomorrow" { return .invalid }
    let symbols = [calendar.weekdaySymbols, calendar.shortWeekdaySymbols,
                   Self.weekdays, Self.weekdays.map { String($0.prefix(3)) }]
    for names in symbols {
      if let index = names.firstIndex(where: { Self.symbol($0) == Self.symbol(label) }) {
        let days = (calendar.component(.weekday, from: now) - index - 1 + 7) % 7
        return .explicit(calendar.date(byAdding: .day, value: -days, to: now))
      }
    }
    let iso = label.split(separator: "-", omittingEmptySubsequences: false)
    if iso.count == 3, let year = Self.decimal(iso[0]), let month = Self.decimal(iso[1]),
       let day = Self.decimal(iso[2]) {
      guard iso[0].count == 4, iso[1].count == 2, iso[2].count == 2 else { return .invalid }
      var gregorian = Calendar(identifier: .gregorian)
      gregorian.timeZone = calendar.timeZone
      return .explicit(civilDate(year: year, month: month, day: day, in: gregorian))
    }
    let numeric = label.split(separator: "/", omittingEmptySubsequences: false)
    if numeric.count == 3, let first = Self.decimal(numeric[0]), let second = Self.decimal(numeric[1]),
       var year = Self.decimal(numeric[2]) {
      guard numeric[0].count <= 2, numeric[1].count <= 2,
            numeric[2].count == 2 || numeric[2].count == 4 else { return .invalid }
      if numeric[2].count == 2 {
        // Use the conversation's century. Never reinterpret a future year as a century ago.
        let current = calendar.component(.year, from: now)
        year += current / 100 * 100
        guard year <= current else { return .invalid }
      }
      // Both common day/month orders must agree, or only one may be valid.
      let candidates = Set([civilDate(year: year, month: first, day: second),
                            civilDate(year: year, month: second, day: first)].compactMap { $0 })
      guard let date = candidates.first else { return .invalid }
      guard candidates.count == 1 else { return .ambiguous }
      return .known(date)
    }
    guard let match = Self.namedDay.firstMatch(in: label, range: NSRange(location: 0, length: label.utf16.count)),
          let monthRange = Range(match.range(at: 1), in: label),
          let dayRange = Range(match.range(at: 2), in: label), let day = Self.decimal(label[dayRange]) else { return .unspecified }
    let monthLabel = Self.symbol(String(label[monthRange]))
    guard let months = monthIndex.numbers[monthLabel], let month = months.first else { return .unspecified }
    guard months.count == 1 else { return .invalid }
    if let yearRange = Range(match.range(at: 3), in: label), let year = Self.decimal(label[yearRange]) {
      return .explicit(civilDate(year: year, month: month, day: day))
    }
    let year = calendar.component(.year, from: now)
    if let date = civilDate(year: year, month: month, day: day), date <= now { return .known(date) }
    return .explicit(civilDate(year: year - 1, month: month, day: day))
  }

  private func civilDate(year: Int, month: Int, day: Int, in source: Calendar? = nil) -> Date? {
    let calendar = source ?? self.calendar
    guard (1...9999).contains(year), (1...13).contains(month), (1...31).contains(day),
          let date = calendar.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
    let actual = calendar.dateComponents([.year, .month, .day], from: date)
    return actual.year == year && actual.month == month && actual.day == day ? date : nil
  }

  private static func symbol(_ value: String) -> String {
    var value = value.lowercased()
    if value.hasSuffix(".") { value.removeLast() }
    return value
  }

  private static func decimal(_ value: some StringProtocol) -> Int? {
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return Int(value)
  }

  struct Bubble {
    let text: String
    let author: ChatMessage.Author
    let clock: Clock
    var directionOnly = false
    var separatedDay = false
  }

  typealias Row = (bubble: Bubble, day: Day, visible: Bool)

  /// The next dated message constrains a clock-only bubble across midnight.
  func messages(from rows: [Row]) -> [ChatMessage] {
    var upper = now
    var interval: DateInterval?
    var ordinary = false
    func midnight(_ base: Date) -> Date? {
      // Check half-open bounds. DateInterval.contains includes midnight of
      // the next day, which must use its own time zone rules.
      if let interval, interval.start <= base, base < interval.end { return ordinary ? interval.start : nil }
      interval = calendar.dateInterval(of: .day, for: base)
      ordinary = false
      guard let interval, interval.duration == 86_400,
            calendar.component(.hour, from: interval.start) == 0,
            calendar.component(.minute, from: interval.start) == 0,
            calendar.component(.second, from: interval.start) == 0,
            calendar.timeZone.secondsFromGMT(for: interval.start) ==
              calendar.timeZone.secondsFromGMT(for: interval.end.addingTimeInterval(-1)),
            (calendar.timeZone.nextDaylightSavingTimeTransition(after: interval.start.addingTimeInterval(-1))
              ?? .distantFuture) >= interval.end else { return nil }
      ordinary = true
      return interval.start
    }
    var messages: [ChatMessage] = []
    messages.reserveCapacity(rows.count)
    for index in rows.indices.reversed() {
      let (bubble, day, visible) = rows[index]
      let date = bubble.directionOnly ? nil :
        resolve(bubble.clock, inheriting: day, before: upper, ordinaryMidnight: midnight)
      // "yes, Dec 14, 19:59" may be a reply ending in a date. If the
      // inferred date predates the preceding dated row, keep only the send
      // direction. Don't move the whole conversation back to that day.
      if bubble.separatedDay, bubble.author == .me, let date, index > 0 {
        let prior = rows[index - 1]
        let anchor = prior.bubble.clock.day.map(Day.known) ?? prior.day
        if case .known = anchor, !prior.bubble.directionOnly,
           let preceding = resolve(prior.bubble.clock, inheriting: anchor, before: now, ordinaryMidnight: midnight),
           preceding > date {
          messages.append(ChatMessage("", author: .me, visible: visible))
          continue
        }
      }
      if let date { upper = date }
      messages.append(ChatMessage(bubble.text, author: bubble.author, sentAt: date, visible: visible))
    }
    messages.reverse()
    return messages
  }

  func bubble(_ description: String) -> Bubble? {
    // Most rows have a comma and space after the sender and before the clock.
    // Fall back to the full delimiter search for names like "Lee,Sam" and
    // separators next to combining characters.
    let bytes = description.utf8
    func separator(at comma: String.Index?) -> Range<String.Index>? {
      guard let comma, let start = comma.samePosition(in: description) else { return nil }
      let space = bytes.index(after: comma)
      guard space != bytes.endIndex else { return nil }
      if bytes[space] == UInt8(ascii: " "), let end = bytes.index(after: space).samePosition(in: description) {
        return start..<end
      }
      let scalars = description.unicodeScalars
      guard bytes[space] >= 128, scalars[space].properties.generalCategory == .spaceSeparator,
            let end = scalars.index(after: space).samePosition(in: description) else { return nil }
      return start..<end
    }
    guard let first = separator(at: bytes.firstIndex(of: UInt8(ascii: ","))) ?? description.range(of: ", "),
          let last = separator(at: bytes.lastIndex(of: UInt8(ascii: ","))) ??
            description.range(of: ", ", options: .backwards) else { return nil }
    let label = PromptSanitizer.sanitizeSingleLinePreserveEmoji(String(description[..<first.lowerBound])).lowercased()
    guard !label.isEmpty, label.count < 256 else { return nil }
    let mine: Bool
    switch label {
    case "you", "your imessage", "you imessage", "your text message", "you text message",
         "your sms", "you sms", "your rcs", "you rcs": mine = true
    default: mine = false
    }
    var boundary = last
    var timestamp = timestampLabel(String(description[last.upperBound...]))
    // A date may have two more separators, as in "Dec 14, 2026, 7:59 PM".
    // Never interpret "yes, Friday" or "Tomorrow" as part of a bare clock.
    // Bound the search before copying or normalizing any part of the body.
    switch timestamp?.day {
    case nil, .unspecified:
      let tail = bytes.suffix(320)
      var end = last.lowerBound
      for _ in 0..<2 {
        guard end > first.lowerBound, end > tail.startIndex,
              let previous = separator(at: tail[..<end].lastIndex(of: UInt8(ascii: ","))),
              previous.upperBound < end else { break }
        let raw = bytes[previous.upperBound..<end]
        // Most comma-separated fragments are chat text. Skip plain ASCII
        // words that cannot start a month name in the current locale or English.
        if let byte = raw.first, byte >= UInt8(ascii: "A"), byte < 128,
           !monthIndex.initials.contains(byte), raw.allSatisfy({ $0 < 128 }) { break }
        guard raw.contains(where: { (48...57).contains($0) }) else { break }
        // Use the same whitespace and directional-mark rules as timestampLabel.
        let part = PromptSanitizer.sanitizeSingleLinePreserveEmoji(String(description[previous.upperBound..<end]))
        let digits = part.utf8.prefix(4)
        if digits.count == 4, digits.allSatisfy({ (48...57).contains($0) }),
           part.utf8.count == 4 || part.dropFirst(4).lowercased() == " at" {
          end = previous.lowerBound
          continue
        }
        // Avoid running the date parser on ordinary endings such as "gate 12".
        if let initial = part.utf8.first, (48...57).contains(initial) {
          guard part.utf8.contains(UInt8(ascii: "/")) || part.utf8.contains(UInt8(ascii: "-")) else { break }
        } else {
          guard let space = part.firstIndex(of: " "),
                monthIndex.numbers[Self.symbol(String(part[..<space]))] != nil else { break }
        }
        guard let dated = timestampLabel(String(description[previous.upperBound...])) else { break }
        if case .unspecified = dated.day { break }
        boundary = previous
        timestamp = dated
        break
      }
    default: break
    }
    guard let timestamp else { return nil }
    switch timestamp.day {
    case .invalid: return nil
    case .ambiguous:
      // The exact sender still establishes direction. Neither the uncertain
      // timestamp nor its body can contribute conversation content.
      return mine ? Bubble(text: "", author: .me, clock: timestamp.clock, directionOnly: true) : nil
    case .unspecified, .known: break
    }
    let clock = timestamp.clock
    // A sent attachment may have no accessible body. Keep its direction
    // even when the clock is ambiguous on the day the clocks change.
    if first.upperBound >= boundary.lowerBound {
      return mine ? Bubble(text: "", author: .me, clock: clock, separatedDay: boundary != last) : nil
    }
    return Bubble(text: String(description[first.upperBound..<boundary.lowerBound]),
                  author: mine ? .me : .participant(label), clock: clock, separatedDay: boundary != last)
  }
}
