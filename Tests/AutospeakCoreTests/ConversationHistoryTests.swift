import XCTest
@testable import AutospeakCore

final class ConversationHistoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testLegacySettingsKeepTheirOriginalPrivacyAndModelChoices() throws {
        let legacy = AutospeakConfig(isEnabled: false, enabledApps: [.messages], excludedTitleKeywords: ["sensitive"],
                                     attachScreenshotForDetails: true, codexModel: "local-model")
        let data = try JSONEncoder().encode(legacy)
        XCTAssertNil((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["conversationPreferences"])
        var loaded = try JSONDecoder().decode(AutospeakConfig.self, from: data)
        XCTAssertEqual(legacy, loaded)
        XCTAssertFalse(loaded.conversation.continueWhileTyping)
        XCTAssertTrue(loaded.conversation.matchMyStyle)
        XCTAssertTrue(loaded.conversation.instantSuggestions)
        XCTAssertFalse(loaded.conversation.prepareRecentReplies)
        XCTAssertEqual(loaded.conversation.emptyEditorDelay, 0.15)
        XCTAssertTrue(loaded.conversation.discordDisplayNames.isEmpty)
        XCTAssertEqual(loaded.conversation.window, 86_400)
        loaded.conversation.historyMinutes = 27
        loaded.conversation.matchMyStyle = false
        loaded.conversation.instantSuggestions = false
        loaded.conversation.emptyEditorDelay = 0.8
        loaded.conversation.discordDisplayNames = ["Example"]
        loaded.conversation.continueWhileTyping = true
        loaded.conversation.prepareRecentReplies = true
        loaded.conversation.automaticSuggestions = false
        loaded.conversation.refreshSeconds = 5
        loaded.codexModel = "chosen-model"
        let updated = try JSONDecoder().decode(AutospeakConfig.self, from: JSONEncoder().encode(loaded))
        XCTAssertEqual(updated, loaded)
        XCTAssertEqual(updated.conversation.window, 1_620)
        XCTAssertFalse(updated.conversation.matchMyStyle)
        XCTAssertFalse(updated.conversation.instantSuggestions)
        XCTAssertTrue(updated.conversation.prepareRecentReplies)
        XCTAssertEqual(updated.conversation.emptyEditorDelay, 0.8)
        XCTAssertEqual(updated.conversation.discordDisplayNames, ["Example"])
        XCTAssertEqual(updated.codexModel, "chosen-model")
        XCTAssertEqual(updated.enabledApps, [.messages])
        XCTAssertFalse(updated.isEnabled)
        XCTAssertTrue(updated.attachScreenshotForDetails)
    }

    func testUntimedOutgoingRowsCanSilenceRepliesWithoutEnteringContext() {
        var settings = ConversationPreferences()
        settings.includeUndatedVisible = false
        let question = ChatMessage("did you go?", author: .other, sentAt: now)
        let response = ChatMessage("only a few minutes", author: .me)
        let photo = ChatMessage("", author: .me)
        for match in [false, true] {
            settings.matchMyStyle = match
            var history = ConversationHistory()
            let input = CapturedWindowContext(transcript: "", page: .init(messages: [question, response]))
            let read = history.read(input, identity: "A", now: now, settings: settings)
            XCTAssertEqual(read.text, "[Other] did you go?")
            XCTAssertEqual(history.voice.sampleCount, 0)
            XCTAssertTrue(history.latestIsOutgoing)
            let previous = history.textFingerprint
            let second = CapturedWindowContext(transcript: "", page: .init(messages: [question, response, photo]))
            _ = history.read(second, identity: "A", now: now, settings: settings)
            XCTAssertTrue(history.latestIsOutgoing)
            XCTAssertNotEqual(history.textFingerprint, previous)
        }
    }

