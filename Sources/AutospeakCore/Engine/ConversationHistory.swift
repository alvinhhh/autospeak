import Foundation

public struct ConversationPreferences: Codable, Equatable, Sendable {
    public static let maximumCharacters = 64_000
    /// Zero selects visible messages only. Otherwise use a rolling time window.
    public var historyMinutes = 1_440
    public var includeUndatedVisible = true
    public var automaticSuggestions = true
    public var continueWhileTyping = false
    public var refreshSeconds: TimeInterval = 1.5
    public var contextCharacters = 16_000

    public init() {}

    public var window: TimeInterval { TimeInterval(min(10_080, max(0, historyMinutes))) * 60 }
    public var characterLimit: Int { min(Self.maximumCharacters, max(500, contextCharacters)) }
    public var checkInterval: TimeInterval { min(60, max(0.5, refreshSeconds)) }
}

/// Message IDs and sender keys are used only locally for alignment and anonymous speaker labels.
public struct ChatMessage: Equatable, Sendable {
    public enum Author: Equatable, Sendable {
        case me, other, participant(String), unknown
    }
    public let text: String
    public let author: Author
    public let sentAt: Date?
    public let id: String?
    public let visible: Bool

    public init(_ text: String, author: Author = .unknown, sentAt: Date? = nil, id: String? = nil, visible: Bool = true) {
        self.text = text
        self.author = author
        self.sentAt = sentAt
        self.id = id
        self.visible = visible
    }
}

public struct ConversationPage: Sendable {
    public let messages: [ChatMessage]
    public let reachedReadLimit: Bool
    /// Recheck the same transcript without exposing or retaining the original page text.
    /// A false result always requires a new read.
    public let verifyUnchanged: (@Sendable () async -> Bool)?

    public init(messages: [ChatMessage], reachedReadLimit: Bool = false,
                verifyUnchanged: (@Sendable () async -> Bool)? = nil) {
        self.messages = messages
        self.reachedReadLimit = reachedReadLimit
        self.verifyUnchanged = verifyUnchanged
    }
}

public struct ContextSummary: Equatable, Sendable {
    public let messageCount: Int
    public let includesUndated: Bool
    public let isScreenText: Bool
    public let limited: Bool

    public var label: String {
        if isScreenText { return messageCount == 0 ? "No readable messages" : "Visible screen text" }
        if messageCount == 0 { return "No messages in the selected interval" }
        var parts = ["\(messageCount) " + (messageCount == 1 ? "message" : "messages")]
        if includesUndated { parts.append("some times unavailable") }
        if limited { parts.append("limit reached") }
        return parts.joined(separator: " · ")
    }
}

/// One active conversation. The app drops this on loss of consent, identity or focus.
/// A page is authoritative for edits and deletions. Retain a prefix only when the pages overlap.
struct ConversationHistory {
    private struct Row {
        let key: String
        let text: String
        let author: ChatMessage.Author
        let sentAt: Date?
        var firstSeen: Date
    }

    static let rowLimit = 512
    private var rows: [Row] = []
    private var identity: String?
    private var lastScreenText: (hash: String, firstSeen: Date)?
    private var verifiedInterval: ClosedRange<Date>?
    private let privacy = PrivacyGuard()

    func canReusePage(at date: Date) -> Bool {
        verifiedInterval?.contains(date) == true
    }

