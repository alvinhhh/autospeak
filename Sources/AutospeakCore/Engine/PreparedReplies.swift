import Foundation

/// One reply set per conversation. Retain no screenshots, drafts, page readers,
/// titles or message history here. A running request owns its own input.
@MainActor final class PreparedReplies {
    struct Ticket: Sendable {
        let chat: String
        let revision: String
        let expires: Date
        var checkedPage: ConversationHistory.CheckedPage?

        func matches(_ other: Ticket) -> Bool {
            chat == other.chat && revision == other.revision
        }
    }

    private struct Ready {
        let ticket: Ticket
        let replies: SuggestionBundle
    }

    private struct Answer {
        let chat: String
        let incoming: String
        let expires: Date
        let tentative: Bool
    }

    private struct Pending {
        let id: UInt64
        let ticket: Ticket
        let task: Task<SuggestionBundle, Error>
        var away: Bool
        var started: Bool
    }

    private var recent: [Ready] = []
    private var answered: [Answer] = []
    private var pending: Pending?
    private var nextID: UInt64 = 0
    private var expiry: Task<Void, Never>?
    private var deadline: Date?
    private let clock: @Sendable () -> Date
    static let capacity = 8
    static let lifetime: TimeInterval = 300

    init(clock: @escaping @Sendable () -> Date) { self.clock = clock }

    deinit {
        expiry?.cancel()
        pending?.task.cancel()
    }

    /// Replacing the last incoming turn invalidates any earlier work, even
    /// if the host later shows an older version of the same conversation.
    func observe(chat: String, revision: String?) {
        if let pending, pending.ticket.chat == chat && pending.ticket.revision != revision {
            cancelPending()
        }
        if recent.contains(where: { $0.ticket.chat == chat && $0.ticket.revision != revision }) {
            recent.removeAll { $0.ticket.chat == chat }
            scheduleExpiry()
        }
    }

    /// The composer patch must be acquired even when instant suggestions
    /// are disabled. Work can finish during this same fresh page read.
    func mayRestore(chat: String) -> Bool {
        pending?.ticket.chat == chat || recent.contains { $0.ticket.chat == chat }
    }

    func checkedPage(for chat: String) -> ConversationHistory.CheckedPage? {
        if let job = pending, job.ticket.chat == chat, job.ticket.expires > clock() { return job.ticket.checkedPage }
        guard let entry = recent.first(where: { $0.ticket.chat == chat }), entry.ticket.expires > clock() else { return nil }
        return entry.ticket.checkedPage
    }

    /// A transiently missing sent bubble must not turn an answered post
    /// back into a target. These entries hold only opaque identities.
    func markAnswered(chat: String, incoming: String, confirmBy: Date? = nil) {
        observe(chat: chat, revision: nil)
        let now = clock()
        if answered.contains(where: { $0.chat == chat && $0.incoming == incoming && $0.expires > now &&
            (!$0.tentative || confirmBy != nil) }) { return }
        answered.removeAll { $0.chat == chat }
        if answered.count >= Self.capacity { answered.removeFirst() }
        answered.append(.init(chat: chat, incoming: incoming, expires: confirmBy ?? now.addingTimeInterval(Self.lifetime),
                              tentative: confirmBy != nil))
        scheduleExpiry()
    }

    func isAnswered(chat: String, incoming: String) -> Bool {
        answered.contains { $0.chat == chat && $0.incoming == incoming && $0.expires > clock() }
    }

    func store(_ bundle: SuggestionBundle, for ticket: Ticket) {
        guard !bundle.suggestions.isEmpty, ticket.expires > clock() else { return }
        recent.removeAll { $0.ticket.chat == ticket.chat }
        if recent.count >= Self.capacity { recent.removeFirst() }
        recent.append(.init(ticket: ticket, replies: .init(suggestions: bundle.suggestions)))
        scheduleExpiry()
    }

    func ready(for ticket: Ticket) -> SuggestionBundle? {
        guard let index = recent.firstIndex(where: { $0.ticket.matches(ticket) }) else { return nil }
        let item = recent[index]
        guard item.ticket.expires > clock() else { return nil }
        // Refresh eviction order only. A busy conversation must still age out.
        if index != recent.count - 1 { recent.append(recent.remove(at: index)) }
        return item.replies
    }

    /// The foreground can rejoin the same work after a fresh read. It will
    /// verify the editor and conversation once more after the model finishes.
    func rejoin(_ ticket: Ticket) -> Task<SuggestionBundle, Error>? {
        guard let job = pending, job.away, job.ticket.matches(ticket), job.ticket.expires > clock() else { return nil }
        pending?.away = false
        scheduleExpiry()
        return job.task
    }

    /// At most one job can be in flight. Only an on-device job for a
    /// previously verified turn may start after leaving the foreground.
    func start(_ ticket: Ticket, provider: any SuggestionBackend, request: SuggestionRequest,
               localDelay: Duration? = nil, permitsBackgroundStart: (@MainActor () -> Bool)? = nil,
               didStart: (@MainActor () -> Void)? = nil) -> Task<SuggestionBundle, Error> {
        cancelPending()
        nextID &+= 1
        let id = nextID
        let task = Task { @MainActor [weak self] in
            defer { self?.finish(id: id) }
            if let localDelay { try await Task.sleep(for: localDelay) }
            try Task.checkCancellation()
            guard self?.pending?.id == id, let now = self?.clock(), ticket.expires > now else { throw CancellationError() }
            if self?.pending?.away == true, permitsBackgroundStart?() != true { throw CancellationError() }
            self?.pending?.started = true
            didStart?()
            let result = try await provider.generateSuggestions(for: request)
            try Task.checkCancellation()
            if self?.pending?.id == id, self?.pending?.away == true {
                self?.store(result, for: ticket)
            }
            return result
        }
        pending = Pending(id: id, ticket: ticket, task: task, away: localDelay != nil, started: false)
        scheduleExpiry()
        return task
    }

    private func finish(id: UInt64) {
        if pending?.id == id {
            pending = nil
            scheduleExpiry()
        }
    }

    func leave() {
        guard let job = pending, job.started, !job.away, job.ticket.expires > clock() else { return }
        pending?.away = true
        scheduleExpiry()
    }

    func interruptForeground() {
        if pending?.away == false { cancelPending() }
    }

    func cancelPending() {
        guard let job = pending else { return }
        pending = nil
        job.task.cancel()
        scheduleExpiry()
    }

    func clear() {
        recent.removeAll()
        answered.removeAll()
        pending?.task.cancel()
        pending = nil
        expiry?.cancel()
        expiry = nil
        deadline = nil
    }

    func trim() {
        recent.removeAll()
        if pending?.away == true { cancelPending() }
        scheduleExpiry()
    }

    /// A single timer also releases replies while the app has no focused
    /// editor. Reading a reply never extends the retention window.
    private func scheduleExpiry() {
        var next = recent.map(\.ticket.expires).min()
        if let answer = answered.map(\.expires).min() { next = min(next ?? answer, answer) }
        if let job = pending, job.away { next = min(next ?? job.ticket.expires, job.ticket.expires) }
        guard next != deadline else { return }
        deadline = next
        expiry?.cancel()
        guard let next else { expiry = nil; return }
        let delay = min(Self.lifetime, max(0, next.timeIntervalSince(clock())))
        expiry = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            let now = self.clock()
            self.deadline = nil
            self.recent.removeAll { $0.ticket.expires <= now }
            self.answered.removeAll { $0.expires <= now }
            if let pending = self.pending, pending.away, pending.ticket.expires <= now {
                self.cancelPending()
            }
            self.scheduleExpiry()
        }
    }
}
