import CryptoKit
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
    // Optional storage keeps older settings files readable.
    private var instant: Bool?
    private var personalize: Bool?
    private var names: [String]?
    private var serverNames: [String: [String]]?
    private var emptyPause: TimeInterval?
    private var localPause: TimeInterval?
    private var localTypingPause: TimeInterval?
    private var prepareUnanswered: Bool?

    /// Opt-in reuse across application switches. Older preferences keep
    /// their original clear-on-deactivation behavior.
    public var prepareRecentReplies: Bool {
        get { prepareUnanswered ?? false }
        set { prepareUnanswered = newValue }
    }

    public var instantSuggestions: Bool {
        get { instant ?? true }
        set { instant = newValue }
    }
    public var matchMyStyle: Bool {
        get { personalize ?? true }
        set { personalize = newValue }
    }
    /// Only an empty, structurally identified editor uses the shorter delay.
    /// Keep the user's typing pause for both drafts and opt-out configurations.
    public var emptyEditorDelay: TimeInterval {
        get { min(30, max(0, emptyPause ?? 0.15)) }
        set { emptyPause = newValue }
    }
    public var localEmptyDelay: TimeInterval {
        get { min(30, max(0, localPause ?? 0)) }
        set { localPause = newValue }
    }
    public var localTypingDelay: TimeInterval {
        get { min(30, max(0, localTypingPause ?? 0.15)) }
        set { localTypingPause = newValue }
    }
    public var discordDisplayNames: [String] {
        get { names ?? [] }
        set { names = Array(newValue.prefix(20)) }
    }
    /// Global names keep the original settings key. Server entries contain only
    /// the selected server ID and names, never a pasted channel or message URL.
    public var discordServerNames: [String: [String]] {
        get { serverNames ?? [:] }
        set { serverNames = newValue.isEmpty ? nil : newValue }
    }

    public init() {}

    public var window: TimeInterval { TimeInterval(min(10_080, max(0, historyMinutes))) * 60 }
    public var characterLimit: Int { min(Self.maximumCharacters, max(500, contextCharacters)) }
    public var checkInterval: TimeInterval { min(60, max(0.5, refreshSeconds)) }
}

/// Message IDs and sender keys are used only locally for alignment and anonymous speaker labels.
public struct ChatMessage: Equatable, Sendable {
    /// Only for a verified media-only post. A typed label is still plain text.
    public enum Media: UInt8, Sendable {
        case gif = 1, image, video
        public var label: String {
            switch self {
            case .gif: "[Shared a GIF]"
            case .image: "[Shared an image]"
            case .video: "[Shared a video]"
            }
        }
    }

    public enum Author: Equatable, Sendable {
        case me, other, participant(String), unknown

        public var isIncoming: Bool {
            switch self {
            case .other: true
            case .participant(let name): !name.isEmpty
            case .me, .unknown: false
            }
        }
    }
    public let text: String
    public let author: Author
    public let sentAt: Date?
    public let id: String?
    public let visible: Bool
    public let media: Media?

    /// A generated attachment label must not separate a code from its label.
    /// Keep the row break and treat identical user-written text normally.
    public var textForPrivacyScan: String { media == nil ? text : "" }

    public init(_ text: String, author: Author = .unknown, sentAt: Date? = nil, id: String? = nil,
                visible: Bool = true, media: Media? = nil) {
        self.text = media?.label ?? text
        self.media = media
        self.author = author
        self.sentAt = sentAt
        self.id = id
        self.visible = visible
    }
}

public struct ConversationPage: Sendable {
    public let messages: [ChatMessage]
    public let reachedReadLimit: Bool
    public var containsOnlyIncomingMessages: Bool {
        !messages.isEmpty && !reachedReadLimit && messages.allSatisfy { $0.author.isIncoming }
    }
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
        if messageCount == 0 { return "No identified incoming messages in the selected interval" }
        var parts = ["\(messageCount) incoming " + (messageCount == 1 ? "message" : "messages")]
        if includesUndated { parts.append("some times unavailable") }
        if limited { parts.append("limit reached") }
        return parts.joined(separator: " · ")
    }
}

/// One active conversation. The app drops this on loss of consent, identity or focus.
/// A page is authoritative for edits and deletions. Retain a prefix only when the pages overlap.
struct ConversationHistory {
    struct Turn: Equatable {
        let text: String
        let author: ChatMessage.Author
        var media: ChatMessage.Media?
    }

    /// Only retain a fingerprint and the UTF-16 bounds, never the value.
    /// The label can scroll away before the other half of a split secret.
    private struct SplitMask: Hashable {
        let range: NSRange
        let digest: SHA256.Digest

