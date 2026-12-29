import XCTest
@testable import AutospeakCore

final class ProposalEndingTests: XCTestCase {
    private func suggestions(for draft: String) -> [String] {
        var config = AutospeakConfig()
        config.conversation.instantSuggestions = true
        config.conversation.continueWhileTyping = true
        config.conversation.matchMyStyle = false
        var history = ConversationHistory()
        let incoming = ChatMessage("want to grab coffee?", author: .other)
        _ = history.read(.init(transcript: "", page: .init(messages: [incoming])),
                         identity: "proposal-ending", now: Date(timeIntervalSince1970: 1_800_000_000),
                         settings: config.conversation)
        return InstantSuggestions.suggest(in: history, draft: draft, config: config)?.suggestions.map(\.text) ?? []
    }

    func testUnfinishedProposalComplementsDoNotReceiveClosingQuestions() {
        for proposal in ["How about we meet at", "What if we went to", "maybe we could go for a",
                         "What if we grab lunch at my", "How about we go back to your"] {
            for whitespace in ["", " ", "  \t"] {
                let draft = proposal + whitespace
                let replies = suggestions(for: draft)
                XCTAssertFalse(replies.contains { $0.hasSuffix(" instead?") }, draft.debugDescription)
                XCTAssertFalse(replies.contains { $0.hasSuffix(" if that works for you?") }, draft.debugDescription)
            }
        }
    }

    func testDanglingConjunctionsAndStartedConditionsDoNotReceiveClosingQuestions() {
        for proposal in ["How about we meet later and", "How about we meet later or",
                         "How about we meet later if", "How about we meet later if that works",
                         "How about we meet later if that works for you", "How about we meet later inst",
                         "What if we went tomorrow instead", "How about we", "Maybe we could grab"] {
            for whitespace in ["", " ", "  \t"] {
                let draft = proposal + whitespace
                let replies = suggestions(for: draft)
                XCTAssertFalse(replies.contains { $0.hasSuffix(" instead?") }, draft.debugDescription)
                XCTAssertFalse(replies.contains { $0.hasSuffix(" if that works for you?") }, draft.debugDescription)
            }
        }
    }

    func testCompleteProposalsKeepClosingQuestions() {
        for draft in ["How about we meet later", "maybe we could grab coffee",
                      "How about we do that", "What if we met at noon", "How about we meet then"] {
            let replies = suggestions(for: draft)
            XCTAssertTrue(replies.contains(draft + " instead?"), draft)
            XCTAssertTrue(replies.contains(draft + " if that works for you?"), draft)
        }
    }
}
