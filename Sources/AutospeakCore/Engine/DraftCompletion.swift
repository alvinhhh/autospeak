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

    struct Prefix {
        let original: String
        let text: String
        let endsInWhitespace: Bool

        init(_ draft: String) {
            original = draft
            text = PromptSanitizer.sanitizeSingleLinePreserveEmoji(draft)
            endsInWhitespace = PromptSanitizer.endsInSpace(draft)
        }

        func suffix(of completion: String) -> String? {
            guard !text.isEmpty else { return nil }
            let full = PromptSanitizer.sanitizeSingleLinePreserveEmoji(completion)
            // A byte match can end inside an emoji or combining sequence.
            // Only use it at a grapheme boundary. Equivalent spellings such
            // as precomposed and decomposed accents still match by character.
            var tail: Substring
            if let end = full.utf8.index(full.utf8.startIndex, offsetBy: text.utf8.count, limitedBy: full.utf8.endIndex),
               full.utf8[..<end].elementsEqual(text.utf8), let boundary = String.Index(end, within: full) {
                tail = full[boundary...]
            } else {
                guard full.starts(with: text) else { return nil }
                tail = full.dropFirst(text.count)
            }
            if endsInWhitespace {
                guard tail.first?.isWhitespace == true else { return nil }
                tail = tail.drop(while: \.isWhitespace)
            } else if tail.first?.isCased == true, text.last?.isCased == true, restartsWordOrPhrase(tail) {
                return nil
            }
            guard !tail.isEmpty, tail.utf16.count <= ReplySuggestion.maximumInsertionUTF16Count else { return nil }
            // Providers check the whole suggestion. If the editor kept any
            // extra spaces or hidden characters, check that exact join too.
            if !full[..<tail.startIndex].utf8.elementsEqual(original.utf8) {
                let inserted = original + tail
                guard !original.contains(where: \.isNewline),
                      PromptSanitizer.sanitizeSingleLinePreserveEmoji(inserted) == full,
                      !PrivacyGuard().containsSensitivePatterns(in: inserted) else { return nil }
            }
            return String(tail)
        }

        private func restartsWordOrPhrase(_ tail: Substring) -> Bool {
            // A provider can restart the entire phrase ("see yousee you soon")
            // or just its last contraction ("I can'tcan't wait").
            if text.contains(" "), let match = tail.range(of: text, options: [.anchored, .caseInsensitive]),
               match.upperBound == tail.endIndex || tail[match.upperBound].isWhitespace ||
                tail[match.upperBound].isPunctuation { return true }

            // Leave ordinary partial words and repeats like "haha" alone.
            func inWord(_ c: Character) -> Bool { c.isLetter || c == "'" || c == "’" }
            let token = tail.prefix(while: inWord)
            guard let end = token.lastIndex(where: \.isLetter) else { return false }
            let next = token[...end]
            guard next.contains("'") || next.contains("’") else { return false }
            let start = text.lastIndex(where: { !inWord($0) }).map { text.index(after: $0) } ?? text.startIndex
            func normalized(_ word: Substring) -> String {
                word.lowercased().replacingOccurrences(of: "’", with: "'")
            }
            return normalized(text[start...].drop(while: { !$0.isLetter })) == normalized(next)
        }
    }

    // Draft entries contain endings only. Join each one to the verified
    // beginning as needed, without manufacturing intermediate suggestions.
    struct Candidates {
        let bundle: SuggestionBundle
        let beginning: String
        let prefix: Prefix

        private func suffix(_ item: ReplySuggestion) -> String? {
            prefix.suffix(of: beginning.isEmpty ? item.text : beginning + item.text)
        }

        var hasMatch: Bool {
            bundle.suggestions.contains { suffix($0) != nil }
        }

        var continuations: SuggestionBundle {
            var seen = Set<String>()
            let replies = bundle.suggestions.compactMap { item -> ReplySuggestion? in
                guard let tail = suffix(item), seen.insert(tail).inserted else { return nil }
                return ReplySuggestion(text: tail, tone: item.tone)
            }
            return SuggestionBundle(suggestions: replies, topicSummary: bundle.topicSummary,
                                    terms: bundle.terms, answerToUserQuestion: bundle.answerToUserQuestion)
        }
    }

    static func continuations(_ bundle: SuggestionBundle, after draft: String) -> SuggestionBundle {
        Candidates(bundle: bundle, beginning: "", prefix: Prefix(draft)).continuations
    }

    public static func cleanInsertion(_ text: String, continuing: Bool) -> String {
        let value = PromptSanitizer.sanitizeSingleLinePreserveEmoji(text)
        return continuing && text.first?.isWhitespace == true && !value.isEmpty ? " " + value : value
    }
}
