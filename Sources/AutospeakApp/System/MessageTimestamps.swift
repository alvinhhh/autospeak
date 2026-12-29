import Foundation
import AutospeakCore

/// Parsers only receive timestamp labels or the accessibility description of a message row.
struct MessageTimestamps {
  let now: Date
  var calendar = Calendar.current
  private static let timePattern = #"(?i)(?<![0-9])([0-9]{1,2}):([0-9]{2})(?:\s*([ap])\.?m\.?)?$"#
  private static let time = try! NSRegularExpression(pattern: timePattern)
  private static let namedDay = try! NSRegularExpression(
    pattern: #"^([\p{L}]+\.?) ([0-9]{1,2})(?:,? ([0-9]{4}))?$"#)
  private static let months = ["january", "february", "march", "april", "may", "june",
                               "july", "august", "september", "october", "november", "december"]
  private static let weekdays = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"]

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
    case unspecified, known(Date), invalid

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

  private static func clockParts(_ value: String) -> (start: String.Index, hour: Int, minute: Int)? {
    guard value.count <= 80,
          let match = time.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count)),
          let range = Range(match.range, in: value) else { return nil }
    func number(_ i: Int) -> Int? {
      Range(match.range(at: i), in: value).flatMap { Int(value[$0]) }
    }
    guard var hour = number(1), let minute = number(2), minute < 60, hour < 24 else { return nil }
    if let marker = Range(match.range(at: 3), in: value) {
      guard (1...12).contains(hour) else { return nil }
      hour = hour % 12 + (value[marker] == "p" ? 12 : 0)
    }
    return (range.lowerBound, hour, minute)
  }

  /// A valid label can have no unique instant during a DST fold or gap.
  /// Require a whole clock or a recognized day prefix, never a body ending in a time.
  func isTimestampLabel(_ raw: String) -> Bool {
    let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(raw).lowercased()
    guard let parts = Self.clockParts(value) else { return false }
    let prefix = Self.dayPrefix(value, before: parts.start)
    if prefix.isEmpty { return true }
    if case .known = parseDay(prefix) { return true }
    return false
  }

  /// A separator can establish the day even when its clock falls in a DST fold
  /// or lies ahead of now. Unrelated captions leave the previous day intact.
  func messageDay(after caption: String, inheriting previous: Day) -> Day {
    let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(caption).lowercased()
    guard !value.isEmpty, value.count <= 80 else { return previous }
    var label = value
    if let match = Self.time.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count)),
       let range = Range(match.range, in: value) {
      label = Self.dayPrefix(value, before: range.lowerBound)
      if label.isEmpty {
        guard case .unspecified = previous, let date = parse(value) else { return previous }
        return .known(date)
      }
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
    let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(raw).lowercased()
    guard let parts = Self.clockParts(value) else { return nil }
    let prefix = Self.dayPrefix(value, before: parts.start)
    let upper = min(upperBound ?? now, now)
    let base: Date
    switch prefix.isEmpty ? day : parseDay(prefix) {
    case .known(let date): base = date
    case .unspecified where prefix.isEmpty: base = upper
    default: return nil
    }
    let candidates = clock(hour: parts.hour, minute: parts.minute, on: base)
    let preceding = candidates.filter { $0 <= upper }
    if preceding.count == 1 { return preceding[0] }
    // A nonexistent clock or two possible DST occurrences have no reliable date.
    guard preceding.isEmpty, !candidates.isEmpty, prefix.isEmpty, case .unspecified = day,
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
      guard candidates.count == 1, let date = candidates.first else { return .invalid }
      return .known(date)
    }
    guard let match = Self.namedDay.firstMatch(in: label, range: NSRange(location: 0, length: label.utf16.count)),
          let monthRange = Range(match.range(at: 1), in: label),
          let dayRange = Range(match.range(at: 2), in: label), let day = Self.decimal(label[dayRange]) else { return .unspecified }
    let monthLabel = Self.symbol(String(label[monthRange]))
    let names = [calendar.monthSymbols, calendar.shortMonthSymbols,
                 Self.months, Self.months.map { String($0.prefix(3)) }]
    let months = Set(names.compactMap { $0.firstIndex(where: { Self.symbol($0) == monthLabel }).map { $0 + 1 } })
    guard let month = months.first else { return .unspecified }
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
    let clock: String
  }

  func bubble(_ description: String) -> Bubble? {
    guard let first = description.range(of: ", "),
          let last = description.range(of: ", ", options: .backwards) else { return nil }
    let label = PromptSanitizer.sanitizeSingleLinePreserveEmoji(String(description[..<first.lowerBound])).lowercased()
    let clock = PromptSanitizer.sanitizeSingleLinePreserveEmoji(String(description[last.upperBound...]))
    guard !label.isEmpty, label.count < 256, isTimestampLabel(clock) else { return nil }
    let mine: Bool
    switch label {
    case "you", "your imessage", "you imessage", "your text message", "you text message",
         "your sms", "you sms", "your rcs", "you rcs": mine = true
    default: mine = false
    }
    // A sent attachment may have no accessible body. Keep its direction
    // even when the clock is ambiguous on the day the clocks change.
    if first.upperBound >= last.lowerBound {
      return mine ? Bubble(text: "", author: .me, clock: clock) : nil
    }
    return Bubble(text: String(description[first.upperBound..<last.lowerBound]),
                  author: mine ? .me : .participant(label), clock: clock)
  }
}
