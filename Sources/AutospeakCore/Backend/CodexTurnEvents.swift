import Foundation

/// Reads the CLI's JSON Lines protocol. An item alone isn't a successful turn.
/// Unexpected or oversized streams can't publish a result.
struct CodexTurnEvents {
    private var line = Data()
    private static let maxBytes = 1_048_576
    private var budget = Self.maxBytes
    private var started = false
    private var response: String?
    private let deadline: ContinuousClock.Instant?

    init(deadline: ContinuousClock.Instant? = nil) {
        self.deadline = deadline
    }

    /// A file-only CLI leaves stdout empty. Even a partial or rejected
    /// event stream commits the request to the JSON Lines protocol.
    var isEmpty: Bool { budget == Self.maxBytes }

    mutating func append(_ chunk: ArraySlice<UInt8>) -> Data? {
        guard budget > 0, chunk.count <= budget else { budget = 0; return nil }
        budget -= chunk.count
        var rest = chunk
        while !rest.isEmpty {
            let end = rest.firstIndex(of: 10) ?? rest.endIndex
            guard line.count + (end - rest.startIndex) <= 262_144 else { budget = 0; return nil }
            line.append(contentsOf: rest[..<end])
            guard end != rest.endIndex else { break }
            rest = rest[(end + 1)...]
            guard !line.isEmpty else { continue }
            guard let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let kind = event["type"] as? String else { budget = 0; return nil }
            line.removeAll(keepingCapacity: true)
            switch kind {
            case "thread.started" where !started: break
            case "turn.started" where !started: started = true
            case "item.started", "item.completed", "item.updated":
                guard let item = event["item"] as? [String: Any],
                      let type = item["type"] as? String else { budget = 0; return nil }
                if type == "reasoning" { continue }
                guard type == "agent_message", started else { budget = 0; return nil }
                if kind == "item.completed" {
                    guard response == nil, let text = item["text"] as? String else { budget = 0; return nil }
                    response = text
                }
            case "turn.completed" where started:
                budget = 0
                if let deadline, .now >= deadline { return nil }
                return response.map { Data($0.utf8) }
            default:
                budget = 0
                return nil
            }
        }
        return nil
    }
}
