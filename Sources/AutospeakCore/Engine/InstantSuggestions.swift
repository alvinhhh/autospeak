import Foundation

/// Fast paths are deliberately narrow. If the last turn needs interpretation,
/// a personal fact or a decision, leave it to the selected model.
enum InstantSuggestions {
    private enum Intent {
        case greeting, thanks, night, morning, available, invitation, timedInvitation, call, news, goodNews, gif
    }

    static func suggest(in history: ConversationHistory, draft: String?, config: AutospeakConfig) -> SuggestionBundle? {
        guard config.conversation.instantSuggestions, config.personaStyle != .custom,
              config.maxGhostTextCharacters > 0 else { return nil }
        let latest = history.turns.last
        guard draft != nil || (!history.latestIsOutgoing && latest?.author.isIncoming == true) else { return nil }
        if latest?.text.contains("[REDACTED]") == true { return nil }
        let voice = history.voice
        let intent: Intent?
        if latest?.media == .gif, latest?.author.isIncoming == true {
            // A GIF has no language of its own. Use only a nearby incoming
            // message for this cue, and leave uncertain cases to the model.
            let previous = history.turns.dropLast().suffix(4).last { $0.media == nil && $0.author.isIncoming }
            intent = previous.map { hasEnglishCue($0.text) } == true ? .gif : nil
        } else {
            intent = latest.flatMap { $0.author.isIncoming ? classify($0.text) : nil }
        }
        let short = voice.brief || config.personaStyle == .conciseDirect
        let options = intent.map { replies(to: $0, short: short) } ?? []
        func originals() -> [String] {
            voice.ranked(options, replyingToThanks: intent == .thanks).map {
                voice.render($0, persona: config.personaStyle)
            }
        }
        var completions: [String] = []
        if let draft {
            guard config.conversation.continueWhileTyping, DraftCompletion.canComplete(draft) else { return nil }
            let prefix = PromptSanitizer.sanitizeSingleLinePreserveEmoji(draft)
            let lower = prefix.lowercased()
            // Preserve every typed character, including a different capitalization.
            if options.contains(where: { $0.first == lower.first }) {
                for original in originals() where original.lowercased().hasPrefix(lower) && original.count > prefix.count {
                    let full = prefix + original.dropFirst(prefix.count)
                    if DraftCompletion.suffix(of: full, after: draft) != nil { completions.append(full) }
                }
            }
            let fragment = lastClause(lower)
            if config.conversation.matchMyStyle {
                let learned = familiarEndings(in: history.familiarPhrases, fragment: fragment,
                                             space: draft.last?.isWhitespace == true).map { prefix + $0 }
                if !learned.isEmpty {
                    // Repetition supplies style, not current availability or commitments.
                    let filter = ReplyFilter(target: latest?.text ?? "", context: "", draft: prefix,
                                             media: latest?.media != nil)
                    completions += learned.filter { filter.accepts($0, as: $0) }
                }
            }
            let endings = continuations(of: fragment, in: intent)
            completions += endings.map { prefix + voice.render($0, persona: config.personaStyle, after: prefix) }
            if completions.isEmpty, fragment.utf8.count >= 5, fragment.contains(" "), fragment.last?.isLetter == true {
                let matches = Self.commonPhrases.filter { $0.hasPrefix(fragment) && $0.count > fragment.count }
                for phrase in voice.ranked(matches) {
                    let suffix = String(phrase.dropFirst(fragment.count))
                    let text = phrase.last == "?" ? voice.render(suffix, persona: config.personaStyle, after: prefix) : suffix
                    completions.append(prefix + text)
                }
            }
        } else {
            completions = originals()
        }
        var seen: Set<String> = []
        var best: [ReplySuggestion] = []
        for text in completions {
            guard !text.isEmpty, seen.insert(text.lowercased()).inserted,
                  text.lowercased() != latest?.text.lowercased(),
                  !PrivacyGuard().containsSensitivePatterns(in: text) else { continue }
            if let draft, DraftCompletion.suffix(of: text, after: draft) == nil { continue }
            best.append(.init(text: text, tone: "conversational"))
            if best.count == 3 { break }
        }
        return best.isEmpty ? nil : SuggestionBundle(suggestions: best)
    }

