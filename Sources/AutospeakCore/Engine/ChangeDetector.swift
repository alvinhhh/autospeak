import CryptoKit
import Foundation

public enum ChangeDecision: Equatable, Sendable {
    case waiting, unchanged, trigger(transcriptHash: String)
}

public struct ChangeDetector: Sendable {
    public static let maxTrackedConversations = 32
    public static let maxHashesPerConversation = 64

    public private(set) var generationID: UInt64 = 0
    /// Opaque SHA-256 hash of the active conversation key (never stores raw window titles or URLs).
    private(set) var keyHash: String?
    private var candidate = ""
    private var since = Date.distantPast
    private var dispatched: [String: [String]] = [:]
    private var conversationOrder: [String] = []
    private var lastDispatch: Date?
    private(set) var readyAt: Date = .distantPast

    public init() {}

    public mutating func reset() {
        keyHash = nil
        candidate = ""
        dispatched.removeAll()
        conversationOrder.removeAll()
        invalidate()
    }

    public mutating func invalidate() { generationID += 1 }

    public mutating func onConversationChanged(_ conversationKey: String) {
        keyHash = Self.fingerprint(conversationKey)
        candidate = ""
        invalidate()
    }

    public mutating func evaluateCapture(conversationKey: String, rawTranscript: String, now: Date, config: AutospeakConfig) -> ChangeDecision {
        let hashedKey = Self.fingerprint(conversationKey)
        if keyHash != hashedKey {
            keyHash = hashedKey
            candidate = ""
            invalidate()
        }
        let normalized = stableScreenText(rawTranscript)
        guard !normalized.isEmpty else { candidate = ""; readyAt = .distantFuture; return .waiting }
        if normalized != candidate {
            candidate = normalized
            since = now
        }
        return decision(hash: Self.fingerprint(candidate), key: hashedKey, now: now, config: config)
    }

    /// Retry decisions and debounce must agree on which OCR changes are real.
    func stableScreenText(_ rawTranscript: String) -> String {
        let normalized = Self.normalizedTranscript(rawTranscript)
        if normalized != candidate, candidate.count >= 12, Self.oneEdit(candidate, normalized) { return candidate }
        return normalized
    }

    /// Accessibility text and drafts have exact boundaries, so even a one-character edit matters.
    mutating func evaluateFingerprint(_ hash: String, conversationKey: String, now: Date, config: AutospeakConfig) -> ChangeDecision {
        let hashedKey = Self.fingerprint(conversationKey)
        if keyHash != hashedKey { onConversationChanged(conversationKey) }
        if candidate != hash {
            candidate = hash
            since = now
        }
        return decision(hash: hash, key: hashedKey, now: now, config: config)
    }

    /// Begin the pause at the edit, not after rereading the entire page.
    /// A different transcript hash on the next read starts a new pause.
    mutating func beginDraft(_ hash: String, now: Date, config: AutospeakConfig) {
        candidate = hash
        since = now
        readyAt = earliestRequest(config)
    }

    func nextProviderStart(_ config: AutospeakConfig) -> Date {
        lastDispatch?.addingTimeInterval(config.minimumRequestIntervalSeconds) ?? .distantPast
    }

    private func earliestRequest(_ config: AutospeakConfig) -> Date {
        max(since.addingTimeInterval(config.debounceSeconds), nextProviderStart(config))
    }

    private mutating func decision(hash: String, key hashedKey: String, now: Date, config: AutospeakConfig) -> ChangeDecision {
        guard dispatched[hashedKey]?.contains(hash) != true else { return .unchanged }
        readyAt = earliestRequest(config)
        guard now >= readyAt else { return .waiting }
        invalidate()
        return .trigger(transcriptHash: hash)
    }

    mutating func restartDebounce() {
        candidate = ""
    }

    mutating func forgetCandidate(conversationKey: String, isScreenText: Bool) {
        forgetDispatched(conversationKey: conversationKey,
                         transcriptHash: isScreenText ? Self.fingerprint(candidate) : candidate)
    }

    static func normalizedTranscript(_ text: String) -> String {
        text.lowercased()
            .replacingOccurrences(of: #"(?m)^\s*(?:\d{1,2}:\d{2}(?:\s*[ap]m)?|typing[.…]*)\s*$"#, with: "", options: .regularExpression)
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func fingerprint(_ value: String) -> String {
        Data(SHA256.hash(data: Data(value.utf8))).base64EncodedString()
    }

    private static func oneEdit(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs), b = Array(rhs)
        guard abs(a.count - b.count) <= 1 else { return false }
        var i = 0, j = 0, differences = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] { i += 1; j += 1; continue }
            differences += 1
            if differences > 1 { return false }
            if a.count >= b.count { i += 1 }
            if b.count >= a.count { j += 1 }
        }
        return differences + a.count - i + b.count - j <= 1
    }

    public mutating func markRequestDispatched(transcriptHash: String, now: Date, applyCooldown: Bool = true) {
        if let keyHash {
            var list = dispatched[keyHash] ?? []
            if !list.contains(transcriptHash) {
                list.append(transcriptHash)
                if list.count > Self.maxHashesPerConversation {
                    list.removeFirst(list.count - Self.maxHashesPerConversation)
                }
                dispatched[keyHash] = list
            }
            conversationOrder.removeAll { $0 == keyHash }
            conversationOrder.append(keyHash)
            while conversationOrder.count > Self.maxTrackedConversations {
                let evicted = conversationOrder.removeFirst()
                dispatched.removeValue(forKey: evicted)
            }
        }
        if applyCooldown { lastDispatch = now }
    }

    /// Enforces retry cooldown after a transient failure without permanently marking the transcript as handled.
    public mutating func markRequestFailed(now: Date) {
        lastDispatch = now
    }

    /// Count a started request even if a focus change cancels the result.
    mutating func markRequestStarted(now: Date) {
        lastDispatch = now
    }

    /// Removes a specific transcript hash from dispatched history when no cached suggestion exists to restore on revisit.
    public mutating func forgetDispatched(conversationKey: String, transcriptHash: String) {
        let hashedKey = Self.fingerprint(conversationKey)
        dispatched[hashedKey]?.removeAll { $0 == transcriptHash }
    }
}
