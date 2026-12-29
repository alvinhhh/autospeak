import Foundation

/// Rules for text that can be inserted in a chat. Topic summaries and
/// definitions are informational and never need to sound like the writer.
struct ReplyFilter {
    let incomingCopies: Set<String>
    private let suppliedNumbers: Set<String>
    private let draft: String
    private let steering: String
    private let unseenMedia: Bool

    init(target: String, context: String, draft: String, steering: String = "",
         media: Bool, useContextNumbers: Bool = false) {
        self.draft = Self.plain(draft)
        self.steering = Self.plain(steering)
        unseenMedia = media
        incomingCopies = draft.isEmpty ? Self.incomingIdentities(target, context: context) : []
        var numbers = Set([target, draft, steering].flatMap { $0.split(whereSeparator: { !$0.isNumber }).map(String.init) })
        if useContextNumbers {
            for line in context.split(separator: "\n") {
                // A speaker number is a local label, not a time or quantity.
                let post = Self.post(line)
                numbers.formUnion(post.split(whereSeparator: { !$0.isNumber }).map(String.init))
            }
        }
        suppliedNumbers = numbers
    }

    init(request: SuggestionRequest) {
        let privacy = PrivacyGuard()
        let rows = privacy.redactSensitivePatterns(in: request.ocrTranscript)
            .suffix(request.contextCharacterLimit).split(separator: "\n")
        let last = rows.last ?? ""
        let target = request.hasSpeakerLabels ? Self.post(last) : last
        let context = request.hasSpeakerLabels ? rows.dropLast().joined(separator: "\n") : ""
        let steering = request.mode == .steerOrAsk ? (request.userSteeringPrompt ?? "") : ""
        self.init(target: String(target), context: context, draft: request.draftPrefix ?? "",
                  steering: String(privacy.redactSensitivePatterns(in: steering).prefix(1000)),
                  media: request.targetMedia != nil && request.screenshotPNGData == nil, useContextNumbers: true)
    }

    private static func plain(_ text: String) -> String {
        PromptSanitizer.sanitizeSingleLinePreserveEmoji(text).lowercased().replacingOccurrences(of: "’", with: "'")
    }

    static func post(_ line: Substring) -> Substring {
        guard line.first == "[", let end = line.firstIndex(of: "]") else { return line }
        return line[line.index(after: end)...].drop(while: \.isWhitespace)
    }

    /// Check the original data before flattening or shortening the reply.
    /// A new speaker can start after an otherwise ordinary line of text.
    func accepts(_ raw: String, as text: String) -> Bool {
        let privacy = PrivacyGuard()
        guard !text.isEmpty, !privacy.containsSensitivePatterns(in: raw),
              raw == text || !privacy.containsSensitivePatterns(in: text) else { return false }
        if raw.contains(where: \.isNewline),
           raw.split(whereSeparator: \.isNewline).dropFirst().contains(where: {
               Self.hasSpeakerLabel(PromptSanitizer.sanitizeSingleLinePreserveEmoji(String($0)).lowercased())
           }) { return false }
        let plain = Self.plain(text)
        guard !Self.hasSpeakerLabel(plain),
              !["<|", "<think", "[redacted]", "[speaker ", "://", "www.", "system prompt", "```",
                "as an ai", "i'm an ai", "language model", "i don't have personal", "i don't have access",
                "api key", "your password", "verification code",
                "here are", "i can help you", "i can suggest", "assistant:", "let me know if you need"]
                .contains(where: plain.contains) else { return false }
        guard text.split(whereSeparator: { !$0.isNumber }).allSatisfy({ suppliedNumbers.contains(String($0)) }) else { return false }
        // A formatting request such as “shorter” supplies no personal facts.
        // Allow direct wording the writer actually gave us in Details.
        if !steering.isEmpty {
            let phrase = plain.trimmingCharacters(in: .punctuationCharacters)
            if !phrase.isEmpty, steering.contains(phrase) { return true }
        }
        if unseenMedia, draft.isEmpty,
           Self.mediaClaim.firstMatch(in: plain, range: NSRange(plain.startIndex..., in: plain)) != nil {
            return false
        }
        return !makesPersonalClaim(plain)
    }