    // A follow-up question can begin after the user has already written a
    // sentence. Strip only the matching context, never any part of the draft.
    private static func lastClause(_ line: String) -> String {
        let words = line.split(separator: " ")
        guard words.count >= 3 else { return line }
        for i in words.indices.dropLast().reversed() {
            let word = words[i]
            if let last = word.last, ",;.!?—".contains(last) || word == "but" || word == "so" || word == "and" {
                return String(line[words[i + 1].startIndex...])
            }
        }
        return line
    }

    private static let cues: Set<String> = ["i", "the", "you", "that", "have", "this", "with", "they", "what", "where", "how",
                                 "when", "your", "would", "could", "should", "lets", "together", "about", "going"]
    private static let invitation = ["want to ", "wanna ", "do you want to ", "do u want to ", "do u wanna ", "you wanna ",
                          "are you up for ", "still up for ", "down for ", "are you down for ",
                          "how about ", "let s ", "should we ", "can we ", "could we ",
                          "are you free for ", "free for "]
    private static let activities: Set<String> = ["lunch", "breakfast", "brunch", "dinner", "coffee", "tea", "movie", "movies",
                                       "walk", "hike", "hang", "game", "play", "meet", "drinks", "food", "pizza"]
    private static let time: Set<String> = ["today", "tomorrow", "tonight", "later", "weekend", "morning", "evening",
                                 "this", "afternoon", "friday", "saturday", "sunday", "monday", "tuesday", "wednesday",
                                 "thursday", "next", "week", "at", "around", "on", "am", "pm", "noon", "midnight",
                                 "after", "before", "by", "work", "school", "now", "rn"]
    private static let modifiers: Set<String> = ["a", "some", "the", "go", "to", "for", "out", "up", "see", "get", "grab", "have",
                                      "and", "catch", "with", "me", "us", "quick", "together", "an"]

    static func hasEnglishCue(_ text: String) -> Bool {
        guard text.allSatisfy({ !$0.isLetter || $0.isASCII }) else { return false }
        let words = PersonalVoice.tokens(String(text.prefix(200)))
        return Set(words).intersection(cues).count >= 2
    }

    // Tokenization must not turn a quotation, separate sentences or a negating
    // symbol into a direct request. Keep apostrophes only inside words.
    private static let decorations: Set<Character> = ["👋", "😊", "🙂", "👍", "🙏", "🎉", "🌙", "☀️", "❤️", "🙌", "🫶", "✨"]