        init(_ range: NSRange, in text: String, originalLocation: Int? = nil) {
            self.range = NSRange(location: originalLocation ?? range.location, length: range.length)
            digest = SHA256.hash(data: Data((text as NSString).substring(with: range).utf8))
        }
    }

    private enum AlignmentKey: Hashable {
        case stable(String)
        case anonymous(String, ChatMessage.Media?)
    }

    private struct Row {
        let key: String
        let hasStableID: Bool
        let originalUTF16Length: Int
        var text: String
        var concealedBody: SHA256.Digest?
        let author: ChatMessage.Author
        let sentAt: Date?
        let media: ChatMessage.Media?
        let wasEmpty: Bool
        var masks: Set<SplitMask> = []
        var firstSeen: Date
        var exceedsStyleBudget = false
        var hiddenLabel: PrivacyGuard.TrailingLabel?
        var possibleCode: SplitMask?

        var alignmentKey: AlignmentKey {
            hasStableID ? .stable(key) : .anonymous(key, media)
        }

        // Compare the sanitized body before masking. Two different values
        // can render identically, and a hidden row retains no readable text.
        var bodyDigest: SHA256.Digest {
            concealedBody ?? SHA256.hash(data: Data(text.utf8))
        }

        // Called only for equal alignment keys. Allow an edit or a sender
        // correction, but a change to both is evidence of a recycled ID.
        func continuesObservation(of previous: Row) -> Bool {
            !hasStableID || author == previous.author ||
                (media == previous.media && bodyDigest == previous.bodyDigest)
        }

        mutating func redact(_ indices: IndexSet) {
            guard !text.isEmpty, !indices.isEmpty else { return }
            if concealedBody == nil { concealedBody = bodyDigest }
            let part = NSMutableString(string: text)
            for interval in indices.rangeView.reversed() {
                part.replaceCharacters(in: NSRange(interval), with: "[REDACTED]")
            }
            text = part as String
        }

        mutating func rememberEnding(of value: String) {
            hiddenLabel = PrivacyGuard.trailingLabel(in: value)
            guard hiddenLabel == nil, possibleCode == nil,
                  let range = PrivacyGuard.possibleCodeSuffix(in: value),
                  range.length <= originalUTF16Length else { return }
            if concealedBody == nil { concealedBody = SHA256.hash(data: Data(value.utf8)) }
            possibleCode = SplitMask(range, in: value, originalLocation: originalUTF16Length - range.length)
        }

        // Only dated rows strictly before the next overlap can be carried
        // forward. Other rows still need alignment, age and split masks.
        // A settings change clears the history before using a different limit.
        mutating func compact(canCarry: Bool, limit: Int) {
            guard !text.isEmpty else { return }
            let tail: String.Index?
            if canCarry {
                guard text.utf8.count > limit,
                      let start = text.index(text.endIndex, offsetBy: -(limit + 1), limitedBy: text.startIndex)
                else { return }
                tail = start
            } else {
                tail = nil
            }
            if hasStableID || canCarry, concealedBody == nil { concealedBody = bodyDigest }
            if let tail, author.isIncoming {
                // Keep one extra character so the suffix can never become
                // a complete turn when an overlapping message is shortened.
                text = String(text[tail...])
            } else {
                exceedsStyleBudget = canCarry && author == .me
                if exceedsStyleBudget, hiddenLabel == nil {
                    rememberEnding(of: text)
                }
                text = ""
            }
        }
    }

    static let rowLimit = 512
    private var rows: [Row] = []
    // The host can unload both halves of a split match, then restore just
    // its value. Retain bounded fingerprints for this conversation only.
    private struct RememberedMask {
        let id: String?
        let mask: SplitMask
        let label: PrivacyGuard.TrailingLabel?
        let length: Int
        let body: SHA256.Digest
    }

    // A host without row IDs may have hundreds of values at the same
    // position. Hash each candidate substring once per distinct range.
    private struct MaskIndex {
        private var byID: [String?: [NSRange: Set<SHA256.Digest>]] = [:]
        private var suffixes: [String: [Int: Set<SHA256.Digest>]] = [:]
        private struct BodyKey: Hashable {
            let named: Bool
            let length: Int
        }
        private var bodies: [BodyKey: [SHA256.Digest: Set<SplitMask>]] = [:]

        init(_ recent: [RememberedMask], rows: [Row]) {
            for entry in recent {
                add(entry.mask, id: entry.id, length: entry.length, body: entry.body)
            }
            for row in rows where !row.masks.isEmpty {
                let id = row.hasStableID ? row.key : nil
                for mask in row.masks {
                    add(mask, id: id, length: row.originalUTF16Length, body: row.bodyDigest)
                }
            }
        }

