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

    // A previous speaker's first-person account can read like our own reply.
    // Match whole posts only, leaving short reactions reusable.
    private static func incomingIdentities(_ target: String, context: String) -> Set<String> {
        var copies: Set<String> = [identity(target)]
        for line in context.split(separator: "\n") {
            guard line.first == "[", let end = line.firstIndex(of: "]") else { continue }
            let post = line[line.index(after: end)...]
            let words = post.split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard words.count == 4, ["i", "im", "ive", "my"].contains(identity(String(words[0]))) else { continue }
            copies.insert(identity(String(post)))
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
        #"\bi(?:'ve|'d| have| had)?(?:\s+(?:already|just|really|actually|never|previously)){0,2}\s+(?:sent|paid|booked|ordered|emailed|transferred|shipped|reserved|bought|preferred|tried|visited|stayed|enjoyed|liked|loved|took|went|ate|drank|saw|been)\b"#
        + #"|\bi (?:really |actually )?prefer\b|\bi(?:'m| am) good for (?!now\b)"#
        + #"|\bestoy (?:libre|disponible|ocupad[oa])\b|\bme (?:gustó|encantó)\b"#
        + #"|\bi(?:'m| am)(?:\s+(?:not|usually|still)){0,2}\s+(?:free|available|around|busy|coming(?!\s+around\b))\b"#
        + #"|\bi (?:can|can't|cannot|could|couldn't)(?:\s+(?:also|still|not)){0,2}\s+(?:meet|come|join|attend|make\s+it|be\s+(?:there|here|available))\b"#
        + #"|\bmy(?:\s+(?:absolute|all[ -]time|very|personal|current|new)){0,2}\s+favou?rite\b|\bfavou?rite\s+of\s+mine\b"#
        + #"|\bi(?:'ll| will|(?:'m| am) going to|(?:'ve)? already)\s+[\p{L}']+\b|\blet me grab\b|\bi can (?:bring|pick you up|send)\b"#)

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
            if text[range.lowerBound] == "i",
               ["do", "did", "have", "had", "am", "was", "were", "can", "could", "would", "should", "might"].contains(before) { continue }
            return true
        }
        return false
    }
}