    private static func plainWords(in message: String) -> [String]? {
        var line = message.trimmingCharacters(in: .whitespaces)
        if let smile = [":)", ":-)"].first(where: line.hasSuffix) {
            line.removeLast(smile.count)
        }
        let characters = Array(line)
        for index in characters.indices {
            let character = characters[index]
            if character.isLetter || character.isNumber || character.isWhitespace || decorations.contains(character) {
                continue
            }
            if character == "'" || character == "’" {
                guard index > 0, index + 1 < characters.count,
                      characters[index - 1].isLetter, characters[index + 1].isLetter else { return nil }
            } else if !".,!?:".contains(character) {
                return nil
            }
        }
        guard let lastWord = characters.lastIndex(where: { $0.isLetter || $0.isNumber }),
              !characters[...lastWord].contains(where: { ".,!?".contains($0) }) else { return nil }
        // Preserve clocks such as 4:30 and 5pm as one token for validation.
        return line.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != ":" }.map(String.init)
    }

    /// Nil means the numeric syntax needs interpretation. A lower or upper
    /// bound still leaves the meeting time open; a headcount is not a clock.
    private static func fixedTime(in words: [String]) -> Bool? {
        let positions = words.indices.filter {
            words[$0].contains(where: \.isNumber) || ["noon", "midnight", "now", "rn"].contains(words[$0])
        }
        let meridiems = words.indices.filter { ["am", "pm"].contains(words[$0]) }
        guard positions.count <= 1 else { return nil }
        guard let index = positions.first else { return meridiems.isEmpty ? false : nil }
        var clock = words[index]
        let marker = index > 0 ? words[index - 1] : ""
        let bounded = ["after", "before", "by"].contains(marker)
        if ["noon", "midnight"].contains(clock) {
            return meridiems.isEmpty ? !bounded : nil
        }
        if ["now", "rn"].contains(clock) {
            return meridiems.isEmpty && !bounded ? true : nil
        }
        var period: String?
        if clock.hasSuffix("am") || clock.hasSuffix("pm") {
            period = String(clock.suffix(2))
            clock.removeLast(2)
        }
        if let suffix = meridiems.first {
            guard meridiems.count == 1, suffix == index + 1, period == nil else { return nil }
            period = words[suffix]
        }
        let parts = clock.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), (1...2).contains(parts[0].count),
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let hour = Int(parts[0]), (period == nil ? (0...23) : (1...12)).contains(hour) else { return nil }
        if parts.count == 2 {
            guard parts[1].count == 2, let minute = Int(parts[1]), (0...59).contains(minute) else { return nil }
        }
        guard bounded || ["at", "around"].contains(marker) || period != nil || parts.count == 2 else { return nil }
        return !bounded
    }

    static func isThanks(_ message: String) -> Bool { classify(message) == .thanks }

    private static func classify(_ message: String) -> Intent? {
        guard message.utf8.count <= 150, !message.contains("://"), !message.contains("@"),
              !message.contains("["), !message.contains(where: \.isNewline),
              let words = plainWords(in: message) else { return nil }
        let phrase = words.joined(separator: " ")
        switch phrase {
        case "hey", "hello", "heyy", "hi", "hii", "yo", "hey there", "heyyy", "hiya", "heya", "hello there", "hey hey", "sup": return .greeting
        case "good night", "night", "gn", "goodnight", "sleep well", "gnight": return message.contains("?") ? nil : .night
        case "good morning", "morning", "gm": return message.contains("?") ? nil : .morning
        case "thanks", "thank you", "ty", "thx", "thanks so much", "thank you so much", "tysm",
             "thanks a lot", "appreciate it", "i appreciate it", "thank u", "thanks for the help": return message.contains("?") ? nil : .thanks
        case "got a sec", "you around", "u around", "are you around", "you there", "u there", "got a minute",
             "got a second", "got a second to talk", "are you busy", "are you there", "can i ask you something",
             "you free", "are you free", "are u free", "u free", "free rn", "are you free rn",
             "you busy", "u busy", "are u busy": return .available
        case "guess what", "guess what happened", "i have news", "i ve got news": return .news
        case "i got the job", "we won", "i got the promotion": return message.contains("?") ? nil : .goodNews
        case "can i call you", "wanna call", "want to call", "can we call", "can i call u", "can we talk": return .call
        default: break
        }
        guard words.count <= 14, !words.isEmpty else { return nil }
        let tokens = Set(words)
        guard let hasTime = fixedTime(in: words) else { return nil }
        let numbers = words.filter { $0.contains(where: \.isNumber) }
        if ["are you free ", "you free ", "u free ", "are u free "].contains(where: phrase.hasPrefix),
           tokens.subtracting(["you", "u", "free", "are"]).subtracting(time).subtracting(numbers).isEmpty {
            return .available
        }
        guard !activities.isDisjoint(with: tokens) else { return nil }
        var rest = words[...]
        if let start = invitation.first(where: phrase.hasPrefix) {
            rest = rest.dropFirst(start.split(separator: " ").count)
        } else if !message.contains("?") || !activities.contains(words[0]) {
            return nil
        }
        guard rest.allSatisfy({ activities.contains($0) || time.contains($0) || modifiers.contains($0) || numbers.contains($0) }) else {
            return nil
        }
        return hasTime ? .timedInvitation : .invitation
    }

    // Common openings complete partial words, even when the user ignored the
    // initial reply and started a different question or transition.
    private static let commonPhrases = [
        "what do you think?", "what did you have in mind?", "what do you mean?", "what about you?",
        "what happened next?", "what time works for you?", "what time were you thinking?",
        "how are you doing?", "how have you been?", "how's it going?", "how did it go?",
        "how about you?", "how does that sound?", "how do you feel about it?",
        "when are you free?", "when would that be?", "when do you want to go?", "where should we meet?",
        "do you want to", "do you think", "are you still", "are you going to", "are you free",
        "i was thinking", "i was wondering if", "i'm not sure if", "i don't know if", "i just wanted to",
        "let me know what you think", "let me know when you're free", "let me know if that works",
        "please let me know", "thanks for letting me know", "thank you so much", "no worries",
        "can you let me know", "could you send me", "would you be able to", "would that work for you?",
        "does that work for you?", "that makes sense", "by the way", "on the other hand"
    ]

    private static func replies(to intent: Intent, short: Bool) -> [String] {
        switch intent {
        case .greeting: return ["hey what's up?", "hey", "how's it going?", "yo", "heyy", "hi", "hey what's good?", "heya"]
        case .morning: return ["good morning", "morning", "how'd you sleep?", "gm"]
        case .night: return ["goodnight", "sleep well", "night", "gn"]
        case .thanks: return ["no worries", "of course", "anytime", "np", "no problem", "you're welcome", "no prob", "ofc"]
        case .available: return ["what's up?", "what's going on?", "what did you have in mind?", "sup?"]
        case .news: return ["what happened?", "wait what?", "tell me"]
        case .goodNews: return ["congrats!", "that's great news!", "how are you feeling?", "congratulations!"]
        case .gif:
            let brief = "what's this from?"
            let source = "where do you find these gifs?"
            return [short ? brief : source, short ? source : brief, "what did you search to find that?"]
        case .invitation:
            let long = ["what time were you thinking?", "where did you have in mind?", "what time works for you?"]
            let brief = ["what time?", "where at?", "when works for you?"]
            return short ? brief + long : long + brief
        case .timedInvitation: return ["where were you thinking?", "where should we meet?", "who else is going?"]
        case .call: return ["what's up?", "when works for you?", "is everything okay?"]
        }
    }

    private static func continuations(of draft: String, in intent: Intent?) -> [String] {
        guard draft.utf8.count <= 220, draft.last?.isLetter == true,
              !draft.contains("://"), !draft.contains("@"), !draft.contains("[") else { return [] }
        switch draft {
        case "what time", "what time were": return draft == "what time" ? [" works for you?", " were you thinking?"] : [" you thinking?"]
        case "what time works", "what day works", "when works", "what would work": return [" for you?", " best for you?"]
        case "let me know", "lmk": return [" what you think", " when you're free", " if that works"]
        case "let me know when", "lmk when": return [" you're free", " you get a chance"]
        case "i was wondering": return [" if you had a minute", " what you thought"]
        case "thanks for", "thank you for", "ty for": return [" letting me know", " the heads up", " the help"]
        case "how did", "how'd": return [" it go?", " that go?"]
        case "what do you", "what do u": return [" think?", " mean?"]
        case "would that", "does that": return [" work for you?", " sound good?"]
        case "when are you", "when are u": return [" free?", " around?"]
        case "can we do", "could we do", "could we meet", "could we try", "can we meet":
            guard [.invitation, .timedInvitation, .available, .call].contains(intent) else { return [] }
            return [" a little later?", " another day?", " a different time?"]
        default: break
        }
        guard [.invitation, .timedInvitation].contains(intent), !draft.contains("?"),
              let stem = proposalOpenings.first(where: draft.hasPrefix) else { return [] }
        let words = draft.dropFirst(stem.count).split(separator: " ")
        guard words.count >= (stem == "how about " || stem == "what about " ? 2 : 1),
              let last = words.last, !unfinishedProposal.contains(last),
              !"instead".hasPrefix(last), !words.contains("if"), !words.contains("instead") else { return [] }
        return [" instead?", " if that works for you?"]
    }

    private static let proposalOpenings = [
        "how about ", "actually how about ", "what about ", "maybe we could ", "could we go ", "what if we "
    ]

    // The next word needs to complete the proposal before we can close it.
    private static let unfinishedProposal: Set<Substring> = [
        "a", "an", "the", "some", "another", "at", "to", "for", "with", "from", "on", "by", "near", "around",
        "after", "before", "until", "about", "into", "and", "or", "but", "so", "my", "your", "our", "their", "just", "maybe",
        "we", "they", "could", "should", "would", "can", "do", "did", "get", "take", "grab", "have", "try"
    ]

    /// A repeated next phrase from this user's own messages can complete an unrelated draft.
    /// Require two occurrences and a two-word match. Never copy names, links or arbitrary content.
    private static let connectiveWords: Set<String> = [
        "a", "about", "actually", "again", "all", "also", "an", "and", "any", "are", "as", "at", "back", "be",
        "best", "bit", "but", "by", "can", "could", "day", "did", "do", "does", "feel", "for", "free", "get",
        "go", "going", "good", "have", "how", "i", "if", "in", "instead", "is", "it", "just", "know", "later",
        "let", "like", "little", "me", "more", "my", "now", "of", "on", "one", "or", "out", "pretty", "really",
        "right", "see", "so", "some", "something", "sounds", "still", "that", "the", "then", "there", "they",
        "think", "thinking", "this", "time", "to", "too", "u", "up", "us", "was", "we", "well", "were", "what",
        "when", "where", "with", "work", "works", "would", "you", "your"
    ]

    static func repeatedPhrases(in turns: [ConversationHistory.Turn]) -> [String] {
        // Count once per transcript, never while traversing each keystroke.
        var counts: [String: Int] = [:]
        for turn in turns.suffix(60) where turn.author == .me && turn.text.utf8.count <= 100 {
            // A second sentence can supply an answer to the first question. Learn only
            // the initial wording, including its punctuation.
            let message = turn.text.lowercased()
            guard message.first?.isLetter == true,
                  message.allSatisfy({ $0.isLetter || " ?!.".contains($0) }) else { continue }
            var line = message
            if let stop = message.firstIndex(where: { ".!?".contains($0) }) {
                let end = message[stop...].prefix(while: { ".!?".contains($0) }).endIndex
                guard end == message.endIndex || message[end] == " " else { continue }
                line = String(message[..<end])
            }
            guard line.contains(" ") else { continue }
            counts[line, default: 0] += 1
        }
        return counts.filter { $0.value >= 2 }.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            .map(\.key).filter { phrase in
                phrase.split(separator: " ").allSatisfy {
                    connectiveWords.contains(String($0).trimmingCharacters(in: .punctuationCharacters))
                }
            }
    }

    private static func familiarEndings(in phrases: [String], fragment: String, space: Bool) -> [String] {
        guard !phrases.isEmpty, fragment.utf8.count >= 5, fragment.contains(" "),
              fragment.last?.isLetter == true else { return [] }
        return phrases.compactMap { phrase in
            guard phrase.hasPrefix(fragment) else { return nil }
            let rest = phrase.dropFirst(fragment.count)
            guard !rest.isEmpty, rest.count <= 35, rest.split(separator: " ").count <= 5,
                  rest.first == " " || (!space && rest.first?.isLetter == true),
                  isFamiliarWording(phrase, fragment: fragment, rest: rest) else { return nil }
            return String(rest)
        }
    }

    // A recurring question can supply its usual wording. In a statement, the writer
    // must start the answer themselves before we finish the word or add a short tail.
    private static func isFamiliarWording(_ phrase: String, fragment: String, rest: Substring) -> Bool {
        guard !rest.contains(" and i "), !rest.contains(" and we ") else { return false }
        if questionOpenings.contains(where: fragment.hasPrefix)
            || (fragment.hasPrefix("let me know") && followUps.contains(where: phrase.hasPrefix)) {
            return true
        }
        let ending = rest.drop(while: \.isLetter).trimmingCharacters(in: .punctuationCharacters.union(.whitespaces))
        return ending.isEmpty || ["again", "too", "later", "instead", "for me", "for us", "for you"].contains(ending)
    }

    private static let questionOpenings = [
        "what ", "where ", "when ", "how ", "do ", "did ", "does ", "is ", "are ", "was ", "were ",
        "can ", "could ", "would ", "have "
    ]
    private static let followUps = ["let me know what ", "let me know when ", "let me know how ",
                                    "let me know where ", "let me know if "]
}