        private mutating func add(_ mask: SplitMask, id: String?, length: Int, body: SHA256.Digest) {
            byID[id, default: [:]][mask.range, default: []].insert(mask.digest)
            if let id, NSMaxRange(mask.range) == length {
                suffixes[id, default: [:]][mask.range.length, default: []].insert(mask.digest)
            }
            let key = BodyKey(named: id != nil, length: length)
            bodies[key, default: [:]][body, default: []].insert(mask)
        }

        func contains(_ mask: SplitMask, id: String?, length: Int, body: SHA256.Digest) -> Bool {
            // The same value can stay at the same offset after an edit.
            // Remember the revised body before the host drops its ID.
            let key = BodyKey(named: id != nil, length: length)
            return byID[id]?[mask.range]?.contains(mask.digest) == true &&
                bodies[key]?[body]?.contains(mask) == true
        }

        func matches(_ text: String, length: Int, id: String?) -> Set<SplitMask> {
            var found: Set<SplitMask> = []
            func include(_ range: NSRange, matching digests: Set<SHA256.Digest>) {
                let mask = SplitMask(range, in: text)
                guard digests.contains(mask.digest) else { return }
                // A longer number can share a known code's last digits,
                // even without changing the code's absolute offset.
                if NSMaxRange(range) == length, range.location > 0,
                   let start = Range(range, in: text)?.lowerBound,
                   text[start].isNumber, text[..<start].last?.isNumber == true { return }
                found.insert(mask)
            }
            if let candidates = byID[id] {
                for (range, digests) in candidates where NSMaxRange(range) <= length {
                    include(range, matching: digests)
                }
            }
            // Editing the beginning of a post can move a code at
            // the end. Only follow that move within the same stable ID.
            if let id, let endings = suffixes[id] {
                for (size, digests) in endings where size <= length {
                    let range = NSRange(location: length - size, length: size)
                    if let checked = byID[id]?[range], digests.isSubset(of: checked) { continue }
                    include(range, matching: digests)
                }
            }
            // If IDs appear or disappear, restore even partial masks only
            // when the entire sanitized message still matches.
            if let candidates = bodies[BodyKey(named: id == nil, length: length)],
               let matches = candidates[SHA256.hash(data: Data(text.utf8))] {
                found.formUnion(matches)
            }
            return found
        }
    }

    private var recentMasks: [RememberedMask] = []
    var retainedRowTextBytes: Int { rows.reduce(0) { $0 + $1.text.utf8.count } }
    private var identity: String?
    private var lastScreenText: (hash: String, firstSeen: Date)?
    private var verifiedInterval: ClosedRange<Date>?
    /// Only a complete, negative scan can issue this receipt. The digest
    /// includes exact bytes and row boundaries before any text is filtered.
    struct CheckedPage: Sendable, Equatable {
        fileprivate let digest: SHA256.Digest
    }
    private(set) var checkedPage: CheckedPage?
    private(set) var reusedPage = false
    /// A screenshot can reveal a value whose label has scrolled away. A
    /// fresh OCR scan alone cannot know about that earlier redaction.
    private(set) var permitsDetailsImage = false
    private var pageCache: (digest: SHA256.Digest, settings: ConversationPreferences, valid: ClosedRange<Date>,
                            text: String, summary: ContextSummary)?
    private(set) var turns: [Turn] = []
    private(set) var familiarPhrases: [String] = []
    private(set) var voice = PersonalVoice()
    private var styleFingerprint = ""
    private var usingPhrases = false
    private(set) var textFingerprint = ""
    /// Direction is needed even if personal style is disabled. No outgoing
    /// text needs to be included in the transcript to detect an answered turn.
    private(set) var latestIsOutgoing = false
    private(set) var incomingID: String?
    var verifiedText: String? { pageCache?.text }
    var validThrough: Date? { pageCache?.valid.upperBound }
    private let privacy = PrivacyGuard()
    private var redactions = HistoryRedactions()

