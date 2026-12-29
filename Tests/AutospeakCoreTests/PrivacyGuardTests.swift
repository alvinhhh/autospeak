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
    func testEligibilityCanOnlyBeReusedForTheSameFieldAndMetadata() {
        let token = UUID()
        let field = composerFixture(focusToken: token)
        XCTAssertTrue(PrivacyGuard.sameEligibility(field, composerFixture(focusToken: token, empty: false)))
        for other in [
            composerFixture(), composerFixture("com.hnc.Discord", focusToken: token),
            composerFixture(focusToken: token, title: "Other"),
            composerFixture(focusToken: token, url: "https://example.com"),
            composerFixture(focusToken: token, role: "AXTextField"),
            composerFixture(focusToken: token, subrole: "AXSecureTextField"),
            composerFixture(focusToken: token, description: "Search"),
            composerFixture(focusToken: token, secure: true),
            composerFixture(focusToken: token, privateWindow: true),
            composerFixture(focusToken: token, placeholder: "Find")
        ] {
            XCTAssertFalse(PrivacyGuard.sameEligibility(field, other))
        }
        let title = composerFixture(focusToken: token, title: "café")
        let differentBytes = composerFixture(focusToken: token, title: "cafe\u{301}")
        XCTAssertFalse(PrivacyGuard.sameEligibility(title, differentBytes))
    }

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

    func testWindowMetadataExclusionsMatchLiteralPercentEncodedKeywordsAndFullURLs() {
        let guardrail = PrivacyGuard()
        let prefix = "https://discord.com/channels/1/2?topic="
        let encodedTopics = ["%63%61%66%C3%A9", "%63%61%66%c3%a9", "%63%61%66%c3%A9"]
        for excludedTopic in encodedTopics {
            for exclusion in [excludedTopic, prefix + excludedTopic] {
                var config = AutospeakConfig()
                config.excludedTitleKeywords = [exclusion]
                for topic in encodedTopics {
                    let url = prefix + topic
                    XCTAssertFalse(guardrail.isWindowMetadataAllowed(
                        windowTitle: "Friends", browserURL: url, isPrivateWindow: false, config: config
                    ), "Exclusion: \(exclusion), URL: \(url)")
                    XCTAssertEqual(guardrail.evaluate(snapshot: composerFixture(
                        "com.google.Chrome", url: url, placeholder: "Message #general"
                    ), config: config), .block(reason: "Excluded title or URL"), exclusion)
                }
                for url in [nil, Optional(prefix + "weekend")] {
                    XCTAssertTrue(guardrail.isWindowMetadataAllowed(
                        windowTitle: "Friends", browserURL: url, isPrivateWindow: false, config: config
                    ), exclusion)
                }
            }
        }
    }

    func testWindowMetadataExclusionsStillMatchDecodedKeywordsAndTitles() {
        let guardrail = PrivacyGuard()
        for (keyword, encodedTopic) in [
            ("CAFÉ", "%63%61%66%C3%A9"),
            ("PASSWORD", "%70%61%73%73%77%6f%72%64")
        ] {
            var config = AutospeakConfig()
            config.excludedTitleKeywords = [keyword]
            XCTAssertFalse(guardrail.isWindowMetadataAllowed(
                windowTitle: "Friends", browserURL: "https://discord.com/channels/1/2?topic=" + encodedTopic,
                isPrivateWindow: false, config: config
            ), keyword)
            XCTAssertFalse(guardrail.isWindowMetadataAllowed(
                windowTitle: "Chat: " + keyword.lowercased(), browserURL: nil,
                isPrivateWindow: false, config: config
            ), keyword)
            XCTAssertTrue(guardrail.isWindowMetadataAllowed(
                windowTitle: "Friends", browserURL: "https://discord.com/channels/1/2?topic=weekend",
                isPrivateWindow: false, config: config
            ), keyword)
        }
    }

    private func checkDiscordField(_ placeholder: String?, _ description: String?, _ expected: PrivacyGuard.Decision,
                                   line: UInt = #line) {
        let environments: [(String, String?)] = [("com.hnc.Discord", nil), ("com.google.Chrome", "https://discord.com/channels/1/2")]
        for (bundle, url) in environments {
            let field = composerFixture(bundle, url: url, description: description, placeholder: placeholder)
            XCTAssertEqual(PrivacyGuard().evaluate(snapshot: field, config: .init()), expected,
                           "\(bundle) \(placeholder ?? "") \(description ?? "")", line: line)
        }
    }

    func testDiscordExplicitMessageEditLabelsAreBlockedInNativeAndBrowserComposers() {
        for label in ["Edit message", "Editing message", "Edit your message", "  EDIT THIS MESSAGE"] {
            let block = PrivacyGuard.Decision.block(reason: "Non-composer input field")
            checkDiscordField(label, nil, block)
            checkDiscordField("Message #general", label, block)
            checkDiscordField(nil, "Text area\n" + label, block)
        }
    }

    func testDiscordChannelAndRecipientNamesContainingEditMessageRemainAllowed() {
        for label in ["Message #edit-message", "Message @Edit Message"] {
            checkDiscordField(label, nil, .allow(.discord))
            checkDiscordField(nil, label, .allow(.discord))
        }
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

    func testSensitiveRangesCoverGroupedCodesAndSecretSeparators() {
        for sensitive in [
            "OTP # 123 456", "login code is:\n１２３‑４５６", "2FA code — 12 34 56",
            "OTP: 12  34", "passcode: 123 - 456", "OTP: 123.456",
            "one‑time code -> 1234", "one-time password: 1 2 3 4", "PIN 1234", "passcode: 1234 5678",
            "١٢٣\u{202F}٤٥٦ is your verification code", "security code：１２３４",
            "password -> alphabet", "password: \"alpha beta\"", "secret = 'alpha beta'",
            "password is: alphabet", "api_key — alphabet", "secret → alphabet",
            "access-token = alphabet", "Pwd IS alphabet", "BEARER alphabet",
            "github_pat_example", "xoxb-abcdefghijk", "AIza" + String(repeating: "z", count: 35)
        ] {
            assertSensitiveSpan(sensitive)
        }
    }

    func testSensitiveRangesRetainOriginalOffsetsAcrossInvisibleScalars() {
        for sensitive in [
            "O\u{200B}TP: 12\u{2060}34\u{FEFF}56",
            "verifi\u{202E}cation code: ١٢\u{2069}٣٤",
            "pass\u{200D}word i\u{200C}s alphabet",
            "B\u{00AD}earer alphabet", "s\u{0}k-abcdefghijk",
            "alice@exam\u{FE0F}ple.com", "otp 𝟙𝟚\u{200B}𝟛𝟜"
        ] {
            assertSensitiveSpan(sensitive)
        }
        // Joining the prefix and label erases the original word boundary.
        assertSensitiveSpan("OTP 4321", prefix: "text\u{0}")
        assertSensitiveSpan("OTP: 1234", prefix: "🔐", suffix: "👩🏾‍💻❤️")
    }

    func testOverlappingRulesUseOriginalTextAndMergeOnlyTheirCoverage() {
        let guardrail = PrivacyGuard()
        let first = "password: Bearer abcdefghijkl"
        let second = "pin: 1234 5678"
        let prefix = "👨‍👩‍👧‍👦 "
        let middle = " and 👩🏾‍💻 "
        let input = prefix + first + middle + second + " ❤️"
        let expected = [NSRange(location: prefix.utf16.count, length: first.utf16.count),
                        NSRange(location: (prefix + first + middle).utf16.count, length: second.utf16.count)]
        XCTAssertEqual(guardrail.sensitiveRanges(in: input), expected)
        XCTAssertTrue(guardrail.containsSensitivePatterns(in: input))
        XCTAssertEqual(guardrail.redactSensitivePatterns(in: input), prefix + "[REDACTED]" + middle + "[REDACTED] ❤️")
        assertSensitiveSpan("password: secret: alphabet")
        assertSensitiveSpan("secret: api key = example")
        assertSensitiveSpan("secret: sk-abcdefghijk")
        assertSensitiveSpan("password: alice@example.com")
    }

    func testOrdinaryDraftsAndEmojiRemainUnchanged() {
        let guardrail = PrivacyGuard()
        for text in [
            "", "What time is dinner?", "I have password issues", "pin island on the map",
            "Let's try the secret ingredient", "login code 123", "OTP 123456789",
            "the order is 123 456", "pin-point accuracy", "1234 is your score",
            "see you at 7 👩🏾‍💻 ❤️ 🏳️‍🌈", "a\u{200B}b 👨‍👩‍👧‍👦 \u{2060} hi"
        ] {
            XCTAssertFalse(guardrail.containsSensitivePatterns(in: text), text)
            XCTAssertEqual(guardrail.sensitiveRanges(in: text), [], text)
            XCTAssertEqual(Array(guardrail.redactSensitivePatterns(in: text).utf8), Array(text.utf8), text)
        }
    }

    private func assertSensitiveSpan(_ sensitive: String, prefix: String = "👩🏾‍💻 ❤️ ", suffix: String = " 👨‍👩‍👧‍👦") {
        let guardrail = PrivacyGuard()
        let input = prefix + sensitive + suffix
        XCTAssertTrue(guardrail.containsSensitivePatterns(in: input), sensitive)
        XCTAssertEqual(guardrail.sensitiveRanges(in: input),
                       [NSRange(location: prefix.utf16.count, length: sensitive.utf16.count)], sensitive)
        XCTAssertEqual(guardrail.redactSensitivePatterns(in: input), prefix + "[REDACTED]" + suffix, sensitive)
    }

    /// Fields that decide eligibility but are not part of the focus identity
    /// must be checked again even when the element and conversation are the same.
    @MainActor func testSameFieldIsClassifiedAgainWhenAnyPrivacyPropertyChanges() async throws {
        @MainActor final class Editor: WindowContextCapturing, TextInserting {
            var inserts = 0
            func captureContext(for snapshot: FocusedComposerSnapshot, includePNGData: Bool) async throws -> CapturedWindowContext {
                .init(transcript: "", page: .init(messages: [.init("Which album is worth hearing?", author: .other, id: "1")]))
            }
            func insertText(_ text: String, into snapshot: FocusedComposerSnapshot) async -> Bool { inserts += 1; return true }
        }
        let token = UUID()
        func field(title: String = "Instagram", url: String = "https://www.instagram.com/direct/t/42/",
                   app: String = "com.google.Chrome", role: String = "AXTextArea", subrole: String? = nil,
                   label: String? = "Message", placeholder: String? = "Message...",
                   secure: Bool = false, privateWindow: Bool = false) -> FocusedComposerSnapshot {
            FocusedComposerSnapshot(focusToken: token, bundleIdentifier: app, appName: "Google Chrome",
                windowTitle: title, browserURL: url, windowID: 7,
                windowFrameAX: CGRect(x: 0, y: 0, width: 900, height: 700),
                inputFrameAX: CGRect(x: 250, y: 640, width: 600, height: 40),
                axRole: role, axSubrole: subrole, axDescription: label, isSecureField: secure,
                isPrivateWindow: privateWindow, isEmpty: true, placeholderValue: placeholder, processID: 42)
        }
        let changed: [(String, FocusedComposerSnapshot)] = [
            ("secure flag", field(secure: true)), ("secure role", field(role: "AXSecureTextField")),
            ("secure subrole", field(subrole: "AXSecureTextField")), ("search subrole", field(subrole: "AXSearchField")),
            ("role", field(role: "AXButton")), ("private window", field(privateWindow: true)),
            ("description", field(label: "Password")), ("placeholder", field(placeholder: "Search")),
            ("labels", field(label: nil, placeholder: nil)), ("title", field(title: "My Bank")),
            ("route", field(url: "https://www.instagram.com/accounts/edit/")),
            ("scheme", field(url: "http://www.instagram.com/direct/t/42/")), ("app", field(app: "com.example.editor"))
        ]
        var config = AutospeakConfig(debounceSeconds: 0, minimumRequestIntervalSeconds: 0)
        config.excludedTitleKeywords = ["bank"]
        func ready(_ live: @escaping @MainActor () -> FocusedComposerSnapshot?) async throws
            -> (AutospeakCoordinator, Editor, DisplayedSuggestionToken) {
            let editor = Editor()
            let c = AutospeakCoordinator(config: config, backend: MockSuggestionBackend(), capturer: editor, inserter: editor)
            c.focusRevalidator = live
            await c.handleFocusUpdate(field())
            await c.pollCaptureIfNeeded()
            await c.handleFocusUpdate(field())
            await c.pollCaptureIfNeeded()
            return (c, editor, try XCTUnwrap(c.activeDisplayedToken))
        }
        for (name, altered) in changed {
            var live = field()
            for viaTab in [false, true] {
                live = field()
                let (c, editor, reply) = try await ready { live }
                live = altered
                if viaTab { await c.handleKeyEvent(.tab(modifiers: []), expectedToken: reply) }
                else {
                    await c.pollCaptureIfNeeded()
                    XCTAssertNil(c.activeDisplayedToken, name)
                    XCTAssertNil(c.activeSnapshot, name)
                }
                XCTAssertEqual(editor.inserts, 0, name)
            }
            live = field()
            let (c, _, _) = try await ready { live }
            await c.handleFocusUpdate(altered)
            XCTAssertNil(c.activeSnapshot, name)
            XCTAssertNil(c.activeApp, name)
            XCTAssertNil(c.activeDisplayedToken, name)
            await c.handleFocusUpdate(field())
            XCTAssertEqual(c.activeApp, .instagram, name)
        }

        let settings: [(String, (inout AutospeakConfig) -> Void)] = [
            ("paused", { $0.isEnabled = false }), ("app off", { $0.enabledApps.remove(.instagram) }),
            ("app excluded", { $0.excludedBundleIDs.insert("com.google.Chrome") }),
            ("browser off", { $0.enabledBrowserBundleIDs = [] }),
            ("title excluded", { $0.excludedTitleKeywords.append("instagram") })
        ]
        for (name, change) in settings {
            let (c, editor, reply) = try await ready { field() }
            change(&c.config)
            XCTAssertNil(c.activeSnapshot, name)
            await c.handleKeyEvent(.tab(modifiers: []), expectedToken: reply)
            await c.handleFocusUpdate(field())
            XCTAssertNil(c.activeSnapshot, name)
            XCTAssertNil(c.activeApp, name)
            await c.pollCaptureIfNeeded()
            XCTAssertNil(c.activeDisplayedToken, name)
            XCTAssertEqual(editor.inserts, 0, name)
        }
    }
}
