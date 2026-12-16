import Foundation

public final class MockSuggestionBackend: SuggestionBackend, Sendable {
    public typealias Override = @Sendable (SuggestionRequest) async throws -> SuggestionBundle
    private let delay: UInt64
    private let override: Override?

    public init(simulatedDelayNanoseconds: UInt64 = 0, override: Override? = nil) {
        delay = simulatedDelayNanoseconds
        self.override = override
    }

    public func generateSuggestions(for request: SuggestionRequest) async throws -> SuggestionBundle {
        try await Task.sleep(nanoseconds: delay)
        if let override { return try await override(request) }
        let words = Set(((request.userSteeringPrompt ?? "") + " " + request.ocrTranscript).lowercased().split { !$0.isLetter }.map(String.init))
        let summary: String
        var replies: [String]
        let glossary = [("nerfed","Made weaker in a game update."), ("cooked","In serious trouble."), ("mid","Unimpressive or average."), ("pr","A pull request proposes a code change."), ("benchmark","A repeatable performance measurement.")]
        if !words.isDisjoint(with: ["nerfed","cooked","mid","gaming"]) {
            summary = "The group is talking about how the game feels."
            replies = ["yeah that feels rough", "what changed this patch?", "guess we need a new strat", "fair enough", "catch you next game"]
        } else if !words.isDisjoint(with: ["ramen","dinner","plans"]) {
            summary = "The group is making dinner plans."
            replies = ["ramen sounds good", "what time works?", "i’m in if there are noodles", "count me in", "i’ll catch the next one"]
        } else if !words.isDisjoint(with: ["pr","benchmark","review"]) {
            summary = "The team is discussing a change and how to check it."
            replies = ["i can take a look", "how did the benchmark go?", "let’s check the numbers", "sounds good", "i’ll follow up tomorrow"]
        } else {
            summary = "Someone is sharing an update."
            replies = ["yeah i get that", "how did it go?", "keep me posted", "makes sense", "talk soon"]
        }
        var answer: String?
        if request.mode == .steerOrAsk {
            if !words.isDisjoint(with: ["decline","exit","leave"]) { replies.swapAt(0,4) }
            else if !words.isDisjoint(with: ["ask","curious","question"]) { replies.swapAt(0,1) }
            answer = glossary.first { (request.userSteeringPrompt ?? "").lowercased().contains($0.0) }?.1 ?? "You could say “\(replies[0])”."
        }
        func id(_ index: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", index))! }
        let count = request.mode == .ambientGhost ? 3 : request.mode == .moreDetails ? 5 : 4
        if let draft = request.draftPrefix {
            replies = ["if that works", "later today", "when you have time", "tomorrow", "after that"].map { draft + " " + $0 }
        } else if request.app == .discord, request.mode == .ambientGhost {
            // Keep both a plain and an emoji edit available in the live simulation.
            replies[1] = "that was wild 😭"
        }
        return SuggestionBundle(suggestions: replies.prefix(count).enumerated().map { ReplySuggestion(id: id($0.offset), text: $0.element, tone: "casual") }, topicSummary: summary, terms: glossary.enumerated().compactMap {
            words.contains($0.element.0) ? TermExplanation(id: id(10 + $0.offset), term: $0.element.0, explanation: $0.element.1) : nil
        }, answerToUserQuestion: answer)
    }
}
