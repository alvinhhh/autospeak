import Foundation
import AutospeakCore

/// Parsers only receive timestamp labels or the accessibility description of a message row.
struct MessageTimestamps {
  let now: Date
  var calendar = Calendar.current
  private static let timePattern = #"(?i)(?<!\d)(\d{1,2}):(\d{2})(?:\s*([ap])\.?m\.?)?$"#
  private static let time = try! NSRegularExpression(pattern: timePattern)

  static func discordID(_ raw: String, inChannel channel: String) -> (id: String, sentAt: Date)? {
    let prefix = "chat-messages-" + channel + "-"
    guard raw.hasPrefix(prefix) else { return nil }
    let digits = raw.dropFirst(prefix.count)
    guard (16...20).contains(digits.count), digits.allSatisfy(\.isNumber), let snowflake = UInt64(digits) else { return nil }
    let milliseconds = (snowflake >> 22) + 1_420_070_400_000
    return (String(digits), Date(timeIntervalSince1970: Double(milliseconds) / 1_000))
  }

  /// Clock-only rows inherit a preceding day separator. In its absence, resolve the
  /// clock time backwards from the next row, including conversations that cross midnight.
  func parse(_ raw: String, on day: Date? = nil, before upperBound: Date? = nil) -> Date? {
    let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(raw).lowercased()
    guard value.count <= 80, let match = Self.time.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count)),
          let range = Range(match.range, in: value) else { return nil }
    func number(_ i: Int) -> Int? {
      Range(match.range(at: i), in: value).flatMap { Int(value[$0]) }
    }
    guard var hour = number(1), let minute = number(2), minute < 60, hour < 24 else { return nil }
    if let marker = Range(match.range(at: 3), in: value) {
      guard (1...12).contains(hour) else { return nil }
      hour = hour % 12 + (value[marker] == "p" ? 12 : 0)
    }
    var prefix = String(value[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
    if prefix.hasSuffix(" at") { prefix.removeLast(3) }
    prefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: ", ·"))
    let upper = upperBound ?? now
    var base = day ?? upper
    if !prefix.isEmpty {
      guard let date = parseDay(prefix) else { return nil }
      base = date
    }
    guard let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base) else { return nil }
    if prefix.isEmpty && day == nil && date > upper.addingTimeInterval(59) {
      return calendar.date(byAdding: .day, value: -1, to: date)
    }
    return date
  }

  private func parseDay(_ label: String) -> Date? {
    if label == "today" { return now }
    if label == "yesterday" { return calendar.date(byAdding: .day, value: -1, to: now) }
    let symbols = [calendar.weekdaySymbols, calendar.shortWeekdaySymbols]
    for names in symbols {
      if let index = names.firstIndex(where: { $0.lowercased() == label }) {
        let days = (calendar.component(.weekday, from: now) - index - 1 + 7) % 7
        return calendar.date(byAdding: .day, value: -days, to: now)
      }
    }
    guard label.contains(where: \.isNumber) else { return nil }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = calendar.timeZone
    formatter.defaultDate = now
    for format in ["MMM d, yyyy", "MMM d yyyy", "MMMM d, yyyy", "MMM d", "MMMM d", "M/d/yy", "M/d/yyyy", "yyyy-MM-dd"] {
      formatter.dateFormat = format
      if var date = formatter.date(from: label) {
        if !format.contains("y"), date > now { date = calendar.date(byAdding: .year, value: -1, to: date) ?? date }
        return date
      }
    }
    return nil
  }

  struct Bubble {
    let text: String
    let author: ChatMessage.Author
    let clock: String
  }

  static func bubble(_ description: String) -> Bubble? {
    guard let first = description.range(of: ", "), let last = description.range(of: ", ", options: .backwards),
          first.upperBound < last.lowerBound else { return nil }
    let label = String(description[..<first.lowerBound]).lowercased()
    let clock = PromptSanitizer.sanitizeSingleLinePreserveEmoji(String(description[last.upperBound...]))
    guard !label.isEmpty, label.count < 256, clock.count <= 80,
          time.firstMatch(in: clock, range: NSRange(location: 0, length: clock.utf16.count)) != nil else { return nil }
    let mine = label == "you" || ["imessage", "text message", "sms", "rcs"].contains {
      label.hasPrefix("your " + $0) || label.hasPrefix("you " + $0)
    }
    return Bubble(text: String(description[first.upperBound..<last.lowerBound]),
                  author: mine ? .me : .participant(label), clock: clock)
  }
}
