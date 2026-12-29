import Foundation

public struct PrivacyGuard: Sendable {
    public enum Decision: Equatable, Sendable {
        case allow(SupportedChatApp)
        case block(reason: String)
    }

    private static let nonComposerPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:search|filter|find|password|passwd|passcode|pin|verification|2fa|otp|email|username|address|url)\b"#)
    private static let positiveComposerPattern = try! NSRegularExpression(
        pattern: #"(?i)\b(?:message|imessage|sms|reply|chat|text\s+message|dm|write\s+a\s+message|send\s+a\s+message)\b"#)

    // Only skip a rule when a required part of its pattern is absent.
    private struct Features {
        var maxDigitsBetweenLetters = 0
        var dashes = 0
        var periods = 0
        var hasAtSign = false
        var hasKeyMarker = false
        var hasAssignment = false
        var hasSecretSeparator = false
        var hasBearerPrefix = false
        var hasInvisible = false

        static func invisible(_ scalar: Unicode.Scalar) -> Bool {
            let properties = scalar.properties
            return properties.isDefaultIgnorableCodePoint || properties.generalCategory == .format
                || (properties.generalCategory == .control && !properties.isWhitespace)
        }

        init(_ text: String) {
            var previous: Unicode.Scalar = " "
            var digits = 0
            for scalar in text.unicodeScalars {
                // No numeric rule allows ASCII letters between its digits.
                if digits > 0, ("A"..."Z").contains(scalar) || ("a"..."z").contains(scalar) {
                    maxDigitsBetweenLetters = max(maxDigitsBetweenLetters, digits)
                    digits = 0
                }
                switch scalar {
                case "0"..."9": digits += 1
                case "-": dashes += 1
                case ".": periods += 1
                case "@": hasAtSign = true
                case "A", "_": hasKeyMarker = true // AKIA, AIza, or underscore
                case ":", "=": hasAssignment = true
                case "#", "：", "→": hasSecretSeparator = true
                case "E", "e":
                    if previous == "B" || previous == "b" { hasBearerPrefix = true }
                case "S", "s":
                    if previous == "I" || previous == "i" { hasSecretSeparator = true }
                case " "..."~": break
                default:
                    // A joiner or presentation selector after a pictograph cannot
                    // interrupt a label, token or number. Leave real emoji alone.
                    let emojiFormat = (scalar == "\u{200D}" || scalar == "\u{FE0F}" || scalar == "\u{FE0E}")
                        && !previous.isASCII && previous.properties.isEmoji
                    if Self.invisible(scalar) && !emojiFormat { hasInvisible = true }
                    if CharacterSet.decimalDigits.contains(scalar) { digits += 1 }
                    // ICU supports Unicode case folding and non-ASCII dashes.
                    if scalar.properties.isAlphabetic {
                        hasBearerPrefix = true
                        hasSecretSeparator = true
                    }
                    if scalar.properties.generalCategory == .dashPunctuation { hasSecretSeparator = true }
                }
                previous = scalar
            }
            maxDigitsBetweenLetters = max(maxDigitsBetweenLetters, digits)
        }
    }

    private struct Rule {
        enum Requirement { case pem, jwt, authorization, key, assignment, digits(Int), atSign }
        let regex: NSRegularExpression
        let requires: Requirement
        let valueInLookahead: Bool

        init(_ pattern: String, requires: Requirement, valueInLookahead: Bool = false) {
            regex = try! NSRegularExpression(pattern: pattern)
            self.requires = requires
            self.valueInLookahead = valueInLookahead
        }

        func applies(to features: Features) -> Bool {
            switch requires {
            case .pem: features.dashes >= 10
            case .jwt: features.periods >= 2
            case .authorization: features.hasAssignment || features.hasBearerPrefix
            case .key: features.hasKeyMarker || features.dashes > 0
            case .assignment: features.hasAssignment || features.hasSecretSeparator || features.dashes > 0
            case .digits(let minimum): features.maxDigitsBetweenLetters >= minimum
            case .atSign: features.hasAtSign
            }
        }
    }

    private static let secretLabel = #"(?:password|passwd|pwd|passcode|pin|secret|api[_ -]?key|access[_ -]?token|private[_ -]?key)"#
    private static let separator = #"(?:[=-]>|[:：=#→]|\p{Pd}(?=\s))"#
    private static let secretValue = #"(?:\"[^\"\r\n]*\"|'[^'\r\n]*'|\S+)"#
    private static let codeLabel = #"(?:verification|security|login|one[\h\p{Pd}]?time|2fa|otp|passcode|auth|pin)(?:\s+(?:code|password|passcode))?"#
    private static let codeDigits = #"\d(?:\h*+(?:[.\p{Pd}]\h*+)?\d){3,7}\b"#
    private static let isolatedCode = try! NSRegularExpression(pattern: #"\A\#(codeDigits)[!?]?\z"#)

    /// At a clipped page edge the code's label may be offscreen. Match only
    /// an entire numeric bubble, without fetching the previous message.
    static func isIsolatedCode(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let value = text.unicodeScalars.contains(where: Features.invisible)
            ? String(text.unicodeScalars.filter { !Features.invisible($0) }) : text
        return isolatedCode.firstMatch(in: value, range: NSRange(location: 0, length: value.utf16.count)) != nil
    }

    private static let rules: [Rule] = [
        // PEM private key headers/blocks
        Rule(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)"#, requires: .pem),
        // JWTs (header.payload.signature)
        Rule(#"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#, requires: .jwt),
        // HTTP Authorization headers and standalone Bearer tokens
        Rule(#"(?i)\b(?:authorization\s*[:=]\s*(?:(?:basic|bearer|digest|token|api[- ]?key)\s+)?[A-Za-z0-9._~+/=-]{6,}|bearer\s+[A-Za-z0-9._~+/=-]{8,})"#, requires: .authorization),
        // API keys & cloud credentials (OpenAI, GitHub, AWS, Slack, Google)
        Rule(#"\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]+|AKIA[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35})\b"#, requires: .key),
        // Capture inside a lookahead so a value that starts another label cannot hide it.
        Rule(#"(?i)\b\#(secretLabel)[\"']?\s*(?:is\b(?:\s*\#(separator))?|\#(separator))\s*(?=(\#(secretValue)))"#,
             requires: .assignment, valueInLookahead: true),
        // Allow a newline before a code, but keep grouped digits on the same line.
        Rule(#"(?i)\b\#(codeLabel)(?:\s+is)?[\s:：#=→>\p{Pd}]*\#(codeDigits)"#, requires: .digits(4)),
        Rule(#"(?i)\b\#(codeDigits)\s+is\s+your\s+\#(codeLabel)\b"#, requires: .digits(4)),
        // US SSN
        Rule(#"\b\d{3}-\d{2}-\d{4}\b"#, requires: .digits(9)),
        // 13-19 digit card numbers (contiguous or space/dash separated)
        Rule(#"(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)"#, requires: .digits(13)),
        // Email addresses
        Rule(#"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, requires: .atSign),
        // Phone numbers (+1 555-123-4567, (555) 123-4567, 555-123-4567)
        Rule(#"(?<!\d)(?:\+\d{1,3}[\s.-]?)?(?:\(\d{3}\)|\d{3})[\s.-]\d{3}[\s.-]\d{4}(?!\d)"#, requires: .digits(10)),
    ]

    public init() {}

    /// Fast pre-check on application bundle ID before touching any Accessibility attributes.
    public func isSupportedBundle(_ bundleIdentifier: String, config: AutospeakConfig) -> Bool {
        guard config.isEnabled else { return false }
        let id = bundleIdentifier.lowercased()
        guard !config.excludedBundleIDs.contains(where: { $0.lowercased() == id }) else {
            return false
        }
        if id == "com.apple.mobilesms" {
            return config.enabledApps.contains(.messages)
        }
        if ["com.hnc.discord", "com.hnc.discordcanary", "com.hnc.discordptb"].contains(id) {
            return config.enabledApps.contains(.discord)
        }
        return config.enabledBrowserBundleIDs.contains(where: { $0.lowercased() == id })
    }

    /// Pre-check on window metadata before inspecting composer AX values.
    public func isWindowMetadataAllowed(
        windowTitle: String,
        browserURL: String?,
        isPrivateWindow: Bool,
        config: AutospeakConfig
    ) -> Bool {
        guard !isPrivateWindow else { return false }
        let title = windowTitle.lowercased()
        let rawURL = browserURL ?? ""
        let decodedURL = (rawURL.removingPercentEncoding ?? rawURL).lowercased()
        let metadata = title + "\n" + decodedURL
        return !config.excludedTitleKeywords.contains(where: { !$0.isEmpty && metadata.contains($0.lowercased()) })
    }

    /// Canonicalizes an HTTPS URL origin and path segments, rejecting dot-segment traversal (`..`), non-443 ports, and userinfo.
    public static func canonicalHTTPSOriginAndSegments(from rawURL: String) -> (host: String, segments: [String])? {
        guard let components = URLComponents(string: rawURL),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              let host = components.host?.lowercased(), !host.isEmpty
        else { return nil }
        let rawPath = components.percentEncodedPath
        if rawPath.contains("\\") { return nil }
        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: true)
        var decodedSegments: [String] = []
        decodedSegments.reserveCapacity(rawSegments.count)
        for seg in rawSegments {
            guard let decoded = String(seg).removingPercentEncoding else { return nil }
            let lower = decoded.lowercased()
            if lower == "." || lower == ".." || lower.contains("/") || lower.contains("\\") {
                return nil
            }
            decodedSegments.append(lower)
        }
        return (host, decodedSegments)
    }

    /// Evaluates full app, browser origin/route, and positive composer semantics BEFORE reading any field text (`AXValue`).
    public func evaluateEligibility(
        bundleIdentifier: String,
        windowTitle: String,
        browserURL: String?,
        isPrivateWindow: Bool,
        axRole: String,
        axSubrole: String?,
        axDescription: String?,
        placeholderValue: String?,
        isSecureField: Bool,
        config: AutospeakConfig
    ) -> Decision {
        guard config.isEnabled else { return .block(reason: "Autospeak is paused") }
        guard !isSecureField, axRole != "AXSecureTextField", axSubrole != "AXSecureTextField" else {
            return .block(reason: "Secure password field")
        }
        guard !isPrivateWindow else {
            return .block(reason: "Private browsing window")
        }
        let id = bundleIdentifier.lowercased()
        guard !config.excludedBundleIDs.contains(where: { $0.lowercased() == id }) else {
            return .block(reason: "Excluded application")
        }
        guard isWindowMetadataAllowed(
            windowTitle: windowTitle,
            browserURL: browserURL,
            isPrivateWindow: isPrivateWindow,
            config: config
        ) else {
            return .block(reason: "Excluded title or URL")
        }
        if axSubrole == "AXSearchField" {
            return .block(reason: "Search field is not a chat composer")
        }
        let placeholder = placeholderValue ?? ""
        let description = axDescription ?? ""
        let fieldMetadata = placeholder + " " + description
        // Match security/search labels on whole word boundaries so e.g. "Message #shopping" is never blocked by "pin".
        let labels = NSRange(location: 0, length: fieldMetadata.utf16.count)
        if Self.nonComposerPattern.firstMatch(in: fieldMetadata, range: labels) != nil {
            return .block(reason: "Non-composer input field")
        }

        // Require positive composer evidence for ALL supported roles (including AXTextArea) so unrelated profile/bio/settings editors are blocked.
        guard ["AXTextArea", "AXTextField", "AXGroup"].contains(axRole) else {
            return .block(reason: "Focus is outside a chat composer")
        }
        let hasPositiveComposerLabel = Self.positiveComposerPattern.firstMatch(in: fieldMetadata, range: labels) != nil
        guard hasPositiveComposerLabel else {
            return .block(reason: "Unlabeled field is not a verified chat composer")
        }

        let app: SupportedChatApp
        switch id {
        case "com.apple.mobilesms":
            app = .messages
        case "com.hnc.discord", "com.hnc.discordcanary", "com.hnc.discordptb":
            app = .discord
        default:
            guard config.enabledBrowserBundleIDs.contains(where: { $0.lowercased() == id }) else {
                return .block(reason: "Unsupported application")
            }
            guard let rawURL = browserURL,
                  let (host, segments) = Self.canonicalHTTPSOriginAndSegments(from: rawURL)
            else {
                return .block(reason: "Verified HTTPS browser URL required")
            }
            if (host == "instagram.com" || host == "www.instagram.com"), segments.first == "direct" {
                app = .instagram
            } else if (host == "discord.com" || host.hasSuffix(".discord.com")), segments.first == "channels" {
                app = .discord
            } else if config.allowedBrowserChatHosts.contains(where: { $0.lowercased() == host }) {
                app = .genericBrowserChat
            } else {
                return .block(reason: "Unrecognized browser chat origin or route")
            }
        }
        return config.enabledApps.contains(app) ? .allow(app) : .block(reason: "Chat application is disabled")
    }

    /// Compare exactly the inputs to evaluate(snapshot:config:) within one
    /// editor. Neither a caret move nor a keystroke changes these inputs.
    static func sameEligibility(_ a: FocusedComposerSnapshot, _ b: FocusedComposerSnapshot) -> Bool {
        func sameBytes(_ left: String?, _ right: String?) -> Bool {
            switch (left, right) {
            case (nil, nil): true
            case let (l?, r?): l.utf8.elementsEqual(r.utf8)
            default: false
            }
        }
        return a.focusToken == b.focusToken && a.processID == b.processID && a.windowID == b.windowID &&
            a.isPrivateWindow == b.isPrivateWindow && a.isSecureField == b.isSecureField &&
            sameBytes(a.bundleIdentifier, b.bundleIdentifier) && sameBytes(a.windowTitle, b.windowTitle) &&
            sameBytes(a.browserURL, b.browserURL) && sameBytes(a.axRole, b.axRole) &&
            sameBytes(a.axSubrole, b.axSubrole) && sameBytes(a.axDescription, b.axDescription) &&
            sameBytes(a.placeholderValue, b.placeholderValue)
    }

    public func evaluate(snapshot s: FocusedComposerSnapshot, config: AutospeakConfig) -> Decision {
        evaluateEligibility(
            bundleIdentifier: s.bundleIdentifier,
            windowTitle: s.windowTitle,
            browserURL: s.browserURL,
            isPrivateWindow: s.isPrivateWindow,
            axRole: s.axRole,
            axSubrole: s.axSubrole,
            axDescription: s.axDescription,
            placeholderValue: s.placeholderValue,
            isSecureField: s.isSecureField,
            config: config
        )
    }

    /// Returns sorted, disjoint UTF-16 ranges in the original transcript for both text and image redaction.
    public func sensitiveRanges(in text: String) -> [NSRange] {
        var matches: [NSRange] = []
        _ = scan(text) { range in
            matches.append(range)
            return false
        }
        guard matches.count > 1 else { return matches }
        matches.sort { $0.location < $1.location }
        var merged: [NSRange] = []
        for range in matches {
            if let last = merged.last, range.location < NSMaxRange(last) {
                merged[merged.count - 1] = NSUnionRange(last, range)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    public func containsSensitivePatterns(in text: String) -> Bool {
        scan(text) { _ in true }
    }

    public func redactSensitivePatterns(in text: String) -> String {
        let ranges = sensitiveRanges(in: text)
        guard !ranges.isEmpty else { return text }
        let redacted = NSMutableString(string: text)
        for range in ranges.reversed() {
            redacted.replaceCharacters(in: range, with: "[REDACTED]")
        }
        return redacted as String
    }

    // The original scan preserves word boundaries that can disappear when controls
    // are removed. The second catches labels and values split by those controls.
    private func scan(_ text: String, stopAt: @escaping (NSRange) -> Bool) -> Bool {
        let features = Features(text)
        func search(_ value: String, features: Features, offsets: [Int] = []) -> Bool {
            let full = NSRange(location: 0, length: value.utf16.count)
            for rule in Self.rules where rule.applies(to: features) {
                var found = false
                rule.regex.enumerateMatches(in: value, range: full) { match, _, stop in
                    guard let match, match.range.length > 0 else { return }
                    var range = rule.valueInLookahead ? NSUnionRange(match.range, match.range(at: 1)) : match.range
                    if !offsets.isEmpty {
                        let start = offsets[range.location]
                        let end = offsets[NSMaxRange(range) - 1] + 1
                        range = NSRange(location: start, length: end - start)
                    }
                    if stopAt((text as NSString).rangeOfComposedCharacterSequences(for: range)) {
                        found = true
                        stop.pointee = true
                    }
                }
                if found { return true }
            }
            return false
        }
        if search(text, features: features) { return true }
        guard features.hasInvisible else { return false }

        // Strip only in the search copy. Each retained UTF-16 unit points back to
        // its source, so controls inside a match are covered and nearby emoji stay intact.
        var cleaned = ""
        var offsets: [Int] = []
        offsets.reserveCapacity(text.utf16.count)
        var offset = 0
        for scalar in text.unicodeScalars {
            let next = offset + scalar.utf16.count
            if !Features.invisible(scalar) {
                cleaned.unicodeScalars.append(scalar)
                offsets.append(contentsOf: offset..<next)
            }
            offset = next
        }
        return search(cleaned, features: Features(cleaned), offsets: offsets)
    }
}
