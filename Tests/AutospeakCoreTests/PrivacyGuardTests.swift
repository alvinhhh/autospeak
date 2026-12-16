import XCTest
@testable import AutospeakCore

func composerFixture(
    _ id: String = "com.apple.MobileSMS",
    focusToken: UUID = UUID(),
    title: String = "Friends",
    url: String? = nil,
    role: String = "AXTextArea",
    subrole: String? = nil,
    description: String? = nil,
    secure: Bool = false,
    privateWindow: Bool = false,
    empty: Bool = true,
    placeholder: String? = "iMessage",
    inputFrameAX: CGRect = CGRect(x: 200, y: 520, width: 580, height: 48),
    contentFrameAX: CGRect? = CGRect(x: 0, y: 60, width: 800, height: 540)
) -> FocusedComposerSnapshot {
    .init(
        focusToken: focusToken,
        bundleIdentifier: id,
        appName: "Chat",
        windowTitle: title,
        browserURL: url,
        windowID: 42,
        windowFrameAX: CGRect(x: 0, y: 0, width: 800, height: 600),
        inputFrameAX: inputFrameAX,
        contentFrameAX: contentFrameAX,
        axRole: role,
        axSubrole: subrole,
        axDescription: description,
        isSecureField: secure,
        isPrivateWindow: privateWindow,
        isEmpty: empty,
        placeholderValue: placeholder,
        processID: 1234
    )
}

