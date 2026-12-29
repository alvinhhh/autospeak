import Foundation

/// A small, per-conversation style profile. Only the host's sender annotations count.
/// All cues passed to the model come from counters or fixed phrases.
public struct PersonalVoice: Equatable, Sendable {
    public private(set) var sampleCount = 0
    private var lowercase = 0, uppercase = 0
    private var wordSamples = 0, words = 0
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
            // Splitting on punctuation can count an entire sentence as one
            // word. Limit this estimate to cased scripts, even in mixed turns.
            if text.allSatisfy({ !$0.isLetter || $0.isUppercase || $0.isLowercase }) {
                wordSamples += 1
                words += tokens.count
            }
            if tokens.count <= 10 {
                let emoji = text.last.flatMap { Self.commonEmoji.contains($0) ? $0 : nil }
                let form = Self.expression(emoji == nil ? text : String(text.dropLast()))
                let key = form.hashValue
                spellings[key, default: 0] += 1
                if let emoji, Self.allows(emoji, after: form) {
                    signoffs[key, default: [:]][emoji, default: 0] += 1
                }
            }
            if sampleCount == 40 { break }
        }
    }

    private static let questionWords: Set<String> = ["what", "when", "why", "how", "who", "which", "where", "can", "could", "would", "did", "are", "do"]
    private static let commonEmoji: Set<Character> = ["😂", "😅", "😊", "😭", "🤣", "💀", "❤️", "👍", "🙌", "🙏", "🎉", "✨", "🫶"]

    // Only fold a single terminal stop or exclamation. Questions, quoted
    // expressions and replies already carrying an emoji stay distinct.
    private static func expression(_ text: String) -> String {
        var form = text.trimmingCharacters(in: .whitespaces).lowercased()
        if form.last == "." || form.last == "!" { form.removeLast() }
        return form.replacingOccurrences(of: "’", with: "'")
    }

    private static func allows(_ emoji: Character, after form: String) -> Bool {
        switch form {
        case "no worries", "no problem", "no prob", "np", "you're welcome":
            return "👍😊🫶".contains(emoji)
        case "thanks", "thank you", "thank u", "thanks so much", "thank you so much", "ty", "tysm", "thx":
            return "🙏❤️😊🫶".contains(emoji)
        case "congrats", "congratulations":
            return "🎉🙌✨❤️🫶".contains(emoji)
        case "haha", "hahaha", "lol", "lmao":
            return "😂🤣".contains(emoji)
        default:
            return false
        }
    }

    static func tokens(_ string: String) -> [String] {
        string.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private var likesAbbreviations: Bool { abbreviatedYou >= 2 && abbreviatedYou > longYou * 2 }
    private var omitsQuestionMarks: Bool { questions >= 2 && questionMarks * 3 < questions }
    private var tendsLowercase: Bool { lowercase >= 2 && lowercase >= uppercase * 2 }
    private var tendsUppercase: Bool { uppercase >= 2 && uppercase >= lowercase * 2 }
    var brief: Bool { wordSamples >= 3 && words <= 4 * wordSamples }

    var modelGuidance: String? {
        guard sampleCount > 0 else { return nil }
        var cues: [String] = []
        if wordSamples > 0 {
            let average = words / wordSamples
            let length = average == 1 ? "1 word" : "\(average) words"
            cues.append("usually about \(length)" + (wordSamples == sampleCount ? "" : " in spaced text"))
        }
        if tendsLowercase { cues.append("lowercase starts") }
        if tendsUppercase { cues.append("capitalized starts") }
        if likesAbbreviations { cues.append("u for you") }
        if omitsQuestionMarks { cues.append("often skips question marks") }
        if periods * 2 > sampleCount { cues.append("uses periods") }
        if exclamations * 3 >= sampleCount { cues.append("uses exclamation marks") }
        return cues.isEmpty ? nil : cues.joined(separator: ", ")
    }

    // These are interchangeable as standalone replies. Leave every other
    // option in its original slot, including other questions and opinions.
    private static let reassurance: Set<String> = ["no worries", "np", "no problem", "no prob"]
    private static let afterThanks = reassurance.union(["you're welcome", "anytime"])
    private static let variants: [Set<String>] = [
        ["of course", "ofc"],
        ["thanks", "thank you", "thank u", "ty", "thx"],
        ["thanks so much", "thank you so much", "tysm"],
        ["hey", "heyy", "hi", "hello", "yo", "heya"],
        ["good morning", "morning", "gm"],
        ["goodnight", "good night", "night", "gn"],
        ["congrats", "congratulations"],
        ["what time were you thinking?", "what time?"],
        ["where did you have in mind?", "where at?"],
        ["what's up?", "sup?"]
    ]

    func ranked(_ options: [String], replyingToThanks: Bool = false) -> [String] {
        guard !spellings.isEmpty, options.count > 1 else { return options }
        let forms = options.map(Self.expression)
        var result = options
        func rank(_ variants: Set<String>) {
            let slots = forms.indices.filter { variants.contains(forms[$0]) }
            guard slots.count > 1 else { return }
            let ranked = slots.sorted {
                spellings[forms[$0].hashValue, default: 0] > spellings[forms[$1].hashValue, default: 0]
            }
            for (slot, source) in zip(slots, ranked) { result[slot] = options[source] }
        }
        // "No worries" also answers an apology. "You're welcome" doesn't.
        rank(replyingToThanks ? Self.afterThanks : Self.reassurance)
        for variants in Self.variants { rank(variants) }
        return result
    }

    func render(_ option: String, persona: ReplyPersonaStyle, after prefix: String? = nil) -> String {
        var text = option
        if likesAbbreviations, option.contains("you") {
            text = option.split(separator: " ", omittingEmptySubsequences: false)
                .map { word in
                    // The first piece can finish a word in the editor ("ba" + "you").
                    if word.startIndex == option.startIndex, prefix?.last?.isWhitespace == false {
                        return String(word)
                    }
                    if word == "you" { return "u" }
                    if word == "you?" { return "u?" }
                    return String(word)
                }.joined(separator: " ")
        }
        // Match the chosen spelling before an omitted question mark can
        // turn a question into an apparent statement.
        let signoffForm = prefix == nil && !signoffs.isEmpty ? Self.expression(text) : nil
        if text.last == "?" {
            if omitsQuestionMarks { text.removeLast() }
        } else if !text.isEmpty, text.last?.isLetter == true {
            if sampleCount >= 2 && exclamations * 2 >= sampleCount { text.append("!") }
            else if sampleCount >= 2 && periods * 2 > sampleCount { text.append(".") }
        }
        if prefix == nil && (tendsUppercase || (!tendsLowercase && persona == .naturalFriendly)) {
            text = text.prefix(1).uppercased() + text.dropFirst()
        }
        if let form = signoffForm {
            let key = form.hashValue
            if let top = signoffs[key]?.max(by: { $0.value < $1.value }), top.value >= 2,
               top.value * 2 > spellings[key, default: 0], Self.allows(top.key, after: form) {
                text += " " + String(top.key)
            }
        }
        return text
    }
}