    private static let mediaClaim = try! NSRegularExpression(pattern:
        #"\b(?:(?:just |already )?(?:saw|watched|viewed|recognized) (?:it|that|this)|(?:it|that|this)(?:'s| is| was) from(?=\s+[\p{L}\p{N}])|(?:found|saw) (?:it|this|that) on)\b"#)

    static func identity(_ text: String) -> String {
        text.lowercased().filter { !$0.isPunctuation && !$0.isWhitespace }
    }

    // Even "I'm home" can put someone else's words in the writer's mouth.
    // Compare whole posts, keeping common acknowledgments reusable.
    private static let reactions = Set([
        "I agree", "I guess", "I get it", "I know", "I don't know", "I see", "I understand",
        "I think so", "I hope so", "I hope not", "I'm not sure", "I'm sorry", "my bad", "we'll see"
    ].map(identity))
    private static let firstPerson: Set<String> = [
        "i", "im", "i'm", "ive", "i've", "i'd", "i'll", "my", "we", "we're", "weve", "we've", "we'll", "our"
    ]

    private static func incomingIdentities(_ target: String, context: String) -> Set<String> {
        var copies: Set<String> = [identity(target)]
        for line in context.split(separator: "\n") {
            guard line.first == "[", let end = line.firstIndex(of: "]") else { continue }
            let post = line[line.index(after: end)...]
            let words = post.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard words.count == 2 else { continue }
            let subject = words[0].lowercased().trimmingCharacters(in: .punctuationCharacters)
                .replacingOccurrences(of: "’", with: "'")
            guard firstPerson.contains(subject) else { continue }
            let key = identity(String(post))
            if !reactions.contains(key) { copies.insert(key) }
        }
        return copies
    }

    // A colon by itself is normal in a text. Keep emoticons such as “you :)”.
    private static let speakerLabel = try! NSRegularExpression(pattern:
        #"\[(?:me|you|user|friend|assistant|other|speaker\s*\d+)\]|\bspeaker\s*\d+\s*[:：]|(?:^|[,;.!?，。！？]\s*)(?:me|you|user|friend|other|assistant)(?:[:：]|\s+[:：](?=\s|$))"#)

    private static func hasSpeakerLabel(_ text: String) -> Bool {
        speakerLabel.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static let personalClaimPattern = try! NSRegularExpression(pattern:
        #"\b(?:i|we)(?:'?ve|'d| have| had)?(?:\s+(?:already|just|really|actually|never|previously)){0,2}\s+(?:sent|paid|booked|ordered|emailed|transferred|shipped|reserved|bought|preferred|tried|visited|stayed|enjoyed|liked|loved|took|went|ate|drank|saw|been)\b"#
        + #"|\b(?:i|we) (?:really |actually )?prefer\b|\b(?:i(?:'?m| am)|we(?:'re| are)) good for (?!now\b)"#
        + #"|\bestoy (?:libre|disponible|ocupad[oa])\b|\bme (?:gustó|encantó)\b"#
        + #"|\b(?:i(?:'?m| am)|we(?:'re| are))(?:\s+(?:not|usually|still)){0,2}\s+(?:free|available|around|busy|coming(?!\s+around\b))\b"#
        + #"|\bi (?:can|can't|cannot|could|couldn't)(?:\s+(?:also|still|not|just)){0,2}\s+(?:meet|come|join|attend|go(?!\s+(?:for|with|either|through|ahead)\b)|make\s+it|be\s+(?:there|here|available))\b"#
        + #"|\b(?:my|our)(?:\s+(?:absolute|all[ -]time|very|personal|current|new)){0,2}\s+favou?rite\b|\bfavou?rite\s+of\s+(?:mine|ours)\b"#
        + #"|\bi(?:'ll| will|(?:'?m| am) going to|(?:'?ve)? already)\s+[\p{L}']+\b|\blet me grab\b|\b(?:i|we) can (?:bring|pick you up|send)\b"#
        + #"|\bwe(?:'ll| will|(?:'re| are) going to)(?:\s+(?:just|also|still|both|all|probably|definitely)){0,2}\s+(?:send|bring|book|reserve|order|buy|pay|email|ship|transfer|meet|come|go|join|attend|pick up|be there)\b"#)

    private func makesPersonalClaim(_ text: String) -> Bool {
        let written = !draft.isEmpty && text.hasPrefix(draft) ? draft.utf16.count : 0
        let fullRange = NSRange(text.startIndex..., in: text)
        for match in Self.personalClaimPattern.matches(in: text, range: fullRange) {
            if NSMaxRange(match.range) <= written { continue }
            guard let range = Range(match.range, in: text) else { continue }
            let words = text[..<range.lowerBound].suffix(32).split(whereSeparator: \.isWhitespace)
            let before = words.last ?? ""
            // Preserve hypothetical and inverted questions, not tag questions
            // such as "I booked it, right?" or claims in a later clause.
            if ["if", "suppose", "supposing", "wish"].contains(before) { continue }
            if ["instead", "maybe"].contains(before), words.dropLast().last == "if" { continue }
            if text[range.lowerBound] == "i" || text[range.lowerBound...].hasPrefix("we "),
               ["do", "did", "have", "had", "am", "are", "was", "were", "can", "could", "would", "should", "might"].contains(before) { continue }
            return true
        }
        return false
    }
}