    func testIntervalIsInclusiveAndUndatedRowsAreVisibleOnly() {
        var settings = ConversationPreferences()
        settings.historyMinutes = 5
        var history = ConversationHistory()
        let page = ConversationPage(messages: [
            .init("ancient", author: .other, sentAt: now.addingTimeInterval(-301)),
            .init("first", author: .me, sentAt: now.addingTimeInterval(-300), visible: false),
            .init("hidden", author: .other, visible: false),
            .init("second", author: .other, sentAt: now.addingTimeInterval(-1)),
            .init("third", author: .other)
        ])
        let capture = CapturedWindowContext(transcript: "sidebar", page: page)
        let first = history.read(capture, identity: "A", now: now, settings: settings)
        XCTAssertEqual(first.text, "[Other] second\n[Other] third")
        XCTAssertEqual(history.voice.sampleCount, 1)
        XCTAssertTrue(first.summary.includesUndated)
        XCTAssertEqual(first.summary.messageCount, 2)
        settings.includeUndatedVisible = false
        let strict = history.read(capture, identity: "A", now: now, settings: settings)
        XCTAssertEqual(strict.text, "[Other] second")
        XCTAssertTrue(history.read(.init(transcript: "unknown age"), identity: "A", now: now, settings: settings).text.isEmpty)
        settings.historyMinutes = 0
        let visible = history.read(capture, identity: "A", now: now, settings: settings)
        XCTAssertEqual(visible.text, "[Other] ancient\n[Other] second\n[Other] third")
        XCTAssertEqual(history.voice.sampleCount, 0)
    }

    func testRollingPageOverlapUpdatesEditsAndIsolatesConversations() {
        var history = ConversationHistory()
        let settings = ConversationPreferences()
        func read(_ values: [(String, String)], key: String = "chat") -> String {
            let rows = values.map { ChatMessage($0.1, author: .other, sentAt: now, id: $0.0) }
            return history.read(.init(transcript: "", page: .init(messages: rows)),
                                identity: key, now: now, settings: settings).text
        }
        XCTAssertEqual(read([("1", "one"), ("2", "two"), ("3", "three")]), "[Other] one\n[Other] two\n[Other] three")
        XCTAssertEqual(read([("2", "edited"), ("3", "three"), ("4", "four")]), "[Other] one\n[Other] edited\n[Other] three\n[Other] four")
        XCTAssertEqual(read([("4", "four"), ("5", "five")], key: "second"), "[Other] four\n[Other] five")
        XCTAssertEqual(read([("7", "new")], key: "second"), "[Other] new")
        XCTAssertTrue(read([], key: "second").isEmpty)
    }

    func testUndatedScreenTextExpiresWithoutChangingLastSeenOnEveryPoll() {
        var settings = ConversationPreferences()
        settings.historyMinutes = 1
        var history = ConversationHistory()
        let shot = CapturedWindowContext(transcript: "hey\n11:34")
        XCTAssertEqual(history.read(shot, identity: "A", now: now, settings: settings).text, "hey\n11:34")
        XCTAssertFalse(history.read(shot, identity: "A", now: now.addingTimeInterval(59), settings: settings).text.isEmpty)
        let changedClock = CapturedWindowContext(transcript: "hey\n11:35")
        XCTAssertTrue(history.read(changedClock, identity: "A", now: now.addingTimeInterval(61), settings: settings).text.isEmpty)
        let page = CapturedWindowContext(transcript: "", page: .init(messages: [.init("hello", author: .other)]))
        XCTAssertFalse(history.read(page, identity: "B", now: now, settings: settings).text.isEmpty)
        XCTAssertTrue(history.read(page, identity: "B", now: now.addingTimeInterval(62), settings: settings).text.isEmpty)
    }

    func testCrossMessageRedactionBeforeSpeakerLabels() {
        var history = ConversationHistory()
        let lines: [ChatMessage] = [
            .init("login code:", author: .participant("private sender")),
            .init("123456", author: .participant("private sender")),
            .init("contact a@example.com", author: .me)
        ]
        let output = history.read(.init(transcript: "", page: .init(messages: lines)), identity: "conversation",
                                  now: now, settings: .init())
        XCTAssertTrue(output.text.contains("[REDACTED]"))
        XCTAssertTrue(output.text.contains("[Speaker 1]"))
        for secret in ["private sender", "123456", "example.com"] { XCTAssertFalse(output.text.contains(secret)) }
    }