    // Readers normally supply at most rowLimit rows. On larger supplied
    // pages, keep complete row boundaries while bounding the extra scan.
    // If context cannot be checked in full, conceal the retained text.
    private static func privacyLookBehind(in messages: ArraySlice<ChatMessage>) -> (text: String?, complete: Bool) {
        guard !messages.isEmpty else { return (nil, true) }
        guard messages.count <= rowLimit else { return (nil, false) }
        var remaining = 64 * 1_024
        var texts: [String] = []
        texts.reserveCapacity(messages.count)
        var hasText = false
        for message in messages {
            let raw = message.textForPrivacyScan
            let size = raw.utf8.count
            guard size < remaining else { return (nil, false) }
            remaining -= size + 1
            let cleaned = PromptSanitizer.sanitizeSingleLinePreserveEmoji(raw)
            let text = PrivacyGuard.hasVisibleText(cleaned) ? cleaned : ""
            texts.append(text)
            hasText = hasText || !text.isEmpty
        }
        return (hasText ? texts.joined(separator: "\n") : nil, true)
    }

    // Length-prefix every field. A chat message can contain any separator.
    private static func digest(_ page: ConversationPage, completeLookBehind: Bool) -> SHA256.Digest {
        // Reuse one fixed-size block. Large fields can go directly to CryptoKit.
        return withUnsafeTemporaryAllocation(byteCount: 8192, alignment: 8) { buffer in
            var hash = SHA256()
            var count = 0
            @inline(__always) func flush() {
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                count = 0
            }
            @inline(__always) func byte(_ value: UInt8) {
                if count == buffer.count { flush() }
                buffer[count] = value
                count += 1
            }
            @inline(__always) func number(_ value: UInt64) {
                if buffer.count - count < 8 { flush() }
                buffer.storeBytes(of: value, toByteOffset: count, as: UInt64.self)
                count += 8
            }
            @inline(__always) func append(_ value: String) {
                var value = value
                value.withUTF8 { bytes in
                    number(UInt64(bytes.count))
                    guard !bytes.isEmpty else { return }
                    if buffer.count - count < bytes.count { flush() }
                    if bytes.count >= buffer.count {
                        hash.update(bufferPointer: UnsafeRawBufferPointer(bytes))
                    } else {
                        UnsafeMutableRawBufferPointer(rebasing: buffer[count...]).copyMemory(from: UnsafeRawBufferPointer(bytes))
                        count += bytes.count
                    }
                }
            }
            byte(page.reachedReadLimit ? 1 : 0)
            number(UInt64(page.messages.count))
            if page.messages.count > rowLimit {
                byte(completeLookBehind ? 1 : 0)
                if completeLookBehind {
                    // Discarded metadata cannot affect the reply, but every
                    // scanned byte, row break and media boundary can.
                    for row in page.messages.dropLast(rowLimit) {
                        byte(row.media?.rawValue ?? 0)
                        append(row.textForPrivacyScan)
                    }
                }
            }
            for row in page.messages.suffix(rowLimit) {
                switch row.author {
                case .me: byte(1)
                case .other: byte(2)
                case .unknown: byte(3)
                case .participant(let key): byte(4); append(key)
                }
                byte((row.visible ? 0x80 : 0) | (row.media?.rawValue ?? 0))
                number(row.sentAt?.timeIntervalSinceReferenceDate.bitPattern ?? UInt64.max)
                if let id = row.id { byte(1); append(id) } else { byte(0) }
                append(row.text)
            }
            if count != 0 { flush() }
            return hash.finalize()
        }
    }

    func canReusePage(at date: Date) -> Bool {
        verifiedInterval?.contains(date) == true
    }

    private static func uniquePositions(in page: [Row]) -> [AlignmentKey: Int] {
        var positions = Dictionary<AlignmentKey, Int>(minimumCapacity: page.count)
        for index in page.indices {
            let key = page[index].alignmentKey
            // Keep duplicates marked even on the third occurrence.
            if positions.updateValue(index, forKey: key) != nil { positions[key] = -1 }
        }
        return positions
    }

    // Find the first full occurrence, or the longest suffix matching the
    // start of this page. KMP avoids rescanning long runs of identical rows.
    private func overlapStart(with page: [Row]) -> Int {
        var fallback = [Int](repeating: 0, count: page.count)
        func advance(_ length: Int, with key: AlignmentKey) -> Int {
            var length = length
            while length > 0, page[length].alignmentKey != key { length = fallback[length - 1] }
            return page[length].alignmentKey == key ? length + 1 : 0
        }
        for index in page.indices.dropFirst() {
            fallback[index] = advance(fallback[index - 1], with: page[index].alignmentKey)
        }
        var length = 0
        for index in rows.indices {
            length = advance(length, with: rows[index].alignmentKey)
            if length == page.count { return index + 1 - length }
        }
        return rows.count - length
    }

