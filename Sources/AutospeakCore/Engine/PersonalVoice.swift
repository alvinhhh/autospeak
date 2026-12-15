import Foundation

/// A small, per-conversation style profile. Only the host's sender annotations count.
/// All cues passed to the model come from counters or fixed phrases.
public struct PersonalVoice: Equatable, Sendable {
    public private(set) var sampleCount = 0
    private var lowercase = 0, uppercase = 0, words = 0
    private var questions = 0, questionMarks = 0, periods = 0, exclamations = 0
    private var abbreviatedYou = 0, longYou = 0
    private var spellings: [Int: Int] = [:]
    private var signoffs: [Int: [Character: Int]] = [:]

    init(turns: [ConversationHistory.Turn] = []) {
        for turn in turns.reversed() where turn.author == .me {
            let text = turn.text
            guard !text.isEmpty, text.utf8.count <= 500, !text.contains("[REDACTED]"),
                  !text.contains("://"), text.first != ">", text.first != "/" else { continue }
            let tokens = Self.tokens(text)
            guard let first = tokens.first, let letter = text.first(where: \.isLetter) else { continue }
            sampleCount += 1
            if letter.isLowercase { lowercase += 1 }
            if letter.isUppercase { uppercase += 1 }
            if text.last == "." { periods += 1 }
            if text.last == "!" { exclamations += 1 }
            if text.last == "?" { questionMarks += 1 }
            if text.last == "?" || Self.questionWords.contains(first) { questions += 1 }
            if tokens.contains("u") { abbreviatedYou += 1 }
            if tokens.contains("you") { longYou += 1 }
            words += tokens.count
            if tokens.count <= 10 {
                let key = tokens.joined(separator: " ").hashValue
                spellings[key, default: 0] += 1
                if let last = text.last, Self.commonEmoji.contains(last) {
                    signoffs[key, default: [:]][last, default: 0] += 1
                }
            }
            if sampleCount == 40 { break }
        }
    }

    private static let questionWords: Set<String> = ["what", "when", "why", "how", "who", "which", "where", "can", "could", "would", "did", "are", "do"]
    private static let commonEmoji: Set<Character> = ["😂", "😅", "😊", "😭", "🤣", "💀", "❤️", "👍", "🙌", "🙏", "🎉", "✨", "🫶"]
    static func tokens(_ string: String) -> [String] {
        string.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private var likesAbbreviations: Bool { abbreviatedYou >= 2 && abbreviatedYou > longYou * 2 }
    private var omitsQuestionMarks: Bool { questions >= 2 && questionMarks * 3 < questions }
    private var tendsLowercase: Bool { lowercase >= 2 && lowercase >= uppercase * 2 }
    private var tendsUppercase: Bool { uppercase >= 2 && uppercase >= lowercase * 2 }
    var brief: Bool { sampleCount >= 3 && words <= 4 * sampleCount }

    var modelGuidance: String? {
        guard sampleCount > 0 else { return nil }
        var cues: [String] = ["usually about \(max(1, words / sampleCount)) words"]
        if tendsLowercase { cues.append("lowercase starts") }
        if tendsUppercase { cues.append("capitalized starts") }
        if likesAbbreviations { cues.append("u for you") }
        if omitsQuestionMarks { cues.append("often skips question marks") }
        if periods * 2 > sampleCount { cues.append("uses periods") }
        if exclamations * 3 >= sampleCount { cues.append("uses exclamation marks") }
        return cues.joined(separator: ", ")
    }

    /// Rank only independently generated options. Untrusted text cannot add a new answer.
    func ranked(_ options: [String]) -> [String] {
        guard !spellings.isEmpty else { return options }
        var scored: [(String, Int)] = []
        for option in options {
            let form = Self.tokens(option).joined(separator: " ")
            let score = max(spellings[form.hashValue, default: 0],
                            spellings[form.replacingOccurrences(of: "you", with: "u").hashValue, default: 0])
            scored.append((option, score))
        }
        return scored.sorted { $0.1 > $1.1 }.map { $0.0 }
    }

    func render(_ option: String, persona: ReplyPersonaStyle, suffix: Bool = false) -> String {
        var text = option
        if likesAbbreviations {
            text = text.split(separator: " ", omittingEmptySubsequences: false)
                .map { word in
                    if word == "you" { return "u" }
                    if word == "you?" { return "u?" }
                    return String(word)
                }.joined(separator: " ")
        }
        if text.last == "?" {
            if omitsQuestionMarks { text.removeLast() }
        } else if !text.isEmpty, text.last?.isLetter == true {
            if sampleCount >= 2 && exclamations * 2 >= sampleCount { text.append("!") }
            else if sampleCount >= 2 && periods * 2 > sampleCount { text.append(".") }
        }
        if !suffix && (tendsUppercase || (!tendsLowercase && persona == .naturalFriendly)) {
            text = text.prefix(1).uppercased() + text.dropFirst()
        }
        // Keep emoji tied to the same expression. A laugh from a joke should
        // never turn up in an unrelated reply.
        if !suffix, !signoffs.isEmpty {
            let key = Self.tokens(text).joined(separator: " ").hashValue
            if let top = signoffs[key]?.max(by: { $0.value < $1.value }), top.value >= 2,
               top.value * 2 > spellings[key, default: 0] {
                text += " " + String(top.key)
            }
        }
        return text
    }
}
