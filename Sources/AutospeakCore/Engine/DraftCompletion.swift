import Foundation

public enum DraftCompletion {
    public static let maximumLength = 1_000

    public static func canComplete(_ draft: String) -> Bool {
        guard !draft.isEmpty, draft.utf16.count <= maximumLength,
              !draft.contains(where: \.isNewline),
              !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !PrivacyGuard().containsSensitivePatterns(in: draft) else { return false }
        return true
    }

    /// The model echoes the user's prefix. Strip it locally, preserving the boundary space
    /// (or lack of one for a partial word). A rewrite must never become an insertion.
    public static func suffix(of completion: String, after draft: String) -> String? {
        Prefix(draft).suffix(of: completion)
    }

    private struct Prefix {
        let text: String
        let length: Int
        let endsInWhitespace: Bool

        init(_ draft: String) {
            text = PromptSanitizer.sanitizeSingleLinePreserveEmoji(draft)
            length = text.count
            endsInWhitespace = draft.last?.isWhitespace == true
        }

        func suffix(of completion: String) -> String? {
            guard !text.isEmpty else { return nil }
            let full = PromptSanitizer.sanitizeSingleLinePreserveEmoji(completion)
            guard full.starts(with: text) else { return nil }
            var tail = full.dropFirst(length)
            if endsInWhitespace {
                guard tail.first?.isWhitespace == true else { return nil }
                tail = tail.drop(while: \.isWhitespace)
            }
            return tail.isEmpty ? nil : String(tail)
        }
    }

    static func continuations(_ bundle: SuggestionBundle, after draft: String) -> SuggestionBundle {
        let prefix = Prefix(draft)
        var seen = Set<String>()
        let replies = bundle.suggestions.compactMap { item -> ReplySuggestion? in
            guard let tail = prefix.suffix(of: item.text), seen.insert(tail).inserted else { return nil }
            return ReplySuggestion(text: tail, tone: item.tone)
        }
        return SuggestionBundle(suggestions: replies, topicSummary: bundle.topicSummary,
                                terms: bundle.terms, answerToUserQuestion: bundle.answerToUserQuestion)
    }

    public static func cleanInsertion(_ text: String, continuing: Bool) -> String {
        let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(text)
        return continuing && text.first?.isWhitespace == true && !value.isEmpty ? " " + value : value
    }
}