    private func reconcile(_ page: inout [Row], cutoff: Date) -> [Row] {
        guard let first = page.first, !rows.isEmpty else { return [] }
        let start = overlapStart(with: page)
        let length = min(rows.count - start, page.count)
        var contiguous = true
        for index in 0..<length {
            let old = rows[start + index]
            if page[index].continuesObservation(of: old) {
                page[index].firstSeen = old.firstSeen
            } else {
                contiguous = false
            }
        }
        // An unchanged run at the start consumes one of the two pages.
        guard start > 0 else { return [] }

        // A deletion elsewhere on the page cannot reset an observation's
        // age. Outside the run, only transfer keys unique on both pages.
        let previous = Self.uniquePositions(in: rows)
        let current = Self.uniquePositions(in: page)
        for (key, index) in current where index >= length {
            if let old = previous[key], old >= 0, page[index].continuesObservation(of: rows[old]) {
                page[index].firstSeen = rows[old].firstSeen
            }
        }
        // Only a unique anchor and an uninterrupted match through the end
        // of the old page justify bringing older, dated content forward.
        guard contiguous, previous[first.alignmentKey] == start,
              current[first.alignmentKey] == 0, start + length == rows.count,
              length >= 2 || first.sentAt != nil else { return [] }
        return rows[..<start].filter { ($0.sentAt ?? .distantPast) >= cutoff }
    }