    func testStyleSamplesNeverEnterTheReplyOrDisplaceTheLatestIncomingPost() {
        for matching in [true, false] {
            var settings = ConversationPreferences()
            settings.contextCharacters = 500
            settings.matchMyStyle = matching
            var history = ConversationHistory()
            let page = ConversationPage(messages: [
                .init("anyone free later?", author: .participant("one"), id: "1"),
                .init("private detail", author: .me, id: "2"),
                .init("[Shared a GIF]", author: .participant("two"), id: "3"),
                .init(String(repeating: "someone ", count: 100), author: .me, id: "4"),
                .init("see u soon", author: .me, id: "5"),
                .init("unattributed line", author: .unknown, id: "6")
            ])
            for _ in 0..<2 {
                let result = history.read(.init(transcript: "unfiltered", page: page), identity: "chat",
                                          now: now, settings: settings)
                XCTAssertEqual(result.text, "[Speaker 2] anyone free later?\n[Speaker 1] [Shared a GIF]")
                XCTAssertEqual(result.summary.messageCount, 2)
                XCTAssertEqual(history.verifiedText, result.text)
                XCTAssertTrue(history.turns.allSatisfy { $0.author.isIncoming })
                XCTAssertEqual(history.turns.last?.text, "[Shared a GIF]")
                XCTAssertEqual(history.voice.sampleCount, matching ? 1 : 0)
            }
            XCTAssertFalse(page.containsOnlyIncomingMessages)
        }
    }

    func testStyleTracksSampleBoundariesSettingsAndTransitionsToScreenText() {
        var history = ConversationHistory()
        var options = ConversationPreferences()
        options.continueWhileTyping = true
        func read(_ posts: [String], incoming: String = "How about later?") {
            let rows = posts.map { ChatMessage($0, author: .me) } + [.init(incoming, author: .other, id: "target")]
            let output = history.read(.init(transcript: "", page: .init(messages: rows)), identity: "chat",
                                      now: now, settings: options)
            XCTAssertEqual(output.text, "[Other] " + incoming)
        }
        let lines = ["that works", "that works"]
        read(lines)
        let separate = history.textFingerprint
        XCTAssertEqual(history.familiarPhrases, ["that works"])
        read([lines.joined(separator: "\n")])
        XCTAssertNotEqual(separate, history.textFingerprint)
        XCTAssertTrue(history.familiarPhrases.isEmpty)
        read(lines)
        read(lines, incoming: "Tomorrow?")
        XCTAssertEqual(history.voice.sampleCount, 2)
        XCTAssertEqual(history.familiarPhrases, ["that works"])
        options.continueWhileTyping = false
        read(lines)
        XCTAssertTrue(history.familiarPhrases.isEmpty)
        _ = history.read(.init(transcript: "screen"), identity: "chat", now: now, settings: options)
        XCTAssertEqual(history.voice.sampleCount, 0)
        read(lines)
        XCTAssertEqual(history.voice.sampleCount, 2)
        options.matchMyStyle = false
        read(lines)
        XCTAssertEqual(history.voice.sampleCount, 0)
    }

    func testPriorScanOnlyAppliesToExactRowsAndCannotHideCrossMessageSecrets() throws {
        var first = ConversationHistory()
        let settings = ConversationPreferences()
        let rows = [ChatMessage("meet at", author: .me), .init("123456", author: .other, id: "same")]
        _ = first.read(.init(transcript: "", page: .init(messages: rows)), identity: "chat", now: now, settings: settings)
        let receipt = try XCTUnwrap(first.checkedPage)
        for changed in [
            [ChatMessage("verification code", author: .me), rows[1]],
            [ChatMessage("verification code", author: .other), .init("", author: .me, id: "file"), rows[1]],
            [rows[0], ChatMessage("OTP: 123456", author: .other, id: "same")],
            rows + [.init("verification", author: .unknown), .init("code 123456", author: .other)]
        ] {
            var fresh = ConversationHistory()
            let output = fresh.read(.init(transcript: "", page: .init(messages: changed)), identity: "chat",
                                    now: now, settings: settings, previouslyChecked: receipt)
            XCTAssertTrue(output.text.contains("[REDACTED]"))
            XCTAssertFalse(output.text.hasSuffix("123456"))
            XCTAssertNil(fresh.checkedPage)
        }
        var restored = ConversationHistory()
        let output = restored.read(.init(transcript: "", page: .init(messages: rows)), identity: "chat",
                                   now: now, settings: settings, previouslyChecked: receipt)
        XCTAssertEqual(output.text, "[Other] 123456")
        XCTAssertNotNil(restored.checkedPage)
    }

