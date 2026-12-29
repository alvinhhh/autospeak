import Foundation

enum DraftJoin {
    private static let unspacedLetters = try? NSRegularExpression(
        pattern: #"\A[\p{scx=Han}\p{scx=Hiragana}\p{scx=Katakana}\p{M}]+\z"#)

    static func suppressesAlternative(after prefix: String, ending: String) -> Bool {
        guard let last = prefix.last, last.isLetter,
              let first = ending.first, first.isLetter else { return false }

        // Latin partial words retain the guard without regex work.
        if last.isASCII || first.isASCII { return true }
        // Keep the original guard if ICU lacks script-extension support.
        guard let unspacedLetters else { return true }
        let boundary = String(last)
        guard unspacedLetters.firstMatch(in: boundary,
            range: NSRange(boundary.startIndex..., in: boundary)) != nil else { return true }

        // Check the whole opening run so mixed spellings such as パizza fail.
        let initialLetters = String(ending.prefix { $0.isLetter })
        return unspacedLetters.firstMatch(in: initialLetters,
            range: NSRange(initialLetters.startIndex..., in: initialLetters)) == nil
    }
}