    mutating func read(
        _ capture: CapturedWindowContext, identity key: String,
        now: Date, settings: ConversationPreferences, previouslyChecked: CheckedPage? = nil
    ) -> (text: String, summary: ContextSummary) {
        if identity != key {
            self = Self()
            identity = key
        }
        reusedPage = false
        let onlyVisible = settings.window == 0
        let cutoff = now.addingTimeInterval(-settings.window)
        let limit = settings.characterLimit
        verifiedInterval = nil
        guard let page = capture.page else {
            rows.removeAll()
            redactions = HistoryRedactions()
            latestIsOutgoing = false
            incomingID = nil
            turns = []
            familiarPhrases = []
            voice = PersonalVoice()
            styleFingerprint = ""
            usingPhrases = false
            pageCache = nil
            checkedPage = nil
            permitsDetailsImage = false
            let raw = privacy.redactSensitivePatterns(in: capture.transcript).trimmingCharacters(in: .whitespacesAndNewlines)
            let hash = ChangeDetector.fingerprint(ChangeDetector.normalizedTranscript(raw))
            if lastScreenText?.hash != hash { lastScreenText = (hash, now) }
            let usable = onlyVisible || (settings.includeUndatedVisible && (lastScreenText?.firstSeen ?? now) >= cutoff)
            let text = usable ? String(raw.suffix(limit)) : ""
            textFingerprint = usable && text == raw ? hash : ChangeDetector.fingerprint(ChangeDetector.normalizedTranscript(text))
            return (text, ContextSummary(messageCount: text.isEmpty ? 0 : 1, includesUndated: true, isScreenText: true, limited: raw.count > limit))
        }

        lastScreenText = nil
        let pageRows = page.messages.suffix(Self.rowLimit)
        // This temporary context never enters the reply or retained rows.
        let lookBehind = Self.privacyLookBehind(in: page.messages[..<pageRows.startIndex])
        let digest = Self.digest(page, completeLookBehind: lookBehind.complete)
        if let cached = pageCache, cached.settings == settings, cached.valid.contains(now), cached.digest == digest {
            if page.verifyUnchanged != nil, !onlyVisible, page.messages.allSatisfy({ $0.sentAt != nil }) {
                verifiedInterval = cached.valid
            }
            reusedPage = true
            return (cached.text, cached.summary)
        }
        pageCache = nil
        func withinWindow(_ row: ChatMessage) -> Bool {
            guard !onlyVisible else { return row.visible }
            if let date = row.sentAt { return date >= cutoff && date <= now.addingTimeInterval(60) }
            return settings.includeUndatedVisible && row.visible
        }
        // Inspect the host's ordering before filtering out our own messages,
        // limiting the style budget, or discarding rows without usable text.
        var laterSentBubble: ChatMessage?
        let lastEligible = pageRows.last { row in
            // An undated sent bubble still answers an earlier eligible post in
            // list order. This never admits its text or assigns it a timestamp.
            if row.author == .me, row.sentAt == nil {
                if row.visible { return true }
                if !onlyVisible, laterSentBubble == nil { laterSentBubble = row }
            }
            return (row.author == .me || row.author.isIncoming) && withinWindow(row)
        }
        let lastPost = lastEligible.map { laterSentBubble ?? $0 }
        latestIsOutgoing = lastPost?.author == .me
        // A label may fall just outside the time window while its code is inside.
        // Find cross-row matches before filtering the page or adding speaker prefixes.
        var texts = pageRows.map { message in
            let text = PromptSanitizer.sanitizeSingleLinePreserveEmoji(message.textForPrivacyScan)
            return PrivacyGuard.hasVisibleText(text) ? text : ""
        }
        if let precedingText = lookBehind.text {
            texts.insert(precedingText, at: 0)
        }
        let pageTexts = texts.suffix(pageRows.count)
        var incoming: [Row] = []
        incoming.reserveCapacity(pageRows.count)
        for (message, scanned) in zip(pageRows, pageTexts) {
            let text = message.media?.label ?? scanned
            // Align the complete page, including rows omitted from the
            // transcript. An edited, removed or reattributed bubble is still
            // an observation at this position and replaces its former text.
            let include = !text.isEmpty && withinWindow(message) && (message.author.isIncoming ||
                (message.author == .me && message.media == nil && settings.matchMyStyle))
            let id = message.id ?? ChangeDetector.fingerprint("\(message.author)\u{0}\(message.sentAt?.timeIntervalSince1970 ?? 0)\u{0}\(text)")
            let author: ChatMessage.Author
            if !include && message.id == nil {
                author = .unknown
            } else if case .participant(let sender) = message.author {
                author = .participant(ChangeDetector.fingerprint(sender))
            } else {
                author = message.author
            }
            let concealedBody = message.id != nil && !include ? SHA256.hash(data: Data(text.utf8)) : nil
            incoming.append(.init(key: id, hasStableID: message.id != nil,
                                  originalUTF16Length: scanned.utf16.count, text: include ? text : "",
                                  concealedBody: concealedBody, author: author, sentAt: message.sentAt,
                                  media: message.media, wasEmpty: scanned.isEmpty, firstSeen: now))
        }
        // Reconcile before scanning: an edit can put a new value immediately
        // after a label that has just scrolled off the visible page.
        var prefix = onlyVisible ? [] : reconcile(&incoming, cutoff: cutoff)
        var scan = texts
        var precedingRow: Int?
        if scan.count == incoming.count {
            if let index = prefix.lastIndex(where: { !$0.wasEmpty }) {
                let last = prefix[index]
                if let lead = last.hiddenLabel {
                    scan.insert(lead.rawValue, at: 0)
                } else if !last.text.isEmpty {
                    // The value can also come first ("123456 is your code").
                    scan.insert(last.text, at: 0)
                    precedingRow = index
                } else if last.possibleCode != nil {
                    // Only a fingerprint survived. Use a stand-in to test
                    // the next row for a label, never as model input.
                    scan.insert("000000", at: 0)
                    precedingRow = index
                }
            } else if !recentMasks.isEmpty,
                      let first = incoming.first(where: { !$0.wasEmpty }), first.hasStableID,
                      let lead = recentMasks.last(where: { $0.id == first.key && $0.label != nil })?.label {
                scan.insert(lead.rawValue, at: 0)
            }
        }
        let clipped = onlyVisible || page.reachedReadLimit || page.messages.count > Self.rowLimit
        // An attachment or an empty row at the read limit provides no
        // evidence that the first number wasn't preceded by a hidden label.
        let firstText = clipped ? texts.firstIndex(where: { !$0.isEmpty }) : nil
        let sensitive: [NSRange]
        if !lookBehind.complete {
            // An earlier label or private-key header may span all omitted
            // context. Use the normal masking and fingerprint retention.
            let length = scan.reduce(0) { $0 + $1.utf16.count + 1 } - 1
            sensitive = length > 0 ? [NSRange(location: 0, length: length)] : []
        } else {
            sensitive = previouslyChecked?.digest == digest && prefix.isEmpty && scan.count == texts.count
                ? [] : redactions.sensitiveRanges(in: scan, using: privacy.sensitiveRanges(in:))
        }
        var remaining = sensitive[...]
        let priorMasks = MaskIndex(recentMasks, rows: rows)
        var offset = scan.count > pageRows.count ? scan[0].utf16.count + 1 : 0
        if let index = precedingRow,
           let match = sensitive.first(where: { $0.location < offset - 1 && NSMaxRange($0) > offset }) {
            let text = scan[0]
            let part = NSIntersectionRange(match, NSRange(location: 0, length: text.utf16.count))
            // A match spanning the newline always ends at this row's edge.
            // Compaction or a previous redaction may have moved the value
            // in the retained text. A restored row uses the original bounds.
            let originalLength = prefix[index].originalUTF16Length
            if part.length <= originalLength || prefix[index].possibleCode != nil {
                let mask = prefix[index].possibleCode ??
                    SplitMask(part, in: text, originalLocation: originalLength - part.length)
                let id = prefix[index].hasStableID ? prefix[index].key : nil
                if prefix[index].masks.insert(mask).inserted {
                    recentMasks.append(.init(id: id, mask: mask, label: nil, length: originalLength,
                                             body: prefix[index].bodyDigest))
                }
            }
            prefix[index].possibleCode = nil
            prefix[index].hiddenLabel = PrivacyGuard.trailingLabel(in: text)
            prefix[index].redact(IndexSet(integersIn: part.location..<NSMaxRange(part)))
        }
        for (index, text) in zip(incoming.indices, pageTexts) {
            let id = incoming[index].hasStableID ? incoming[index].key : nil
            let range = NSRange(location: offset, length: incoming[index].originalUTF16Length)
            offset += range.length + 1
            // Ranges are sorted and disjoint. A spanning match remains at
            // the front until its last bubble has been processed.
            while let match = remaining.first, NSMaxRange(match) <= range.location { remaining.removeFirst() }
            var indices = IndexSet()
            var masks = priorMasks.matches(text, length: range.length, id: id)
            for mask in masks {
                indices.insert(integersIn: mask.range.location..<NSMaxRange(mask.range))
            }
            if firstText == pageTexts.startIndex + index, PrivacyGuard.isIsolatedCode(text) {
                indices.insert(integersIn: 0..<range.length)
                masks.insert(SplitMask(NSRange(location: 0, length: range.length), in: text))
            }
            var label: PrivacyGuard.TrailingLabel?
            for match in remaining {
                if match.location >= NSMaxRange(range) { break }
                let portion = NSIntersectionRange(range, match)
                guard portion.length > 0 else { continue }
                let local = NSRange(location: portion.location - range.location, length: portion.length)
                indices.insert(integersIn: local.location..<NSMaxRange(local))
                if portion != match {
                    masks.insert(SplitMask(local, in: text))
                    if match.location < range.location, id != nil {
                        let position = index + scan.count - pageRows.count
                        if let previous = scan[..<position].last(where: { !$0.isEmpty }) {
                            label = PrivacyGuard.trailingLabel(in: previous)
                        }
                    }
                }
            }
            if !masks.isEmpty {
                let body = incoming[index].concealedBody ?? SHA256.hash(data: Data(text.utf8))
                incoming[index].concealedBody = body
                for mask in masks where !priorMasks.contains(mask, id: id, length: range.length, body: body) {
                    recentMasks.append(.init(id: id, mask: mask, label: label, length: range.length, body: body))
                }
            }
            incoming[index].masks = masks
            if incoming[index].text.isEmpty || !indices.isEmpty {
                if !onlyVisible, incoming[index].sentAt != nil, index < incoming.count - 1 {
                    if incoming[index].text.isEmpty {
                        incoming[index].rememberEnding(of: text)
                    } else {
                        incoming[index].hiddenLabel = PrivacyGuard.trailingLabel(in: text)
                    }
                }
                incoming[index].redact(indices)
            }
        }
        if recentMasks.count > Self.rowLimit * 2 {
            recentMasks.removeFirst(recentMasks.count - Self.rowLimit * 2)
        }
        var limited = page.reachedReadLimit || prefix.count + incoming.count > Self.rowLimit || page.messages.count > Self.rowLimit
        if !prefix.isEmpty { incoming = Array((prefix + incoming).suffix(Self.rowLimit)) }
        let clear = sensitive.isEmpty && !incoming.contains(where: { !$0.masks.isEmpty }) &&
            !page.reachedReadLimit && page.messages.count <= Self.rowLimit
        permitsDetailsImage = onlyVisible && clear
        checkedPage = clear && pageRows.last(where: withinWindow)?.author.isIncoming == true
            ? CheckedPage(digest: digest) : nil
        let eligible = incoming.filter {
            (!$0.text.isEmpty || $0.exceedsStyleBudget) && (onlyVisible || ($0.sentAt ?? $0.firstSeen) >= cutoff)
        }
        if onlyVisible {
            // No alignment is performed in this mode. Only split masks
            // have a use beyond the current page.
            incoming.removeAll { $0.masks.isEmpty }
            for index in incoming.indices { incoming[index].text = "" }
        } else {
            for index in incoming.indices {
                let carry = index < incoming.count - 1 && incoming[index].sentAt != nil
                incoming[index].compact(canCarry: carry, limit: limit)
            }
        }
        rows = incoming
        var participants: [String: Int] = [:]
        var parts: [String] = []
        var kept: [Turn] = []
        var samples: [Turn] = []
        var sampleBudget = limit
        var left = limit
        var targetKey: String?
        var hasUndated = false
        for row in eligible.reversed() {
            let speaker: String
            switch row.author {
            case .me:
                // Keep style samples local. An outgoing post, even a very
                // long one, must never push the reply target out of the chat.
                if row.exceedsStyleBudget { sampleBudget = -1; continue }
                if settings.matchMyStyle, sampleBudget >= row.text.count, samples.count < 60 {
                    samples.append(Turn(text: row.text, author: .me))
                }
                sampleBudget -= row.text.count + 1
                continue
            case .other: speaker = "[Other] "
            case .unknown: continue
            case .participant(let key):
                if participants[key] == nil { participants[key] = participants.count + 1 }
                speaker = "[Speaker \(participants[key]!)] "
            }
            if targetKey == nil {
                // Direct and Messages can repeat the same text within a
                // single timestamp. Count only occurrences of this exact row.
                let occurrence = row.hasStableID ? 1 : eligible.count { $0.key == row.key && $0.media == row.media }
                // The same anonymous speaker number may be assigned to a
                // different participant when the host corrects a heading.
                let sender: String
                if case .participant(let digest) = row.author { sender = digest } else { sender = "" }
                targetKey = "\(sender)\u{0}\(row.media?.rawValue ?? 0)\u{0}\(occurrence)\u{0}" + row.key
            }
            let line = speaker + row.text
            sampleBudget -= line.count + 1
            if line.count > left {
                limited = true
                if parts.isEmpty {
                    parts.append(speaker + "…" + row.text.suffix(max(0, left - speaker.count - 1)))
                    hasUndated = row.sentAt == nil
                }
                break
            }
            parts.append(line)
            kept.append(Turn(text: row.text, author: row.author, media: row.media))
            left -= line.count + 1
            hasUndated = hasUndated || row.sentAt == nil
        }
        let summary = ContextSummary(messageCount: parts.count, includesUndated: hasUndated, isScreenText: false, limited: limited)
        let text = parts.reversed().joined(separator: "\n")
        // Only complete, in-budget rows with structural sender metadata can influence personal style.
        turns = kept.reversed()
        samples.reverse()
        // New incoming messages rarely change the user's style. Include
        // boundaries so that one multiline post and two posts stay distinct.
        let style = samples.isEmpty ? "" : ChangeDetector.fingerprint(
            samples.map { "\($0.text.utf8.count):\($0.text)" }.joined())
        let usePhrases = settings.matchMyStyle && settings.continueWhileTyping && settings.instantSuggestions
        if style != styleFingerprint { voice = PersonalVoice(turns: samples) }
        if style != styleFingerprint || usePhrases != usingPhrases {
            familiarPhrases = usePhrases ? InstantSuggestions.repeatedPhrases(in: samples) : []
            styleFingerprint = style
            usingPhrases = usePhrases
        }
        // An identically worded message can be a new turn. Keep the local row
        // identity in the acceptance token's context, never in the model input.
        let tailKey = targetKey.map(ChangeDetector.fingerprint) ?? ""
        incomingID = targetKey == nil ? nil : tailKey
        var direction = "page"
        if latestIsOutgoing, let lastPost {
            // A second send also invalidates a manual suggestion. Use only
            // metadata here, including when style matching is disabled.
            let revision = lastPost.id ?? "\(lastPost.sentAt?.timeIntervalSince1970 ?? 0):\(pageRows.count { $0.author == .me })"
            direction = "answered:" + revision
        }
        textFingerprint = ChangeDetector.fingerprint(direction + "\u{0}" + tailKey + "\u{0}" + style + "\u{0}" + text)
        // A byte-identical page can still age out, or a future timestamp can enter the interval.
        if onlyVisible || !pageRows.contains(where: { ($0.sentAt ?? now) > now.addingTimeInterval(60) }) {
            let oldest = eligible.lazy.map { $0.sentAt ?? $0.firstSeen }.min() ?? now
            // Direction can depend on a sent row even when style is disabled.
            let firstExpiry = min(oldest, lastEligible?.sentAt ?? oldest)
            let until = onlyVisible ? Date.distantFuture : firstExpiry.addingTimeInterval(settings.window)
            let interval = now...max(now, until)
            pageCache = (digest, settings, interval, text, summary)
            if page.verifyUnchanged != nil, !onlyVisible, pageRows.allSatisfy({ $0.sentAt != nil }) {
                verifiedInterval = interval
            }
        }
        return (text, summary)
    }
}