final class PrivacyGuardTests: XCTestCase {
    func testClassificationAndExclusions() {
        let guardrail = PrivacyGuard()
        func decision(_ s: FocusedComposerSnapshot, config: AutospeakConfig = .init()) -> PrivacyGuard.Decision {
            guardrail.evaluate(snapshot: s, config: config)
        }
        XCTAssertEqual(decision(composerFixture()), .allow(.messages))
        for id in ["com.hnc.Discord", "com.hnc.DiscordCanary", "com.hnc.DiscordPTB"] {
            XCTAssertEqual(decision(composerFixture(id, placeholder: "Message #general")), .allow(.discord))
        }
        for id in ["com.apple.Safari", "com.google.Chrome", "company.thebrowser.Browser"] {
            XCTAssertEqual(decision(composerFixture(id, url: "https://www.instagram.com/direct/t/123", placeholder: "Message...")), .allow(.instagram))
            XCTAssertEqual(decision(composerFixture(id, url: "https://discord.com/channels/1/2", placeholder: "Message #general")), .allow(.discord))
            XCTAssertEqual(decision(composerFixture(id, title: "Instagram", placeholder: "Message...")), .block(reason: "Verified HTTPS browser URL required"))
            XCTAssertEqual(decision(composerFixture(id, url: "http://www.instagram.com/direct", placeholder: "Message...")), .block(reason: "Verified HTTPS browser URL required"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://www.instagram.com:8443/direct", placeholder: "Message...")), .block(reason: "Verified HTTPS browser URL required"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://user@www.instagram.com/direct", placeholder: "Message...")), .block(reason: "Verified HTTPS browser URL required"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://www.instagram.com/direct/../accounts/login", placeholder: "Message...")), .block(reason: "Verified HTTPS browser URL required"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://www.instagram.com/direct/%2e%2e/accounts/login", placeholder: "Message...")), .block(reason: "Verified HTTPS browser URL required"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://www.instagram.com/directEvil", placeholder: "Message...")), .block(reason: "Unrecognized browser chat origin or route"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://discord.com/channelsEvil", placeholder: "Message...")), .block(reason: "Unrecognized browser chat origin or route"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://instagram.com.evil.example/direct", placeholder: "Message...")), .block(reason: "Unrecognized browser chat origin or route"))
            XCTAssertEqual(decision(composerFixture(id, url: "https://www.instagram.com/accounts/login", placeholder: "Message...")), .block(reason: "Unrecognized browser chat origin or route"))
        }
        var genericCfg = AutospeakConfig(enabledApps: [.messages, .discord, .instagram, .genericBrowserChat])
        genericCfg.allowedBrowserChatHosts = ["web.whatsapp.com"]
        XCTAssertEqual(decision(composerFixture("com.google.Chrome", title: "Chat", url: "https://web.whatsapp.com/", placeholder: "Type a message"), config: genericCfg), .allow(.genericBrowserChat))
        XCTAssertEqual(decision(composerFixture("com.google.Chrome", title: "WhatsApp", url: "https://evil.example/", placeholder: "Type a message"), config: genericCfg), .block(reason: "Unrecognized browser chat origin or route"))

        for title in ["PASSWORD", "Incognito", "Banking"] {
            XCTAssertEqual(decision(composerFixture(title: title)), .block(reason: "Excluded title or URL"))
        }
        XCTAssertEqual(decision(composerFixture(privateWindow: true)), .block(reason: "Private browsing window"))
        XCTAssertEqual(decision(composerFixture("COM.APPLE.PASSWORDS")), .block(reason: "Excluded application"))
        for field in [composerFixture(role: "AXSecureTextField"), composerFixture(subrole: "AXSecureTextField"), composerFixture(secure: true)] {
            XCTAssertEqual(decision(field), .block(reason: "Secure password field"))
        }
        // Unrelated multiline editors (AXTextArea with neutral/profile metadata) MUST be rejected!
        XCTAssertEqual(decision(composerFixture("com.hnc.Discord", role: "AXTextArea", placeholder: "About me")), .block(reason: "Unlabeled field is not a verified chat composer"))
        XCTAssertEqual(decision(composerFixture("com.hnc.Discord", role: "AXTextArea", placeholder: nil)), .block(reason: "Unlabeled field is not a verified chat composer"))
        XCTAssertEqual(decision(composerFixture(subrole: "AXSearchField")), .block(reason: "Search field is not a chat composer"))
        XCTAssertEqual(decision(composerFixture(role: "AXComboBox")), .block(reason: "Focus is outside a chat composer"))
        XCTAssertEqual(decision(composerFixture(role: "AXTextField", placeholder: nil)), .block(reason: "Unlabeled field is not a verified chat composer"))
        XCTAssertEqual(decision(composerFixture(role: "AXTextField", placeholder: "iMessage")), .allow(.messages))
        XCTAssertEqual(decision(composerFixture(placeholder: "Search messages")), .block(reason: "Non-composer input field"))
        XCTAssertEqual(decision(composerFixture(description: "Filter channels")), .block(reason: "Non-composer input field"))
        XCTAssertEqual(decision(composerFixture("com.hnc.Discord", placeholder: "Message #shopping")), .allow(.discord))
        XCTAssertEqual(decision(composerFixture("com.hnc.Discord", placeholder: "Enter PIN")), .block(reason: "Non-composer input field"))
    }

    func testRedactionAndMultilineSensitiveRanges() {
        let guarder = PrivacyGuard()
        let secrets = [
            "sk-proj-example01234",
            "ghp_example012345",
            "AKIAABCDEFGHIJKLMNOP",
            "123-45-6789",
            "4111 1111 1111 1111",
            "OTP: 123456",
            "verification code is 654321",
            "security code: 4829",
            "otp: ١٢٣٤",
            "verification code\n４５６７",
            "secret: alphabet",
            "Bearer abcdefgh",
            "2fa code 12345678",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.signatureToken123",
            "Bearer superSecretTokenValue1234",
            "Authorization: Basic dXNlcjpwYXNzd29yZA==",
            "Authorization: Bearer abcdef12345678",
            "password: mySuperSecretPassword!",
            "alice@example.com",
            "+1 555-867-5309",
            "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQE\n-----END PRIVATE KEY-----"
        ]
        for secret in secrets {
            let redacted = guarder.redactSensitivePatterns(in: secret)
            XCTAssertEqual(redacted, "[REDACTED]", "Failed to redact: \(secret)")
            XCTAssertTrue(guarder.containsSensitivePatterns(in: secret))
            XCTAssertFalse(guarder.sensitiveRanges(in: secret).isEmpty)
        }
        let multiline = "Your verification code:\n948271"
        let ranges = guarder.sensitiveRanges(in: multiline)
        XCTAssertFalse(ranges.isEmpty)
        XCTAssertTrue(guarder.redactSensitivePatterns(in: multiline).contains("[REDACTED]"))
        XCTAssertFalse(guarder.redactSensitivePatterns(in: multiline).contains("948271"))
        XCTAssertFalse(guarder.containsSensitivePatterns(in: "yo wanna grab ramen tonight at 7?"))
    }
}