    mutating func read(
        _ capture: CapturedWindowContext, identity key: String,
        now: Date, settings: ConversationPreferences
    ) -> (text: String, summary: ContextSummary) {
        if identity != key {
            self = Self()
            identity = key
        }
        let onlyVisible = settings.window == 0
        let cutoff = now.addingTimeInterval(-settings.window)
        let limit = settings.characterLimit
        verifiedInterval = nil
        guard let page = capture.page else {
            rows.removeAll()
            let raw = privacy.redactSensitivePatterns(in: capture.transcript).trimmingCharacters(in: .whitespacesAndNewlines)
            let hash = ChangeDetector.fingerprint(ChangeDetector.normalizedTranscript(raw))
            if lastScreenText?.hash != hash { lastScreenText = (hash, now) }
            let usable = onlyVisible || (settings.includeUndatedVisible && (lastScreenText?.firstSeen ?? now) >= cutoff)
            let text = usable ? String(raw.suffix(limit)) : ""
            return (text, ContextSummary(messageCount: text.isEmpty ? 0 : 1, includesUndated: true, isScreenText: true, limited: raw.count > limit))
        }

        lastScreenText = nil
        let pageRows = page.messages.suffix(Self.rowLimit)
        func withinWindow(_ row: ChatMessage) -> Bool {
            guard !onlyVisible else { return row.visible }
            if let date = row.sentAt { return date >= cutoff && date <= now.addingTimeInterval(60) }
            return settings.includeUndatedVisible && row.visible
        }
        // A label may fall just outside the time window while its code is inside.
        // Find cross-row matches before filtering the page or adding speaker prefixes.
        let texts = pageRows.map { PromptSanitizer.sanitizeSingleLinePreserveEmoji($0.text) }
        let sensitive = privacy.sensitiveRanges(in: texts.joined(separator: "\n"))
        var offset = 0
        var incoming: [Row] = []
        for (message, text) in zip(pageRows, texts) {
            let range = NSRange(location: offset, length: text.utf16.count)
            offset += range.length + 1
            guard !text.isEmpty, withinWindow(message) else { continue }
            let redacted: String
            if sensitive.contains(where: { NSIntersectionRange($0, range).length > 0 }) {
                let part = NSMutableString(string: text)
                let indices = sensitive.reduce(into: IndexSet()) { indices, match in
                    let portion = NSIntersectionRange(range, match)
                    if portion.length > 0 {
                        let start = portion.location - range.location
                        indices.insert(integersIn: start..<(start + portion.length))
                    }
                }
                for interval in indices.rangeView.reversed() {
                    part.replaceCharacters(in: NSRange(interval), with: "[REDACTED]")
                }
                redacted = part as String
            } else {
                redacted = text
            }
            let id = message.id ?? ChangeDetector.fingerprint("\(message.author)\u{0}\(message.sentAt?.timeIntervalSince1970 ?? 0)\u{0}\(redacted)")
            let author: ChatMessage.Author
            if case .participant(let sender) = message.author {
                author = .participant(ChangeDetector.fingerprint(sender))
            } else {
                author = message.author
            }
            incoming.append(.init(key: id, text: redacted, author: author, sentAt: message.sentAt, firstSeen: now))
        }
        var prefix: [Row] = []
        if !onlyVisible, let first = incoming.first {
            // A single repeated "ok" is not sufficient evidence of continuity.
            let candidates = rows.indices.filter { rows[$0].key == first.key }
            if let start = candidates.last(where: { start in
                let length = min(rows.count - start, incoming.count)
                return zip(rows[start...].prefix(length), incoming.prefix(length)).allSatisfy { $0.key == $1.key }
            }) {
                let length = min(rows.count - start, incoming.count)
                for index in 0..<length { incoming[index].firstSeen = rows[start + index].firstSeen }
                if start + length == rows.count && (length >= 2 || first.sentAt != nil) {
                    prefix = rows[..<start].filter { ($0.sentAt ?? .distantPast) >= cutoff }
                }
            }
        }
        rows = Array((prefix + incoming).suffix(Self.rowLimit))
        let eligible = rows.filter { onlyVisible || ($0.sentAt ?? $0.firstSeen) >= cutoff }
        if !onlyVisible, page.verifyUnchanged != nil,
           pageRows.allSatisfy({ $0.sentAt.map { $0 <= now.addingTimeInterval(60) } == true }),
           let oldest = eligible.compactMap(\.sentAt).min() {
            // An unchanged page can still age out of the requested interval.
            verifiedInterval = now...max(now, oldest.addingTimeInterval(settings.window))
        }
        var participants: [String: Int] = [:]
        var parts: [String] = []
        var left = limit
        var limited = page.reachedReadLimit || page.messages.count > Self.rowLimit || prefix.count + incoming.count > Self.rowLimit
        var hasUndated = false
        for row in eligible.reversed() {
            let speaker: String
            switch row.author {
            case .me: speaker = "[Me] "
            case .other: speaker = "[Other] "
            case .unknown: speaker = ""
            case .participant(let key):
                if participants[key] == nil { participants[key] = participants.count + 1 }
                speaker = "[Speaker \(participants[key]!)] "
            }
            let line = speaker + row.text
            if line.count > left {
                limited = true
                if parts.isEmpty {
                    parts.append(speaker + "…" + row.text.suffix(max(0, left - speaker.count - 1)))
                    hasUndated = row.sentAt == nil
                }
                break
            }
            parts.append(line)
            left -= line.count + 1
            hasUndated = hasUndated || row.sentAt == nil
        }
        let summary = ContextSummary(messageCount: parts.count, includesUndated: hasUndated, isScreenText: false, limited: limited)
        return (parts.reversed().joined(separator: "\n"), summary)
    }
}
