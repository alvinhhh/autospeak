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

    // A match cannot exist without its required characters. For non-ASCII
    // input always run the number checks since ICU recognizes Unicode digits.
    private struct Features {
        let hasAtSign: Bool
        let mayHaveDigits: Bool

        init(_ text: String) {
            hasAtSign = text.utf8.contains(0x40)
            mayHaveDigits = text.utf8.contains { $0 >= 0x80 || (48...57).contains($0) }
        }
    }

    private struct Rule {
        enum Requirement { case none, digit, atSign }
        let regex: NSRegularExpression
        let requires: Requirement

        init(_ pattern: String, requires: Requirement = .none) {
            regex = try! NSRegularExpression(pattern: pattern)
            self.requires = requires
        }

        func applies(to features: Features) -> Bool {
            switch requires {
            case .none: true
            case .digit: features.mayHaveDigits
            case .atSign: features.hasAtSign
            }
        }
    }

    private static let rules: [Rule] = [
        // PEM private key headers/blocks
        Rule(#"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----[\s\S]*?(?:-----END [A-Z0-9 ]*PRIVATE KEY-----|$)"#),
        // JWTs (header.payload.signature)
        Rule(#"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\b"#),
        // HTTP Authorization headers (Basic, Bearer, Digest, Token, ApiKey, or raw credentials) and standalone Bearer tokens
        Rule(#"(?i)\b(?:authorization\s*[:=]\s*(?:(?:basic|bearer|digest|token|api[- ]?key)\s+)?[A-Za-z0-9._~+/=-]{6,}|bearer\s+[A-Za-z0-9._~+/=-]{8,})"#),
        // API keys & cloud credentials (OpenAI, GitHub, AWS, Slack, Google)
        Rule(#"\b(?:sk-[A-Za-z0-9_-]{8,}|gh[pousr]_[A-Za-z0-9_]{8,}|github_pat_[A-Za-z0-9_]+|AKIA[A-Z0-9]{16}|xox[baprs]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{35})\b"#),
        // Labeled passwords / secrets / tokens
        Rule(#"(?i)\b(?:password|passwd|pwd|passcode|pin|secret|api[_ -]?key|access[_ -]?token|private[_ -]?key)\s*(?:is|:|=)\s*\S+"#),
        // 4-to-8 digit OTP / verification / security / 2FA codes (allows newline between label and digits)
        Rule(#"(?i)\b(?:verification|security|login|one[- ]?time|2fa|otp|passcode|auth)(?:\s+code)?(?:\s+is)?[\s:#=-]*\d{4,8}\b"#, requires: .digit),
        // US SSN
        Rule(#"\b\d{3}-\d{2}-\d{4}\b"#, requires: .digit),
        // 13-19 digit card numbers (contiguous or space/dash separated)
        Rule(#"(?<!\d)(?:\d[ -]?){12,18}\d(?!\d)"#, requires: .digit),
        // Email addresses
        Rule(#"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#, requires: .atSign),
        // Phone numbers (+1 555-123-4567, (555) 123-4567, 555-123-4567)
        Rule(#"(?<!\d)(?:\+\d{1,3}[\s.-]?)?(?:\(\d{3}\)|\d{3})[\s.-]\d{3}[\s.-]\d{4}(?!\d)"#, requires: .digit),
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

    /// Returns UTF-16 `NSRange`s of all sensitive matches across the full joined transcript (shared by text and image redaction).
    public func sensitiveRanges(in text: String) -> [NSRange] {
        let fullRange = NSRange(location: 0, length: (text as NSString).length)
        var matches: [NSRange] = []
        let features = Features(text)
        for rule in Self.rules where rule.applies(to: features) {
            for result in rule.regex.matches(in: text, range: fullRange) where result.range.length > 0 {
                matches.append(result.range)
            }
        }
        return matches
    }

    public func containsSensitivePatterns(in text: String) -> Bool {
        let range = NSRange(location: 0, length: text.utf16.count)
        let features = Features(text)
        return Self.rules.contains { $0.applies(to: features) && $0.regex.firstMatch(in: text, range: range) != nil }
    }

    public func redactSensitivePatterns(in text: String) -> String {
        let features = Features(text)
        return Self.rules.reduce(text) { value, rule in
            guard rule.applies(to: features) else { return value }
            return rule.regex.stringByReplacingMatches(in: value, range: NSRange(location: 0, length: value.utf16.count), withTemplate: "[REDACTED]")
        }
    }
}