    func testNoReplyContextWhenLastIncomingPostExpiresOrIsReattributed() {
        var history = ConversationHistory()
        var settings = ConversationPreferences()
        settings.historyMinutes = 1
        func read(_ author: ChatMessage.Author, offset: Double = 0) -> String {
            let page = ConversationPage(messages: [
                .init("why?", author: author, sentAt: now.addingTimeInterval(-59), id: "a"),
                .init("i have a question", author: .me, sentAt: now, id: "b")
            ])
            return history.read(.init(transcript: "", page: page), identity: "chat",
                                now: now.addingTimeInterval(offset), settings: settings).text
        }
        XCTAssertEqual(read(.other), "[Other] why?")
        XCTAssertTrue(read(.me).isEmpty)
        XCTAssertTrue(read(.unknown).isEmpty)
        XCTAssertEqual(read(.other), "[Other] why?")
        XCTAssertTrue(read(.other, offset: 2).isEmpty)
        XCTAssertEqual(history.voice.sampleCount, 1)
        XCTAssertTrue(history.turns.isEmpty)
    }

    func testSensitiveLabelOutsideIntervalStillProtectsItsValue() {
        let page = ConversationPage(messages: [
            .init("login code:", sentAt: now.addingTimeInterval(-86_401)),
            .init("197234", author: .other, sentAt: now),
        ])
        var history = ConversationHistory()
        let result = history.read(.init(transcript: "", page: page), identity: "A", now: now, settings: .init())
        XCTAssertEqual(result.summary.messageCount, 1)
        XCTAssertEqual(result.text, "[Other] [REDACTED]")
    }

    func testNewestRowsAreBoundedAndPromptPreservesLargerHistoryWhenRequested() {
        var history = ConversationHistory()
        var settings = ConversationPreferences()
        settings.contextCharacters = 8_000
        let messages: [ChatMessage] = [
            .init("start-marker", author: .other), .init(String(repeating: "x", count: 5_000), author: .other),
            .init("last-marker", author: .other)
        ]
        let result = history.read(.init(transcript: "", page: .init(messages: messages)),
                                  identity: "test", now: now, settings: settings)
        let request = SuggestionRequest(generationID: 1, app: .messages, windowTitle: "", ocrTranscript: result.text,
                                        contextCharacterLimit: settings.characterLimit, mode: .ambientGhost)
        let prompt = PromptSanitizer.buildPrompt(for: request, customStylePrompt: "")
        XCTAssertTrue(prompt.contains("start-marker"))
        XCTAssertTrue(prompt.contains("last-marker"))
        settings.contextCharacters = 500
        let clipped = history.read(.init(transcript: "", page: .init(messages: messages)),
                                   identity: "test", now: now, settings: settings)
        XCTAssertEqual(clipped.text, "[Other] last-marker")
        XCTAssertTrue(clipped.summary.limited)
        let huge = history.read(.init(transcript: "", page: .init(messages: [.init(String(repeating: "a", count: 2100), author: .other)])),
                                identity: "test", now: now, settings: settings)
        XCTAssertEqual(huge.text.count, 500)
        XCTAssertTrue(huge.text.hasPrefix("[Other] …"))
        let many = (0..<700).map { ChatMessage("line \($0)", author: .other) }
        let capped = history.read(.init(transcript: "", page: .init(messages: many)), identity: "B", now: now, settings: .init())
        XCTAssertEqual(capped.summary.messageCount, ConversationHistory.rowLimit)
        XCTAssertTrue(capped.text.hasSuffix("line 699"))
        XCTAssertTrue(capped.summary.limited)
    }

    func testAvailableModelsFilterHiddenMalformedAndDuplicateIDs() {
        let cache = Data(#"{"models":[{"visibility":"list","slug":"chat-sol","display_name":"Sol","service_tiers":[{"id":"priority"}]},{"visibility":"hide","slug":"internal"},{"visibility":"list","slug":"--switch"},{"visibility":"list","slug":"chat-sol"},{"visibility":"list","slug":"chat-astra"}]}"#.utf8)
        let models = CodexModel.parse(cache)
        XCTAssertEqual(models.map(\.id), ["chat-sol", "chat-astra"])
        XCTAssertEqual(models.map(\.name), ["Sol", "chat-astra"])
        XCTAssertEqual(models.map(\.speeds), [[.standard, .fast], [.standard]])
        let tiers = Data(#"{"models":[{"visibility":"list","slug":"two-speeds","service_tiers":[{"id":"ultrafast"},{"id":"priority"},{"id":"unused"}]}]}"#.utf8)
        XCTAssertEqual(CodexModel.parse(tiers).first?.speeds, [.standard, .fast, .ultrafast])
        XCTAssertTrue(CodexModel.parse(Data()).isEmpty)
        for value in ["", "with space", "-m", "a\nb", "a\"b", String(repeating: "A", count: 150)] {
            XCTAssertFalse(CodexModel.isValidID(value))
        }
    }
}
