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
        let prefix = PromptSanitizer.sanitizeSingleLinePreserveEmoji(draft)
        let full = PromptSanitizer.sanitizeSingleLinePreserveEmoji(completion)
        guard !prefix.isEmpty, full.hasPrefix(prefix), full.count > prefix.count else { return nil }
        var tail = full.dropFirst(prefix.count)
        if draft.last?.isWhitespace == true {
            guard tail.first?.isWhitespace == true else { return nil }
            tail = tail.drop(while: \.isWhitespace)
        }
        return tail.isEmpty ? nil : String(tail)
    }

    static func continuations(_ bundle: SuggestionBundle, after draft: String) -> SuggestionBundle {
        var seen = Set<String>()
        let replies = bundle.suggestions.compactMap { item -> ReplySuggestion? in
            guard let tail = suffix(of: item.text, after: draft), seen.insert(tail).inserted else { return nil }
            return ReplySuggestion(text: tail, tone: item.tone)
        }
        return SuggestionBundle(suggestions: replies, topicSummary: bundle.topicSummary,
                                terms: bundle.terms, answerToUserQuestion: bundle.answerToUserQuestion)
    }

    public static func cleanInsertion(_ text: String, continuing: Bool) -> String {
        let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(text)
        return continuing && text.first == " " && !value.isEmpty ? " " + value : value
    }
}
