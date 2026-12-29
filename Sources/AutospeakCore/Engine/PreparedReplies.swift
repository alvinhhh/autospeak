import Foundation

/// One reply set per conversation. Retain no screenshots, drafts, page readers,
/// titles or message history here. A running request owns its own input.
@MainActor final class PreparedReplies {
    struct Ticket: Sendable {
        let chat: String
        let revision: String
        var expires: Date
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
        var ticket: Ticket
        let task: Task<SuggestionBundle, Error>
        var away: Bool
        var started: Bool
        var rejoined = false
        var preview: [ReplySuggestion]?

        var needsExpiry: Bool { away || rejoined }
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
        let now = clock()
        if let job = pending, job.ticket.chat == chat, job.ticket.expires > now, !job.task.isCancelled { return true }
        return recent.contains { $0.ticket.chat == chat && $0.ticket.expires > now }
    }

    func checkedPage(for chat: String) -> ConversationHistory.CheckedPage? {
        if let job = pending, job.ticket.chat == chat, job.ticket.expires > clock(), !job.task.isCancelled {
            return job.ticket.checkedPage
        }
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
        // A virtualized list can roll back more than one turn. Keep earlier
        // answers in this chat until their own expiry or capacity eviction.
        answered.removeAll { $0.expires <= now || ($0.chat == chat && $0.incoming == incoming) }
        if answered.count >= Self.capacity { answered.removeFirst() }
        answered.append(.init(chat: chat, incoming: incoming, expires: confirmBy ?? now.addingTimeInterval(Self.lifetime),
                              tentative: confirmBy != nil))
        scheduleExpiry()
    }

    func isAnswered(chat: String, incoming: String) -> Bool {
        answered.contains { $0.chat == chat && $0.incoming == incoming && $0.expires > clock() }
    }

    func store(_ bundle: SuggestionBundle, for ticket: Ticket) {
        let now = clock()
        guard !bundle.suggestions.isEmpty, ticket.expires > now else { return }
        recent.removeAll { $0.ticket.chat == ticket.chat || $0.ticket.expires <= now }
        if recent.count >= Self.capacity { recent.removeFirst() }
        recent.append(.init(ticket: ticket, replies: .init(suggestions: bundle.suggestions)))
        scheduleExpiry()
    }

    func ready(for ticket: Ticket) -> (replies: SuggestionBundle, expires: Date)? {
        guard let index = recent.firstIndex(where: { $0.ticket.matches(ticket) }) else { return nil }
        let item = recent[index]
        let end = min(item.ticket.expires, ticket.expires)
        guard end > clock() else { return nil }
        // Refresh eviction order only. A busy conversation must still age out.
        if index != recent.count - 1 { recent.append(recent.remove(at: index)) }
        return (item.replies, end)
    }

    /// The foreground can rejoin the same work after a fresh read. It will
    /// verify the editor and conversation once more after the model finishes.
    func rejoin(_ ticket: inout Ticket?) -> Task<SuggestionBundle, Error>? {
        guard let lookup = ticket, let job = pending, job.away, job.ticket.matches(lookup),
              !job.task.isCancelled else { return nil }
        // Both the running job and the caller's eventual cache write must
        // respect the original window, even across repeated app switches.
        let end = min(job.ticket.expires, lookup.expires)
        guard end > clock() else { return nil }
        ticket?.expires = end
        pending?.ticket.expires = end
        pending?.rejoined = true
        pending?.away = false
        scheduleExpiry()
        return job.task
    }

    private func canStart(_ id: UInt64) -> Bool {
        guard let pending, pending.id == id, !pending.task.isCancelled else { return false }
        return pending.ticket.expires > clock()
    }

    /// Only one job owns the pending slot. Only an on-device job for a
    /// previously verified turn may start after leaving the foreground.
    func start(_ ticket: Ticket, provider: any SuggestionBackend, request: SuggestionRequest,
               localDelay: Duration? = nil, permitsBackgroundStart: (@MainActor () -> Bool)? = nil,
               onAwayFailure: (@MainActor (Error) -> Void)? = nil,
               didStart: (@MainActor () -> Void)? = nil) -> Task<SuggestionBundle, Error> {
        cancelPending()
        nextID &+= 1
        let id = nextID
        let task = Task { @MainActor [weak self] in
            defer { self?.finish(id: id) }
            if let localDelay { try await Task.sleep(for: localDelay) }
            guard self?.canStart(id) == true else { throw CancellationError() }
            // Both callbacks can synchronously invalidate or replace this job.
            if self?.pending?.away == true {
                guard permitsBackgroundStart?() == true, self?.canStart(id) == true else { throw CancellationError() }
            }
            if let didStart {
                didStart()
                guard self?.canStart(id) == true else { throw CancellationError() }
            }
            self?.pending?.started = true
            let result: SuggestionBundle
            do {
                // The foreground can join or leave after submission. trim()
                // cancels the task based on who needs the reply at that time.
                result = try await provider.generateSuggestions(for: request)
            } catch {
                // A rejoined job has a foreground caller to handle its error.
                // Expired or cancelled work no longer owns the original input.
                if !(error is CancellationError), self?.canStart(id) == true, self?.pending?.away == true {
                    onAwayFailure?(error)
                }
                throw error
            }
            try Task.checkCancellation()
            guard let self, let current = self.pending, current.id == id,
                  !current.needsExpiry || current.ticket.expires > self.clock() else { throw CancellationError() }
            if current.away {
                self.store(result, for: current.ticket)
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

    func leave(preview: [ReplySuggestion]? = nil, verifiedFor ticket: Ticket? = nil) {
        guard let job = pending, !job.away else { return }
        guard job.started, job.ticket.expires > clock() else { cancelPending(); return }
        if let ticket, ticket.matches(job.ticket) {
            pending?.ticket.expires = min(job.ticket.expires, ticket.expires)
            pending?.preview = preview
        }
        pending?.away = true
        scheduleExpiry()
    }

    /// A preview belongs to a running request, never to the ready cache.
    /// Transfer it back only after rejoining that exact turn.
    func takePreview(for ticket: Ticket) -> [ReplySuggestion]? {
        guard let job = pending, job.rejoined, !job.away, !job.task.isCancelled,
              job.ticket.matches(ticket), min(job.ticket.expires, ticket.expires) > clock(),
              let preview = job.preview, !preview.isEmpty else { return nil }
        pending?.preview = nil
        return preview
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
        if let job = pending, job.needsExpiry { next = min(next ?? job.ticket.expires, job.ticket.expires) }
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
            if let pending = self.pending, pending.needsExpiry, pending.ticket.expires <= now {
                self.cancelPending()
            }
            self.scheduleExpiry()
        }
    }
}
